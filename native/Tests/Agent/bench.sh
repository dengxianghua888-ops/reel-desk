#!/bin/bash
# Agent 接口计时（不在快测里）：应用内一条命令到回执、经小桥往返，p50 和 p95。过线 ≤ 5 毫秒。
# 计时用的是带 -enable-testing 的优化版。
#
#   native/Tests/Agent/bench.sh [条数]     默认 2000 条
#
# 先拿 perf 锁（common.sh 的 perf_lock_take：被占就等，最多 30 分钟，到点没拿到退出 75，不照测），锁里
# 再编优化版（不计时）；静盘探针（外接盘 200 次 4 KB write+fsync）中位 ≤ 2 毫秒才计时，不静每分钟再测，
# 最多等 5 分钟，仍不静照测并标出来；计时后再测一次。
# 工程库、套接字、产物都在外盘本次的临时目录里，跑完删（KEEP=1 保留）；锁跑完立刻删。
set -euo pipefail
# shellcheck source=../../scripts/common.sh
source "$(cd "$(dirname "$0")/../../scripts" && pwd)/common.sh"

N="${1:-2000}"
WORK="$(mktemp -d "${TMPDIR}editing-agent.XXXXXXXX")"
HAVE_LOCK=""
now() { TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S +08'; }

cleanup() {
    if [ -n "$HAVE_LOCK" ]; then perf_lock_release; echo "== 放锁 $(now)"; fi
    if [ "${KEEP:-}" = 1 ]; then echo "保留：$WORK"; else rm -rf "$WORK"; fi
}
trap cleanup EXIT

perf_lock_take 'A-1 Agent 接口计时（Claude，claude/a1-agent）' || exit 75
HAVE_LOCK=1
echo "== 拿到 perf 锁 $(now)"

# 优化版：内核和 Agent 库、测试程序（带 --bench 入口）、小桥。
OUT="$("$SCRIPTS/build.sh" --release --testing Agent)"
SRCS=()
while IFS= read -r f; do SRCS+=("$f"); done < <(swift_sources "$NATIVE/Tests/Agent")
swiftc_old -swift-version 6 -warnings-as-errors -O -whole-module-optimization -parse-as-library \
    -module-cache-path "$(dirname "$OUT")/module-cache" -I "$OUT" -L "$OUT" -lAgent -lKernel -lsqlite3 \
    -plugin-path "$TESTING_PLUGINS" -F "$TESTING_FW" -L "$TESTING_LIB" \
    -Xlinker -rpath -Xlinker "$TESTING_FW" -Xlinker -rpath -Xlinker "$TESTING_LIB" \
    -o "$WORK/agent-bench" "${SRCS[@]}"
swiftc_old -swift-version 6 -warnings-as-errors -O -parse-as-library -D EDITING_AGENT_BRIDGE_MAIN \
    -module-name EditingAgentBridge -module-cache-path "$(dirname "$OUT")/module-cache" \
    "$NATIVE"/Agent/Bridge/*.swift -o "$WORK/editing-agent-bridge"
echo "== 构建完 $(now)（不计时）"

probe() { "$WORK/agent-bench" --bench probe "$WORK" | awk '/^DISK/{print $2, $3}'; }
started=$SECONDS
while :; do
    r="$(probe)"
    echo "   静盘探针 $(now)：中位 ${r% *} 毫秒，p95 ${r#* } 毫秒"
    if awk -v m="${r% *}" 'BEGIN{exit !(m <= 2)}'; then QUIET=是; break; fi
    if [ $((SECONDS - started)) -ge 300 ]; then QUIET=否; echo "   盘不静，照测"; break; fi
    sleep 60
done

echo "== 计时 $(now)"
"$WORK/agent-bench" --bench run "$WORK" "$WORK/editing-agent-bridge" "$N"
r="$(probe)"
echo "   计时后静盘探针 $(now)：中位 ${r% *} 毫秒，p95 ${r#* } 毫秒"
echo "== 盘静：$QUIET"
