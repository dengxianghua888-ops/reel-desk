#!/bin/bash
# 真模型验收。由非作者在带 Metal 权限的本机终端运行。
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
source "$here/../../../scripts/common.sh"
if [ "$#" -lt 3 ] || [ "$#" -gt 4 ]; then
    echo "用法：$0 <旧环境的 python3> <已安装模型目录> <本机 ffmpeg> [已安装中文语音，默认 Tingting]" >&2
    exit 2
fi
python="$1"
models="$2"
ffmpeg="$3"
voice="${4:-Tingting}"
[ -x "$python" ] && [ -d "$models" ] && [ -x "$ffmpeg" ] || {
    echo '请提供已存在的分析 Python、模型目录和 FFmpeg 路径。' >&2
    exit 2
}

run="$(mktemp -d "${TMPDIR}editing-agent.XXXXXXXX")"
echo "验收证据：$run" >&2
export TMPDIR="$run/" HF_HOME="$run/hf" XDG_CACHE_HOME="$run/cache"
worker="$NATIVE/Workers/Transcribe"
"$python" -B -E -s "$worker/worker.py" --models "$models" --diagnose --verify --compute > "$run/health.json"
# 先准备与编译，正式计时只在持有 perf 锁时开始。
/usr/bin/python3 -B -c 'import json, sys; sys.exit(0 if json.load(open(sys.argv[1]))["ready"] else "分析环境未就绪，见 health.json")' "$run/health.json"
out="$("$SCRIPTS/build.sh" --release Workers)"
swiftc_old -parse-as-library -swift-version 6 -warnings-as-errors -O \
    -I "$out" -L "$out" -lWorkers -lKernel -lsqlite3 -module-cache-path "$MODULE_CACHE" \
    "$here/main.swift" -o "$run/transcribe"

perf_lock_take 'W-1210-01 非作者验收，中文逐词和十分钟转写'
trap 'perf_lock_release' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
/usr/bin/python3 -B "$here/measure.py" "$run" "$python" "$models" "$worker" "$ffmpeg" "$voice"
