#!/bin/bash
# 把 native/ 下每个模块目录编成静态库加 swiftmodule：lib<模块>.a 和 <模块>.swiftmodule，都在同一个
# 产物目录。stdout 只打一行：产物目录。
#
#   native/scripts/build.sh                 调试版，全部模块，产物在 native/.build/debug/
#   native/scripts/build.sh --release       优化版，产物在 native/.build/release/
#   native/scripts/build.sh --release --testing  计时专用优化版，产物在 native/.build/release-testing/
#   native/scripts/build.sh Kernel Agent    只编列出的模块和它们依赖的模块
#
# 按依赖分层编：Kernel 先编；Media 和 Agent 都只依赖 Kernel，两个同时编。上层编译时用 -I 引下层的
# swiftmodule。链接成程序时：-I <产物目录> -L <产物目录> -lAgent -lMedia -lKernel -lsqlite3（用到哪个写哪个）。
# 模块目录里（含子目录）没有 .swift 就跳过，并删掉它的旧产物。
#
# 没变就不重编：每个模块按「源码（相对路径和内容）、参数、脚本、所依赖模块的 swiftmodule 内容」算摘要，
# 和产物旁边的 <模块>.inputs 一样就跳过。下层只改了实现、接口没变时，swiftmodule 一个字节不变，上层不重编。
#
# 产物根目录可用 NATIVE_BUILD_DIR 改（要在外盘）；模块缓存各工作树共用（见 common.sh 的 MODULE_CACHE）。
# 本机 TMPDIR 在外盘时新版编译驱动和 swift build 会崩，所以一律用旧驱动。代码告警当错误。
set -euo pipefail
# shellcheck source=common.sh
source "$(dirname "$0")/common.sh"
# run_suites 拿着快测锁调的不再等 perf 锁（见 common.sh 的 run_suites）
[ -n "${EDITING_AGENT_QUICKTEST_HELD:-}" ] || perf_lock_wait build.sh

usage() { echo "用法：build.sh [--release [--testing]] [${MODULES[*]}…]" >&2; }

CONFIG=debug
TESTING=0
WANT=" "
for a in "$@"; do
    case "$a" in
        --release) CONFIG=release ;;
        --testing) TESTING=1 ;;
        Kernel | Media | Agent | Workers) WANT="$WANT$a " ;;
        *) usage; exit 2 ;;
    esac
done
[ "$TESTING" -eq 0 ] || [ "$CONFIG" = release ] || { usage; exit 2; }
[ "$WANT" != " " ] || WANT=" ${MODULES[*]} "

# 补上依赖：从上层往下层走一遍，被需要的模块把它的依赖也标上。
for ((i = ${#MODULES[@]} - 1; i >= 0; i--)); do
    m="${MODULES[$i]}"
    case "$WANT" in *" $m "*)
        for d in $(module_deps "$m"); do WANT="$WANT$d "; done ;;
    esac
done

OUT="$BUILD_ROOT/$CONFIG"
[ "$TESTING" -eq 0 ] || OUT="$BUILD_ROOT/release-testing"
mkdir -p "$OUT" "$MODULE_CACHE"

if [ "$CONFIG" = release ]; then
    OPT=(-O -whole-module-optimization -num-threads "$JOBS")
    [ "$TESTING" -eq 0 ] || OPT+=(-enable-testing)
else
    OPT=(-Onone -g -enable-testing -whole-module-optimization -num-threads "$JOBS")
fi
COMMON=(-swift-version 6 -warnings-as-errors -module-cache-path "$MODULE_CACHE" -parse-as-library)

build_module() {
    local m="$1" srcs=()
    collect_swift_sources "$NATIVE/$m" || return 1
    sources_complete build.sh "$NATIVE/$m" || return 1
    srcs=(${SOURCES[@]+"${SOURCES[@]}"})
    local lib="$OUT/lib$m.a" mod="$OUT/$m.swiftmodule" stamp="$OUT/$m.inputs"
    if [ ${#srcs[@]} -eq 0 ]; then
        rm -rf "$lib" "$OUT/$m".swift* "$stamp"
        echo "build.sh：$m 没有 .swift，跳过。" >&2
        return 0
    fi

    local ifaces=() d
    for d in $(module_deps "$m"); do
        [ -e "$OUT/$d.swiftmodule" ] || { echo "build.sh：$m 依赖的 $d 没编出来。" >&2; return 1; }
        ifaces+=("$d=$(shasum <"$OUT/$d.swiftmodule" | cut -d' ' -f1)")
    done
    local digest
    digest="$(inputs_digest "${srcs[@]}" "$SCRIPTS/build.sh" "$SCRIPTS/common.sh" -- "${COMMON[*]}" "${OPT[*]}" \
        ${ifaces[@]+"${ifaces[@]}"})"
    if [ -f "$lib" ] && [ -e "$mod" ] && [ "$(cat "$stamp" 2>/dev/null)" = "$digest" ]; then
        return 0
    fi
    rm -f "$stamp"
    swiftc_old "${COMMON[@]}" "${OPT[@]}" -I "$OUT" \
        -emit-library -static -module-name "$m" \
        -emit-module -emit-module-path "$mod" \
        -o "$lib" "${srcs[@]}"
    echo "$digest" >"$stamp"
}

# 一层一层编：依赖都编好了的模块同时编；各自的编译输出先记下，编完按顺序打出来。
LOGS="$(mktemp -d "${TMPDIR}editing-agent.build.XXXXXXXX")"
trap 'rm -rf "$LOGS"' EXIT
DONE=" "
while :; do
    LAYER=()
    for m in "${MODULES[@]}"; do
        case "$WANT" in *" $m "*) ;; *) continue ;; esac
        case "$DONE" in *" $m "*) continue ;; esac
        ready=1
        for d in $(module_deps "$m"); do
            case "$DONE" in *" $d "*) ;; *) ready=0 ;; esac
        done
        [ "$ready" -eq 1 ] && LAYER+=("$m")
    done
    [ ${#LAYER[@]} -gt 0 ] || break
    PIDS=()
    for m in "${LAYER[@]}"; do
        build_module "$m" 2>"$LOGS/$m.log" &
        PIDS+=($!)
    done
    rc=0
    for i in "${!LAYER[@]}"; do
        wait "${PIDS[$i]}" || rc=1
        cat "$LOGS/${LAYER[$i]}.log" >&2
        DONE="$DONE${LAYER[$i]} "
    done
    [ "$rc" -eq 0 ] || exit 1
done
# 原测试程序与库同目录；即使库命中增量缓存也要交付底片。
case "$WANT" in
    *" Media "*) "$SCRIPTS/install-canvas-resource.sh" "$OUT/Resources" ;;
esac
echo "$OUT"
