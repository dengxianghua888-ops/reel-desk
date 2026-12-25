#!/bin/bash
# V4 验证 · 合成：一条命令构建加测量。沙箱外跑（系统媒体框架在命令沙箱里会卡住）。
#   bash native/Spikes/V4-compose/run.sh
# 构建、计时、一致性比较都吃机器，全部在自己拿到的 perf 锁里做，做完立刻释放；锁外什么都不跑。
#   V4_LOCK_WAIT_MIN=分钟 排队等锁（默认不等），等不到就退出，退出码 3。
#   V4_PART=timing|consistency|all（默认 all）：计时 = 预览帧率、单帧耗时、内存峰值、不限速吞吐；
#   一致性 = 预览、取帧器、导出三路逐像素比较。
# 计时前先测静盘探针（外接盘 200 次 4 KB write+fsync 中位 ≤ 2 毫秒才开始，最多等 5 分钟），计时后再测一次。
# 结果在打印出来的运行目录里：*.json、对比图 *.png、进程清单 ps-*.txt、过程记录 meta.jsonl。
set -uo pipefail
source '/Volumes/硬盘/剪辑agent/.local-ci/temp-env.sh' || { echo '临时目录环境加载失败，停止' >&2; exit 1; }

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="${V4_SRC:-/Volumes/硬盘/剪辑agent/.local-ci/fixtures/sprint-20261209/sample-4k-hlg-vfr-10min.mov}"
SECONDS_PREVIEW="${V4_SECONDS:-20}"
PART="${V4_PART:-all}"
LOCK=/Volumes/硬盘/剪辑agent/.local-ci/locks/perf
now() { TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S +08'; }
note() { echo "$1" >&2; printf '{"t":"%s","note":"%s"}\n' "$(now)" "$1" >> "$RUN/meta.jsonl"; }
procs() { ps -axo pid,%cpu,comm -r | head -10; ps -Ao pid,ppid,etime,comm | grep -E 'VT(De|En)coderXPCService' | grep -v grep; }
# 静盘探针：在自己的运行目录（外接盘）里 200 次 4 KB write+fsync，打印中位毫秒数
probe() {
  python3 -I - "$RUN" <<'PY'
import os, sys, time, statistics
p = os.path.join(sys.argv[1], 'probe.bin'); buf = b'\0' * 4096; xs = []
fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
for _ in range(200):
    t = time.perf_counter(); os.write(fd, buf); os.fsync(fd); xs.append((time.perf_counter() - t) * 1000)
os.close(fd); os.remove(p)
print('%.2f' % statistics.median(xs))
PY
}
# 中位 <= 2 毫秒才算静；不静就每 60 秒再测，最多等 5 分钟，仍不静就照测并记下来
wait_quiet_disk() {
  local tries=0 p
  while :; do
    p="$(probe)"; procs > "$RUN/ps-probe-$tries.txt"
    note "静盘探针（计时前第 $((tries + 1)) 次）：200 次 4 KB write+fsync 中位 $p 毫秒"
    awk -v p="$p" 'BEGIN { exit !(p <= 2) }' && return 0
    tries=$((tries + 1))
    if [ "$tries" -gt 5 ]; then note "盘不静（探针中位 $p 毫秒），照测"; return 0; fi
    sleep 60
  done
}

RUN="$(mktemp -d "${TMPDIR}editing-agent.XXXXXXXX")" || exit 1
echo "运行目录：$RUN" >&2

deadline=$(( $(date +%s) + ${V4_LOCK_WAIT_MIN:-0} * 60 ))
until mkdir "$LOCK" 2>/dev/null; do
  if [ "$(date +%s)" -ge "$deadline" ]; then
    note "perf 锁一直被占用（$(tr '\n' ' ' < "$LOCK/owner" 2>/dev/null)），没拿到，什么都没跑"
    exit 3
  fi
  sleep 5
done
trap 'rm -rf "$LOCK"' EXIT
printf 'V4 合成验证：构建、计时、一致性（Claude，claude/v4-compose）\n%s\n' "$(now)" > "$LOCK/owner"
note "拿到 perf 锁，开始构建"

SWIFT_USE_OLD_DRIVER=1 xcrun swiftc -O -swift-version 5 -module-cache-path "$RUN/mc" -o "$RUN/v4" "$HERE"/*.swift \
  > "$RUN/build.log" 2>&1 || { note "构建失败，见 build.log"; exit 1; }
rm -rf "$RUN/mc"
note "构建完成；$(sysctl -n hw.model)，macOS $(sw_vers -productVersion)，样片 $(basename "$SRC")"

FAIL=0
run() {
  local name="$1"; shift
  echo "== $name" >&2
  if "$RUN/v4" "$@" --src "$SRC" > "$RUN/$name.json" 2> "$RUN/$name.log"; then
    cat "$RUN/$name.json"
  else
    echo "$name 失败，见 $RUN/$name.log" >&2; FAIL=1
  fi
}

if [ "$PART" != consistency ]; then
  wait_quiet_disk
  procs > "$RUN/ps-before.txt"
  note "开始计时"
  # 对照：不带合成描述直接播原片（一路 4K 解码）。它不到 1 倍速说明机器上有别的媒体负载，后面的数不可信
  run plain-4k        preview --plain 1 --seconds "$SECONDS_PREVIEW"
  # 预览：两路 4K 解码 + 文字 + 模糊 + 缩放叠加，AVPlayer 正常速度播
  run preview-4k-30   preview --canvas 4k   --fps 30 --seconds "$SECONDS_PREVIEW"
  run preview-4k-60   preview --canvas 4k   --fps 60 --seconds "$SECONDS_PREVIEW"
  run preview-1080-30 preview --canvas 1080 --fps 30 --seconds "$SECONDS_PREVIEW"
  # 同 preview-4k-30，但用 kCIContextMemoryLimit 把 Core Image 渲染内存限在 256 MB，看内存能压多少
  run preview-4k-30-cimem256 preview --canvas 4k --fps 30 --seconds "$SECONDS_PREVIEW" --ci-mem 256
  # 不限速吞吐：同一份合成描述，AVAssetReader 尽快拉帧
  run bench-4k          bench --canvas 4k   --seconds 20
  run bench-4k-fullblur bench --canvas 4k   --seconds 20 --blur full
  run bench-1080        bench --canvas 1080 --seconds 20
  procs > "$RUN/ps-after.txt"
  note "计时完成；计时后静盘探针中位 $(probe) 毫秒"
fi

if [ "$PART" != timing ]; then
  run consistency-4k consistency --canvas 4k --out "$RUN"
  note "一致性比较完成"
fi

rm -rf "$LOCK"; trap - EXIT
note "已释放 perf 锁"
echo "完成。结果：$RUN" >&2
exit $FAIL
