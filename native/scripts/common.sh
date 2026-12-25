# 构建和快测脚本共用的部分，由 build.sh、test.sh、test-media.sh、test-app.sh、package.sh、perf-lock.sh 加载，
# 不单独跑。
#
# 模块按依赖分层编：Kernel 先编，Media 和 Agent 都只依赖 Kernel，两个同时编。
# 加新模块：改 MODULES 和 module_deps 两处。

NATIVE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS="$NATIVE/scripts"
# shellcheck source=/dev/null
source "${EDITING_AGENT_TEMP_ENV:-/Volumes/硬盘/剪辑agent/.local-ci/temp-env.sh}" || {
    echo "$(basename "$0")：外盘临时目录加载失败，停止。" >&2
    exit 1
}

MODULES=(Kernel Media Agent Workers)

# 模块直接依赖的模块，按编译顺序。
module_deps() {
    case "$1" in
        Kernel) ;;
        Media | Agent | Workers) echo Kernel ;;
        *) echo "未知模块：$1" >&2; return 1 ;;
    esac
}

# 最低系统版本：所有 swiftc 调用（经 swiftc_old）都带 -target。媒体用了 CVReadOnlyPixelBuffer，要 macOS 26。
# 安装包的 LSMinimumSystemVersion 跟着可执行文件里记的走，也就是这个值。
MACOS_MIN=26.0
TARGET="$(uname -m)-apple-macos$MACOS_MIN"

# 产物根目录（每个工作树自己的）。模块缓存（系统框架编出来的 Clang 模块和 Swift 模块，冷的时候占
# 冷构建九成时间）各工作树共用一份，放在外盘 .local-ci/cache/ 下：编译器自己加锁、按编译器版本和参数
# 分目录，多个工作树同时编不冲突；这里只有系统和 SDK 的模块，各工作树自己的产物还在 BUILD_ROOT。
# 可以整个删掉，会自动重建，但只在没人编译时删。不要用符号链接指过去（旧驱动会崩）。
BUILD_ROOT="${NATIVE_BUILD_DIR:-$NATIVE/.build}"
MODULE_CACHE="${NATIVE_MODULE_CACHE:-$(dirname "${TMPDIR%/}")/cache/swift-modules}"

# 并行度：编一个模块时代码生成用几个线程、编测试程序时同时跑几个前端。取性能核数。
JOBS="$(sysctl -n hw.perflevel0.physicalcpu 2>/dev/null || echo 4)"

# ---- perf 锁（正式计时独占机器）和 screen 锁（拉窗口、冒烟）----
# 拿锁：mkdir 原子拿，owner 里写谁、做什么、北京时间和一个随机令牌，同时导出令牌（perf 锁是
# EDITING_AGENT_PERF_TOKEN，screen 锁是 EDITING_AGENT_SCREEN_TOKEN）；放锁：令牌对上才删。
# 命令行用 scripts/perf-lock.sh take|release|status。
# build.sh、test*.sh、package.sh 开头都调 perf_lock_wait：锁在、又不是自己的（令牌对不上），就打印 owner，
# 每 10 秒看一次，等锁空了再开工，最多等 30 分钟，超时返回非零。查锁和真正开工之间有一个很短的窗口，
# 这期间别人拿到锁拦不住：所以拿 perf 锁的一方拿到后先等「残余负载」退完（perf_lock_drain），再交给计时。
# 冒烟、开窗口的作业（拉起应用、导出、ffmpeg，按进程名认不全）全程拿着 screen 锁，所以残余负载也算上
# 别人拿着的 screen 锁；自己这个作业拿着的（令牌对得上）不算。
LOCK_DIR="$(dirname "${TMPDIR%/}")/locks"
PERF_LOCK="${EDITING_AGENT_PERF_LOCK:-$LOCK_DIR/perf}"
SCREEN_LOCK="${EDITING_AGENT_SCREEN_LOCK:-$LOCK_DIR/screen}"
PERF_WAIT_MAX="${EDITING_AGENT_PERF_WAIT_MAX:-1800}"  # 秒；自检用环境变量改小
SCREEN_WAIT_MAX="${EDITING_AGENT_SCREEN_WAIT_MAX:-1800}"
# 残余负载：按进程名（整名匹配的扩展正则）认编译器和测试程序；最多等多少秒。自检用环境变量改。
PERF_DRAIN="${EDITING_AGENT_PERF_DRAIN:-swift-frontend|xctest|[a-z]+-tests}"
PERF_DRAIN_MAX="${EDITING_AGENT_PERF_DRAIN_MAX:-300}"

# lock_mine <锁目录> <令牌>：令牌非空、和 owner 里记的一样。
lock_mine() { [ -n "$2" ] && grep -qxF "token=$2" "$1/owner" 2>/dev/null; }

# lock_owner <锁目录>：owner 里除令牌以外的几行，接成一行。
lock_owner() { grep -v '^token=' "$1/owner" 2>/dev/null | paste -sd ' ' - || true; }

# lock_take <锁目录> <锁名> <谁、做什么> <最多等秒>：等锁空（每 10 秒看一次）再拿，令牌放在 LOCK_TOKEN。
# 到点没拿到返回 75。
lock_take() {
    local dir="$1" name="$2" waited=0
    until mkdir "$dir" 2>/dev/null; do
        [ "$waited" -gt 0 ] || echo "${name} 锁被占（$(lock_owner "$dir")），等它空了再拿。" >&2
        if [ "$waited" -ge "$4" ]; then
            echo "等了 ${waited} 秒 ${name} 锁还没空，没拿到。" >&2
            return 75
        fi
        sleep 10
        waited=$((waited + 10))
    done
    LOCK_TOKEN="$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
    printf '%s\n%s\ntoken=%s\n' "$3" "$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S +08')" "$LOCK_TOKEN" >"$dir/owner"
}

# lock_release <锁目录> <锁名> <令牌>：锁是自己的才删；锁已经不在了也算放了。
lock_release() {
    [ -d "$1" ] || return 0
    lock_mine "$1" "$3" || { echo "${2} 锁不是自己的（$(lock_owner "$1")），不放。" >&2; return 1; }
    rm -r "$1"
}

perf_lock_mine() { lock_mine "$PERF_LOCK" "${EDITING_AGENT_PERF_TOKEN:-}"; }
perf_lock_owner() { lock_owner "$PERF_LOCK"; }
perf_lock_release() { lock_release "$PERF_LOCK" perf "${EDITING_AGENT_PERF_TOKEN:-}"; }
screen_lock_mine() { lock_mine "$SCREEN_LOCK" "${EDITING_AGENT_SCREEN_TOKEN:-}"; }
screen_lock_release() { lock_release "$SCREEN_LOCK" screen "${EDITING_AGENT_SCREEN_TOKEN:-}"; }

# screen_lock_take <谁、做什么>：等 screen 锁空（最多 SCREEN_WAIT_MAX 秒，超时返回 75）再拿，导出令牌。
screen_lock_take() {
    lock_take "$SCREEN_LOCK" screen "$1" "$SCREEN_WAIT_MAX" || return
    export EDITING_AGENT_SCREEN_TOKEN="$LOCK_TOKEN"
}

# 屏幕锁着时窗口不算看得见，挂着表单的窗口截不到（C-1224-24）：靠这两样判断的，锁着就报 blocked。
screen_is_locked() { [[ "$(ioreg -n Root -d1 -a)" == *CGSSessionScreenIsLocked* ]]; }

# perf_lock_wait <脚本名>
perf_lock_wait() {
    local me="$1" waited=0
    while [ -d "$PERF_LOCK" ] && ! perf_lock_mine; do
        [ "$waited" -gt 0 ] ||
            echo "${me}：perf 锁被占（$(perf_lock_owner)），等它空了再开工，最多等 $((PERF_WAIT_MAX / 60)) 分钟。" >&2
        if [ "$waited" -ge "$PERF_WAIT_MAX" ]; then
            echo "${me}：等了 ${waited} 秒 perf 锁还没空（$(perf_lock_owner)），退出。" >&2
            return 75
        fi
        sleep 10
        waited=$((waited + 10))
    done
    [ "$waited" -eq 0 ] || echo "${me}：perf 锁空了，等了 ${waited} 秒，开工。" >&2
}

# perf_lock_take <谁、做什么>：等锁空（同上，最多 30 分钟）再拿；拿到后导出令牌，再等残余负载退完。超时返回 75。
perf_lock_take() {
    lock_take "$PERF_LOCK" perf "$1" "$PERF_WAIT_MAX" || return
    export EDITING_AGENT_PERF_TOKEN="$LOCK_TOKEN"
    perf_lock_drain
}

# perf_residual：残余负载，比如「swift-frontend×3 kernel-tests×1 screen 锁（谁、做什么、几点）」；
# 没有就什么也不打。进程按名字计数；screen 锁在、又不是自己的才算。
perf_residual() {
    local pids out=""
    pids="$(pgrep -x "$PERF_DRAIN" 2>/dev/null | tr '\n' ',')" || true
    if [ -n "$pids" ]; then
        out="$({ ps -o comm= -p "${pids%,}" 2>/dev/null || true; } | sed 's#.*/##' | sort | uniq -c |
            awk '{ printf "%s%s×%s", sep, $2, $1; sep = " " }')"
    fi
    if [ -d "$SCREEN_LOCK" ] && ! screen_lock_mine; then
        out="${out:+$out }screen 锁（$(lock_owner "$SCREEN_LOCK")）"
    fi
    printf '%s' "$out"
}

# perf_lock_drain：拿到锁以后，等查锁之后、拿锁之前就开跑的编译、测试和冒烟（多半在别的工作树里）退完：
# 隔 2 秒连着两次都看不到才算退完（刚过了查锁、还没起编译器的也等上）。最多等 PERF_DRAIN_MAX 秒，
# 到点还有就在 owner 里记一行「有残余负载」，照样交给计时；等锁的人看 owner 也看得到这一行。
perf_lock_drain() {
    local waited=0 quiet=0 told="" left
    while :; do
        left="$(perf_residual)"
        if [ -z "$left" ]; then quiet=$((quiet + 1)); else quiet=0; fi
        [ "$quiet" -lt 2 ] || break
        if [ "$waited" -ge "$PERF_DRAIN_MAX" ]; then
            [ -n "$left" ] || break
            echo "有残余负载：等了 ${waited} 秒还有 ${left}" >>"$PERF_LOCK/owner"
            echo "拿到 perf 锁后等了 ${waited} 秒，还有 ${left}，照样开始；owner 里记了「有残余负载」。" >&2
            return 0
        fi
        if [ -n "$left" ] && [ -z "$told" ]; then
            echo "拿到 perf 锁了，先等 ${left} 退完，最多 ${PERF_DRAIN_MAX} 秒。" >&2
            told=1
        fi
        sleep 2
        waited=$((waited + 2))
    done
    [ -z "$told" ] || echo "残余负载退完了，等了 ${waited} 秒。" >&2
}

# ---- 快测锁（测试程序轮流跑）----
# 外盘是 USB 机械盘：几条线的快测同时打它只会多寻道，谁都慢（12-10 实测落盘中位从平时 0.5 毫秒涨到 160–207
# 毫秒）。编译也打盘，所以 run_suites 编译之前就用 flock 拿锁，跑完关闭描述符；shell 退出时内核也会放锁。
# /bin/bash 3.2 不支持 {fd}，用固定的 9 号描述符，并在启动编译和测试程序时关闭它。两个文件都保留，owner 仅供提示。
QUICKTEST_LOCK="${EDITING_AGENT_QUICKTEST_LOCK:-$LOCK_DIR/quicktest.flock}"
QUICKTEST_OWNER="${QUICKTEST_LOCK%.flock}.owner"
QUICKTEST_WAIT_MAX="${EDITING_AGENT_QUICKTEST_WAIT_MAX:-1800}"
QUICKTEST_WAITED=0

# quicktest_lock_take <脚本名>：拿到为止；等了几秒放在 QUICKTEST_WAITED。
quicktest_lock_take() {
    local me="$1" owner told="" rc remaining start=$SECONDS
    QUICKTEST_WAITED=0
    mkdir -p "$LOCK_DIR" "$(dirname "$QUICKTEST_LOCK")" || return
    exec 9>>"$QUICKTEST_LOCK" || return
    while :; do
        if perl -MFcntl=:flock -MErrno=EWOULDBLOCK -e '
            open(my $f, ">&=", shift) or die "open lock fd: $!\n";
            exit 0 if flock($f, LOCK_EX | LOCK_NB);
            exit 1 if $! == EWOULDBLOCK;
            die "flock: $!\n";
        ' 9; then
            break
        else
            rc=$?
        fi
        if [ "$rc" -ne 1 ]; then
            exec 9>&-
            return "$rc"
        fi
        if [ -z "$told" ]; then
            owner="$(paste -sd ' ' - 2>/dev/null <"$QUICKTEST_OWNER" || true)"
            echo "${me}：快测锁被占（${owner:-还没写 owner}），等它跑完，最多等 ${QUICKTEST_WAIT_MAX} 秒。" >&2
            told=1
        fi
        QUICKTEST_WAITED=$((SECONDS - start))
        remaining=$((QUICKTEST_WAIT_MAX - QUICKTEST_WAITED))
        if [ "$remaining" -le 0 ]; then
            echo "${me}：等了 ${QUICKTEST_WAITED} 秒快测锁还没空，退出。" >&2
            exec 9>&-
            return 75
        fi
        if [ "$remaining" -lt 2 ]; then sleep "$remaining"; else sleep 2; fi
    done
    QUICKTEST_WAITED=$((SECONDS - start))
    QUICKTEST_SAVED_TRAPS="$(trap -p EXIT INT TERM)"
    trap 'quicktest_lock_release' EXIT
    trap 'quicktest_lock_release; exit 130' INT
    trap 'quicktest_lock_release; exit 143' TERM
    printf 'pid=%s\n%s（%s）\n%s\n' "$$" "$me" "${NATIVE%/native}" "$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S +08' 9>&-)" \
        >"$QUICKTEST_OWNER" || true
    [ -z "$told" ] || echo "${me}：拿到快测锁，等了 ${QUICKTEST_WAITED} 秒。" >&2
}

# quicktest_lock_release：关闭描述符，换回拿锁前的 trap。
quicktest_lock_release() {
    exec 9>&-
    trap - EXIT INT TERM
    eval "${QUICKTEST_SAVED_TRAPS:-}"
    QUICKTEST_SAVED_TRAPS=""
}

# 源码清单（collect_swift_sources、collect_test_sources、sources_complete、swift_sources）。
# shellcheck source=swift-sources.sh
source "$SCRIPTS/swift-sources.sh"

# 输入摘要：每个文件相对 native/ 的路径和内容，再加若干字符串（参数、依赖的摘要）。不含绝对路径，
# 换工作树、换目录摘要不变。用法：inputs_digest <文件…> -- <字符串…>
# 先写进临时文件再算，内建的 printf 不写管道（见 swift-sources.sh）。
inputs_digest() {
    local files=() list f rc=0
    while [ $# -gt 0 ] && [ "$1" != -- ]; do files+=("$1"); shift; done
    [ $# -gt 0 ] && shift
    list="$(mktemp "${TMPDIR}editing-agent.digest.XXXXXXXX")"
    {
        for f in ${files[@]+"${files[@]}"}; do printf '%s\n' "${f#"$NATIVE"/}"; done
        cat ${files[@]+"${files[@]}"}
        printf '%s\n' "$TARGET" "$@"
    } >"$list" || rc=$?
    [ "$rc" -ne 0 ] || shasum <"$list" | cut -d' ' -f1 || rc=$?
    rm -f "$list"
    return "$rc"
}

# 跑旧驱动版 swiftc，带上 -target；滤掉「旧驱动已弃用」这一行提示，其余输出原样给出。
swiftc_old() {
    local log rc=0
    log="$(mktemp "${TMPDIR}editing-agent.swiftc.XXXXXXXX")"
    SWIFT_USE_OLD_DRIVER=1 swiftc -target "$TARGET" "$@" 2>"$log" || rc=$?
    grep -v 'legacy driver is now deprecated' "$log" >&2 || true
    rm -f "$log"
    return "$rc"
}

# 命令行工具自带的 Swift Testing。
CLT=/Library/Developer/CommandLineTools
TESTING_FW="$CLT/Library/Developer/Frameworks"
TESTING_LIB="$CLT/Library/Developer/usr/lib"
TESTING_PLUGINS="$CLT/usr/lib/swift/host/plugins/testing"

# 测试目录之外、要一起编进测试程序的源码目录。界面线的 App/Core 不编成库，直接编进它的测试程序。
suite_extra_sources() {
    case "$1" in
        App) printf '%s\n' "$NATIVE/App/Core" "$NATIVE/Interop" ;;
    esac
}

# 按源码 import 和模块依赖收集测试程序的库。SUITE_MODULES 给构建用，SUITE_LIBS 给链接用（上层在前）。
collect_suite_modules() {
    local want=" " m d i
    SUITE_MODULES=()
    SUITE_LIBS=()
    for m in "${MODULES[@]}"; do
        if grep -qE "^(@testable )?import $m\$" "$@" 2>/dev/null; then want="$want$m "; fi
    done
    for ((i = ${#MODULES[@]} - 1; i >= 0; i--)); do
        m="${MODULES[$i]}"
        case "$want" in *" $m "*)
            for d in $(module_deps "$m"); do want="$want$d "; done ;;
        esac
    done
    for ((i = ${#MODULES[@]} - 1; i >= 0; i--)); do
        m="${MODULES[$i]}"
        case "$want" in *" $m "*)
            SUITE_MODULES+=("$m")
            SUITE_LIBS+=("-l$m")
            ;;
        esac
    done
    SUITE_LIBS+=(-lsqlite3)
}

# 一个测试目录的全部源码（测试目录加额外目录），放进 SOURCES。
collect_suite_sources() {
    local extra files
    collect_test_sources "$NATIVE/Tests/$1" || return 1
    files=(${SOURCES[@]+"${SOURCES[@]}"})
    while IFS= read -r extra; do
        [ -n "$extra" ] || continue
        collect_swift_sources "$extra" || return 1
        files+=(${SOURCES[@]+"${SOURCES[@]}"})
    done <<<"$(suite_extra_sources "$1")"
    SOURCES=("${files[@]}")
}

# 编译一个测试程序前核对它的源码清单（sources_complete）。
suite_sources_complete() {
    local extra dirs=()
    while IFS= read -r extra; do
        [ -z "$extra" ] || dirs+=("$extra")
    done <<<"$(suite_extra_sources "$2")"
    sources_complete "$1" --tests "$NATIVE/Tests/$2" ${dirs[@]+"${dirs[@]}"}
}

# run_suites <脚本名> <测试目录名…> -- <交给 Swift Testing 的参数…>
#
# 对每个 native/Tests/<名字>：构建它 import 的模块（和依赖），编出测试程序 <产物目录>/<名字小写>-tests 并跑。
# 测试目录不存在或没有 .swift 就跳过。测试源码里没有 @main 时用脚本带的入口。拿到快测锁（见上）以后，几个测试
# 程序同时编、挨个跑。整体（从拿到锁算起，含构建）限 90 秒，超了返回非零；单个测试程序跑超
# 90 秒按卡住处理，直接杀掉。测试的临时文件放在外盘上这次运行自己的目录里，目录名带 .noindex（Spotlight 不进
# 这种目录，不用改系统设置）；通过就删，失败留着并打印路径。
run_suites() {
    local me="$1" started
    QUICKTEST_WAITED=0
    shift
    perf_lock_wait "$me" || return
    local suites=()
    while [ $# -gt 0 ] && [ "$1" != -- ]; do suites+=("$1"); shift; done
    [ $# -gt 0 ] && shift

    local p
    for p in "$TESTING_FW/Testing.framework" "$TESTING_PLUGINS"; do
        [ -e "$p" ] || { echo "${me}：找不到 Swift Testing（${p}）。" >&2; return 1; }
    done

    local s found=() modules=()
    for s in "${suites[@]}"; do
        collect_test_sources "$NATIVE/Tests/$s" || return 1
        if [ ${#SOURCES[@]} -eq 0 ]; then
            echo "${me}：Tests/$s 没有测试，跳过。" >&2
            continue
        fi
        found+=("$s")
        collect_suite_sources "$s" || return 1
        collect_suite_modules "${SOURCES[@]}"
        modules+=(${SUITE_MODULES[@]+"${SUITE_MODULES[@]}"})
    done
    if [ ${#found[@]} -eq 0 ]; then
        echo "${me}：没有要跑的测试，通过。"
        return 0
    fi

    # 先拿快测锁再编译，几套快测的编译也不重叠。排队时 perf 锁可能被别人拿走：攥着快测锁等它，它那边跑快测又
    # 在等快测锁，两边就互相等死，所以放掉快测锁，等 perf 锁空了重排。build.sh 不再查 perf 锁也是这个原因。
    local asked=$SECONDS
    while :; do
        quicktest_lock_take "$me" || return
        [ -d "$PERF_LOCK" ] && ! perf_lock_mine || break
        quicktest_lock_release
        perf_lock_wait "$me" || return
    done
    started=$SECONDS
    QUICKTEST_WAITED=$((started - asked))

    local out run
    if [ ${#modules[@]} -gt 0 ]; then
        out="$(EDITING_AGENT_QUICKTEST_HELD=1 "$SCRIPTS/build.sh" "${modules[@]}" 9>&-)" || { quicktest_lock_release; return 1; }
    else
        out="$BUILD_ROOT/debug"
        mkdir -p "$out"
    fi
    run="$(mktemp -d "${TMPDIR}editing-agent.XXXXXXXX")"

    # 几个测试程序同时编；各自的编译输出先记下，编完再按顺序打出来。
    local i pids=() bins=() rc=0
    for i in "${!found[@]}"; do
        build_suite "$me" "${found[$i]}" "$out" >"$run/${found[$i]}.bin" 2>"$run/${found[$i]}.log" 9>&- &
        pids+=($!)
    done
    for i in "${!found[@]}"; do
        wait "${pids[$i]}" || rc=1
        cat "$run/${found[$i]}.log" >&2
        bins+=("$(cat "$run/${found[$i]}.bin")")
    done
    local built=$SECONDS
    if [ "$rc" -ne 0 ]; then
        quicktest_lock_release
        rm -rf "$run"
        return 1
    fi

    for i in "${!found[@]}"; do
        mkdir -p "$run/${found[$i]}.noindex" 9>&-
        echo "== Tests/${found[$i]}"
        # perl 定闹钟再 exec：闹钟跟着测试程序，到点系统发 SIGALRM 结束它，不留后台进程。
        TMPDIR="$run/${found[$i]}.noindex/" EDITING_AGENT_LIBRARY_DIR="$run/${found[$i]}.noindex/library" perl -e 'alarm shift; exec @ARGV or die "exec: $!\n"' 90 \
            "${bins[$i]}" "$@" 9>&- || rc=$?
        if [ "$rc" -eq 142 ]; then
            echo "${me}：Tests/${found[$i]} 跑了 90 秒还没完，按卡住处理已杀掉（媒体测试要在命令沙箱外跑）。" >&2
        fi
        [ "$rc" -eq 0 ] || break
    done
    quicktest_lock_release
    local elapsed=$((SECONDS - started)) waited=""
    [ "$QUICKTEST_WAITED" -eq 0 ] || waited="（另等锁 ${QUICKTEST_WAITED} 秒，不算在内）"
    echo "快测（${found[*]}）：构建 $((built - started)) 秒，共 ${elapsed} 秒${waited}。"

    if [ "$rc" -ne 0 ]; then
        echo "${me}：有测试失败，现场留在 $run" >&2
        return "$rc"
    fi
    rm -rf "$run"
    if [ "$elapsed" -gt 90 ]; then
        echo "${me}：超过 90 秒（${elapsed} 秒），快测不合格。" >&2
        return 1
    fi
}

# build_suite <脚本名> <测试目录名> <产物目录>：编出测试程序，stdout 打它的路径。
# 输入（源码、链的模块的摘要、参数、脚本）没变就不重编。链的模块只是实现变了（摘要变、接口没变）也要
# 重编：测试程序要链新库。
build_suite() {
    local me="$1" s="$2" out="$3"
    local name srcs=()
    name="$(tr '[:upper:]' '[:lower:]' <<<"$s")-tests"
    collect_suite_sources "$s" || return 1
    suite_sources_complete "$me" "$s" || return 1
    srcs=(${SOURCES[@]+"${SOURCES[@]}"})
    if ! grep -lq '^@main' "${srcs[@]}"; then
        local entry="$out/$name-main.swift"
        cat >"$entry" <<'SWIFT'
// 快测脚本生成：测试目录里没有 @main 时用的入口。
import Foundation
import Testing

@main struct GeneratedTestMain {
    static func main() async {
        let code: CInt = await Testing.__swiftPMEntryPoint(passing: nil)
        exit(code)
    }
}
SWIFT
        srcs+=("$entry")
    fi

    local stamps=() m
    collect_suite_modules "${srcs[@]}"
    for m in ${SUITE_MODULES[@]+"${SUITE_MODULES[@]}"}; do
        stamps+=("$m=$(cat "$out/$m.inputs" 2>/dev/null)")
    done

    local flags=(-swift-version 6 -warnings-as-errors -Onone -j "$JOBS" -enable-batch-mode -parse-as-library)
    local stamp="$out/$name.inputs" digest
    digest="$(inputs_digest "${srcs[@]}" "$SCRIPTS/common.sh" -- "${flags[*]}" ${stamps[@]+"${stamps[@]}"})"
    if [ -x "$out/$name" ] && [ "$(cat "$stamp" 2>/dev/null)" = "$digest" ]; then
        echo "$out/$name"
        return 0
    fi
    rm -f "$stamp"
    mkdir -p "$MODULE_CACHE"
    swiftc_old "${flags[@]}" -module-cache-path "$MODULE_CACHE" \
        -I "$out" -L "$out" "${SUITE_LIBS[@]}" \
        -plugin-path "$TESTING_PLUGINS" -F "$TESTING_FW" -L "$TESTING_LIB" \
        -Xlinker -rpath -Xlinker "$TESTING_FW" -Xlinker -rpath -Xlinker "$TESTING_LIB" \
        -o "$out/$name" "${srcs[@]}" >&2 || {
        echo "${me}：Tests/$s 编译失败。" >&2
        return 1
    }
    echo "$digest" >"$stamp"
    echo "$out/$name"
}
