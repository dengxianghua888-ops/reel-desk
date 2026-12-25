#!/bin/bash
# 合并前验证：把一个或几个 PR 依次模拟合入最新主干，跑四套快测，日志归档。只在本机合，不推送。
#
#   native/scripts/premerge.sh [--worktree 工作树] [--out 目录] [--only test.sh,test-app.sh] [--package] [PR 号或本机提交…]
#
# 不给 PR 就只跑主干头。工作树默认是这个脚本所在的检出，要干净；跑完、失败、中断都切回原来的分支或提交。
# 全程拿着 perf 锁，别的工作树的编译和快测会等（NO_PERF=1 不拿）。--package：快测全绿以后再打一个安装包。
# 输出目录默认 .local-ci/logs/premerge/<北京时间>-<PR 号>/：heads.txt（主干、各 PR 头、合入后的树）、每套一份日志、
# summary.tsv（脚本、退出码、秒）、package/。
# 退出码：全绿 0，有红 1，用法不对或工作树不干净 2，合并冲突 3，没等到锁 75。
set -euo pipefail
# shellcheck source=common.sh
source "$(dirname "$0")/common.sh"

die() { echo "premerge：$*" >&2; exit 2; }
WT="$(dirname "$NATIVE")" OUT="" PACKAGE="" WANT=()
SUITES=(test.sh test-workers.sh test-media.sh test-app.sh)
while [ $# -gt 0 ]; do
    case "$1" in
        --worktree) WT="${2:?--worktree 要跟目录}"; shift ;;
        --out) OUT="${2:?--out 要跟目录}"; shift ;;
        --only) IFS=, read -r -a SUITES <<<"${2:?--only 要跟脚本名，逗号隔开}"; shift ;;
        --package) PACKAGE=1 ;;
        -*) die "用法：premerge.sh [--worktree 目录] [--out 目录] [--only 脚本,脚本] [--package] [PR 号或本机提交…]" ;;
        *) WANT+=("$1") ;;
    esac
    shift
done
g() { git -C "$WT" "$@"; }
dirty="$(g status --porcelain)" || die "不是 git 工作树：$WT"
[ -z "$dirty" ] || die "工作树不干净：$WT"
BACK="$(g symbolic-ref -q --short HEAD || g rev-parse HEAD)"

BASE=refs/remotes/origin/codex/desktop-main
refs=("+refs/heads/codex/desktop-main:$BASE")
ref_of() { if [[ "$1" =~ ^[0-9]{1,6}$ ]]; then echo "refs/remotes/origin/pr-$1"; else echo "$1"; fi; }
for n in ${WANT[@]+"${WANT[@]}"}; do
    [ "$(ref_of "$n")" = "$n" ] || refs+=("+refs/pull/$n/head:$(ref_of "$n")")
done
for i in 1 2 3; do
    g -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 fetch -q origin "${refs[@]}" && break
    [ "$i" -lt 3 ] || die "取不到主干或 PR。"
    sleep 15
done
heads=()
for n in ${WANT[@]+"${WANT[@]}"}; do
    heads+=("$(g rev-parse -q --verify "$(ref_of "$n")^{commit}")") || die "没有这个提交：$n"
done

NAME="${WANT[*]:-main}"
NAME="$(TZ=Asia/Shanghai date '+%m%d-%H%M')-${NAME//[ \/]/-}"
OUT="${OUT:-$(dirname "${TMPDIR%/}")/logs/premerge/$NAME}"
mkdir -p "$OUT"
PERF_OURS=""
finish() {
    if [ -n "$PERF_OURS" ] && perf_lock_mine; then perf_lock_release || true; fi
    g merge --abort 2>/dev/null || true
    g checkout -q "$BACK" || echo "premerge：没切回 ${BACK}，看 $WT" >&2
}
trap finish EXIT
trap 'exit 130' INT TERM

g checkout -q --detach "$BASE"
echo "主干 $(g rev-parse HEAD)" >"$OUT/heads.txt"
for i in ${heads[@]+"${!heads[@]}"}; do
    echo "${WANT[$i]} ${heads[$i]}" >>"$OUT/heads.txt"
    g merge -q --no-ff --no-edit "${heads[$i]}" >"$OUT/merge-$((i + 1)).log" 2>&1 || {
        echo "合并冲突：${WANT[$i]}（$OUT/merge-$((i + 1)).log）"
        g -c core.quotepath=off diff --name-only --diff-filter=U
        exit 3
    }
done
echo "模拟合入树 $(g rev-parse 'HEAD^{tree}')" >>"$OUT/heads.txt"

if [ "${NO_PERF:-}" != 1 ] && ! perf_lock_mine; then
    PERF_OURS=1
    perf_lock_take "premerge.sh（PID $$）：合并前快测 $NAME"
fi
bad=0
: >"$OUT/summary.tsv"
run() { # <脚本名> [参数…]
    local t=$SECONDS rc=0
    "$WT/native/scripts/$1" "${@:2}" >"$OUT/$1.log" 2>&1 || rc=$?
    printf '%s\t%s\t%s\n' "$1" "$rc" "$((SECONDS - t))" | tee -a "$OUT/summary.tsv"
    [ "$rc" -eq 0 ] || { bad=1; grep -E '✘|error:|超时|超过 90 秒|卡住' "$OUT/$1.log" | head -15 || true; }
}
uptime >"$OUT/load.txt"
for s in "${SUITES[@]}"; do run "$s"; done
uptime >>"$OUT/load.txt"
if [ -n "$PACKAGE" ] && [ "$bad" -eq 0 ]; then run package.sh --out "$OUT/package"; fi
echo "$OUT"
exit "$bad"
