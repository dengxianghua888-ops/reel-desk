#!/bin/bash
# 打安装包：调 build.sh 编应用用到的模块，编应用和外接 Agent 的小桥，拼「剪辑Agent.app」（带说明 Skill），
# 临时签名，打 zip，报大小。
#
#   native/scripts/package.sh              优化版；产物放 <包根>/<北京日期>-<提交>/
#   native/scripts/package.sh --out 目录    产物放指定目录（要在外盘）
#   native/scripts/package.sh --debug       调试版
#
# 包根默认是外盘归档目录 /Volumes/硬盘/剪辑agent/.local-ci/archive/native-packages，可用
# EDITING_AGENT_PACKAGE_ROOT 改。stdout 最后一行是 .app 的路径。
# 应用用到哪些模块，看 native/App 里的 `import Kernel|Media|Agent`，只编和链这些。
# 包标识 com.editing-agent.native.dev，临时签名（codesign -s -）：只给本机和测试机用，不对外发。
# 计分板第 11 项：压缩 ≤ 10 MB，解开 ≤ 25 MB；超了照样出包，打印「超线」。
set -euo pipefail
# shellcheck source=common.sh
source "$(dirname "$0")/common.sh"
perf_lock_wait package.sh

CONFIG=release
OUT_DIR=""
while [ $# -gt 0 ]; do
    case "$1" in
        --debug) CONFIG=debug ;;
        --out) OUT_DIR="${2:?--out 要跟目录}"; shift ;;
        *) echo "用法：package.sh [--debug] [--out 目录]" >&2; exit 2 ;;
    esac
    shift
done

BUNDLE_ID=com.editing-agent.native.dev
APP_NAME=剪辑Agent
EXE=EditingAgent
COMMIT="$(git -C "$NATIVE" rev-parse --short=8 HEAD)"
[ -z "$(git -C "$NATIVE" status --porcelain -- .)" ] || COMMIT="$COMMIT-dirty"
STAMP_BJ="$(TZ=Asia/Shanghai date '+%Y%m%d')"
if [ -z "$OUT_DIR" ]; then
    OUT_DIR="${EDITING_AGENT_PACKAGE_ROOT:-/Volumes/硬盘/剪辑agent/.local-ci/archive/native-packages}/$STAMP_BJ-$COMMIT"
fi

# ---- 模块：应用 import 了哪些就编哪些（build.sh 会补上依赖）----
collect_swift_sources "$NATIVE/App"
[ ${#SOURCES[@]} -gt 0 ] || { echo "package.sh：native/App 里没有 .swift。" >&2; exit 1; }
APP_SOURCES=("${SOURCES[@]}")
collect_swift_sources "$NATIVE/Interop"
SOURCES=("${APP_SOURCES[@]}" ${SOURCES[@]+"${SOURCES[@]}"})
sources_complete package.sh "$NATIVE/App" "$NATIVE/Interop"
APP_SOURCES=("${SOURCES[@]}")
USED=()
for m in "${MODULES[@]}"; do
    if grep -qE "^import $m\$" "${APP_SOURCES[@]}"; then USED+=("$m"); fi
done

LINK=()
if [ ${#USED[@]} -gt 0 ]; then
    FLAG=()
    [ "$CONFIG" = release ] && FLAG=(--release)
    LIBDIR="$("$SCRIPTS/build.sh" ${FLAG[@]+"${FLAG[@]}"} "${USED[@]}")"
    LINK=(-I "$LIBDIR" -L "$LIBDIR")
    # 上层在前：Agent、Media、Workers 都依赖 Kernel
    for m in Agent Media Workers Kernel; do
        [ -f "$LIBDIR/lib$m.a" ] && LINK+=("-l$m")
    done
    [ -f "$LIBDIR/libKernel.a" ] && LINK+=(-lsqlite3)
    echo "package.sh：链接模块 ${USED[*]}（${LIBDIR}）" >&2
else
    echo "package.sh：应用还没 import 内核、媒体、Agent 模块，不编库。" >&2
fi

if [ "$CONFIG" = release ]; then
    OPT=(-O -whole-module-optimization)
else
    OPT=(-Onone -g)
fi

# ---- 编应用、拼包（在外盘临时目录里拼好再搬到产物目录）----
STAGE="$(mktemp -d "${TMPDIR}editing-agent.XXXXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/$APP_NAME.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/zh-Hans.lproj" "$MODULE_CACHE"
STARTED=$SECONDS
swiftc_old -swift-version 6 -warnings-as-errors "${OPT[@]}" -module-name EditingAgent \
    -module-cache-path "$MODULE_CACHE" ${LINK[@]+"${LINK[@]}"} \
    -Xlinker -dead_strip -Xlinker -dead_strip_dylibs \
    -o "$APP/Contents/MacOS/$EXE" "${APP_SOURCES[@]}"
echo "package.sh：应用编译 $((SECONDS - STARTED)) 秒。" >&2

# ---- 外接 Agent 的小桥和说明 Skill（命令照 native/Agent/README.md）----
# 小桥只依赖 Darwin，单独编；外接 Agent 用它经 stdio 连应用的套接字。
swiftc_old -swift-version 6 -warnings-as-errors "${OPT[@]}" -parse-as-library -D EDITING_AGENT_BRIDGE_MAIN \
    -module-name EditingAgentBridge -module-cache-path "$MODULE_CACHE" \
    -o "$APP/Contents/MacOS/editing-agent-bridge" "$NATIVE"/Agent/Bridge/*.swift
mkdir -p "$APP/Contents/Resources/Skill"
cp "$NATIVE/Agent/Skill/SKILL.md" "$APP/Contents/Resources/Skill/SKILL.md"
"$SCRIPTS/install-canvas-resource.sh" "$APP/Contents/Resources"

# 最低系统版本跟着可执行文件里记的（build.sh 和这里都用编译器默认目标）
MINOS="$(otool -l "$APP/Contents/MacOS/$EXE" | awk '/LC_BUILD_VERSION/{f=1} f&&/minos/{print $2; exit}')"
VERSION="0.1.$(git -C "$NATIVE" rev-list --count HEAD)"
cat >"$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>CFBundleLocalizations</key><array><string>zh-Hans</string></array>
  <key>CFBundleExecutable</key><string>$EXE</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>$APP_NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>EditingAgentCommit</key><string>$COMMIT</string>
  <key>LSMinimumSystemVersion</key><string>${MINOS:-14.0}</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.video</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSRemovableVolumesUsageDescription</key><string>剪辑Agent 直接读你放在外接磁盘上的素材，不复制、不上传。</string>
  <key>NSNetworkVolumesUsageDescription</key><string>剪辑Agent 直接读你放在网络磁盘上的素材，不复制、不上传。</string>
</dict></plist>
PLIST
plutil -lint -s "$APP/Contents/Info.plist"
: >"$APP/Contents/Resources/zh-Hans.lproj/InfoPlist.strings"
# 先签包里的小桥，再签整个包（主程序和资源）
codesign --force --sign - --timestamp=none "$APP/Contents/MacOS/editing-agent-bridge" 2>/dev/null
codesign --force --sign - --timestamp=none "$APP" 2>/dev/null
codesign --verify --strict "$APP"

ZIP="$STAGE/$APP_NAME-$STAMP_BJ-$COMMIT.zip"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

mkdir -p "$OUT_DIR"
rm -rf "${OUT_DIR:?}/$APP_NAME.app"
ditto "$APP" "$OUT_DIR/$APP_NAME.app"
cp "$ZIP" "$OUT_DIR/"

# ---- 大小：压缩包字节数；解开后全部文件字节数之和 ----
ZIP_BYTES="$(stat -f %z "$ZIP")"
APP_BYTES="$(find "$APP" -type f -print0 | xargs -0 stat -f %z | awk '{s+=$1} END {print s+0}')"
mb() { awk -v b="$1" 'BEGIN {printf "%.2f", b / 1048576}'; }
verdict() { awk -v b="$1" -v lim="$2" 'BEGIN {print (b <= lim * 1048576) ? "过线" : "超线"}'; }
REPORT="$OUT_DIR/size.txt"
{
    echo "提交 $COMMIT · $CONFIG · 最低系统 ${MINOS:-?} · $(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M +08')"
    echo "压缩 $(mb "$ZIP_BYTES") MB（$ZIP_BYTES 字节，线 10 MB，$(verdict "$ZIP_BYTES" 10)）"
    echo "解开 $(mb "$APP_BYTES") MB（$APP_BYTES 字节，线 25 MB，$(verdict "$APP_BYTES" 25)）"
} | tee "$REPORT" >&2
echo "$OUT_DIR/$APP_NAME.app"
