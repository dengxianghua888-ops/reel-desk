#!/bin/bash
# 最小验收：对着一个安装包，每个场景一条命令，看它在这个包里能不能用。
#
#   native/scripts/accept.sh --app <剪辑Agent.app> --out <证据目录> [S1 S2 S3 S4 S5 S8 S9 S10 S11 S13 S14 | all]
#
# 每个场景一行写进 <证据目录>/summary.tsv：场景、结论（pass、fail、blocked）、秒、一句话；日志、截图、工程库副本在
# <证据目录>/<场景>/。blocked 是没测成：产品还做不到，或者这台机器上按不到，一句话里写缺什么。
# 退出码：全过 0，有 fail 1，没有 fail 但有 blocked 75。证据目录要在外盘、还不存在。
# S1 用 Tests/App/Launch/measure.sh 量，它自己拿 perf、screen 两把锁。S13 S14 转给 smoke-agent.sh，钩子替人走每一步，不用人在场。
# 冒烟已经有的 S17 S18 S21 也能点名，结果记进同一张表。屏幕锁着时 S1、S17 是 blocked。
# 场景在 native/Tests/App/Accept/accept.py，S11 在旁边的 spoken_cut.py，样片和转写环境跟 S13 用同一份。
# 应用在隔离的 HOME、作品库、内存钥匙串里跑，碰不到真的；
# S1 照 measure.sh 的办法，换随机的包标识、用自己造的作品库，HOME 没隔离。
set -euo pipefail
# shellcheck source=common.sh
source "$(dirname "$0")/common.sh"
# shellcheck source=spoken-sample.sh
source "$SCRIPTS/spoken-sample.sh"

ALL=(S1 S2 S3 S4 S5 S8 S9 S10 S11 S13 S14)
APP="" OUT="" SCENES=()
die() { echo "accept：$*" >&2; exit 2; }
while [ $# -gt 0 ]; do
    case "$1" in
        --app) APP="${2:?--app 要跟 .app 路径}"; shift ;;
        --out) OUT="${2:?--out 要跟证据目录}"; shift ;;
        all) SCENES+=("${ALL[@]}") ;;
        S1 | S2 | S3 | S4 | S5 | S8 | S9 | S10 | S11 | S13 | S14 | S17 | S18 | S21) SCENES+=("$1") ;;
        *) die "用法：accept.sh --app 剪辑Agent.app --out 证据目录 [${ALL[*]} | all]" ;;
    esac
    shift
done
[ "${#SCENES[@]}" -gt 0 ] || SCENES=("${ALL[@]}")
[[ "$OUT" == /Volumes/* && ! -e "$OUT" && -d "$(dirname "$OUT")" ]] || die "--out 要是外盘上还不存在的目录，上一级要在。"
EXE="$APP/Contents/MacOS/EditingAgent"
[[ "$APP" == /* && -x "$EXE" && -x "$APP/Contents/MacOS/editing-agent-bridge" ]] || die "--app 要是安装包的绝对路径。"
codesign --verify --strict "$APP"
/usr/bin/strings "$EXE" | awk '$0=="EDITING_AGENT_TEST_SPOKEN_EXPORT" {seen=1} END {exit !seen}' ||
    die "包里缺隔离开关，停止启动，免得碰真的钥匙串和偏好域。"
FFMPEG="${EDITING_AGENT_FFMPEG:-$(command -v ffmpeg || echo "$HOME/.local/bin/ffmpeg")}"
[ -x "$FFMPEG" ] || die "找不到 ffmpeg（设 EDITING_AGENT_FFMPEG）。"

mkdir "$OUT"
SUMMARY="$OUT/summary.tsv"
printf '场景\t结论\t秒\t一句话\n' >"$SUMMARY"
RUN="" PERF_OURS=""
finish() {
    if screen_lock_mine; then screen_lock_release || true; fi
    perf_done
    [ -z "$RUN" ] || rm -rf "$RUN"
}
perf_done() { # 只放自己拿的 perf 锁；调用方拿着的不动
    if [ -n "$PERF_OURS" ] && perf_lock_mine; then perf_lock_release || true; fi
    PERF_OURS=""
}
trap finish EXIT
trap 'exit 130' INT TERM

smoke() { # <场景> <smoke-agent.sh 的开关> [--unattended]：结论看退出码，75 是它自己报的 blocked
    local started=$SECONDS rc=0 verdict=pass
    "$SCRIPTS/smoke-agent.sh" --app "$APP" "$2" "$OUT/$1" ${3:+"$3"} 2>&1 | tee "$OUT/$1.log" || rc=$?
    case "$rc" in 0) ;; 75) verdict=blocked ;; *) verdict=fail ;; esac
    printf '%s\t%s\t%s\t%s\n' "$1" "$verdict" $((SECONDS - started)) "$(grep "^smoke-agent" "$OUT/$1.log" | tail -n 1 | tr '\t' ' ')" >>"$SUMMARY"
}

for scene in "${SCENES[@]}"; do
    case "$scene" in
        S13) smoke "$scene" --assistant --unattended ;;
        S14) smoke "$scene" --method --unattended ;;
        S17) smoke "$scene" --fcpxml ;;
        S18) smoke "$scene" --style-card ;;
        S21) smoke "$scene" --three-versions ;;
        *)
            RUN="$(mktemp -d "${TMPDIR}editing-agent.XXXXXXXX")"
            mkdir "$OUT/$scene"
            if [ "$scene" = S2 ] && ! perf_lock_mine; then # 卡 1 秒的线，量的时候独占机器
                PERF_OURS=1
                perf_lock_take "accept.sh（PID $$）：S2"
            fi
            if [ "$scene" != S1 ]; then
                perf_lock_wait accept.sh
                screen_lock_take "accept.sh（PID $$）：${scene}，拉起剪辑Agent"
            fi
            if [ "$scene" = S11 ] && ! spoken_prepare "$RUN"; then
                printf '%s\tblocked\t0\t%s\n' "$scene" "$SPOKEN_WHY" >>"$SUMMARY"
            else
                python3 -I "$NATIVE/Tests/App/Accept/accept.py" "$scene" "$APP/Contents/MacOS" "$RUN" "$FFMPEG" "$OUT" ||
                    printf '%s\tfail\t0\t验收脚本自己出错退出\n' "$scene" >>"$SUMMARY"
            fi
            if screen_lock_mine; then screen_lock_release; fi
            perf_done
            rm -rf "$RUN"
            RUN=""
            ;;
    esac
    tail -n 1 "$SUMMARY" >&2
done
awk -F'\t' '$2=="fail" {f=1} $2=="blocked" {b=1} END {exit f ? 1 : b ? 75 : 0}' "$SUMMARY"
