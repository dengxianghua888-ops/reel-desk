#!/bin/bash
# V2 验证：原片直读。一条命令构建加测量，结果是一堆 JSON 加一页摘要。
#
#   native/Spikes/V2-media-read/run.sh [结果目录]
#
# 机器上的规矩（2026-12-10 主推定）：有人拿着 .local-ci/locks/perf 时，别人在锁外只做轻活。
# 所以本脚本先等锁，拿到以后才构建、解码、跑 ffmpeg；拿不到就什么重活都不做，直接退出。
# 锁里的顺序：构建（不计时）→ 静盘探针（中位 ≤ 2 毫秒才开始，最多等 5 分钟）→ 计时（结束再测一次探针）（首帧、播放掉帧、拖动帧率）→ 正确性（HDR 键名和色差、读了多少字节）→ 立刻放锁。
#
# 环境变量：
#   V2_PHASE           all（默认）| timing（只跑计时）| check（只跑正确性）
#   V2_LOCK_DEADLINE   等锁到北京时间几点，格式 "2026-12-10 05:30"；不给就等 V2_PERF_WAIT_MIN 分钟（默认 120）
#   V2_ROUNDS          计时项各重复几次，默认 3
#   V2_ITEMS           计时跑哪几项，默认 "open play scrub"
#   V2_LOCK_BUDGET_MIN 一次占锁最多几分钟，默认 28（规矩是不超过 30）；到点就停手放锁，没跑的项记在 env.txt
#   V2_SAMPLE          样片（默认 12-09 造的 10 分钟 4K 变帧 HEVC）
#   V2_FFMPEG          ffmpeg（默认 ~/.local/bin/ffmpeg）
#
# 媒体框架在命令沙箱里读片会卡住：在沙箱外跑。样片只读；改标记的 HLG 副本只放在本次的临时目录里。
set -u
source '/Volumes/硬盘/剪辑agent/.local-ci/temp-env.sh' || { echo "temp-env.sh 加载失败，停" >&2; exit 1; }

HERE="$(cd "$(dirname "$0")" && pwd)"
SAMPLE="${V2_SAMPLE:-/Volumes/硬盘/剪辑agent/.local-ci/fixtures/sprint-20261209/sample-4k-hlg-vfr-10min.mov}"
FF="${V2_FFMPEG:-$HOME/.local/bin/ffmpeg}"
ROUNDS="${V2_ROUNDS:-3}"
PHASE="${V2_PHASE:-all}"
WORK="$(mktemp -d "${TMPDIR}editing-agent.XXXXXXXX")" || exit 1
OUT="${1:-$WORK/results}"
mkdir -p "$OUT" "$WORK/hdr"
LOCK=/Volumes/硬盘/剪辑agent/.local-ci/locks/perf
HAVE_LOCK=0
bj() { TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S +08'; }

release_lock() {
    if [ "$HAVE_LOCK" = 1 ]; then rm -r "$LOCK" && HAVE_LOCK=0 && echo "计时锁已放回 $(bj)"; fi
}
cleanup() {
    release_lock
    rm -rf "$WORK/mc" "$WORK/hdr" "$WORK/probe" "$WORK/retag-hlg-12s.mov" "$WORK/v2probe"
    case "$OUT" in "$WORK"/*) ;; *) rmdir "$WORK" 2>/dev/null ;; esac
}
trap cleanup EXIT
trap 'exit 130' INT TERM

[ -f "$SAMPLE" ] || { echo "样片不在：$SAMPLE" >&2; exit 1; }
[ -x "$FF" ] || { echo "ffmpeg 不在：$FF" >&2; exit 1; }

if [ -n "${V2_LOCK_DEADLINE:-}" ]; then
    deadline=$(TZ=Asia/Shanghai date -j -f '%Y-%m-%d %H:%M' "$V2_LOCK_DEADLINE" +%s) || exit 1
else
    deadline=$(( $(date +%s) + ${V2_PERF_WAIT_MIN:-120} * 60 ))
fi
echo "== 等计时锁，最晚到 $(TZ=Asia/Shanghai date -r "$deadline" '+%Y-%m-%d %H:%M +08')"
while :; do
    if mkdir "$LOCK" 2>/dev/null; then
        HAVE_LOCK=1
        LOCK_T0=$(date +%s)
        printf 'V2-media-read\nClaude（V2 原片直读：构建、首帧、播放掉帧、拖动帧率、HDR 比较、读字节）\n%s\n' "$(bj)" > "$LOCK/owner"
        break
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
        echo "没拿到计时锁，什么都不跑 $(bj)"
        echo "skipped_no_lock=$(bj)" >> "$OUT/env.txt"
        exit 3
    fi
    sleep 3
done

echo "== 构建（锁里，不计时；旧版编译驱动，模块缓存在外盘）$(bj)"
SWIFT_USE_OLD_DRIVER=1 swiftc -O -swift-version 5 -suppress-warnings -module-cache-path "$WORK/mc" \
    -o "$WORK/v2probe" "$HERE"/*.swift 2>&1 | grep -v 'legacy driver'
[ -x "$WORK/v2probe" ] || { echo "构建失败" >&2; exit 1; }
P="$WORK/v2probe"

BUDGET_END=$(( LOCK_T0 + ${V2_LOCK_BUDGET_MIN:-28} * 60 ))
run() {   # run <名字> <参数…>：失败也留下 JSON，不中断后面的项；超出占锁预算就不跑、跑到一半也停
    local name="$1"; shift
    if [ "$(date +%s)" -ge "$BUDGET_END" ]; then
        echo "  $name 没跑：占锁到预算了"; echo "over_budget_skipped=$name" >> "$OUT/env.txt"; return
    fi
    "$P" "$@" --out "$OUT/$name.json" > /dev/null &
    local pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$(date +%s)" -ge "$BUDGET_END" ]; then
            kill "$pid"; echo "  $name 跑到一半停了：占锁到预算了"; echo "over_budget_killed=$name" >> "$OUT/env.txt"
        fi
        sleep 1
    done
    wait "$pid" || echo "  $name 失败，见 $OUT/$name.json"
}
{
    echo "machine=$(sysctl -n machdep.cpu.brand_string) $(( $(sysctl -n hw.memsize) / 1073741824 ))GB macOS $(sw_vers -productVersion)"
    echo "sample=$SAMPLE"
    echo "lock_at=$(TZ=Asia/Shanghai date -r "$LOCK_T0" '+%Y-%m-%d %H:%M:%S +08')"
    echo "build_done_at=$(bj)"
} >> "$OUT/env.txt"

# 静盘探针（主推 12-10 定）：外接盘上 200 次 4 KB write+fsync 的中位。
probe() {   # probe <名字>：打印中位毫秒，顺手记下谁在占 CPU
    "$P" diskprobe "$WORK/probe" --out "$OUT/$1.json" > /dev/null
    ps -axo pid,%cpu,comm -r | head -8 > "$OUT/$1-ps.txt"
    /usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["median_ms"])' "$OUT/$1.json"
}

if [ "$PHASE" != check ]; then
    echo "== 静盘探针 $(bj)"
    t_probe=$(date +%s); n=0; quiet=0
    while :; do
        n=$((n + 1)); m=$(probe "diskprobe-before-$n")
        echo "probe_before_$n=${m}ms $(bj)" | tee -a "$OUT/env.txt"
        if awk "BEGIN { exit !($m <= 2) }"; then quiet=1; break; fi
        [ $(( $(date +%s) - t_probe )) -ge 300 ] && break
        sleep 60
    done
    echo "disk_quiet_before=$quiet" >> "$OUT/env.txt"
    [ "$quiet" = 1 ] || echo "盘不静（探针中位 ${m} 毫秒），照测"
    echo "== 计时（独占）$(bj)"
    {
        echo "timing_start=$(bj)"
        echo "load=$(uptime | sed 's/.*load averages*: //')"
        echo "disk_tps_before=$(iostat -d -w 1 -c 2 2>/dev/null | tail -1)"
    } >> "$OUT/env.txt"
    ITEMS=" ${V2_ITEMS:-open play scrub} "
    run frames frames "$SAMPLE"
    run decode-before decode "$SAMPLE"
    if [[ "$ITEMS" == *" open "* ]]; then
        echo "-- 量一：打开到首帧（先冷后热，每次新进程）"
        for i in $(seq "$ROUNDS"); do run "open-cold-$i" open "$SAMPLE" --evict; done
        for i in $(seq "$ROUNDS"); do run "open-warm-$i" open "$SAMPLE"; done
    fi
    if [[ "$ITEMS" == *" play "* ]]; then
        echo "-- 量二：三刀首尾相接，正常速度播 30 秒"
        for i in $(seq "$ROUNDS"); do run "play-$i" play "$SAMPLE" --seconds 30; done
    fi
    if [[ "$ITEMS" == *" scrub "* ]]; then
        echo "-- 量三：拖播放头 5 秒，每秒 60 次定位"
        for i in $(seq 2); do run "scrub-$i" scrub "$SAMPLE" --seconds 5; done
    fi
    run decode-after decode "$SAMPLE"
    echo "timing_end=$(bj)" >> "$OUT/env.txt"
    m=$(probe diskprobe-after)
    echo "probe_after=${m}ms $(bj)" | tee -a "$OUT/env.txt"
fi

if [ "$PHASE" != timing ]; then
    echo "== 正确性 $(bj)"
    [ "$PHASE" = check ] && run frames frames "$SAMPLE"
    echo "-- 改标记的 HLG 副本（前 12 秒，不重编码，只改 VUI 和 colr），看系统对正确标记的片子怎么处理"
    "$FF" -v error -y -i "$SAMPLE" -t 12 -map 0:v -map 0:a -c copy \
        -bsf:v hevc_metadata=colour_primaries=9:transfer_characteristics=18:matrix_coefficients=9 \
        -color_primaries bt2020 -color_trc arib-std-b67 -colorspace bt2020nc -movflags +write_colr \
        "$WORK/retag-hlg-12s.mov" || exit 1
    echo "-- 量四：HDR 认没认、颜色对不对（两条片取同一时刻）"
    run hdr-original hdr "$SAMPLE" --at 5.4 --ffmpeg "$FF" --work "$WORK/hdr" --tag original
    run hdr-retag-hlg hdr "$WORK/retag-hlg-12s.mov" --at 5.4 --ffmpeg "$FF" --work "$WORK/hdr" --tag retag-hlg
    cp "$WORK"/hdr/*.png "$OUT"/ 2>/dev/null
    echo "-- 量五：打开时读了多少字节（先清掉页缓存一次，再不清一次；这里的耗时不算数）"
    run read-cold open "$SAMPLE" --evict
    run read-warm open "$SAMPLE"
fi
release_lock
echo "end=$(bj)" >> "$OUT/env.txt"

echo "== 摘要"
/usr/bin/python3 -I "$HERE/summary.py" "$OUT" | tee "$OUT/summary.txt"
echo "结果目录：$OUT"
