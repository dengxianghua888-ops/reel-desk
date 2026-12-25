#!/bin/bash
# 构建 Workers 和 Kernel，运行离线快测，含构建限 90 秒。
set -euo pipefail
source "$(dirname "$0")/common.sh"

perf_lock_wait test-workers.sh
started=$SECONDS
# Deliberately seed the parent's proxy environment, including mixed case.
export http_proxy=http://127.0.0.1:1 HTTPS_PROXY=http://127.0.0.1:1 AlL_pRoXy=socks5://127.0.0.1:1
run_suites test-workers.sh Workers -- "$@"

scratch="$(mktemp -d "${TMPDIR}editing-agent.XXXXXXXX")"
trap 'rm -r "$scratch"' EXIT
export TMPDIR="$scratch/"
/usr/bin/python3 -B "$NATIVE/Workers/Transcribe/test_model_manifest.py"
/usr/bin/python3 -B "$NATIVE/Tests/Workers/Fixtures/test_adapter.py"
# Optional on hosts that have the locked local transcription environment.
if [ -n "${EDITING_AGENT_TRANSCRIBE_PYTHON:-}${EDITING_AGENT_TRANSCRIBE_MODELS:-}" ]; then
    mkdir "$scratch/home"
    HOME="$scratch/home" /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network* (local ip "*:*") (remote ip "*:*") (with send-signal SIGKILL))' \
        "${EDITING_AGENT_TRANSCRIBE_PYTHON:?}" -B -E -s \
        "$NATIVE/Tests/Workers/Fixtures/test_adapter.py" --real-dependencies "${EDITING_AGENT_TRANSCRIBE_MODELS:?}"
fi
elapsed=$((SECONDS - started - QUICKTEST_WAITED))
waited=""
[ "$QUICKTEST_WAITED" -eq 0 ] || waited="（另等锁 ${QUICKTEST_WAITED} 秒，不算在内）"
echo "Workers 快测（含 Python 契约）：${elapsed} 秒${waited}。"
if [ "$elapsed" -gt 90 ]; then
    echo 'Workers 快测超过 90 秒。' >&2
    exit 1
fi
