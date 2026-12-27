#!/bin/bash
# 冷启动计时（界面线 U-1）：打包 → 编测量工具 → 造库 → 拿锁 → 静盘探针 → 各组 → 再探 → 交锁 → 汇总。
#
#   native/Tests/App/Launch/measure.sh          四组：直接执行、`open`、驻留叫回、回到上次作品切完第一刀
#   TCC=1 native/Tests/App/Launch/measure.sh    再加一组：`open` 拉起、作品库在外接盘上（会弹系统授权提示，
#                                               没人点），量界面卡不卡、提示窗口在不在
# 环境变量：RUNS（默认 10）、RUNS_RESIDENT（默认 5）、LOCK_WAIT_MIN（等锁最多几分钟，默认 60）。
# MEASURE_APP=<.app> 量现成的包，不打包；MEASURE_OUT=<目录> 明细写到那里，工作目录收尾时删掉（accept.sh 的 S1 这样调）。
# 每组用一份改了包标识、重签过的新拷贝，第一次启动含系统对新程序的首次检查，单列，不进中位和最大。
# 要在命令沙箱外跑（会弹窗口、抢焦点）。构建、造库在锁外（有人在正式计时就先等）；拿到性能锁和屏幕锁后只做
# 静盘探针和计时，测完立刻交锁（单次占锁 ≤ 10 分钟）。拿不到锁就不测，退出码 3。
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../../../scripts/common.sh
source "$HERE/../../../scripts/common.sh"

RUNS=${RUNS:-10}
WORK="$(mktemp -d "${TMPDIR}editing-agent.XXXXXXXX")"
R="${MEASURE_OUT:-$WORK/results}"
SAMPLE=/Volumes/硬盘/剪辑agent/.local-ci/fixtures/sprint-20261209/sample-4k-hlg-vfr-10min.mov  # 只读引用
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
HELD_SCREEN=0
HELD_PERF=0
PERF_WAIT_MAX=$((${LOCK_WAIT_MIN:-60} * 60))  # common.sh 的等锁上限，跟着 LOCK_WAIT_MIN
SCREEN_WAIT_MAX=$PERF_WAIT_MAX
echo "工作目录：$WORK"
bj() { TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S +08'; }

release_locks() {
    if [ "$HELD_SCREEN" = 1 ]; then screen_lock_release || true; HELD_SCREEN=0; fi
    if [ "$HELD_PERF" = 1 ]; then perf_lock_release || true; HELD_PERF=0; fi
}
cleanup() {
    release_locks
    local a
    for a in "$WORK"/fresh-*/*.app; do [ -e "$a" ] && "$LSREGISTER" -u "$a" 2>/dev/null; done
    rm -rf "$WORK"/fresh-* "$WORK/library" "$WORK/cut" "$WORK/cut.run" "$WORK/pkg" "$WORK/probe.bin"
    if [ -n "${MEASURE_OUT:-}" ]; then rm -rf "$WORK"; fi
}
trap cleanup EXIT INT TERM

# 有人拿着性能锁（在正式计时）就先不编译
perf_lock_wait measure.sh || exit 3
# ---- 构建、造库（锁外，不计时；别人在正式计时就先等）----
APP="${MEASURE_APP:-$("$NATIVE/scripts/package.sh" --out "$WORK/pkg" | tail -1)}"
SRCS=("$NATIVE"/App/Core/*.swift "$NATIVE"/Interop/*.swift "$HERE/main.swift")
collect_suite_modules "${SRCS[@]}"
LIBDIR="$("$NATIVE/scripts/build.sh" --release "${SUITE_MODULES[@]}")"
swiftc_old -swift-version 5 -O -module-cache-path "$MODULE_CACHE" \
    -I "$LIBDIR" -L "$LIBDIR" "${SUITE_LIBS[@]}" \
    -o "$WORK/bench" "${SRCS[@]}"
BENCH="$WORK/bench"
"$BENCH" seed --library "$WORK/library" --works 200
"$BENCH" seed --library "$WORK/cut" --works 200 --media "$SAMPLE" --cut

# 每组一份系统没见过的拷贝：改包标识再重签
fresh() {
    local d="$WORK/fresh-$1"
    mkdir -p "$d"
    ditto "$APP" "$d/剪辑Agent.app"
    plutil -replace CFBundleIdentifier -string "com.editing-agent.native.dev.probe.$1.$RANDOM$RANDOM" \
        "$d/剪辑Agent.app/Contents/Info.plist"
    codesign -f -s - "$d/剪辑Agent.app" 2>/dev/null
    echo "$d/剪辑Agent.app"
}
A_DIRECT="$(fresh direct)"
A_OPEN="$(fresh open)"
A_RESIDENT="$(fresh resident)"
A_CUT="$(fresh cut)"
[ "${TCC:-0}" = 1 ] && A_TCC="$(fresh tcc)"

# 两把锁都走 common.sh（owner 里带令牌）。先拿 perf：它等残余负载时也等别人的 screen 锁放掉。
echo "等性能锁和屏幕锁…"
if perf_lock_take 'Claude 界面线 U-1：冷启动计时'; then HELD_PERF=1; fi
if [ "$HELD_PERF" = 1 ] && screen_lock_take 'Claude 界面线 U-1：冷启动计时'; then HELD_SCREEN=1; fi
if [ "$HELD_SCREEN" != 1 ]; then
    echo "到点没拿到锁：perf（$(perf_lock_owner)）screen（$(lock_owner "$SCREEN_LOCK")），什么都没跑" >&2
    exit 3
fi
echo "拿到锁：$(bj)"

# ---- 静盘探针：外接盘上 200 次 4 KB write+fsync，打印「中位 p90」毫秒 ----
probe() {
    /usr/bin/python3 -I - "$WORK/probe.bin" <<'PY'
import os, sys, time
p = sys.argv[1]
fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
buf = b"\0" * 4096
xs = []
for _ in range(200):
    t = time.perf_counter(); os.write(fd, buf); os.fsync(fd); xs.append((time.perf_counter() - t) * 1000)
os.close(fd); os.unlink(p)
xs.sort()
print("%.2f %.2f" % ((xs[99] + xs[100]) / 2, xs[179]))
PY
}
mkdir -p "$R"
ENV="$R/env.txt"
QUIET=no
for i in 1 2 3 4 5 6; do
    read -r P_MED P_P90 <<<"$(probe)"
    echo "静盘探针 ${i}：中位 $P_MED 毫秒，p90 $P_P90 毫秒（$(bj)）" | tee -a "$ENV"
    if awk -v m="$P_MED" 'BEGIN {exit !(m <= 2.0)}'; then QUIET=yes; break; fi
    [ "$i" -lt 6 ] && sleep 60
done
[ "$QUIET" = yes ] || echo "盘不静：等了 5 分钟仍 > 2 毫秒，照测" | tee -a "$ENV"
{ echo "quiet_disk=$QUIET"; echo "start=$(bj)"; uptime; } >>"$ENV"

# 每组开始前把访达调到最前面：最前面的应用开着大窗口，会把我们的窗口压在底下。记下当时最前面的是谁，被挡住时 S1 照它说。
front() {
    open -a Finder && sleep 1
    echo "front_$1=$(lsappinfo info "$(lsappinfo front)" | sed -n '1s/^"\([^"]*\)".*/\1/p')" >>"$ENV"
}
N=$((RUNS + 1))
front 1-direct
"$BENCH" launch --app "$A_DIRECT" --mode direct --library "$WORK/library" --runs $N --work "$R" --label 1-direct
front 2-open
"$BENCH" launch --app "$A_OPEN" --mode open --library "$WORK/library" --inline --runs $N --work "$R" --label 2-open
front 3-resident
"$BENCH" launch --app "$A_RESIDENT" --mode direct --library "$WORK/library" --resident \
    --runs $((${RUNS_RESIDENT:-5} + 1)) --work "$R" --label 3-resident
front 4-reopen-cut
"$BENCH" launch --app "$A_CUT" --mode direct --library "$WORK/cut" --cut --runs $N --work "$R" --label 4-reopen-cut
# 每次只核大小、修改时间和三段指纹；全文摘要读 1.8 GB，量完核一次
grep -F "$SAMPLE" "${SAMPLE%/*}/SHA256SUMS" | shasum -a 256 -c - | tee -a "$ENV"
if [ "${TCC:-0}" = 1 ]; then
    "$BENCH" windows >"$R/windows-before.txt"
    "$BENCH" launch --app "$A_TCC" --mode open --library "$WORK/library" --hold 6 --runs 1 --work "$R" --label 4-open-tcc
fi
echo "end=$(bj)" >>"$ENV"
read -r P_MED P_P90 <<<"$(probe)"
echo "静盘探针（结束）：中位 $P_MED 毫秒，p90 $P_P90 毫秒（$(bj)）" | tee -a "$ENV"
release_locks
echo "已交锁：$(bj)"

"$BENCH" report --work "$R"
du -sk "$APP" | awk '{print "程序包 " $1 " KB"}' | tee -a "$ENV"
echo "明细在 ${R}（summary.md、env.txt、各组 run-XX.json）；静盘：$QUIET"
