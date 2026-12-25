# Agent

Agent 线（Claude 执行）：由命令登记表生成工具、MCP、读取工具、编辑会话、应用内助手、助手库、多助手编排、记忆；见推进计划第 2 节。
模块 `Agent` 只依赖 `Kernel` 和 Foundation（`Bridge/` 只依赖 Darwin），不依赖 Media、AppKit。

```text
外接 Agent ──stdio──▶ editing-agent-bridge ──Unix 套接字（0600）──▶ 应用进程（唯一常驻）
（Claude Code、Codex） 按需启动、用完就退      一行一条 JSON            MCPServer → MCPSession → AgentTools
                       原样转发字节，不解析                              → CommandEndpoint（内核：读工程、读日志、草稿）
                                                                         → MediaHooks（取画面、导入、导出、转写）
```

外接 Agent 改工程只有一条路（STATE 第 21 条）：命令和导入进执行者自己的草稿（内核旁表，每步落盘），`propose`
提交成建议，用户在界面上采用后才成为工程日志里的一条 `adopt_draft`。工程开了「自动采用」（用户在界面上开，
存在工程库里）时提交就采用。Agent 的工具清单里没有采用和开关自动采用，内核也拦着 `agent:` 执行者。

| 文件 | 是什么 |
|---|---|
| `Endpoint.swift` | 向下要的接口：`CommandEndpoint`（内核，`Engine` 直接满足；没有直接改工程的方法，只有草稿）；`FrameProvider`（按工具层给的文档取画面）、`AssetImporter`（只出命令，由工具层放进草稿）、`ExportProvider` 和挂接点 `MediaHooks`（媒体线实现、界面线接上） |
| `Tools.swift`、`BuiltinTools.swift` | 工具：命令清单自动生成的（进草稿），加读工程和取画面（默认看草稿）、读某一步之后的变化、读日志、撤销、重做（只管草稿）、导入素材、导出 |
| `DraftTools.swift` | 编辑会话的工具：提交建议、读草稿、把草稿挪到最新、丢弃草稿 |
| `Transcripts.swift`、`TranscriptTools.swift` | 文字稿：Agent 这边的值类型 `SourceTranscript` 和接口 `TranscriptProvider`（应用用 Workers 的转写实现，经 `MediaHooks.transcripts` 接上）；工具 `transcribe`（按需排队转写，wait 最多 120 秒）、`read_transcript`（按时间线时间分页读露出来的词，ref 是 `片段 id#序号`，带 basis；词时点不可靠的词只给文字，ref 为 null）和 `delete_words`（按 ref 删词，往草稿里从后往前发 `ripple_delete`）。三个工具的结果算同意范围里的「文字稿」 |
| `WordCuts.swift` | 删词的翻译器（纯函数）：ref → 时间线上要删的几段。逐段核对：词和刀口两边挨着的词都可靠、两个刀口都找得到静音（开头用第一个要删的词前面的停顿，结尾用后面留下的词前面的停顿）、之间没有没被词盖住的说话，不满足就整批拒绝并说清哪一段、为什么；刀口对齐画布帧格；同一片段里挨着的词、跨片段跨轨道相接的段并成一刀 |
| `DraftWatch.swift` | 草稿事件的唯一订阅（一个作品一个）：判断这批事件要不要重读，通知账本、评审板、并排比 |
| `MCPSession.swift` | MCP 协议（JSON-RPC 2.0）：现行版 2026-07-28（`server/discover`、每个请求带 `_meta`）和旧版 `initialize` 握手都认 |
| `MCPServer.swift` | 套接字服务：一条连接一条线程、连接内串行、多连接同时在线、单实例、停服务关连接 |
| `JSONValue.swift` | JSON 值（整数不经浮点） |
| `Bridge/` | stdio 小桥，和套接字默认位置 `AgentSocket` |
| `Skill/SKILL.md` | 给外接 Agent 看的剪辑器说明（Claude Code Skill 格式），随包带 |

## 应用里怎么接（界面线）

```swift
let hooks = MediaHooks()                       // 媒体线的实现做好后：hooks.frames = …，随时可接
let server = MCPServer(tools: AgentTools(endpoint: engine, media: hooks))
try server.start(socketPath: Library.defaultDirectory + "/agent.sock")
// 退出时 server.stop()：关掉所有连接（小桥随之退出），删掉套接字文件
```

- 套接字默认位置 `~/Library/Application Support/剪辑Agent/agent.sock`（作品库目录里），常量在
  `Bridge/UnixSocket.swift` 的 `AgentSocket.defaultRelativePath`，小桥只认这一处。应用里 endpoint 是转发器，
  转给当前打开的作品（`App/Core/AgentLink.swift`）；测试改了作品库目录（`EDITING_AGENT_LIBRARY_DIR`）时
  套接字跟着走，小桥用 `--socket` 或 `EDITING_AGENT_SOCKET` 指过去。路径最多 103 字节。
- 不要在 Swift 并发线程池里阻塞等待：MCP 的请求在连接线程上读，交给并发线程池执行命令。
- 执行者是 `agent:<客户端名> <版本>`（取客户端自报的 clientInfo），没报的是 `agent:未署名客户端`。草稿按执行者挂，
  每个执行者最多一个打开的草稿。
- 应用里换了打开的作品时，转发器把 `CommandEndpoint` 的每样原样转给当前作品的 `Engine` 就行（签名和 `Engine`
  的公开方法一样）。界面上的审阅条读 `Engine.liveDrafts()`，用户点采用调 `Engine.adoptDraft(id, actor: "user")`，
  开关自动采用调 `Engine.setAutoAdopt(_:actor:)`；这些不经 Agent。打开作品时给它开一个 `DraftWatch`（换作品时
  `stop()` 旧的），记忆账本 `follow`，评审板、并排比在 `listen` 里按 `touched(by:)`、`Compare.refresh` 重读。
- `AssetImporter.plan` 要读原片身份（同步读盘，外接盘可能卡在授权提示），放在实现方自己的队列上，不要在 Swift
  并发线程池里同步等。`TranscriptProvider` 同理：核对原片在素材的门上做。
- `read_transcript` 一页的花费跟 limit 和轨道数走：每轨二分找起点、每个片段在文字稿里二分（`SourceTranscript`
  建的时候排一次序），每轨最多收 limit + 1 项、看 200 个片段；文字稿由实现方留在内存里，翻页不重读文件。
- `delete_words` 的花费跟 ref 个数走：每个词经 `SourceTranscript.itemOfWord` 直接找到位置，前后留下的项最晚的
  终点、最早的起点查建文字稿时算好的 `latestEnd`、`earliestStart`（词时点可以交叠，不只看紧挨的那个），静音和
  没被词盖住的说话二分找，不扫文字稿。有一处删不了、basis 对不上、或刀数加草稿已有的步数超过 500，都整体拒绝。各刀一次交给内核
  （`performInDraft(_:actor:basis:)`，一个事务）：内核放之前再核对 basis（带作品；读完到交刀之间草稿或工程变了、
  换了作品，都回 nil），有一刀放不进去就改回去，草稿和能重做的步都不变，不用工具层撤回。采用是一条日志，撤销
  一步全部回来。已知限制：刀作用到全部轨道（不填 tracks 时），只护着要删的词所在片段里留下的词，配乐和别的轨道
  上的声音在刀口处照切。

## 应用内助手（`Assistant/`）

```swift
let client = AnthropicClient(apiKey: { try keychain.read("anthropic") })   // 每次请求前取，只放进 x-api-key 头
let assistant = Assistant(model: client, tools: AgentTools(endpoint: forwarder, media: hooks), consent: consentSheet)
let reply = try await assistant.send("把开头三秒剪掉")   // 跑到模型不再要工具为止
```

- 工具就是进程内的 `AgentTools`，不走 MCP；执行者固定 `agent:assistant`，所以和外接 Agent 一样只进草稿、
  `propose`，采用仍由用户在审阅条上做。
- `ConsentGate` 由界面实现：`request(_:)` 收到本次要发、还没同意过的范围（工程结构、素材路径、画面截图；
  文字稿留给以后的转写工具），返回用户同意的那些。同意过的整个会话不再问；同一条消息里拒绝过的不再问。
  没同意的部分不发，模型看到的是「用户没同意」。用户打的话、系统提示和工具清单不含工程数据，不问。
- `AnthropicConfig`：默认 `claude-opus-5-5`、effort `medium`、`max_tokens` 16000，可改。默认开了服务端拒绝兜底
  （`fallbacks: "default"`，beta `server-side-fallback-2026-07-01`）：安全分类器误拒时，服务端换推荐的模型
  重跑同一个请求；不想要就 `fallbacks = false`。还没做流式。
- 回复的 `stopReason` 为 `refusal` 时 `refusalCategory` 给类别（只供显示）；`max_rounds` 表示一条消息里
  请求模型的次数到了上限。请求失败抛 `ModelError`（按 HTTP 状态和错误类型分，`missingKey` 提示去设置里填密钥），
  不自动重试；用户再发一句就接着来。
- 密钥不写日志、不进工程库、不进错误文本（万一服务端把它回显在错误里，抛出前替换成 `***`）。

## 小桥怎么编、怎么连

```bash
SWIFT_USE_OLD_DRIVER=1 swiftc -O -parse-as-library -D EDITING_AGENT_BRIDGE_MAIN \
  -module-name EditingAgentBridge -module-cache-path <外盘目录> \
  native/Agent/Bridge/*.swift -o editing-agent-bridge
```

`build.sh` 不编它，由界面线的 `package.sh` 打进安装包：`剪辑Agent.app/Contents/MacOS/editing-agent-bridge`，
说明 Skill 在 `剪辑Agent.app/Contents/Resources/Skill/SKILL.md`。不加载 Foundation，启动约 1 毫秒。用法：
`editing-agent-bridge [--socket <路径>]`，不给读 `EDITING_AGENT_SOCKET`，再没有用默认位置。
连不上应用：stderr 说「剪辑 Agent 没在运行」，退出 69；Agent 关 stdin：等应用回完剩下的再退，退出 0；
应用先断：退出 69。

## 接入外接 Agent（给用户的说明）

下面 `<小桥>` 是安装包里的小桥 `剪辑Agent.app/Contents/MacOS/editing-agent-bridge`，说明 Skill 在
`剪辑Agent.app/Contents/Resources/Skill/SKILL.md`（`package.sh` 放的）。
套接字不在默认位置时，在命令后加 `--socket <路径>`，或设环境变量 `EDITING_AGENT_SOCKET`。这些命令由用户自己跑。

**Claude Code**：一行加上 MCP 服务（stdio，`--scope user` 对所有目录生效），再装剪辑器说明 Skill：

```bash
claude mcp add --scope user editing-agent -- "<小桥>"
mkdir -p ~/.claude/skills/editing-agent && cp "<剪辑Agent.app>/Contents/Resources/Skill/SKILL.md" ~/.claude/skills/editing-agent/
```

**Codex**：在 `~/.codex/config.toml` 里加一段；说明 Skill 放进 `~/.codex/skills/editing-agent/`（`$CODEX_HOME/skills`；本机 Codex 0.174 也读 `~/.agents/skills`）：

```toml
[mcp_servers.editing_agent]
command = "<小桥>"
# args = ["--socket", "<套接字路径>"]
```

试用时不想改配置，可以只给这一次的参数：
`codex exec -c 'mcp_servers.editing_agent.command="<小桥>"' "…"`；
`claude -p --mcp-config '{"mcpServers":{"editing-agent":{"command":"<小桥>"}}}' --strict-mcp-config "…"`。

**剪辑器说明 Skill**：`Skill/SKILL.md`（frontmatter 带 name、description），随安装包带。告诉外接 Agent：时间单位 flick、
先读工程拿片段 id、命令进草稿、提交建议等用户采用、用 read_draft 和 read_changes 看结果、冲突时 rebase 或丢弃、
撤销只管草稿、看画面默认看草稿、导出只导已采用的部分。
说明里反引号括起来的小写蛇形名都当工具名，快测逐个核对它们在 tools/list 里；参数名不加反引号。

## 测试和计时

- `native/scripts/test.sh` 跑 `Tests/Agent`（沙箱里能跑）：两种握手、工具清单和命令清单一致、命令进草稿且回执在落盘之后、
  错误参数不改草稿和工程、读取工具（读工程默认读草稿）、撤销重做只管自己的草稿、提交建议和自动采用、冲突时 rebase 和丢弃、
  媒体没接上时的错误、导入进草稿、套接字启停和单实例、连接内串行和多连接、
  小桥转发和断开退出（测试程序带 `--bridge` 起子进程，跑的是同一份 `Bridge.main`）、说明 Skill 里的工具名都在清单里。
- `native/Tests/Agent/bench.sh`：在 perf 锁里用优化版计时（应用内一条命令到回执、经小桥往返）。
- 测试和计时都用真的内核 `Engine`（临时目录里的工程库）；只有媒体三类用替身（`Tests/Agent/Support/Fakes.swift`）。
