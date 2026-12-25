#!/bin/bash
# perf 锁的命令行：拿锁、放锁、看谁拿着。正式计时都用它（规矩见 common.sh 的 perf 锁一节）。
#
#   export EDITING_AGENT_PERF_TOKEN="$(native/scripts/perf-lock.sh take '谁、做什么')"
#       等锁空（每 10 秒看一次，最多 30 分钟，超时退出 75）再拿；owner 里写说明、北京时间和令牌；
#       拿到后先等别处还在跑的 swift-frontend、xctest、*-tests 退出、别人拿着的 screen 锁放掉（最多 5 分钟，
#       到点还有就在 owner 里记「有残余负载」，照样返回）。stdout 只打令牌。导出之后，自己跑的 build.sh、test*.sh、package.sh 认得锁是自己的，不等。
#   native/scripts/perf-lock.sh release     令牌（EDITING_AGENT_PERF_TOKEN）对上才放
#   native/scripts/perf-lock.sh status      锁空打「空」，有人拿着打 owner（不含令牌）
#
# 脚本里也可以 source common.sh 后直接用 perf_lock_take / perf_lock_release（会顺手导出令牌）；
# screen 锁同样有 screen_lock_take / screen_lock_release / screen_lock_mine（令牌是 EDITING_AGENT_SCREEN_TOKEN）。
set -euo pipefail
# shellcheck source=common.sh
source "$(dirname "$0")/common.sh"

case "${1:-}" in
    take)
        [ -n "${2:-}" ] || { echo "用法：perf-lock.sh take '谁、做什么'" >&2; exit 2; }
        perf_lock_take "$2"
        echo "perf 锁拿到了：$(perf_lock_owner)" >&2
        echo "$EDITING_AGENT_PERF_TOKEN"
        ;;
    release)
        perf_lock_release
        echo "perf 锁放了。" >&2
        ;;
    status)
        if [ -d "$PERF_LOCK" ]; then perf_lock_owner; echo; else echo 空; fi
        ;;
    *)
        echo "用法：perf-lock.sh take '谁、做什么' | release | status" >&2
        exit 2
        ;;
esac
