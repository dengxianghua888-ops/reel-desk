#!/bin/bash
# 验证三 · 日志式保存：量三个数。
#
#   run.sh perf       单步落盘（含对照：NORMAL、攒批）、一万步重开、快测时长，约 7 分钟
#   run.sh latency    只量单步落盘
#   run.sh reopen     只量重开
#   run.sh crash      强杀：NORMAL、攒批、正式落盘各 1000 次，各限 9 分钟
#   run.sh crash-full 正式落盘（FULL）强杀 1000 次，限 25 分钟
#
# perf 和 crash 分两次排锁，免得一次占锁超过 30 分钟。
#
# 都要先拿性能锁 .local-ci/locks/perf：别人拿着锁时锁外只做轻活，所以编译、造库也放在拿到锁之后
# （先构建再计时，构建不计时）。一直等到 mkdir 成功，最晚等到 PERF_LOCK_UNTIL（北京时间
# 「YYYY-MM-DD HH:MM」）或 PERF_LOCK_WAIT_MIN 分钟（默认 90）；到点还拿不到就不测，退出码 3。
# 做完立刻交锁。
# 库都建在外盘这次运行自己的目录里；结果写到该目录的 result.txt，跑完删掉库文件，结果留着。
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
NATIVE="$(cd "$HERE/../.." && pwd)"
# shellcheck source=/dev/null
source "${EDITING_AGENT_TEMP_ENV:-/Volumes/硬盘/剪辑agent/.local-ci/temp-env.sh}" || {
    echo "run.sh：外盘临时目录加载失败，停止。" >&2
    exit 1
}
WHAT="${1:-all}"
case "$WHAT" in perf | latency | reopen | crash | crash-full) ;; *) echo "用法：run.sh perf|latency|reopen|crash|crash-full" >&2; exit 2 ;; esac
want() { for w in "$@"; do [ "$WHAT" = "$w" ] && return 0; done; return 1; }

RUN="$(mktemp -d "${TMPDIR}editing-agent.XXXXXXXX")"
RESULT="$RUN/result.txt"
BENCH="$RUN/v3bench"
say() { printf '%s\n' "$*" | tee -a "$RESULT"; }
stamp() { TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S +08'; }

LOCK=/Volumes/硬盘/剪辑agent/.local-ci/locks/perf
HAVE_LOCK=0
release_lock() {
    if [ "$HAVE_LOCK" = 1 ]; then rm -r "$LOCK" && HAVE_LOCK=0 && say "$(stamp) 已交还性能锁"; fi
}
trap release_lock EXIT
trap 'exit 130' INT TERM
if [ -n "${PERF_LOCK_UNTIL:-}" ]; then
    LOCK_DEADLINE="$(TZ=Asia/Shanghai date -j -f '%Y-%m-%d %H:%M:%S' "$PERF_LOCK_UNTIL:00" +%s)"
else
    LOCK_DEADLINE=$(($(date +%s) + ${PERF_LOCK_WAIT_MIN:-90} * 60))
fi

say "验证三 · 日志式保存 · $WHAT · $(stamp)"
say "$(stamp) 等性能锁，最晚到 $(TZ=Asia/Shanghai date -r "$LOCK_DEADLINE" '+%m-%d %H:%M +08')"
until mkdir "$LOCK" 2>/dev/null; do
    if [ "$(date +%s)" -ge "$LOCK_DEADLINE" ]; then
        say "$(stamp) 到点没拿到性能锁（锁主：$(tr '\n' ' ' <"$LOCK/owner" 2>/dev/null)），什么都没跑，退出。"
        exit 3
    fi
    sleep 1
done
HAVE_LOCK=1
printf 'V3 日志式保存（Claude 执行，分支 claude/v3-journal）：%s\n开始 %s\n' "$WHAT" "$(stamp)" >"$LOCK/owner"
say "$(stamp) 拿到性能锁；先构建，不计时"

OUT="$("$NATIVE/scripts/build.sh" --release)"
LOG="$RUN/swiftc.log"
rc=0
SWIFT_USE_OLD_DRIVER=1 swiftc -swift-version 6 -warnings-as-errors -O \
    -module-cache-path "$(dirname "$OUT")/module-cache" -I "$OUT" -L "$OUT" -lKernel -lsqlite3 \
    -o "$BENCH" "$HERE/main.swift" \
    "$NATIVE/Tests/Kernel/Support/Workload.swift" "$NATIVE/Tests/Kernel/Support/CrashHarness.swift" 2>"$LOG" || rc=$?
grep -v 'legacy driver is now deprecated' "$LOG" >&2 || true
rm -f "$LOG"
[ "$rc" -eq 0 ] || exit "$rc"

DEVICE="$(df "$RUN" | awk 'NR == 2 {print $1}')"
DISK="$( (diskutil info "$DEVICE" 2>/dev/null || true) | awk -F': *' '/Protocol/ {p=$2} /File System Personality/ {f=$2} END {print f " / " p}')"
STORE="$( (diskutil info "$DEVICE" 2>/dev/null || true) | awk -F': *' '/APFS Physical Store/ {sub(/s[0-9]+$/, "", $2); print $2}')"
PHYSICAL="$( (diskutil info "${STORE:-none}" 2>/dev/null || true) | awk -F': *' '/Media Name/ {print $2}')"
say "机器：$(sysctl -n hw.model) · macOS $(sw_vers -productVersion) · 库所在盘：$DEVICE（$DISK，$PHYSICAL）"
say "目录：$RUN"
FAILED=0

# 静盘探针：开头结尾各测一次。开头不安静就隔 10 秒再测，最多 5 次；还不安静照跑，但输出里标出来。
probe() {
    "$BENCH" probe "$RUN" | grep 静盘探针 | sed "s/^/$(stamp) $1/" | tee -a "$RESULT"
    return "${PIPESTATUS[0]}"
}
quiet=0
for try in 1 2 3 4 5; do
    if probe "开头第 $try 次 "; then quiet=1; break; fi
    sleep 10
done
[ "$quiet" = 1 ] || say "$(stamp) 盘一直不安静，下面的计时只作参考"

if want perf reopen; then
    say ""
    say "== 造一万步的库（不 fsync，不计时）· $(stamp)"
    "$BENCH" build "$RUN/p10000.sqlite" 10000 250 | tee -a "$RESULT"
    "$BENCH" build "$RUN/p9999.sqlite" 9999 250 | tee -a "$RESULT"
    "$BENCH" build "$RUN/big9999.sqlite" 9999 2000 | tee -a "$RESULT"
fi

if want perf latency; then
    say ""
    say "== 单步落盘 · $(stamp)"
    "$BENCH" rawsync "$RUN" 200 | tee -a "$RESULT"   # 盘本身刷一次要多久，不经 SQLite
    "$BENCH" latency "$RUN/latency.sqlite" 5000 fsync | tee -a "$RESULT"
    "$BENCH" latency "$RUN/latency-full.sqlite" 500 fullfsync | tee -a "$RESULT"
    "$BENCH" latency "$RUN/latency-normal.sqlite" 5000 normal | tee -a "$RESULT"   # 对照：提交不 fsync
    "$BENCH" latency "$RUN/latency-off.sqlite" 5000 off | tee -a "$RESULT"   # 不 fsync 的地板，只作对照
    # 对照：攒批，窗口 16 毫秒（一帧）、每批最多 64 条；命令一条接一条、每 4 毫秒一条、每 33 毫秒一条。
    "$BENCH" latency-group "$RUN/latency-g0.sqlite" 2000 0 16 64 | tee -a "$RESULT"
    "$BENCH" latency-group "$RUN/latency-g4.sqlite" 1000 4 16 64 | tee -a "$RESULT"
    "$BENCH" latency-group "$RUN/latency-g33.sqlite" 300 33 16 64 | tee -a "$RESULT"
    rm -f "$RUN"/latency*.sqlite*
fi

if want perf reopen; then
    say ""
    say "== 一万步重开（页缓存是热的）· $(stamp)"
    for db in p10000 p9999 big9999; do
        "$BENCH" reopen-series "$RUN/$db.sqlite" snapshot 9 | tee -a "$RESULT"
    done
    for db in p10000 big9999; do
        "$BENCH" reopen-series "$RUN/$db.sqlite" diff-full 5 | tee -a "$RESULT"
        "$BENCH" reopen-series "$RUN/$db.sqlite" command-full 5 | tee -a "$RESULT"
    done
    ls -l "$RUN"/*.sqlite | awk '{print "  " $5 " 字节 " $NF}' | sed "s|$RUN/||" | tee -a "$RESULT"
    rm -f "$RUN"/*.sqlite*
fi

if want perf; then
    # 快测时长：全新产物目录（模块缓存也是冷的）、模块缓存热但重编、什么都不用编。
    say ""
    say "== 快测时长 · $(stamp)"
    FAST="$RUN/fasttest-build"
    for label in 冷构建 缓存热重编 不用编; do
        [ "$label" = 缓存热重编 ] && rm -f "$FAST"/debug/*.inputs
        if NATIVE_BUILD_DIR="$FAST" "$NATIVE/scripts/test.sh" >"$RUN/fasttest.log" 2>&1; then ok=通过; else ok="没过（退出码 $?）"; fi
        say "  $label：$(grep -E '快测：' "$RUN/fasttest.log" | tail -1) $ok"
        grep -E '强杀 [0-9]+ 次|Test run with' "$RUN/fasttest.log" | sed 's/^/    /' | tee -a "$RESULT" || true
    done
    du -sh "$FAST/module-cache" | awk '{print "  模块缓存 " $1}' | tee -a "$RESULT"
    rm -rf "$FAST" "$RUN/fasttest.log"
fi

crash_run() {  # 落盘方式 次数 时间预算秒
    say ""
    say "== 强杀 $2 次，落盘方式 $1 · $(stamp)"
    local dir="$RUN/crash-${1//:/-}"
    mkdir -p "$dir"
    if "$BENCH" crash "$dir" "$2" "$1" "$3" | tee -a "$RESULT"; then
        rm -rf "$dir"
    else
        FAILED=1
        say "强杀有丢失或不一致，现场留在 $dir"
    fi
}
if want crash; then
    say ""
    say "== 快测一遍，留下每条测试的结果 · $(stamp)"
    if "$NATIVE/scripts/test.sh" >"$RUN/fasttest.log" 2>&1; then ok=通过; else ok="没过（退出码 $?）"; FAILED=1; fi
    grep -E 'passed after|failed after|Test run with|强杀 [0-9]+ 次|快测：' "$RUN/fasttest.log" | sed 's/^/  /' | tee -a "$RESULT" || true
    say "  快测$ok"
    rm -f "$RUN/fasttest.log"
    crash_run normal 1000 540
    crash_run group:16:64 1000 540
    crash_run fsync 1000 540   # 正式落盘再跑一次，这次在锁里
fi
if want crash-full; then
    crash_run fsync 1000 1500
fi

probe "结尾 " || true
release_lock
say ""
say "结束 · $(stamp) · 结果在 $RESULT"
exit "$FAILED"
