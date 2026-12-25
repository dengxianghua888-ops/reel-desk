#!/bin/zsh
# 验证五 · 导出：一条命令构建加测量。
#   ./run.sh quick   20 秒以内的小样上跑三项的正确性
#   ./run.sh a       第 1、2 项（纯剪切、分段缓存）的计时，接着做它们的解码校验和 ffmpeg 独立校验
#   ./run.sh b       第 3 项（全量重编码）：编码方式和编码参数，缩放都放在解码端；计时和解码校验
#   ./run.sh c       第 3 项：缩放放在哪（解码端 / 自己缩 / 编码端），计时和解码校验
#   ./run.sh d       音频按源片时间线摆放（空洞补零）之后的复测：第 1、2 项的成片和校验，加一条重编码看音画对齐
#   ./run.sh full    a、b、c 依次跑，分三次占锁（每次占锁不超过 30 分钟，主推 12-10 的规矩）
# 每次都先拿性能锁（.local-ci/locks/perf），拿到后才构建、跑；做完才放锁。占锁超过 27 分钟就先放锁退出（退出码 4）。
# 最晚等到 V5_LOCK_DEADLINE（秒级时间戳，默认 90 分钟后），到点没拿到就什么都不跑，退出码 3。
# 有人拿着锁时，编译、媒体编解码、大文件读写都算重活，不能在锁外做。
# 静盘探针（主推 12-10）：每次计时前在外接盘上 200 次 4 KB write+fsync 取中位，≤ 2 毫秒才开始；
# 一轮开头最多等 5 分钟，每次计时前最多等 60 秒（多半是等自己上一次导出的写回），仍不静就照测并记下。计时结束再测一次。
# 每次计时前先把要读的文件整读一遍进内存缓存（记用时），计时量的是管线加写盘，读盘的代价另外单测。
# 结果一行一个 JSON，写到 results/<北京时间>-<模式>.jsonl；成片计时后才删，只留结果。
# 系统媒体框架在命令沙箱里会卡住，要在沙箱外跑。
set -uo pipefail
zmodload zsh/datetime
source '/Volumes/硬盘/剪辑agent/.local-ci/temp-env.sh' || { echo "temp-env.sh 加载失败，停"; exit 1; }
HERE=${0:A:h}
MODE=${1:-quick}
if [[ $MODE == full ]]; then "$HERE/run.sh" a && "$HERE/run.sh" b && "$HERE/run.sh" c; exit $?; fi
[[ $MODE == (quick|a|b|c|d) ]] || { echo "模式只有 quick | a | b | c | d | full"; exit 2; }
SRC=${V5_SRC:-/Volumes/硬盘/剪辑agent/.local-ci/fixtures/sprint-20261209/sample-4k-hlg-vfr-10min.mov}
LOCK=/Volumes/硬盘/剪辑agent/.local-ci/locks/perf
W=$(mktemp -d "${TMPDIR}editing-agent.XXXXXXXX") || exit 1
STAMP=$(TZ=Asia/Shanghai date '+%Y%m%d-%H%M')
mkdir -p "$HERE/results"
RES="$HERE/results/$STAMP-$MODE.jsonl"
OWN_LOCK=0

cleanup() {
  rm -rf "$W"
  [[ $OWN_LOCK == 1 ]] && rm -r "$LOCK"
}
trap cleanup EXIT INT TERM

note() { print -r -- "$1" | tee -a "$RES"; }
step() { print -u2 "== $(TZ=Asia/Shanghai date '+%H:%M:%S') $*"; }

# ---- 先拿锁 ----
DEADLINE=${V5_LOCK_DEADLINE:-$(( EPOCHSECONDS + 5400 ))}
waited=0
until mkdir "$LOCK" 2>/dev/null; do
  if (( EPOCHSECONDS >= DEADLINE )); then
    note "{\"test\":\"lock\",\"acquired\":false,\"waited_s\":$waited}"
    step "到 $(TZ=Asia/Shanghai date -r $DEADLINE '+%H:%M') 还没拿到性能锁，什么都没跑，退出"
    exit 3
  fi
  (( waited % 600 == 0 )) && step "等性能锁（$(tr '\n' ' ' < $LOCK/owner 2>/dev/null)），已等 $((waited/60)) 分钟"
  sleep 2; (( waited += 2 ))
done
print -r -- "V5 导出验证（Claude 执行，claude/v5-export）：$MODE
开始 $(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S +08')" > "$LOCK/owner"
OWN_LOCK=1
LOCK_T0=$EPOCHREALTIME
note "{\"test\":\"lock\",\"acquired\":true,\"waited_s\":$waited,\"mode\":\"$MODE\",\"source\":\"${SRC:t}\"}"

# ---- 构建（不计入任何计时） ----
step 构建
mkdir -p "$W/mc"
t0=$EPOCHREALTIME
SWIFT_USE_OLD_DRIVER=1 swiftc -O -module-cache-path "$W/mc" -o "$W/v5export" "$HERE"/Sources/*.swift 2>"$W/build.log" \
  || { cat "$W/build.log"; exit 1; }
B="$W/v5export"
note "{\"test\":\"build\",\"s\":$(( EPOCHREALTIME - t0 ))}"
DUR=$("$B" verify "$SRC" | python3 -c 'import json,sys; print(json.load(sys.stdin)["duration_s"])')

v() { "$B" "$@" 2>>"$W/err.log" | tee -a "$RES" || { cat "$W/err.log"; exit 1; }; }
chk() { python3 "$HERE/check.py" "$@" 2>>"$W/err.log" | tee -a "$RES"; }
release() { rm -r "$LOCK"; OWN_LOCK=0; note "{\"test\":\"lock_released\",\"held_s\":$(( EPOCHREALTIME - LOCK_T0 ))}"; }
guard() {   # 占锁快到 30 分钟：先放锁退出，剩下的重新排队再做
  if (( EPOCHREALTIME - LOCK_T0 > ${V5_MAX_HOLD:-1620} )); then
    note "{\"test\":\"hold_limit\",\"held_s\":$(( EPOCHREALTIME - LOCK_T0 )),\"next\":\"$1\"}"
    step "占锁快到 30 分钟，先放锁；没做的：$1"
    exit 4
  fi
}

# 静盘探针：外接盘（自己的临时目录）上 200 次 4 KB write+fsync，记中位、p90 和当时占 CPU 最多的进程
probe() {
  python3 - "$W" "$1" <<'PY' | tee -a "$RES"
import os, sys, time, json, statistics, subprocess
d, label = sys.argv[1], sys.argv[2]
p = os.path.join(d, "probe.bin")
fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
b, ts = b"\0" * 4096, []
for _ in range(200):
    t = time.perf_counter(); os.write(fd, b); os.fsync(fd); ts.append((time.perf_counter() - t) * 1000)
os.close(fd); os.remove(p); ts.sort()
top = subprocess.run(["ps", "-axo", "pid,%cpu,comm", "-r"], capture_output=True, text=True).stdout.splitlines()[1:6]
print(json.dumps({"test": "disk_probe", "label": label, "median_ms": round(statistics.median(ts), 3),
                  "p90_ms": round(ts[179], 3), "top": [" ".join(x.split()) for x in top]}, ensure_ascii=False))
PY
}
# 等盘静：中位 ≤ 2 毫秒就返回；$2 最多等几秒，$3 每次隔几秒；到点仍不静就记一笔照测
quiet() {
  local label=$1 max=${2:-60} gap=${3:-15} t0=$EPOCHSECONDS m
  while true; do
    m=$(probe "$label" | python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["median_ms"])')
    (( m <= 2 )) && return 0
    if (( EPOCHSECONDS - t0 + gap > max )); then
      note "{\"test\":\"disk_not_quiet\",\"label\":\"$label\",\"median_ms\":$m}"
      step "盘不静（探针中位 $m 毫秒），照测：$label"
      return 0
    fi
    sleep $gap
  done
}
# 把要读的文件整读一遍进内存缓存，记用时（一两秒以内说明本来就在缓存里）
warm() {
  local t0=$EPOCHREALTIME
  cat "$@" > /dev/null
  note "{\"test\":\"warm\",\"files\":$#,\"s\":$(( EPOCHREALTIME - t0 ))}"
}
# 一次计时：先预读，再等盘静，再跑
WARM_EXTRA=()
tv() { warm "$SRC" "${WARM_EXTRA[@]}"; quiet "$1 ${@:3}"; v "$@"; }

if [[ $MODE == quick ]]; then
  step 第1项 小样剪切
  v cut "$SRC" --ranges 10.37-14.2,30.41-33.6 --out "$W/cut.mov"
  v verify "$W/cut.mov" --decode --expect 7.02
  chk "$W/cut.mov" "$SRC" --pieces 10.37-14.2,30.41-33.6
  step 第2项 小样分段缓存
  v segments "$SRC" --seconds 20 --count 4 --cache "$W/cache" --out "$W/seg.mov" --build
  v verify "$W/seg.mov" --decode --expect 20
  chk "$W/seg.mov" "$SRC" --pieces 0-20 --box --boundaries 5.37,10.37,15.37
  step 第3项 小样重编码
  v transcode "$SRC" --codec hevc --mode vt2 --seconds 10 --out "$W/tc.mov"
  v verify "$W/tc.mov" --decode --expect 10
  release
  exit 0
fi

K="$W/keep"; mkdir -p "$K"
R3="0.37-$(( DUR * 0.2 )),$(( DUR * 0.3 + 0.41 ))-$(( DUR * 0.667 )),$(( DUR * 0.75 + 0.23 ))-$(( DUR - 0.5 ))"
OUTLEN=$(python3 -c "r='$R3'; print(sum(float(b)-float(a) for a,b in (p.split('-') for p in r.split(','))))")
BOUND=$(python3 -c "d=$DUR; print(','.join(str(int(d*k/8)+0.37) for k in range(1,8)))")

if [[ $MODE == d ]]; then
# ======== d：音频按源片时间线摆放之后的复测 ========
step 先用跨两个音频空洞的小样把关，不过就放锁
v cut "$SRC" --ranges 55.37-65.2,118.41-123.6 --out "$W/gate.mov"
chk "$W/gate.mov" "$SRC" --pieces 55.37-65.2,118.41-123.6 > "$W/gate.json"
# 把关只看大错：画面全过、音频整体对齐（中位信噪比 ≥ 30 dB）、总长差 ≤ 25 毫秒
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); a=d["audio"]; sys.exit(0 if d["pass_video"] and a["snr_db_median"] >= 30 and abs(a["length_diff_ms"]) <= 25 else 5)' "$W/gate.json" \
  || { step 小样没过，放锁; release; exit 5; }
rm -f "$W/gate.mov"
step 静盘探针（一轮开头，最多等 5 分钟）
quiet start 300 60
tv cut "$SRC" --ranges "$R3" --out "$K/cut-aac.mov"
tv cut "$SRC" --ranges "$R3" --out "$K/cut-copy.mov" --audio copy
tv cut "$SRC" --ranges "$R3" --sink null
tv segments "$SRC" --count 8 --cache "$K/cache" --out "$K/seg-aac.mov" --build
WARM_EXTRA=("$K"/cache/*.mov)
tv segments "$SRC" --count 8 --cache "$K/cache" --out "$K/seg-copy.mov" --audio copy
WARM_EXTRA=()
tv transcode "$SRC" --codec hevc --mode vt --scale encoder --out "$K/tc-hevc-vt-encoder.mov"
probe end
guard "d 段的校验"
step 校验
for f in cut-aac cut-copy; do
  v verify "$K/$f.mov" --decode --expect "$OUTLEN"
  chk "$K/$f.mov" "$SRC" --pieces "$R3"
  rm -f "$K/$f.mov"
done
v verify "$K/seg-aac.mov" --decode --expect "$DUR"
v verify "$K/seg-copy.mov" --expect "$DUR"
for f in seg-aac seg-copy; do
  chk "$K/$f.mov" "$SRC" --pieces "0-$DUR" --box --boundaries "$BOUND"
  rm -f "$K/$f.mov"
done
rm -rf "$K/cache"
v verify "$K/tc-hevc-vt-encoder.mov" --decode --expect "$DUR"
rm -f "$K/tc-hevc-vt-encoder.mov"
release
step 完成，结果在 "$RES"
exit 0
fi

step 静盘探针（一轮开头，最多等 5 分钟）
quiet start 300 60

if [[ $MODE == a ]]; then
# ======== a：第 1、2 项计时 ========
step 盘：读源片、顺序写
# 源片可能已在内存缓存里（不清缓存），看 mb_per_s 判断是不是冷读
t0=$EPOCHREALTIME; cat "$SRC" > /dev/null; t1=$EPOCHREALTIME
note "{\"test\":\"disk_read_source\",\"s\":$(( t1 - t0 )),\"mb_per_s\":$(( 1813721960 / 1048576.0 / (t1 - t0) ))}"
quiet "dd"
t0=$EPOCHREALTIME; dd if=/dev/zero of="$W/dd.bin" bs=8m count=192 2>/dev/null; sync; t1=$EPOCHREALTIME
note "{\"test\":\"disk_write_1536mb\",\"s\":$(( t1 - t0 )),\"mb_per_s\":$(( 1536 / (t1 - t0) ))}"

step 对照 12-09 的 AVAssetExportSession 纯剪切，同一时刻同一块盘
REF="$HERE/../../../docs/sprint-20261209/实测/export.swift"
if [[ -f $REF ]]; then
  SWIFT_USE_OLD_DRIVER=1 swiftc -O -module-cache-path "$W/mc" -o "$W/export1209" "$REF" 2>>"$W/build.log"
  mkdir -p "$W/x"
  warm "$SRC"; quiet export1209
  "$W/export1209" "$SRC" "$W/x" cut-pass | python3 -c 'import json,sys; d=json.load(sys.stdin); d["test"]="export1209"; print(json.dumps(d))' | tee -a "$RES"
fi

step 第1项 纯剪切
tv cut "$SRC" --ranges "$R3" --out "$K/cut-aac.mov"
tv cut "$SRC" --ranges "$R3" --reader raw --out "$K/cut-raw.mov"
# 不写盘：只读加智能渲染，量管线吞吐
tv cut "$SRC" --ranges "$R3" --sink null
tv cut "$SRC" --ranges "$R3" --sink null --reader raw
tv cut "$SRC" --ranges "$R3" --sink null --audio none
tv cut "$SRC" --ranges "$R3" --sink null --audio none --reader raw
tv cut "$SRC" --ranges "$R3" --sink null --audio copy

guard "第2项及以后"
step 第2项 分段缓存
tv segments "$SRC" --count 8 --cache "$K/cache" --out "$K/seg-aac.mov" --build
WARM_EXTRA=("$K"/cache/*.mov)
tv segments "$SRC" --count 8 --cache "$K/cache" --sink null
tv segments "$SRC" --count 8 --cache "$K/cache" --sink null --audio copy
tv segments "$SRC" --count 8 --cache "$K/cache" --out "$K/seg-aac.mov"
tv segments "$SRC" --count 8 --cache "$K/cache" --out "$K/seg-copy.mov" --audio copy
tv segments "$SRC" --count 8 --cache "$K/cache" --out "$K/seg-ref.mov" --ref
WARM_EXTRA=()
probe end

# ---- a：校验（仍拿着锁） ----
guard "第1、2项的校验"
step 校验
rm -rf "$W/x"
for f in cut-aac cut-raw; do
  v verify "$K/$f.mov" --decode --expect "$OUTLEN"
  chk "$K/$f.mov" "$SRC" --pieces "$R3"
  rm -f "$K/$f.mov"
done
v verify "$K/seg-aac.mov" --decode --expect "$DUR"
for f in seg-aac seg-copy; do
  chk "$K/$f.mov" "$SRC" --pieces "0-$DUR" --box --boundaries "$BOUND"
  rm -f "$K/$f.mov"
done
v verify "$K/seg-ref.mov" --expect "$DUR"
rm -rf "$K/cache" "$K/seg-ref.mov"
release
step 完成，结果在 "$RES"
exit 0
fi

if [[ $MODE == b ]]; then
# ======== b：第 3 项，编码方式和参数（缩放都在解码端） ========
step 第3项 全量重编码
tv transcode "$SRC" --codec hevc --mode decode
tv transcode "$SRC" --codec hevc --mode decode --native
for c in h264 hevc; do
  for m in writer vt vt2; do tv transcode "$SRC" --codec $c --mode $m --out "$K/tc-$c-$m.mov"; done
  # 1 分钟片：内存峰值（和 10 分钟比），以及编码参数的影响
  for opt in "" "--realtime 1" "--speed 0"; do
    tv transcode "$SRC" --codec $c --mode vt --seconds 60 --out "$K/tc-$c-60.mov" ${=opt}
  done
done
probe end

guard "第3项的解码校验"
step 校验
for c in h264 hevc; do for m in writer vt vt2; do
  v verify "$K/tc-$c-$m.mov" --decode --expect "$DUR"
  rm -f "$K/tc-$c-$m.mov"
done; done
rm -f "$K"/tc-*-60.mov
release
step 完成，结果在 "$RES"
exit 0
fi

# ======== c：第 3 项，缩放放在哪 ========
step 第3项 缩放方案
for s in reader encoder transfer; do tv transcode "$SRC" --codec hevc --mode decode --scale $s; done
for c in hevc h264; do for s in transfer encoder; do
  tv transcode "$SRC" --codec $c --mode vt --scale $s --out "$K/tc-$c-vt-$s.mov"
done; done
for c in hevc h264; do
  tv transcode "$SRC" --codec $c --mode vt2 --scale transfer --out "$K/tc-$c-vt2-transfer.mov"
  # 1 分钟片：内存峰值和 10 分钟比
  tv transcode "$SRC" --codec $c --mode vt --scale transfer --seconds 60 --out "$K/tc-$c-60.mov"
done
guard "c 段写入端缩放和校验"
for c in hevc h264; do tv transcode "$SRC" --codec $c --mode writer --scale encoder --out "$K/tc-$c-writer-encoder.mov"; done
probe end

guard "第3项缩放方案的解码校验"
step 校验
rm -f "$K"/tc-*-60.mov
for f in "$K"/tc-*.mov; do
  v verify "$f" --decode --expect "$DUR"
  rm -f "$f"
done
release
step 完成，结果在 "$RES"
