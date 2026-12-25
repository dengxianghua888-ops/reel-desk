#!/bin/bash
# 旧作品导入的损失清单：report.sh <旧版数据目录>
# 旧版数据目录是有 product/workspace-product.sqlite 的那一层，旧版默认在 ~/Library/Application Support/剪辑Agent/data。
# 先退出旧版。照导入的做法（LegacyCopy）把三个库连同 -wal、-shm，和单独存的文档复制到外盘临时目录，核对完整性，
# 只读副本，原目录不写；跑完删掉副本。素材文件不复制：这一步只出清单，不看原片在不在。
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../../../scripts/common.sh
source "$HERE/../../../scripts/common.sh"

SRC="${1:?用法：report.sh <旧版数据目录>}"
WORK="$(mktemp -d "${TMPDIR}editing-agent.XXXXXXXX")"
trap 'rm -rf "$WORK"' EXIT
collect_swift_sources "$NATIVE/Kernel"
swiftc_old -swift-version 6 -module-name LegacyReport -module-cache-path "$WORK/cache" \
    "${SOURCES[@]}" "$HERE/main.swift" -o "$WORK/report"
mkdir -p "$WORK/library"
"$WORK/report" "$SRC" "$WORK/library"
