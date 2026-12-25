#!/bin/bash
# 外接 Agent 冒烟：Agent 不经界面剪一刀并导出（夜包的验收项）。没人看着也能跑，失败返回非零。
#
#   native/scripts/smoke-agent.sh                 打包，再冒烟
#   native/scripts/smoke-agent.sh --app <.app>    用现成的包
#   native/scripts/smoke-agent.sh --media <文件>  换测试素材（默认冲刺夹具里 8 秒的 4K 片，要长过 3 秒）
#   native/scripts/smoke-agent.sh --keep          通过了也留下临时目录
#   native/scripts/smoke-agent.sh --assistant <证据目录>  按提示操作口播助手
#   native/scripts/smoke-agent.sh --method <证据目录>     按提示导入并运行方法包
#   native/scripts/smoke-agent.sh --style-card <证据目录>  试做、采用、重开并撤销风格卡
#   native/scripts/smoke-agent.sh --three-versions <证据目录> 出三版、选版、重开并撤销
#   native/scripts/smoke-agent.sh --fcpxml <证据目录>       从菜单导出并核对 FCPXML
#   …… --assistant|--method <证据目录> --unattended        不用人点：钩子按提示一步步走（accept.sh 的 S13、S14）
# 后五个场景不带 --app 就重新打包，带了就用现成的包（accept.sh 这样调）。
#
# 外接场景依次验证 MCP 草稿自动采用、界面编辑与导出、审阅条、回首页和直接退出的封面。
# 口播场景通过真实窗口验证设置、转写、删词、审阅和导出，另外对应用及工作进程采样 IP 套接字。
# 驱动及各步断言在 native/Tests/App/Smoke/smoke_driver.py。
set -euo pipefail
# shellcheck source=common.sh
source "$(dirname "$0")/common.sh"

APP=""
MEDIA=/Volumes/硬盘/剪辑agent/.local-ci/fixtures/sprint-20261209/sample-4k-8s.mov
EVIDENCE=""
MODE=""
UNATTENDED=""
KEEP=0
while [ $# -gt 0 ]; do
    case "$1" in
        --app) APP="${2:?--app 要跟 .app 路径}"; shift ;;
        --media) MEDIA="${2:?--media 要跟文件}"; shift ;;
        --assistant|--method|--style-card|--three-versions|--fcpxml) MODE="$1"; EVIDENCE="${2:?需要证据目录}"; shift ;;
        --unattended) UNATTENDED=1 ;;
        --keep) KEEP=1 ;;
        *) echo "用法：smoke-agent.sh [--app 剪辑Agent.app] [--media 文件] [--keep] [{--assistant|--method|--style-card|--three-versions|--fcpxml} <证据目录>] [--unattended]" >&2; exit 2 ;;
    esac
    shift
done

say() { echo "smoke-agent：$*" >&2; }
die() { say "$*"; exit 1; }

PERF_WAIT_MAX="${SMOKE_WAIT_SECONDS:-1800}"
SCREEN_WAIT_MAX="$PERF_WAIT_MAX"
FFMPEG="${EDITING_AGENT_FFMPEG:-$(command -v ffmpeg || echo "$HOME/.local/bin/ffmpeg")}"
[ -x "$FFMPEG" ] || die "找不到 ffmpeg（设 EDITING_AGENT_FFMPEG）。"
if [ -n "$EVIDENCE" ]; then
    [[ "$EVIDENCE" == /Volumes/* && ! -e "$EVIDENCE" && ! -L "$EVIDENCE" ]] || die "证据目录要在外盘、尚不存在。"
    mkdir "$EVIDENCE"
else
    [ -f "$MEDIA" ] || die "找不到测试素材 ${MEDIA}。"
    case "$MEDIA" in /*) ;; *) MEDIA="$PWD/$MEDIA" ;; esac
fi

RUN="$(mktemp -d "${TMPDIR}editing-agent.XXXXXXXX")"
OWN_SCREEN=0
OK=0

finish() {
    if [ "$OWN_SCREEN" = 1 ]; then screen_lock_release || true; fi
    if [[ -n "$EVIDENCE" || ( "$OK" = 1 && "$KEEP" = 0 ) ]]; then
        rm -rf "$RUN"
    else
        say "现场留在 $RUN"
    fi
}
trap finish EXIT
trap 'exit 130' INT TERM

perf_lock_wait smoke-agent.sh

if [[ "$MODE" == --assistant || "$MODE" == --method ]]; then
    TRANSCRIBE="$(dirname "${TMPDIR%/}")/transcribe.noindex"
    [[ -x "$TRANSCRIBE/venv/bin/python" && -d "$TRANSCRIBE/models" ]] || die "缺本机转写环境 ${TRANSCRIBE}。"
    /usr/bin/say -v '?' | awk '$1=="Tingting" {seen=1} END {exit !seen}' ||
        { say "blocked，本机没有 Tingting。"; exit 75; }
    # 解释器和模型用本机装好的，转写脚本用这份源码里的。
    mkdir "$RUN/transcribe"
    ln -s "$TRANSCRIBE/venv" "$TRANSCRIBE/models" "$RUN/transcribe/"
    ln -s "$NATIVE/Workers/Transcribe" "$RUN/transcribe/worker"
    ln -s "$FFMPEG" "$RUN/transcribe/ffmpeg"
    TRANSCRIBE="$RUN/transcribe"
fi

if [ -z "$APP" ]; then
    APP="$("$SCRIPTS/package.sh" --out "$RUN/pkg" 2>"${EVIDENCE:-$RUN}/package.log" | tail -n 1)" ||
        die "打包失败，日志：${EVIDENCE:-$RUN}/package.log"
fi
EXE="$APP/Contents/MacOS/EditingAgent"
BRIDGE="$APP/Contents/MacOS/editing-agent-bridge"
for f in "$EXE" "$BRIDGE"; do [ -x "$f" ] || die "包里没有 $f"; done
[ -f "$APP/Contents/Resources/Skill/SKILL.md" ] || die "包里没有 Contents/Resources/Skill/SKILL.md"

if [ -n "$EVIDENCE" ]; then
    codesign --verify --strict "$APP"
    # 缺隔离开关时停止，避免触发真实钥匙串和偏好域。
    HOOK=EDITING_AGENT_TEST_SPOKEN_EXPORT
    if [[ "$MODE" == --style-card ]]; then HOOK=EDITING_AGENT_TEST_STYLE_CARD; fi
    if [[ "$MODE" == --three-versions ]]; then HOOK=EDITING_AGENT_TEST_THREE_VERSIONS; fi
    if [[ "$MODE" == --fcpxml ]]; then HOOK=EDITING_AGENT_TEST_FCPXML; fi
    if [ -n "$UNATTENDED" ]; then HOOK=EDITING_AGENT_TEST_SPOKEN_STEP; fi
    /usr/bin/strings "$EXE" | awk -v hook="$HOOK" '$0==hook {seen=1} END {exit !seen}' ||
        die "包里缺冒烟隔离开关，停止启动。"
    # 现成的包没有对应的压缩包，记可执行文件的
    if [ -d "$RUN/pkg" ]; then PACKED=("$RUN"/pkg/*.zip); else PACKED=("$EXE"); fi
    shasum -a 256 "${PACKED[@]}" | awk '{print $1}' >"$EVIDENCE/package.sha256"
fi

if [[ "$MODE" == --fcpxml ]]; then
    swiftc_old -module-cache-path "$MODULE_CACHE" "$NATIVE/Tests/App/Smoke/FCPXML/main.swift" -o "$RUN/verify-fcpxml"
fi
if [[ "$MODE" == --style-card || "$MODE" == --three-versions || "$MODE" == --fcpxml ]]; then
    MEDIA="$RUN/剪辑样片.mov"
    "$FFMPEG" -nostdin -v error -f lavfi -i 'testsrc2=size=640x360:rate=30' -f lavfi -i 'sine=frequency=440' \
        -t 4 -c:v libx264 -pix_fmt yuv420p -c:a pcm_s16le "$MEDIA"
elif [ -n "$EVIDENCE" ]; then
    # 把「嗯」念成有停顿的一小句，避免被语音段门槛略掉。
    /usr/bin/say -v Tingting -r 155 -o "$RUN/speech.aiff" \
        '今天我想分享一个拍摄视频的小技巧。先把灯放在窗边，然后试着拍一段。[[slnc 900]]嗯，我刚才说错了。[[slnc 900]]接下来调整相机的角度，记得把声音录清楚。最后回看一遍，你就能发现哪些地方还可以做得更好。'
    MEDIA="$RUN/口播样片.mov"
    "$FFMPEG" -nostdin -v error -f lavfi -i 'testsrc=size=640x360:rate=30' -i "$RUN/speech.aiff" \
        -af apad=whole_dur=21 -map 0:v -map 1:a -c:v libx264 -pix_fmt yuv420p -c:a pcm_s16le -ar 48000 -ac 1 -shortest "$MEDIA"
fi

# ---- 拉起应用（拿 screen 锁；perf 被占就等）----
perf_lock_wait smoke-agent.sh
screen_lock_take "smoke-agent.sh（PID $$）：拉起剪辑Agent"
OWN_SCREEN=1
# 损失清单和预览上的标题要看截图里的像素；别的场景截图只留作证据
if [[ -z "$MODE" || "$MODE" == --fcpxml ]] && screen_is_locked; then
    say "blocked，屏幕锁着，截图作不得准，解锁后再跑。"
    OK=1  # 什么都没跑，不用留现场
    exit 75
fi
STARTED=$SECONDS
say "拉起 $APP"
python3 -I "$NATIVE/Tests/App/Smoke/smoke_driver.py" "$EXE" "$BRIDGE" "$RUN" "$MEDIA" "$FFMPEG" \
    "$EVIDENCE" "${TRANSCRIBE:-}" "$MODE" "$UNATTENDED"
OK=1
say "通过，共 $((SECONDS - STARTED)) 秒。${UNATTENDED:+没覆盖：真鼠标点击和打字、方法下拉、系统的打开和存储面板、在设置里选转写环境、真的在线模型、另一个系统账户。}"
