#!/bin/bash
# 内核前台追加计时（计分 4，不在快测里）：一条命令从调用到落盘回执，p50、p95、p99 和最慢。过线：p99 ≤ 1 毫秒。
# 计时用的是带 -enable-testing 的优化版。
#
#   native/Tests/Kernel/bench-append.sh [条数] [快照间隔] [片段数]     默认 10000 500 1000
#
# 先拿 perf 锁（common.sh 的 perf_lock_take：被占就等，最多 30 分钟，到点没拿到退出 75，不照测），锁里
# 再编优化版（不计时）。计时程序开头、结尾各测一次静盘探针，只打印，不等盘静。
# 工程库、测试程序都在外盘本次的临时目录里，跑完删（KEEP=1 保留）；锁跑完立刻删。
set -euo pipefail
# shellcheck source=../../scripts/common.sh
source "$(cd "$(dirname "$0")/../../scripts" && pwd)/common.sh"

WORK="$(mktemp -d "${TMPDIR}editing-agent.XXXXXXXX")"
HAVE_LOCK=""
now() { TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S +08'; }

cleanup() {
    if [ -n "$HAVE_LOCK" ]; then perf_lock_release; echo "== 放锁 $(now)"; fi
    if [ "${KEEP:-}" = 1 ]; then echo "保留：$WORK"; else rm -rf "$WORK"; fi
}
trap cleanup EXIT

perf_lock_take "内核前台追加计时（$(basename "${NATIVE%/native}")）" || exit 75
HAVE_LOCK=1
echo "== 拿到 perf 锁 $(now)"

OUT="$("$SCRIPTS/build.sh" --release --testing Kernel)"
collect_suite_sources Kernel
swiftc_old -swift-version 6 -warnings-as-errors -O -whole-module-optimization -parse-as-library \
    -module-cache-path "$MODULE_CACHE" -I "$OUT" -L "$OUT" -lKernel -lsqlite3 \
    -plugin-path "$TESTING_PLUGINS" -F "$TESTING_FW" -L "$TESTING_LIB" \
    -Xlinker -rpath -Xlinker "$TESTING_FW" -Xlinker -rpath -Xlinker "$TESTING_LIB" \
    -o "$WORK/kernel-bench" "${SOURCES[@]}"
echo "== 构建完 $(now)（不计时）"

echo "== 计时 $(now)"
"$WORK/kernel-bench" --bench-append "$WORK" "${1:-10000}" "${2:-500}" "${3:-1000}"
