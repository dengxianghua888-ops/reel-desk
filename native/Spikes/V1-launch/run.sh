#!/bin/zsh
# V1 启动和重开：一条命令拿锁、构建、造库、测静盘、测量、交锁、汇总。
#   ./run.sh              六组：直接执行 / open / 封面帧 / 驻留叫回，各 RUNS 次 + 第一次；作品列表对照两组
#   ./run.sh check        跑一次自检（存界面截图和应显示的帧），不计时
# 环境变量：RUNS（默认 10）、RUNS_VARIANT（对照组，默认 5）、SPIKE_MEDIA（默认 10 分钟 4K 样片）、
#           MODULE_CACHE（复用模块缓存，省十几分钟）、
#           LOCK_UNTIL（最晚等到几点拿锁，北京时间「YYYY-MM-DD HH:MM」；不给就等 LOCK_WAIT_MIN 分钟，默认 90）。
# 规矩：构建、造库（要解码一帧）、计时都重，全部放在拿到性能锁和屏幕锁之后；等不到就什么都不跑，退出码 3。
# 计时前测「静盘探针」（200 次 4 KB write+fsync 的中位）：≤ 2 毫秒才开始；否则每 60 秒重测，最多 5 分钟，
# 还不静就照测并标「盘不静」。计时结束再测一次，然后立刻交锁。
# 要在命令沙箱外跑（系统媒体框架在沙箱里会卡住），而且会弹窗口、抢焦点。
set -euo pipefail
source '/Volumes/硬盘/剪辑agent/.local-ci/temp-env.sh' || { print -u2 '临时目录不可用，停止'; exit 1; }

HERE=${0:A:h}
MODE=${1:-measure}
RUNS=${RUNS:-10}
MEDIA=${SPIKE_MEDIA:-/Volumes/硬盘/剪辑agent/.local-ci/fixtures/sprint-20261209/sample-4k-hlg-vfr-10min.mov}
WORK=$(mktemp -d "${TMPDIR}editing-agent.XXXXXXXX")
MC=${MODULE_CACHE:-$WORK/module-cache}
LOCKS=/Volumes/硬盘/剪辑agent/.local-ci/locks
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
HELD=()
print "工作目录：$WORK"

release_locks() { for l in $HELD; do rm -r "$LOCKS/$l" 2>/dev/null || true; done; HELD=(); }
cleanup() {
    release_locks
    for a in $WORK/fresh-*/V1Launch.app(N); do "$LSREGISTER" -u "$a" 2>/dev/null || true; done
    rm -rf "$WORK"/fresh-* "$WORK"/*.db(N) "$WORK"/*.db-*(N) "$WORK"/probe.bin(N)
    [[ -z ${MODULE_CACHE:-} ]] && rm -rf "$MC"
    true
}
trap cleanup EXIT INT TERM
now() { TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S +08'; }

# ---- 拿独占锁：先性能锁，再屏幕锁；等不到就不跑 ----
if [[ -n ${LOCK_UNTIL:-} ]]; then
    DEADLINE=$(TZ=Asia/Shanghai date -j -f '%Y-%m-%d %H:%M' "$LOCK_UNTIL" +%s)
else
    DEADLINE=$(( $(date +%s) + ${LOCK_WAIT_MIN:-90} * 60 ))
fi
take_lock() {
    local name=$1
    while ! mkdir "$LOCKS/$name" 2>/dev/null; do
        (( $(date +%s) >= DEADLINE )) && return 1
        sleep 15
    done
    printf 'V1 启动和重开（Claude）%s\n%s\n' "$MODE" "$(now)" > "$LOCKS/$name/owner"
    HELD+=($name)
}
print "等性能锁和屏幕锁（最晚 $(TZ=Asia/Shanghai date -r $DEADLINE '+%m-%d %H:%M +08')）…"
if ! take_lock perf || ! take_lock screen; then
    print -u2 "到点没拿到锁（现在 $(cat $LOCKS/perf/owner $LOCKS/screen/owner 2>/dev/null | tr '\n' ' ')），什么都没跑"
    exit 3
fi
print "拿到锁：$(now)"

# ---- 构建（锁内，不计时）----
SWIFTC=(env SWIFT_USE_OLD_DRIVER=1 swiftc -O -swift-version 5 -target arm64-apple-macos14.0 -module-cache-path "$MC")
APP=$WORK/build/V1Launch.app
mkdir -p "$APP/Contents/MacOS" "$MC"
print "构建应用…"
$SWIFTC -o "$APP/Contents/MacOS/V1Launch" "$HERE"/Shared/*.swift "$HERE"/App/*.swift 2>&1 | grep -E 'error' -A3 || true
[[ -x $APP/Contents/MacOS/V1Launch ]] || { print -u2 '应用构建失败'; exit 1; }
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>V1Launch</string>
  <key>CFBundleIdentifier</key><string>com.editing-agent.spike.v1launch</string>
  <key>CFBundleName</key><string>V1 启动实测</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
codesign -f -s - "$APP" 2>/dev/null
print "构建测量工具…"
$SWIFTC -o "$WORK/build/v1bench" "$HERE"/Shared/*.swift "$HERE"/Bench/*.swift 2>&1 | grep -E 'error' -A3 || true
BENCH=$WORK/build/v1bench
[[ -x $BENCH ]] || { print -u2 '测量工具构建失败'; exit 1; }
print "程序大小：$(du -sk "$APP" | cut -f1) KB；构建完：$(now)"

# ---- 造库 ----
"$BENCH" seed --db "$WORK/seed.db" --media "$MEDIA"

# 每组一份「系统没见过」的程序：改包标识再重签，第一次启动就包含系统对新程序的首次检查
fresh() {
    local d=$WORK/fresh-$1
    mkdir -p "$d"; cp -R "$APP" "$d/"
    plutil -replace CFBundleIdentifier -string "com.editing-agent.spike.v1launch.$1.$RANDOM$RANDOM" "$d/V1Launch.app/Contents/Info.plist"
    codesign -f -s - "$d/V1Launch.app" 2>/dev/null
    print "$d/V1Launch.app"
}

if [[ $MODE == check ]]; then
    A=$(fresh check)
    "$BENCH" launch --app "$A" --mode direct --db "$WORK/seed.db" --runs 1 --work "$WORK/results" --label check --check &
    BP=$!
    # 结果写出后应用还留 3 秒：用系统截屏截下整个窗口（含视频层；没有录屏权限就只有 ui.png）
    for i in {1..300}; do [[ -f $WORK/results/check/run-00.json ]] && break; sleep 0.1; done
    sleep 0.5
    WID=$(plutil -extract window_number raw "$WORK/results/check/run-00.json" 2>/dev/null || true)
    [[ -n $WID ]] && screencapture -x -o -l "$WID" "$WORK/results/check/screen.png" 2>/dev/null || true
    wait $BP
    ls -la "$WORK/results/check"
    print "自检产物在 $WORK/results/check"
    exit 0
fi

# ---- 静盘探针：在本次工作目录（外接盘）里 200 次 4 KB write+fsync，打印「中位 p90」毫秒 ----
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
mkdir -p "$WORK/results"
QUIET=no
for i in {1..6}; do
    read P_MED P_P90 <<< "$(probe)"
    print "静盘探针 $i：中位 $P_MED 毫秒，p90 $P_P90 毫秒（$(now)）" | tee -a "$WORK/results/env.txt"
    if (( P_MED <= 2.0 )); then QUIET=yes; break; fi
    (( i < 6 )) && sleep 60
done
[[ $QUIET == yes ]] || print "盘不静：等了 5 分钟仍 > 2 毫秒，照测" | tee -a "$WORK/results/env.txt"
{ print "quiet_disk=$QUIET"; print "start=$(now)"; uptime; } >> "$WORK/results/env.txt"

N=$((RUNS + 1))
V=$(( ${RUNS_VARIANT:-5} + 1 ))
"$BENCH" launch --app "$(fresh direct)" --mode direct --db "$WORK/seed.db" --runs $N --work "$WORK/results" --label 1-direct
"$BENCH" launch --app "$(fresh open)" --mode open --db "$WORK/seed.db" --runs $N --work "$WORK/results" --label 2-open
"$BENCH" launch --app "$(fresh poster)" --mode direct --db "$WORK/seed.db" --runs $N --work "$WORK/results" --label 3-direct-poster --poster
"$BENCH" resident --app "$(fresh resident)" --db "$WORK/seed.db" --runs $RUNS --work "$WORK/results" --label 4-resident
# 对照：作品列表换成 AppKit 表格 / 去掉，看 SwiftUI 占多少
"$BENCH" launch --app "$(fresh appkit)" --mode direct --db "$WORK/seed.db" --runs $V --work "$WORK/results" --label 5-direct-appkit-list --set SPIKE_SIDEBAR=appkit
"$BENCH" launch --app "$(fresh nolist)" --mode direct --db "$WORK/seed.db" --runs $V --work "$WORK/results" --label 6-direct-no-list --set SPIKE_SIDEBAR=none
print "end=$(now)" >> "$WORK/results/env.txt"
read P_MED P_P90 <<< "$(probe)"
print "静盘探针（结束）：中位 $P_MED 毫秒，p90 $P_P90 毫秒（$(now)）" | tee -a "$WORK/results/env.txt"
release_locks
print "已交锁：$(now)"

"$BENCH" report --work "$WORK/results"
print "\n明细和汇总在 $WORK/results（summary.md、env.txt、各组 run-XX.json）；静盘：$QUIET"
