#!/bin/bash
# 脚本自检：改了 scripts/ 下的脚本后手跑一次（不在快测里，半分钟左右）。任何一条不对就返回非零。
#
#   native/scripts/selftest.sh
#
# 1. 静态查 native/ 下的 .sh（Spikes/ 除外，注释行不查）：变量名后面紧跟中文字符，比如 "$me：…"。
#    UTF-8 环境下 bash 3.2 会把后面的字节读进变量名，set -u 下报 unbound variable，那一行要打的提示就丢了。
#    写成 "${me}：…"。
# 2. 在 UTF-8 环境下让一个测试故意失败：返回非零，提示里打出现场目录，目录还在。
# 3. 假 perf 锁被别人拿着、等待上限设 0：打印 owner，退出 75；带上拿锁时的令牌就放行。
# 4. 拿锁后等残余负载：用一个起了专名的 sleep 充当「别的工作树里的编译」（只认这个名字，不碰真编译）。
#    它 3 秒后自己退：拿锁要等到它退了才返回，owner 里没有「有残余负载」；它一直跑、上限 2 秒：到点返回，
#    owner 里记了「有残余负载」和它的名字。
# 5. 拿 perf 锁时等 screen 锁：别人拿着（3 秒后放），等它放了才返回；自己拿着（令牌对上），不等；
#    别人拿着、上限 0 秒，owner 里记「有残余负载」和 screen 锁的 owner。
# 6. 每个测试目录的源码清单收 200 遍，每遍都和 find 直接列出来的一样（同样跳过自带 main.swift 的子目录）。
# 7. 编译前的防线：完整的清单核对通过；Tests/Agent 的清单拿掉 Support/Harness.swift，核对报「清单不全」。
# 8. 快测锁被别人拿着（上限 0 秒）：还没编译就退出 75。排队时 perf 锁被别人拿走：轮到自己也不编，放掉快测锁去等 perf 锁。
# 9. premerge.sh 在一个假仓库上：全绿退 0，快测红退 1，合并冲突报出文件退 3；每次都切回原来的分支、放锁。
# 10. 验收 S1 的判线：切第一刀那组窗口被挡住，1-direct 超线、没量够各来一次，都要照样判 fail。
set -euo pipefail
# shellcheck source=common.sh
source "$(dirname "$0")/common.sh"

fail() { echo "selftest.sh：$1" >&2; exit 1; }
UTF8=en_US.UTF-8
WORK="$(mktemp -d "${TMPDIR}editing-agent.XXXXXXXX")"
LOAD=""
trap '[ -z "$LOAD" ] || kill "$LOAD" 2>/dev/null; rm -rf "$WORK"' EXIT

# ---- 1 ----
bad="$(find "$NATIVE" -name '*.sh' -not -path '*/.build/*' -not -path "$NATIVE/Spikes/*" -print0 |
    xargs -0 perl -ne 'print "$ARGV:$.: $_" if !/^\s*#/ && /\$[A-Za-z_][A-Za-z0-9_]*[^\x00-\x7F]/; close ARGV if eof')"
[ -z "$bad" ] || { printf '%s\n' "$bad" >&2; fail '上面这些行变量名后面紧跟中文字符，改成 ${变量}。'; }
echo "1 通过：没有变量名后紧跟中文字符。"

# ---- 2 ----
T="$WORK/native"
mkdir -p "$T/scripts" "$T/Tests/Selftest"
cp "$SCRIPTS"/{common,swift-sources,build}.sh "$T/scripts/"
cat >"$T/Tests/Selftest/FailTests.swift" <<'SWIFT'
// selftest.sh 生成：故意失败的测试。
import Testing

@Test func deliberatelyFails() {
    #expect(1 + 1 == 3, "自检：故意失败")
}
SWIFT
rc=0
out="$(LC_ALL=$UTF8 NATIVE_BUILD_DIR="" bash -c 'source "$1/scripts/common.sh"; run_suites 自检 Selftest' _ "$T" 2>&1)" ||
    rc=$?
[ "$rc" -ne 0 ] || fail "故意失败的测试返回了零。"
case "$out" in *"unbound variable"*) printf '%s\n' "$out" >&2; fail "有变量没定义（看上面）。" ;; esac
left="$(printf '%s\n' "$out" | sed -n 's/^自检：有测试失败，现场留在 //p' | tail -1)"
case "$left" in "${TMPDIR}editing-agent."*) ;; *) printf '%s\n' "$out" >&2; fail "失败提示里没有现场目录。" ;; esac
[ -d "$left" ] || fail "提示的现场目录不在：$left"
rm -rf "$left"
echo "2 通过：故意失败的测试返回 ${rc}，提示里打出了现场目录，目录在。"

# ---- 3 ----
lock="$WORK/perf"
mkdir "$lock"
printf '自检假锁\n2026-12-10 00:00 +08\ntoken=someone-else\n' >"$lock/owner"
rc=0
out="$(LC_ALL=$UTF8 EDITING_AGENT_PERF_LOCK="$lock" EDITING_AGENT_PERF_WAIT_MAX=0 \
    bash -c 'source "$1"; perf_lock_wait 自检' _ "$SCRIPTS/common.sh" 2>&1)" || rc=$?
[ "$rc" -eq 75 ] || { printf '%s\n' "$out" >&2; fail "锁被别人拿着时应退出 75，实际 ${rc}。"; }
case "$out" in *自检假锁*) ;; *) printf '%s\n' "$out" >&2; fail "等锁时没打印 owner。" ;; esac
case "$out" in *someone-else*) fail "打印 owner 时把令牌也打出来了。" ;; esac
LC_ALL=$UTF8 EDITING_AGENT_PERF_LOCK="$lock" EDITING_AGENT_PERF_WAIT_MAX=0 EDITING_AGENT_PERF_TOKEN=someone-else \
    bash -c 'source "$1"; perf_lock_wait 自检' _ "$SCRIPTS/common.sh" || fail "令牌对上了却没放行。"
echo "3 通过：别人的锁等到上限退出 75 并打印 owner；令牌对上放行。"

# ---- 4 ----
fake="sfload$$"
ln -s /bin/sleep "$WORK/$fake"
take() {  # take <上限秒> [screen 令牌]：拿 $WORK/drain 锁，打印用时（秒）和 owner，然后放掉
    local t0=$SECONDS
    LC_ALL=$UTF8 EDITING_AGENT_PERF_LOCK="$WORK/drain" EDITING_AGENT_PERF_DRAIN="$fake" \
        EDITING_AGENT_SCREEN_LOCK="$WORK/screen" EDITING_AGENT_SCREEN_TOKEN="${2:-}" \
        EDITING_AGENT_PERF_DRAIN_MAX="$1" bash -c 'source "$1"; perf_lock_take 自检 2>/dev/null' _ "$SCRIPTS/common.sh"
    echo "$((SECONDS - t0))"
    cat "$WORK/drain/owner"
    rm -r "$WORK/drain"
}
"$WORK/$fake" 3 &
LOAD=$!
out="$(take 30)"
kill -0 "$LOAD" 2>/dev/null && fail "残余负载还在跑，拿锁就返回了。"
case "$out" in *有残余负载*) printf '%s\n' "$out" >&2; fail "残余负载退了，owner 里却记了「有残余负载」。" ;; esac
"$WORK/$fake" 60 &
LOAD=$!
out="$(take 2)"
kill -0 "$LOAD" 2>/dev/null || fail "上限 2 秒的那次残余负载提前没了，测不到。"
case "$out" in *"有残余负载"*"$fake"*) ;; *) printf '%s\n' "$out" >&2; fail "到点还有残余负载，owner 里没记。" ;; esac
[ "$(printf '%s\n' "$out" | head -1)" -le 10 ] || fail "上限 2 秒，拿锁却用了 $(printf '%s\n' "$out" | head -1) 秒。"
{ kill "$LOAD" && wait "$LOAD"; } 2>/dev/null || true
LOAD=""
echo "4 通过：拿锁后等残余负载退了才返回；到点还在跑就在 owner 里记「有残余负载」。"

# ---- 5 ----
fake_screen() {  # fake_screen <令牌>：在 $WORK/screen 摆一把别的作业拿着的 screen 锁
    mkdir "$WORK/screen"
    printf '自检假冒烟\n2026-12-10 00:00 +08\ntoken=%s\n' "$1" >"$WORK/screen/owner"
}
fake_screen someone-else
(sleep 3; rm -r "$WORK/screen") &
out="$(take 30)"
[ ! -d "$WORK/screen" ] || fail "别人的 screen 锁还在，拿 perf 锁就返回了。"
case "$out" in *有残余负载*) printf '%s\n' "$out" >&2; fail "screen 锁放了，owner 里却记了「有残余负载」。" ;; esac
fake_screen mine
out="$(take 30 mine)"
[ "$(printf '%s\n' "$out" | head -1)" -le 4 ] || fail "screen 锁是自己的，拿 perf 锁却等了 $(printf '%s\n' "$out" | head -1) 秒。"
case "$out" in *有残余负载*) printf '%s\n' "$out" >&2; fail "screen 锁是自己的，owner 里却记了「有残余负载」。" ;; esac
out="$(take 0 not-mine)"
case "$out" in *"有残余负载"*"自检假冒烟"*) ;; *) printf '%s\n' "$out" >&2; fail "到点别人的 screen 锁还在，owner 里没记。" ;; esac
rm -r "$WORK/screen"
echo "5 通过：拿 perf 锁时等别人的 screen 锁放掉；自己拿着的不等；到点还在就记进 owner。"

# ---- 6 ----
for s in Kernel Agent Media App; do
    want="$(find "$NATIVE/Tests/$s" -mindepth 1 -type d -exec test -e '{}/main.swift' ';' -prune \
        -o -type f -name '*.swift' -print | LC_ALL=C sort)"
    extra="$(suite_extra_sources "$s")"
    [ -z "$extra" ] || want="$want"$'\n'"$(IFS=$'\n'; find $extra -type f -name '*.swift' | LC_ALL=C sort)"
    for ((i = 1; i <= 200; i++)); do
        collect_suite_sources "$s" || fail "Tests/$s 第 $i 遍收清单出错。"
        got=""
        for f in ${SOURCES[@]+"${SOURCES[@]}"}; do got="$got$f"$'\n'; done
        [ "${got%$'\n'}" = "$want" ] || fail "Tests/$s 第 $i 遍的源码清单和 find 的不一样：${#SOURCES[@]} 个文件。"
    done
done
echo "6 通过：四个测试目录的源码清单各收 200 遍，每遍都和 find 的一样。"

# ---- 7 ----
for s in Kernel Agent Media App; do
    collect_suite_sources "$s"
    suite_sources_complete 自检 "$s" || fail "Tests/$s 完整的清单没通过核对。"
done
collect_suite_sources Agent
fewer=()
for f in "${SOURCES[@]}"; do
    case "$f" in */Support/Harness.swift) ;; *) fewer+=("$f") ;; esac
done
[ ${#fewer[@]} -eq $((${#SOURCES[@]} - 1)) ] || fail "Tests/Agent 里找不到 Support/Harness.swift，这一条要改。"
SOURCES=("${fewer[@]}")
out="$(suite_sources_complete 自检 Agent 2>&1)" && fail "清单少了 Support/Harness.swift，核对却通过了。"
case "$out" in *清单不全*) ;; *) fail "清单少了文件，核对的提示不对：$out" ;; esac
echo "7 通过：完整的清单核对通过；少一个文件就报「清单不全」，不编。"

# ---- 8 ----
quick() {  # quick <等快测锁的上限秒> <命令…>：假快测锁、假 perf 锁，输出进 quick.log
    LC_ALL=$UTF8 NATIVE_BUILD_DIR="$WORK/build" EDITING_AGENT_QUICKTEST_LOCK="$WORK/quicktest.flock" EDITING_AGENT_PERF_LOCK="$lock" \
        EDITING_AGENT_QUICKTEST_WAIT_MAX="$1" EDITING_AGENT_PERF_WAIT_MAX="${perf_max:-0}" "${@:2}" >"$WORK/quick.log" 2>&1
}
not_built() { [ "$rc" -eq 75 ] && [ ! -e "$WORK/build" ] || { cat "$WORK/quick.log" >&2; fail "${1}，应当不编译、退出 75，实际 ${rc}。"; }; }
suite=(bash -c 'source "$1/scripts/common.sh"; run_suites 自检 Selftest' _ "$T")
exec 8>>"$WORK/quicktest.flock"  # 8 号描述符开着就是「别人拿着」
perl -MFcntl=:flock -e 'open(my $f, ">&=", 8) or die; flock($f, LOCK_EX) or die'
mv "$lock" "$lock.taken"
rc=0; quick 0 "${suite[@]}" 8>&- || rc=$?
not_built "快测锁被别人拿着"
rm "$WORK/quick.log"
perf_max=10 quick 60 "${suite[@]}" 8>&- &
until grep -q 快测锁被占 "$WORK/quick.log" 2>/dev/null; do sleep 0.1; done
mv "$lock.taken" "$lock"
exec 8>&-
until grep -q 'perf 锁被占' "$WORK/quick.log" || ! kill -0 $! 2>/dev/null; do sleep 0.1; done
# 它等 perf 锁的这 10 秒里，快测锁要拿得到；它还得活着，因为退出时内核也会放锁
perl -MFcntl=:flock -e 'open(my $f, ">>", shift) or die; exit !flock($f, LOCK_EX | LOCK_NB)' "$WORK/quicktest.flock" && kill -0 $! 2>/dev/null && freed=1 || freed=""
rc=0; wait $! || rc=$?
not_built "排队时 perf 锁被别人拿走"
[ -n "$freed" ] || fail "排队时 perf 锁被别人拿走，它攥着快测锁等 perf 锁。"
EDITING_AGENT_QUICKTEST_HELD=1 quick 0 "$T/scripts/build.sh" Kernel || fail "拿着快测锁编译，还在等 perf 锁。"
echo "8 通过：先拿快测锁再编译；排队时 perf 锁被拿走就放掉快测锁再等。"

# ---- 9 ----
G="$WORK/repo"
r() { git -C "$G" "$@"; }
save() { echo "$2" >"$G/$1"; r add -A; r commit -qm "$1"; }
git init -q -b codex/desktop-main "$G"
mkdir -p "$G/native/scripts"
echo '#!/bin/bash' >"$G/native/scripts/test.sh"
chmod +x "$G/native/scripts/test.sh"
save 一.txt 原文
r checkout -q -b ok; save 二.txt 新
r checkout -q -b red; save native/scripts/test.sh 'exit 1'
r checkout -q -b clash ok^; save 一.txt 另一种改法
r checkout -q codex/desktop-main; save 一.txt 主干改过
r checkout -q -b mine
r remote add origin "$G"
pre() {  # pre <分支> <该退出几>：跑完还在原来的分支、工作树干净、锁放了
    rc=0
    out="$(EDITING_AGENT_PERF_LOCK="$WORK/pre" EDITING_AGENT_PERF_DRAIN="$fake" \
        bash "$SCRIPTS/premerge.sh" --worktree "$G" --only test.sh --out "$WORK/$1" "$1" 2>&1)" || rc=$?
    [ "$rc $(r symbolic-ref --short HEAD) $(r status --porcelain)" = "$2 mine " ] && [ ! -e "$WORK/pre" ] ||
        { printf '%s\n' "$out" >&2; r status >&2; fail "premerge.sh $1 应当退出 $2 并还原，实际 ${rc}。"; }
}
pre ok 0
grep -q "^test.sh	0	" "$WORK/ok/summary.tsv" || fail "快测的结果没记进 summary.tsv。"
pre red 1
pre clash 3
case "$out" in *一.txt*) ;; *) printf '%s\n' "$out" >&2; fail "没报出冲突的文件。" ;; esac
echo "9 通过：premerge.sh 全绿、有红、冲突各退各的码，都切回原来的分支、工作树干净。"

# ---- 10 ----
PYTHONPATH="$NATIVE/Tests/App/Smoke:$NATIVE/Tests/App/Accept" python3 -B - <<'PY' || fail "有一组窗口被挡住，别的组就不判 fail 了。"
import app_driver, launch_line
rows = [f"| {s} | {n} | 1 | 1 | 1 | {count} |" for s, n, _, count in launch_line.LAUNCH[1:]]
for bad in ("900 | 900 | 10", "250 | 250 | 7"):
    table = [*rows, f"| 1-direct | 冷启动到可操作 | 1 | {bad} |", "| 4-reopen-cut | 窗口被挡住 | — | — | — | 1 |"]
    try: raise SystemExit(f"没判 fail：{launch_line.launch_line(chr(10).join(table), 'front_4-reopen-cut=Finder')}")
    except app_driver.Fail as e: print(e)
PY
echo "10 通过：有一组窗口被挡住，别的组超线、没量够照样判 fail。"
