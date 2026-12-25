#!/bin/bash
# 内核夜跑：和快测同一个测试程序、同一套断言，只把次数换大（KERNEL_TEST_LOAD=nightly，见 Support/Load.swift）：
# 强杀 1000 次、契约 3 × 400 步、200 个任务并发调用、快照卡住时追加 200 条、每 100 条一份快照。
# 不是快测：不限 90 秒，整体看门狗 1 小时（超了按卡住处理，直接杀掉）。不计时，不拿 perf 锁。
#
#   native/Tests/Kernel/nightly.sh                 跑全部
#   native/Tests/Kernel/nightly.sh --filter Crash  其余参数原样交给 Swift Testing
set -euo pipefail
# shellcheck source=../../scripts/common.sh
source "$(cd "$(dirname "$0")/../../scripts" && pwd)/common.sh"

STARTED=$SECONDS
OUT="$("$SCRIPTS/build.sh" Kernel)"
BIN="$(build_suite nightly.sh Kernel "$OUT")"
RUN="$(mktemp -d "${TMPDIR}editing-agent.XXXXXXXX")"
rc=0
KERNEL_TEST_LOAD=nightly TMPDIR="$RUN/" perl -e 'alarm shift; exec @ARGV or die "exec: $!\n"' 3600 \
    "$BIN" "$@" || rc=$?
echo "内核夜跑：共 $((SECONDS - STARTED)) 秒。"
if [ "$rc" -ne 0 ]; then
    [ "$rc" -eq 142 ] && echo "nightly.sh：跑了 1 小时还没完，按卡住处理已杀掉。" >&2
    echo "nightly.sh：有测试失败，现场留在 $RUN" >&2
    exit "$rc"
fi
rm -rf "$RUN"
