#!/bin/bash
# 快测：构建 Kernel、Agent，编译并跑 native/Tests/Kernel 和 native/Tests/Agent 下的全部测试
# （Swift Testing）。两组都不起窗口、不碰媒体框架，命令沙箱里也能跑。媒体测试见 test-media.sh。
# 整体（含构建）限 90 秒，超时或任何一条失败都返回非零。
#
#   native/scripts/test.sh                 跑全部
#   native/scripts/test.sh --filter Store  只跑名字匹配的（参数原样交给 Swift Testing）
#   native/scripts/test.sh --filter ReviewRoundTests  比较轮、选版崩溃恢复及格式升级
#
# 测试的临时文件放在外盘上这次运行自己的目录里；通过就删，失败留着并打印路径。
set -euo pipefail
# shellcheck source=common.sh
source "$(dirname "$0")/common.sh"

if [ "${1:-}" = --filter ] && [[ "${2:-}" == ReviewRoundTests* ]]; then
    run_suites test.sh Kernel -- "$@"
else
    run_suites test.sh Kernel Agent -- "$@"
fi
