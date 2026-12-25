#!/bin/bash
# 将同一份只读底片交付到 App 或测试程序的资源目录，包含增量构建。
set -euo pipefail
source_movie="$(dirname "$0")/../Media/Resources/canvas-black-1.mov"
resources="${1:?需要资源目录}"
movie="$resources/Media/canvas-black-1.mov"
if [ ! -f "$source_movie" ] || [ -L "$source_movie" ]; then
    echo "缺少合成底片：$source_movie" >&2
    exit 1
fi
if [ -L "$resources" ] || [ -L "$resources/Media" ] || [ -L "$movie" ] || [ -d "$movie" ]; then
    echo "合成底片安装位置异常：$movie" >&2
    exit 1
fi
mkdir -p "$resources/Media"
install -C -S -m 444 "$source_movie" "$movie"
