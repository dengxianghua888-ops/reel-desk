#!/bin/bash
# 媒体长片计时：先编优化版，再拿 perf 锁，前后各跑一次静盘探针，中间跑各项计时，每项打一行 JSON。
# 计时用的是带 -enable-testing 的优化版。
# 不是快测：要独占机器，手动跑一次，数字写进 PR 说明。系统媒体框架在命令沙箱里会卡，要在沙箱外跑。
# 锁规矩（common.sh）：编译前别人拿着锁就等；计时用 perf_lock_take 拿锁（被占就等，最多 30 分钟，没拿到退出 75），
# 一次不超过 10 分钟，退出时放。开头、结尾的静盘探针中位都 ≤ 2 毫秒，这一轮才算数；不静照跑，最后打「不算数」、退出码 4。
#
#   native/Tests/Media/Support/bench.sh            全套：探测、纯剪切加校验、重编码 1 分钟和整条
#   native/Tests/Media/Support/bench.sh pipeline   分清盘和管线：纯剪切不写盘 / 写盘，1 分钟重编码不带 / 带标题
#   native/Tests/Media/Support/bench.sh title      导出内存峰值（计分 10，线 300 MB）：1 分钟不带标题、一条（两次）、三条、
#                                                  贴纸加标题，整条 10 分钟一条（两次）；再各来一次一条标题从头盖到尾的，
#                                                  看用时（合成器每帧都要画、要缩）
#   native/Tests/Media/Support/bench.sh transcode  只量 10 分钟 4K 整条重编码（M-3 的线：≤ 45 秒），写盘、不写盘各一次
#   native/Tests/Media/Support/bench.sh disk       盘的物理下限（同一块外接盘，不经页缓存）：顺序读源片、顺序写同样大小加 fsync、
#                                                  读回、边读边写，1 MB 和 8 MB 两种块；再把纯剪切（计分板 7b）拆成
#                                                  源片冷不写盘 / 源片热不写盘 / 源片冷写盘三次，看多花的在盘上还是管线上
#   native/Tests/Media/Support/bench.sh cache      渲染缓存：10 分钟 4K 整条重编码，空缓存导出、后台渲满、全命中导出、
#                                                  中间分割一刀后马上导出
#
# 样片默认在 .local-ci/fixtures/sprint-20261209/，可用 EDITING_AGENT_FIXTURES 改。
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../../../scripts/common.sh
source "$HERE/../../../scripts/common.sh"

CI=/Volumes/硬盘/剪辑agent/.local-ci
FIXTURES="${EDITING_AGENT_FIXTURES:-$CI/fixtures/sprint-20261209}"
LONG="$FIXTURES/sample-1080p-60min.mp4"
FOURK="$FIXTURES/sample-4k-hlg-vfr-10min.mov"
for f in "$LONG" "$FOURK"; do [ -f "$f" ] || { echo "bench.sh：找不到样片 $f" >&2; exit 1; }; done

RUN="$(mktemp -d "${TMPDIR}editing-agent.XXXXXXXX")"
HELD=0
cleanup() { rm -rf "$RUN"; [ "$HELD" = 0 ] || perf_lock_release; }
trap cleanup EXIT

OUT="$("$SCRIPTS/build.sh" --release --testing Media)"
srcs=()
while IFS= read -r f; do srcs+=("$f"); done < <(swift_sources "$NATIVE/Tests/Media")
BIN="$RUN/media-bench"
"$SCRIPTS/install-canvas-resource.sh" "$RUN/Resources"
perf_lock_wait bench.sh
swiftc_old -swift-version 6 -warnings-as-errors -O -whole-module-optimization -parse-as-library \
    -module-cache-path "$MODULE_CACHE" -I "$OUT" -L "$OUT" -lMedia -lKernel -lsqlite3 \
    -plugin-path "$TESTING_PLUGINS" -F "$TESTING_FW" -L "$TESTING_LIB" \
    -Xlinker -rpath -Xlinker "$TESTING_FW" -Xlinker -rpath -Xlinker "$TESTING_LIB" \
    -o "$BIN" "${srcs[@]}"

perf_lock_take "媒体长片计时（工作树 $(basename "$(git -C "$HERE" rev-parse --show-toplevel)")）：bench.sh ${1:-全套}，不超过 10 分钟" ||
    exit 75
HELD=1

bench() { TMPDIR="$RUN/" "$BIN" --bench "$@"; }
# 开头、结尾的静盘探针：中位 ≤ 2 毫秒才算数。
QUIET=1
edge_probe() {
    local line
    line="$(bench diskprobe "$RUN" "$@")"
    echo "$line"
    case "$line" in *'"quiet":true'*) ;; *) QUIET=0 ;; esac
}
finish() {
    edge_probe wait
    if [ "$QUIET" = 1 ]; then echo "# 开头、结尾盘都静，这一轮算数"; else echo "# 开头或结尾盘不静，这一轮不算数"; exit 4; fi
}

echo "# $(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M +08')  $(sw_vers -productVersion)  $(sysctl -n machdep.cpu.brand_string)"
edge_probe
if [ "${1:-}" = transcode ]; then
    # 10 分钟 4K HLG 整条重编码到 1080p：先不写盘（只走管线），再照常写外盘。
    bench export transcode "$FOURK" "$RUN/transcode.mov" all dry
    bench diskprobe "$RUN" wait
    bench export transcode "$FOURK" "$RUN/transcode.mov" all
    rm -f "$RUN/transcode.mov"
    finish
    exit 0
fi
if [ "${1:-}" = title ]; then
    for run in 0-60 "0-60 title" "0-60 title" "0-60 title3" "0-60 title sticker" "all title" "all title" "0-60 title full" "all title full"; do
        # shellcheck disable=SC2086
        bench export transcode "$FOURK" "$RUN/title.mov" $run
        rm -f "$RUN/title.mov"
    done
    finish
    exit 0
fi
if [ "${1:-}" = cache ]; then
    bench rendercache "$FOURK" "$RUN/cache"
    rm -rf "${RUN:?}/cache"
    finish
    exit 0
fi
if [ "${1:-}" = disk ]; then
    bench disk "$FOURK" "$RUN" 1024
    bench diskprobe "$RUN" wait
    bench disk "$FOURK" "$RUN" 8192
    bench diskprobe "$RUN" wait
    bench export passthrough "$FOURK" "$RUN/cut.mov" v5 dry cold
    bench export passthrough "$FOURK" "$RUN/cut.mov" v5 dry warm
    bench export passthrough "$FOURK" "$RUN/cut.mov" v5 cold
    rm -f "$RUN/cut.mov"
    finish
    exit 0
fi
if [ "${1:-}" = pipeline ]; then
    # 同一份 10 分钟 4K 三段：先只走管线（读、解、编切点、改时间戳，样本不写），再照常写外盘；差的就是盘。
    bench export passthrough "$FOURK" "$RUN/cut.mov" v5 dry
    bench diskprobe "$RUN" wait
    bench export passthrough "$FOURK" "$RUN/cut.mov" v5
    rm -f "$RUN/cut.mov"
    bench diskprobe "$RUN" wait
    bench export transcode "$FOURK" "$RUN/plain.mov" 0-60
    rm -f "$RUN/plain.mov"
    bench diskprobe "$RUN" wait
    bench export transcode "$FOURK" "$RUN/title.mov" 0-60 title
    rm -f "$RUN/title.mov"
    finish
    exit 0
fi
bench probe "$LONG" 9
# 10 分钟 4K：纯剪切（验证五的三段，计时后 ffmpeg 逐帧校验）；重编码 1 分钟和整条（比内存是否随时长涨）。成片写外盘，测完就删。
bench diskprobe "$RUN" wait
bench export passthrough "$FOURK" "$RUN/cut.mov" v5 check
rm -f "$RUN/cut.mov"
bench diskprobe "$RUN" wait
bench export transcode "$FOURK" "$RUN/transcode-1min.mov" 0-60
rm -f "$RUN/transcode-1min.mov"
bench diskprobe "$RUN" wait
bench export transcode "$FOURK" "$RUN/transcode.mov" all
rm -f "$RUN/transcode.mov"
finish
