#!/bin/bash
# 界面线快测：把 native/App/Core（不编成库）和 native/Tests/App 下的测试编成一个测试程序跑（Swift Testing），
# 链上它们 import 的模块。Tests/App 里自带 main.swift 的子目录（比如 Launch/）是单独的小程序，不编进来。
# 界面以后会有起窗口、碰媒体框架的测试，所以这组在命令沙箱外跑；单独限 90 秒（含构建），测试程序跑超
# 90 秒按卡住处理直接杀掉。Tests/App 不存在或没有测试就直接通过。
#
#   native/scripts/test-app.sh                   跑全部
#   native/scripts/test-app.sh --filter Library  只跑名字匹配的（参数原样交给 Swift Testing）
set -euo pipefail
# shellcheck source=common.sh
source "$(dirname "$0")/common.sh"

run_suites test-app.sh App -- "$@"
