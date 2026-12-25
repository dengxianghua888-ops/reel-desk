#!/bin/bash
# 界面线快测：把 native/App/Core 和本目录的测试编成一个 Swift Testing 程序，用 build.sh 编它们依赖的模块。
# 测试碰媒体框架，在命令沙箱外跑。整体（含构建）限 90 秒，失败或超时返回非零。
#
#   native/Tests/App/run.sh                  跑全部
#   native/Tests/App/run.sh --filter Library 只跑名字匹配的（参数原样交给 Swift Testing）
#
# 界面（App/UI）要起窗口，不在快测里；冷启动和驻留在 Launch/measure.sh 里量。
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../../scripts/common.sh
source "$HERE/../../scripts/common.sh"

STARTED=$SECONDS
ROOT="${NATIVE_BUILD_DIR:-$NATIVE/.build}"
OUT="$ROOT/debug"
mkdir -p "$OUT" "$ROOT/module-cache"
for p in "$TESTING_FW/Testing.framework" "$TESTING_PLUGINS"; do
    [ -e "$p" ] || { echo "run.sh：找不到 Swift Testing（${p}）。" >&2; exit 1; }
done

ENTRY="$OUT/app-tests-main.swift"
cat >"$ENTRY" <<'SWIFT'
// Tests/App/run.sh 生成的入口。
import Foundation
import Testing

@main struct AppTestMain {
    static func main() async {
        let code: CInt = await Testing.__swiftPMEntryPoint(passing: nil)
        exit(code)
    }
}
SWIFT
SRCS=("$NATIVE"/App/Core/*.swift "$HERE"/*.swift "$ENTRY")
collect_suite_modules "${SRCS[@]}"
LIBDIR="$("$SCRIPTS/build.sh" "${SUITE_MODULES[@]}")"
ARCHIVES=()
for module in "${SUITE_MODULES[@]}"; do
    ARCHIVES+=("$LIBDIR/lib$module.a")
done
BIN="$OUT/app-tests"
STAMP="$OUT/app-tests.inputs"
DIGEST="$({ printf '%s\n' "${SRCS[@]}"; cat "${SRCS[@]}" "$0" "$SCRIPTS/common.sh" "${ARCHIVES[@]}"; } | shasum | cut -d' ' -f1)"
if [ ! -x "$BIN" ] || [ "$(cat "$STAMP" 2>/dev/null)" != "$DIGEST" ]; then
    rm -f "$STAMP"
    swiftc_old -swift-version 6 -warnings-as-errors -Onone -whole-module-optimization -parse-as-library \
        -module-name AppTests -module-cache-path "$ROOT/module-cache" \
        -I "$LIBDIR" -L "$LIBDIR" "${SUITE_LIBS[@]}" \
        -plugin-path "$TESTING_PLUGINS" -F "$TESTING_FW" -L "$TESTING_LIB" \
        -Xlinker -rpath -Xlinker "$TESTING_FW" -Xlinker -rpath -Xlinker "$TESTING_LIB" \
        -o "$BIN" "${SRCS[@]}" || { echo "run.sh：测试编译失败。" >&2; exit 1; }
    echo "$DIGEST" >"$STAMP"
fi
BUILT=$SECONDS

RUN="$(mktemp -d "${TMPDIR}editing-agent.XXXXXXXX")"
rc=0
TMPDIR="$RUN/" perl -e 'alarm shift; exec @ARGV or die "exec: $!\n"' 90 "$BIN" "$@" || rc=$?
ELAPSED=$((SECONDS - STARTED))
echo "界面线快测：构建 $((BUILT - STARTED)) 秒，共 ${ELAPSED} 秒。"
if [ "$rc" -ne 0 ]; then
    [ "$rc" -eq 142 ] && echo "run.sh：跑了 90 秒还没完，按卡住处理已杀掉。" >&2
    echo "run.sh：有测试失败，现场留在 $RUN" >&2
    exit "$rc"
fi
rm -rf "$RUN"
if [ "$ELAPSED" -gt 90 ]; then
    echo "run.sh：超过 90 秒（${ELAPSED} 秒），快测不合格。" >&2
    exit 1
fi
