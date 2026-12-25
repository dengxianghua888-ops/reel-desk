#!/bin/bash
# V6 验证 · Agent 接口。一条命令构建加自测。
#   ./run.sh           构建 + 自测 + 强杀后查日志 + 计时代码跑通检查（不出数字，不用锁）
#   ./run.sh bench     构建 + 正式计时（n=2000）。必须拿到 perf 锁才跑，拿不到退出 75，不照测
#   ./run.sh agents [claude|codex]  构建 + Claude Code、Codex 各连一次做任务并核对（花额度）
# KEEP=1 保留临时目录（日志、回放记录）。
set -euo pipefail
source '/Volumes/硬盘/剪辑agent/.local-ci/temp-env.sh' || { echo "temp-env.sh 加载失败，停"; exit 1; }

HERE="$(cd "$(dirname "$0")" && pwd)"
MODE="${1:-selftest}"
SAMPLE="${V6_SAMPLE:-/Volumes/硬盘/剪辑agent/.local-ci/fixtures/sprint-20261209/sample-4k-8s.mov}"
LOCK=/Volumes/硬盘/剪辑agent/.local-ci/locks/perf
WORK="$(mktemp -d "${TMPDIR}editing-agent.XXXXXXXX")"
BIN="$WORK/bin"
APP_PID=""
HAVE_LOCK=""
mkdir -p "$BIN"

cleanup() {
  if [ -n "$APP_PID" ]; then kill "$APP_PID" 2>/dev/null || true; wait "$APP_PID" 2>/dev/null || true; fi
  if [ -n "$HAVE_LOCK" ]; then rm -r "$LOCK"; fi
  if [ "${KEEP:-}" = 1 ]; then echo "保留：$WORK"; else rm -rf "$WORK"; fi
}
trap cleanup EXIT

now() { TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S +08'; }

build() {
  local t0=$SECONDS
  echo "== 构建 $(now)"
  # 三个程序并行编译；「legacy driver is now deprecated」是本机规定用旧驱动带出的警告，滤掉。
  ( export SWIFT_USE_OLD_DRIVER=1
    swiftc -O -module-cache-path "$WORK/mc" -o "$BIN/v6app" "$HERE"/App/*.swift "$HERE"/Shared/*.swift -lsqlite3 & p1=$!
    swiftc -O -module-cache-path "$WORK/mc" -o "$BIN/v6bridge" "$HERE/Bridge/main.swift" "$HERE/Shared/Unix.swift" & p2=$!
    swiftc -O -module-cache-path "$WORK/mc" -o "$BIN/v6probe" "$HERE/Probe/main.swift" "$HERE"/Shared/*.swift & p3=$!
    wait $p1; wait $p2; wait $p3 ) 2>&1 | grep -v 'legacy driver is now deprecated' || true
  for b in v6app v6bridge v6probe; do [ -x "$BIN/$b" ] || { echo "构建失败：$b"; exit 1; }; done
  echo "   用时 $((SECONDS - t0)) 秒"
}

# start_app <名字> [--fullfsync]：起一个新应用（新工程、新日志库），等它打印 ready。
start_app() {
  local dir="$WORK/$1"; shift
  mkdir -p "$dir"
  SOCK="$dir/app.sock"; DB="$dir/journal.sqlite"; DIR="$dir"
  "$BIN/v6app" --socket "$SOCK" --db "$DB" "$@" >"$dir/app.out" 2>"$dir/app.err" &
  APP_PID=$!
  local i=0
  until grep -q '^ready' "$dir/app.out" 2>/dev/null; do
    kill -0 "$APP_PID" 2>/dev/null || { echo "应用没起来："; cat "$dir/app.err"; exit 1; }
    i=$((i + 1)); [ $i -lt 500 ] || { echo "应用 10 秒没就绪"; exit 1; }
    sleep 0.02
  done
}
stop_app() { kill "$APP_PID"; wait "$APP_PID" 2>/dev/null || true; APP_PID=""; }

journal() { sqlite3 -readonly "$DB" "$1"; }

selftest() {
  echo "== 自测 $(now)"
  start_app selftest
  "$BIN/v6probe" selftest --bridge "$BIN/v6bridge" --socket "$SOCK" --sample "$SAMPLE"
  local rows cmds actors
  rows=$(journal "SELECT count(*) FROM journal")
  cmds=$(journal "SELECT group_concat(command, ',') FROM (SELECT command FROM journal ORDER BY seq)")
  actors=$(journal "SELECT group_concat(actor, ',') FROM (SELECT DISTINCT actor FROM journal ORDER BY seq)")
  [ "$rows" = 6 ] && [ "$cmds" = "import_media,split_clip,delete_clip,add_text,add_text,delete_clip" ] &&
    [ "$actors" = "v6probe-selftest 0.1,v6probe-legacy 0.1" ] || { echo "失败  日志：$rows 条 [$cmds] [$actors]"; exit 1; }
  echo "通过  日志 6 条，只有改工程的命令；执行者取自 _meta 的 clientInfo（现行版）或 initialize（旧版）"
  kill -9 "$APP_PID"; wait "$APP_PID" 2>/dev/null || true; APP_PID=""
  rows=$(journal "SELECT count(*) FROM journal")
  [ "$rows" = 6 ] || { echo "失败  强杀后日志剩 $rows 条"; exit 1; }
  echo "通过  强杀应用后，报过成功的 6 条都在日志里"
}

# bench_once <名字> <n> <启动次数> [--fullfsync]
bench_once() {
  local name=$1 n=$2 starts=$3; shift 3
  start_app "$name" "$@"
  "$BIN/v6probe" bench --bridge "$BIN/v6bridge" --socket "$SOCK" --sample "$SAMPLE" --n "$n" --starts "$starts" |
    tee "$WORK/$name.txt"
  stop_app
}

# 不拿锁不计时，也不在别人计时的时候编译：先拿锁，再构建（不计入），再计时，跑完由 cleanup 立刻 rm -r。
take_lock() {
  mkdir "$LOCK" 2>/dev/null || { echo "perf 锁被占：$(tr '\n' ' ' <"$LOCK/owner" 2>/dev/null)；等它释放再跑"; exit 75; }
  HAVE_LOCK=1
  printf 'V6 Agent 接口计时（Claude）\n%s\n' "$(now)" >"$LOCK/owner"
  echo "== 拿到 perf 锁 $(now)"
}

# 静盘探针：外接盘上 200 次 4 KB write+fsync，输出「中位 p95」（毫秒）。
disk_probe() { "$BIN/v6probe" disk --dir "$WORK" | awk '/^DISK/{print $2, $3}'; }

# 计时前等盘静：中位 ≤ 2 毫秒才开始；不静就 60 秒后再测，最多等 5 分钟（算在占锁时间里），仍不静就照测并标出来。
quiet_disk() {
  local t0=$SECONDS r
  while :; do
    r=$(disk_probe); DISK_BEFORE=${r%% *}
    echo "   静盘探针 $(now)：中位 ${DISK_BEFORE} 毫秒，p95 ${r#* } 毫秒"
    if awk -v m="$DISK_BEFORE" 'BEGIN{exit !(m <= 2)}'; then DISK_QUIET=1; return; fi
    if [ $((SECONDS - t0)) -ge 300 ]; then DISK_QUIET=0; echo "   盘不静（探针中位 ${DISK_BEFORE} 毫秒），照测"; return; fi
    sleep 60
  done
}

bench() {
  echo "== 计时（独占）$(now)"
  quiet_disk
  echo "-- 默认（WAL、synchronous=FULL、fullfsync=OFF）"
  bench_once bench 2000 30
  echo "-- 加 fullfsync=ON（每次提交 F_FULLFSYNC，掉电也不丢）"
  bench_once bench-fullfsync 1000 0 --fullfsync
  local r; r=$(disk_probe)
  echo "   计时后静盘探针 $(now)：中位 ${r%% *} 毫秒，p95 ${r#* } 毫秒"
  echo "DISKPROBE 前=${DISK_BEFORE} 后=${r%% *} 静=${DISK_QUIET}"
}

agent_task() { echo "导入 $SAMPLE，在 3 秒处分割，删掉后一段，加标题『测试』"; }

run_claude() {
  local bin="${CLAUDE_BIN:-}"
  if [ -z "$bin" ]; then
    bin=$(ls -d "$HOME/Library/Application Support/Claude/claude-code/"*/*/claude.app/Contents/MacOS/claude 2>/dev/null | tail -1)
  fi
  [ -x "$bin" ] || { echo "找不到 Claude Code 可执行文件"; return 1; }
  start_app claude
  # 单次参数：--mcp-config 指临时文件、--strict-mcp-config 只用它；不动任何持久配置。
  printf '{"mcpServers":{"editing-agent":{"type":"stdio","command":"%s","args":["--socket","%s"]}}}\n' \
    "$BIN/v6bridge" "$SOCK" >"$DIR/mcp.json"
  echo "== Claude Code $("$bin" --version) $(now)"
  local t0=$SECONDS
  (cd "$DIR" && "$bin" -p "$(agent_task)" --mcp-config "$DIR/mcp.json" --strict-mcp-config \
      --allowedTools mcp__editing-agent --output-format stream-json --verbose >"$DIR/claude.jsonl" 2>"$DIR/claude.err") ||
    echo "Claude Code 退出码非 0"
  echo "   用时 $((SECONDS - t0)) 秒"
  report_agent claude
}

run_codex() {
  local bin="${CODEX_BIN:-/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex}"
  [ -x "$bin" ] || { echo "找不到 Codex 可执行文件"; return 1; }
  start_app codex
  echo "== Codex $("$bin" --version) $(now)"
  local t0=$SECONDS
  # 单次覆盖：-c mcp_servers.<名字>.*；不改 ~/.codex 下的配置文件。
  "$bin" exec --skip-git-repo-check --json -C "$DIR" \
      -c "mcp_servers.editing_agent.command=\"$BIN/v6bridge\"" \
      -c "mcp_servers.editing_agent.args=[\"--socket\",\"$SOCK\"]" \
      ${CODEX_EXTRA:-} "$(agent_task)" </dev/null >"$DIR/codex.jsonl" 2>"$DIR/codex.err" ||
    echo "Codex 退出码非 0"
  echo "   用时 $((SECONDS - t0)) 秒"
  report_agent codex
}

report_agent() {
  echo "-- 日志（谁、做了什么）"
  journal "SELECT seq, actor, command, params FROM journal ORDER BY seq"
  echo "-- 读工程核对"
  "$BIN/v6probe" check --socket "$SOCK" --sample "$SAMPLE" || AGENT_FAIL=1
  stop_app
  echo "-- 应用这边的连接记录"
  cat "$DIR/app.err"
  if [ -n "${V6_EVIDENCE:-}" ]; then mkdir -p "$V6_EVIDENCE/$1"; cp "$DIR"/*.jsonl "$DIR"/*.err "$DIR/app.err" "$DIR/journal.sqlite" "$V6_EVIDENCE/$1/" 2>/dev/null || true; fi
}

# 有人拿着 perf 锁时，锁外只做轻活：自测、连 Agent 也要等锁空着再跑。
if [ "$MODE" = bench ]; then
  take_lock
elif [ -d "$LOCK" ]; then
  echo "perf 锁在用（$(tr '\n' ' ' <"$LOCK/owner" 2>/dev/null)），锁外不编译、不跑自测，等它空了再来"; exit 75
fi
build
case "$MODE" in
  selftest)
    selftest
    # 只确认计时代码能跑通（n=10，数字丢掉）；不拿锁不出计时结果。
    bench_once smoke 10 1 >/dev/null && grep -q '^RESULT ' "$WORK/smoke.txt" && echo "通过  计时代码能跑通（数字不作数，不输出）"
    ;;
  bench) bench ;;
  agents)
    AGENT_FAIL=""
    if [ "${2:-codex}" != codex ]; then run_claude || AGENT_FAIL=1; fi
    if [ "${2:-claude}" != claude ]; then run_codex || AGENT_FAIL=1; fi
    [ -z "$AGENT_FAIL" ] || { echo "有一家没做对"; exit 1; }
    ;;
  *) echo "用法：./run.sh [selftest|bench|agents]"; exit 64 ;;
esac
echo "== 完成 $(now)"
