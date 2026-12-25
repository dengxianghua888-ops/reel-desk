#!/bin/bash
# 用自己的旧作品试导入：import.sh <旧版数据目录> [作品库目录]
# 旧版数据目录是有 product/workspace-product.sqlite 的那一层，旧版默认在 ~/Library/Application Support/剪辑Agent/data。
# 先退出旧版和新版。作品库目录不给就在外盘临时目录新建一个，跑完打出怎么用新版打开它看成片。
# 和应用里导入走同一条路（内核 LegacyImport.run，探测用媒体线的 MediaProbe）：旧目录只读，只往作品库里写。
# 媒体框架在命令沙箱里读片会卡住，在沙箱外跑。
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../../../scripts/common.sh
source "$HERE/../../../scripts/common.sh"

SRC="${1:?用法：import.sh <旧版数据目录> [作品库目录]}"
LIB="${2:-$(mktemp -d "${TMPDIR}editing-agent.XXXXXXXX")}"
WORK="$(mktemp -d "${TMPDIR}editing-agent.XXXXXXXX")"
trap 'rm -rf "$WORK"' EXIT
OUT="$("$SCRIPTS/build.sh" Kernel Media)"
mkdir -p "$MODULE_CACHE" "$LIB"
swiftc_old -swift-version 6 -module-cache-path "$MODULE_CACHE" -I "$OUT" -L "$OUT" -lMedia -lKernel -lsqlite3 \
    "$HERE/main.swift" -o "$WORK/import"
status=0
"$WORK/import" "$SRC" "$LIB" || status=$?
echo
echo "作品库：$LIB"
echo "用新版打开看：EDITING_AGENT_LIBRARY_DIR=\"$LIB\" <剪辑Agent.app>/Contents/MacOS/EditingAgent"
exit "$status"
