#!/bin/bash
# 媒体快测：构建 Kernel、Media，编译并跑 native/Tests/Media 下的全部测试（Swift Testing）。
# 系统媒体框架在命令沙箱里读片会卡住，所以这组要在沙箱外跑；单独限 90 秒（含构建），
# 测试程序跑超 90 秒按卡住处理直接杀掉。Tests/Media 不存在或没有测试就直接通过。
#
#   native/scripts/test-media.sh                 跑全部
#   native/scripts/test-media.sh --filter Probe  只跑名字匹配的（参数原样交给 Swift Testing）
set -euo pipefail
# shellcheck source=common.sh
source "$(dirname "$0")/common.sh"

run_suites test-media.sh Media -- "$@"
