# native

剪辑 Agent 的原生版（Swift，单进程）。方案见 `docs/sprint-20261209/01-核心诉求与新版方案.md` 第 4 节，
泳道和写入范围见 `02-推进计划.md` 第 2 节，评审只看 `03-协作规则.md` 第 4 节的八条不变量。

| 目录 | 是什么 | 泳道 |
|---|---|---|
| `Kernel/` | 文档模型、命令登记表、日志和快照（工程库） | 内核线 |
| `Media/` | 读片、播放、合成、导出 | 媒体线 |
| `App/` | 窗口、时间线、各面板 | 界面线 |
| `Agent/` | 工具生成、MCP、应用内助手 | Agent 线 |
| `Tests/Kernel/` | 内核快测（Swift Testing） | 跟着内核线 |
| `Spikes/` | 第 1–2 天的验证程序，不进安装包 | 各验证 |
| `scripts/` | 构建和快测脚本 | 内核线维护 |

`Kernel/` 只能依赖 Swift 标准库、Foundation、SQLite3（不变量第 7 条），不 import AppKit、AVFoundation、SwiftUI。

## 构建和快测

本机只有命令行工具。TMPDIR 在外盘时新版编译驱动和 `swift build` 会崩，所以不用 Swift 包管理器，
用旧驱动 `SWIFT_USE_OLD_DRIVER=1 swiftc` 加几个脚本（共用部分在 `scripts/common.sh`）：

```bash
native/scripts/build.sh               # Kernel，再 Media 和 Agent 同时编；产物在 native/.build/debug/
native/scripts/build.sh --release     # 优化版 → native/.build/release/
native/scripts/build.sh Kernel Agent  # 只编列出的模块和它们的依赖
native/scripts/test.sh                # 跑 Tests/Kernel 和 Tests/Agent；沙箱里能跑；整体 90 秒内
native/scripts/test.sh --filter Store # 其余参数原样交给 Swift Testing
native/scripts/test-media.sh          # 跑 Tests/Media；要在命令沙箱外跑；单独 90 秒内
native/scripts/test-app.sh            # 跑 Tests/App（连 App/Core 一起编）；在命令沙箱外跑；单独 90 秒内
native/Tests/Kernel/nightly.sh        # 内核夜跑：同一套断言换大次数（强杀 1000 次等），不限 90 秒
native/scripts/accept.sh --app <.app> --out <证据目录> all  # 最小验收：对着安装包，底线场景每个一行 pass、fail、blocked
native/scripts/premerge.sh 310 311     # 合并前：把几个 PR 模拟合入最新主干，跑四套快测，日志归档；--package 再打一个包
native/scripts/perf-lock.sh status    # perf 锁谁拿着；take '谁、做什么' 拿锁（stdout 是令牌），release 放锁
native/scripts/selftest.sh            # 改了脚本后手跑：查变量名后紧跟中文字符、故意失败看现场目录、等锁、等残余负载、
                                      # 源码清单收 200 遍不少文件、清单不全时不编
```

- perf 锁：`build.sh`、`test*.sh`、`package.sh`、`smoke-agent.sh` 开头查锁，别人拿着就打印 owner、每 10 秒看一次，锁空再开工，
  最多等 30 分钟（超时退出 75）。计时一律 `export EDITING_AGENT_PERF_TOKEN="$(native/scripts/perf-lock.sh take '…')"`
  拿锁（或在脚本里 `perf_lock_take`），自己跑的脚本凭令牌放行，完了 `perf-lock.sh release`。查锁和真正开工
  之间有一个很短的窗口，这期间别人拿到锁拦不住；所以拿到锁后先等别处还在跑的 `swift-frontend`、`xctest`、
  `*-tests` 退出、别人拿着的 screen 锁放掉（隔 2 秒连着两次看不到才算完，最多 5 分钟），到点还有就在 owner
  里记一行「有残余负载」，照样开始计时。
- screen 锁：冒烟、开窗口的作业（拉起应用、导出、ffmpeg）全程拿着，用 `screen_lock_take` / `screen_lock_release`，
  令牌在 `EDITING_AGENT_SCREEN_TOKEN`。自己这个作业拿着的 screen 锁，拿 perf 锁时不等。
- quicktest 锁：`test*.sh` 编译之前对 `quicktest.flock` 加锁，几套快测的编译和运行都不重叠。跑完关描述符，脚本
  被杀时内核自动放锁。等锁时提示一次 `quicktest.owner` 的内容，每 2 秒重试，最多等 30 分钟；排队时 perf 锁被人拿走，
  就放掉快测锁、等 perf 锁空了重排。90 秒从拿到锁算起，含构建和运行。
  测试临时目录名带 `.noindex`，Spotlight 不去索引。
- 脚本里变量名后面紧跟中文字符要加花括号（`"${me}：…"`）：UTF-8 环境下 bash 3.2 会把后面的字节读进变量名。

- 每个模块目录（含子目录）编成一个静态库加 swiftmodule：`lib<模块>.a`、`<模块>.swiftmodule`，放在同一个
  产物目录，`build.sh` 的 stdout 只打这个目录。目录里没有 `.swift` 就跳过。
- 依赖：Media、Agent 都只依赖 Kernel，Agent 不依赖 Media。上层编译用 `-I <产物目录>`；链接成程序用
  `-I <产物目录> -L <产物目录> -lAgent -lMedia -lKernel -lsqlite3`（用到哪个写哪个）。加模块改
  `common.sh` 里的 `MODULES` 和 `module_deps`。
- 没变就不重编：模块按输入摘要（源码相对路径和内容、参数、脚本、所依赖模块的 swiftmodule 内容）判断，
  存在产物旁的 `<模块>.inputs`。下层只改实现、接口没变时 swiftmodule 一个字节不变，上层不重编；测试程序
  还要链新库，跟着重编。
- 最低系统版本统一在 `common.sh` 的 `MACOS_MIN`（26.0，媒体用了 CVReadOnlyPixelBuffer），`swiftc_old`
  给每次调用带上 `-target`；安装包的最低系统版本跟着可执行文件里记的。
- 编模块用整体优化加 `-num-threads <性能核数>`；测试程序不用整体优化，`-j <性能核数>` 分批并行编，几个
  测试程序同时编。
- 测试：`Tests/<名字>/` 编成一个测试程序，链接源码里 import 的模块和它们的依赖；自带 `main.swift` 的
  子目录（单独的小程序，如 `Tests/App/Launch/`）不编进来；`Tests/App` 还连 `App/Core` 一起编。没有 `@main`
  就用脚本带的入口；测试目录不存在或没有 `.swift` 就跳过。超 90 秒失败；单个测试程序跑超 90 秒按卡住处理，直接杀掉
  （媒体测试误在沙箱里跑会这样）。
- 脚本都先加载 `/Volumes/硬盘/剪辑agent/.local-ci/temp-env.sh`，加载失败就停；别的机器用
  `EDITING_AGENT_TEMP_ENV` 指向自己的同类脚本。
- 产物在 `native/.build/`（已忽略），可用 `NATIVE_BUILD_DIR` 改到外盘别处。模块缓存（系统框架的 Clang
  和 Swift 模块，冷的时候占冷构建九成时间）各工作树共用一份，在外盘 `.local-ci/cache/swift-modules/`，
  可用 `NATIVE_MODULE_CACHE` 改；编译器自己加锁，坏了整个删掉会重建。别的脚本自己调 `swiftc_old` 时用
  `-module-cache-path "$MODULE_CACHE"`。同一个产物目录不要同时跑两个脚本。
- 测试的临时文件放在外盘 `mktemp -d` 出来的目录里，通过就删，失败留着并打印路径。
- Swift Testing 用命令行工具自带的那份（`Testing.framework` 和 `TestingMacros` 插件），不另装。
- 代码告警当错误（`-warnings-as-errors`），语言模式 Swift 6。

## 工程库（Kernel）

对外只有 `Engine`（一个打开着的工程，`actor`）。界面、外接 Agent、应用内助手、方法都经它改工程：

```swift
let engine = try Engine.open(path)                       // 文件不存在就新建
let r = try await engine.perform(name: "split_clip", params: json, actor: "agent:claude")
let r2 = try await engine.perform(SplitClip(clip: "a", at: t, newID: "b"), actor: "user")
let doc = await engine.document()                        // 值类型副本；拿着跑很久的马上 .detached()，再放掉它
let log = try await engine.entries(after: 0, limit: 100) // 「记录」面板、Agent 的「我刚才做了什么」
_ = try await engine.undo(actor: "user")                 // 没得撤返回 nil；redo 同理
let tools = engine.registry.infos                        // 命令名、中文说明、参数 JSON Schema、能否撤销
await engine.close()
```

- `Engine` 是唯一持有工程库的地方。调用排进它自己的串行队列（自定义执行器，不绑主线程），一个接一个
  执行，回执序号就是执行顺序。`perform` 返回时这一步已落盘。
- 落盘口径只有一种（检查点一）：WAL + `synchronous=FULL`，普通 fsync 到盘的写缓存为止。进程被杀、系统
  崩溃不丢；断电或拔盘时盘写缓存里最后几条可能丢。
- 一个工程 = SQLite 文件（`journal` 一条命令一行：序号、命令名、参数 JSON、执行者、差异 JSON、时间、
  撤销链；`meta` 格式版本）+ 旁边的快照目录 `<库路径>-snapshots/`（每 500 条一份，只留最近 3 份）。
  旧格式在打开时逐级就地升级（一个事务）；加一级格式在 `Kernel/StoreFormat.swift` 的 `upgradeSteps` 末尾加一步。
  升级前先留底：库连同 -wal、-shm 和快照目录克隆（不是 APFS 就复制）到库旁边的
  `backups/<旧格式名>-<北京时间>/`，留底没成就不升级、库不动（`Kernel/FormatBackup.swift`）。留底不自动删。
  工程库以外的文件（assistants.json 等）升级前调 `FormatBackup.saveBeforeUpgrade(path, oldFormat:)`，同一套。
  快照和 WAL 检查点都在后台线程，和前台不共用锁；快照文件不刷盘，坏了或和日志对不上号就用更旧的
  一份或从头重放。细节在 `Kernel/Snapshots.swift` 文件头。
- 打开 = 最近能用的快照 + 重放其后的差异。差异是片段级的（拿走、平移、放上），和命令实现的版本无关；
  重放时核对现状，对不上就报库损坏。边界写在 `Kernel/Diff.swift` 文件头。
- 撤销、重做用反向差异，各自也是一条日志（`undo`、`redo`，参数 `{"of": 被撤的那条, "command": 原命令名}`）；两个栈串在
  日志里，重开后照样能撤。细节在 `Kernel/Store.swift` 文件头。`engine.undoTop`、`redoTop` 是栈顶（日志序号、
  原命令名、中文动作名，没有为 nil），按钮提示写「撤销：\(top.action)」；栈变的时候算好，读不查库，算一次只读
  一行（`Kernel/StackTops.swift`）。
- 撤销底线（`Kernel/UndoFloor.swift`）：`engine.setUndoFloor(reason:actor:)` 从这一步开始算，之前的步撤不掉，
  重做栈清空；执行者只能是 `user` 或 `import`。导入旧作品每个作品导完设一次；从模板新建、从工程包导入成新作品
  也用它，往已有作品里套模板不设。到了底线 `canUndo` 为 false、`undoTop` 为 nil、`undo` 回 nil；
  `atUndoFloor` 为 true 时，按钮提示用 `undoFloorReason()`（底线那条日志的原因），不要写死「导入」。
- 命令：`import_asset`、`insert_clip`、`split_clip`、`delete_clip`（可波纹）、`move_clip`、`trim_clip`（改入点
  或出点，可波纹）、`ripple_delete`（删掉时间线上一段、后面前移，可只作用于某几条轨道）、`add_text`（标题：
  文字、起止、位置、字号）、`edit_text`（只改标题的文字；和原来一样报不合法、不进日志）、`set_transform`、
  `set_volume`、`set_keyframe`、`remove_keyframe`、`set_mask`、`remove_mask`、`set_blur`（效果，见下一条）、
  `set_lut`、`set_transition`（调色和转场，见下两条）、`set_canvas`（画布，见下三条）。时间单位是整数
  flick（1/705,600,000 秒）。加命令：写一个 `EditCommand`（名字、中文说明、中文动作名 `action`（「分割片段」，
  界面、审阅条、Agent 都用它，`CommandRegistry.action(name)` 查）、参数 JSON Schema、能否撤销、`apply`：先校验、
  算出差异，再 `doc.apply(diff)` 一次套上），登记进
  `CommandRegistry.standard`，并在快测 `registryDescribesEveryCommand` 里加样例、在 `AtomicityTests` 里加
  不合法情形。改文档只有 `Document.apply(diff)` 一个入口（`Kernel/DocumentEdit.swift`）：哪一步不合法，前面
  做过的就地撤回，文档不变；不复制文档。
- 效果（`Kernel/Effects.swift`、`EffectCommands.swift`）：画面变换 `transform`（位置、缩放、旋转、不透明度；
  标题的位置也在这里）、音量 `volume`、关键帧 `keys`、蒙版 `mask`、模糊 `blur` 都是片段上的可选字段，整数，
  单位写在字段注释里；默认值就是升级前的画法。改效果的命令拿走、放上那个片段，一步撤销，变更流的时间段就是它。
  关键帧的时间用素材时间，剪、拖、分割不用改。插值只有 `clip.value(属性, at: 素材时间)` 一处，时间线时间换素材
  时间只有 `clip.sourceTime(atTimeline:)` 一处，媒体线、界面线都调它们。静态图素材（`MediaInfo.still`）的片段
  长短不受时长限制，贴纸就是它。
- 调色和转场（`Kernel/Grade.swift`、`Transitions.swift`，clip-v6）：LUT 文件当素材登记（`MediaInfo.lut` 是格子边长，
  .cube 由媒体探测解析），不能放上时间线；片段的 `grade`（LUT 素材 id、强度千分比）由 `set_lut` 一组片段一步套上。
  `transition`（叠化、闪黑、四向擦除，时长）挂在切点后面的片段上，以切点为中心；作用在哪一段、两边是不是停帧只用
  `doc.transitionWindow(clip:)` 一处算，没有紧挨着的前片是淡入，之后剪得放不下了为 nil（不报错、不删）。
  set_transition 拒短于一帧、比前片或本片长、和相邻切点的窗口重叠。
  画法在媒体线（`Media/Blends.swift`、`CubeLUT.swift`）：.cube 登记时整份解析（`MediaProbe.info`，3D、边长 2…128、
  定义域 0…1、至多 100 MB），坏的不登记；LUT 在片段画面最先套（缩好之前），按强度和原样的混，强度 0 和没套一样。
  转场窗口里前片、本片放在两条合成视频轨上（A/B，按 `transitionWindow` 给的窗口和停帧），合成器按进度合起来；
  擦除走蒙版那条路。**已知限制**：窗口里的段这一版不进渲染缓存（导出时当场用整条合成渲，后台不渲），窗口外的
  照常缓存、窗口边界处切段；以后单做。
  声音在同一个窗口里交叉淡化（`Media/Volume.swift`）：等功率曲线（本片 sin、前片 cos，平方和为 1；不相关的两段
  响度不掉），乘在 `Volume.gain` 上，预览的处理插头和导出用同一个倍数；摆法（前后余量、A/B 两道）在 `Sounding`，
  预览、导出都照它。停帧的那边声音不延长，没有素材那截是静音。窗口外和没有转场逐样本一样。
- 画布（`Kernel/Canvas.swift`）：`Document.canvas`（宽高、帧长）由命令写进差异（`Diff.canvas`）。画布空着时，
  insert_clip 放进第一个带画面的片段就顺带定下来（一步撤销）；之后插什么尺寸、帧率都不变，要改用 `set_canvas`。
  老工程没有这个字段，打开时不改，下一次插入时定成插入前算出来的。渲染一律用 `doc.renderCanvas`。
  帧长换成 flick 只用 `FrameDuration.ticks`（标准帧率正好整除，别的四舍五入）；set_canvas 的帧长记进日志前约到最简，
  分母不超过 Int32.max。
- 旧作品导入（`Kernel/LegacyImport/`，K-14a、K-14b）：先 `LegacyCopy.make(from: 旧版数据目录, library: 作品库目录)`
  把三个库连同 -wal、-shm 和单独存的文档复制到作品库目录的 legacy-import/ 下，比对复制前后源文件没变、跑完整性检查；
  原目录一律不写，库连只读也不开。`copy.open()` 得到 `LegacyStore`，库都用只读连接（`Connection(path:readOnly:)`）；
  跑完 `copy.remove()`。旧版在不在跑由界面查；是不是旧版数据目录用 `LegacyCopy.isLegacyDirectory(path)`（make 查的也是它）。`works()` 列出没进回收站的作品；`LegacyImport.plan` 读每个作品的 head revision，
  出导入计划：要登记的素材（按旧的 mediaFacts，带文件可能在的位置）、依次执行的命令（set_canvas，每个旧元素一条
  insert_clip）、损失清单（没导的、近似的）。出计划前在内存里试跑一遍，放不上的拿掉、记进清单。单位换算写在
  `LegacyMapper.swift` 开头。真样本的清单用 `Tests/Kernel/LegacyReport/report.sh <旧版数据目录>` 看。
  整个导入是 `LegacyImport.run(from: 旧版数据目录, into: library, probe:, progress:)`（`LegacyImporter.swift`，探测由
  调用方给；progress 先报复制，每个作品报开始、导完带结果；任务取消了在两个作品之间抛 CancellationError）：
  每个作品建一个新作品，拷进旧版的素材只克隆到新作品的「导入的素材/」，克隆不了就原地登记、清单记一行；原片
  不在就登记占位素材（素材检查给的说明是 `LegacyImport.missingReason`）；命令的执行者是 `import`，每一步一格撤销。
  进度记在 library.sqlite 的 `legacy_imports` 表（`legacyImports()` 可读），导完的下次跳过；上次没导完、没人
  改过的删掉重导，改过的留着、另导一份。用自己的旧作品试：`Tests/Kernel/LegacyImportRun/import.sh <旧版数据目录>
  [作品库目录]`（沙箱外跑），再用 `EDITING_AGENT_LIBRARY_DIR` 指着那个作品库打开应用看。
- 素材登记（`Kernel/Assets.swift`）：素材就是硬盘上那个文件，不转码不拷贝。`FileIdentity.read(path)` 只读
  打开原片，取大小、修改时间、抽样指纹（开头、中间、结尾各 64 KB 加大小）和文件书签；媒体属性
  `MediaInfo` 由媒体线探测后填，内核不碰媒体框架。两样合成 `ImportAsset` 交给 `perform`。素材片段引用的素材
  必须先登记，出点不能超过素材时长，否则命令不合法（`Document.validateSource`）；文字片段 `asset` 为空串、
  带 `title`。按页读素材用 `doc.assetIDs(after:limit:)`：按 id 升序，二分找起点，不扫素材表。
- 作品库（`Kernel/Library.swift`）：`Library.open(目录)`（产品默认 `Library.defaultDirectory`，即
  `~/Library/Application Support/剪辑Agent/`）；`list()` 一次查询、最近打开在前；`create`、`rename`、
  `setCover`（封面图由界面写，内核只存路径）、`delete`（只做标记，文件不动）、`restore`、
  `open(id) -> Engine`。同一个作品同一时间只开一个 `Engine`，由调用方保证。
- 工程包（`Kernel/ProjectPackage.swift`）：`engine.exportProject(to: 路径)` 导出成一个单文件 SQLite（整本日志和 meta，
  草稿和请求键清空；不带 -wal、快照、素材本体），只在开头占一下引擎队列，复制在后台，前台照常剪；回执里的
  `lastSeq` 是开始那一刻的，`assets` 是那一刻的素材登记。日志含素材原路径。`library.createProject(fromExport:
  name:relink:)` 从这样的文件新建作品：在 package-import/ 下的副本上核对（完整性、格式、两种重放一致），按 relink
  换素材，设撤销底线「从包新建「名字」」，改名进 projects/。不收的抛 invalid 或 corrupt，消息带文件名，作品库不变。
- 前台占用（`Kernel/ForegroundActivity.swift`）：预览播放、拖动时间线、导出时界面
  `engine.foreground.begin("预览播放")` 拿一个令牌，停下时 `release()`（放几次只减一次，忘了放、令牌释放时自动放）。
  `count` 是当前值，`await idle()` 等回到 0（放掉最后一个时唤醒，不轮询）。进程里只有一处（`.shared`），渲染缓存、
  Agent 都订阅它。开着自动采用时，前台占着期间提交的建议先排队（`autoAdoptQueue`），空下来按提交顺序逐条采用，
  各是一步撤销；一轮只采用一条，用户的命令照常插在中间。用户自己点的采用不排队。队列只在内存里，强杀后那几条
  留在审阅条上待审。
- 草稿（`Kernel/Drafts.swift`）：一份最多 `StoreOptions.draftMaxSteps`（500）步，到了上限 `performInDraft` 抛
  `KernelError.draftFull(steps:)`（说法「这份草稿已经 N 步，先交上去再开新的」），草稿不变。按类型认，别按字认。
  一次放好几步用 `performInDraft(_:actor:basis:)`（`Kernel/DraftSteps.swift`）：`basis` 是读到的那份文档的标记
  （`DraftView.basis`、`engine.projectBasis`，都带作品），对不上回 nil；全放进去或者草稿不变，一刀一步撤销。
- 请求键（`Kernel/Requests.swift`）：`perform`、`undo`、`redo`、`performInDraft`、`undoInDraft`、`redoInDraft`、
  `propose`、`discardDraft` 都可以带 `requestKey:`（默认 nil）。同一个执行者带同一个键再来，不再执行，原样回上次的
  回执，`duplicate` 为 true；草稿的回执和 `ProposeReceipt` 还带 `draftStatus`（草稿现在的状态，后来丢了就是
  discarded）。键和那一步同一个事务落盘，断线重连、崩溃后重发都认得出；同一个键换了命令或参数抛 `.invalid`。
  外接 Agent 用工具参数 `request_key`，应用内助手用 tool_use id。
- 变更流（`Kernel/ChangeFeed.swift`）：`for await change in engine.changes()`，主线每提交一条日志（命令、撤销、重做、
  采用，包括排队后的自动采用）来一个 `EngineChange`：序号 `first...seq`、命令名、执行者、改动的时间段 `range`
  （从差异算，平移过的到 `Ticks.max`，只动素材为空区间，nil 当整条；再并上改前、改后牵动的转场窗口，只在
  `Document.changeRange(after:)` 一处算），和这两段窗口本身 `windows`（`TransitionReach`，每次提交算一次）。
  草稿里的改动不发。可以多个订阅者；订阅者慢时只留最新一条，中间的并进去（时间段取并集，`windows` 为 nil），
  内存不涨；流退出时自动注销。界面用 `range` 刷新；渲染缓存按日志差异标脏、平移只挪不重算，再并上 `windows`
  （改前那段跟着平移换算），收到并过的变更时那几步按 `range` 失效（`SegmentPlan.update(_: [Commit], in:)`）。
  草稿的事件另走 `engine.draftChanges()`：开了、提交成建议、采用、丢弃、过期、rebase，草稿状态落盘以后各发一条 `DraftChange`（草稿 id、事件、新状态、执行者、那一刻主线的序号），不带文档；慢了同一个草稿
  只留最新的，最多 64 条，再多标上 `missed`、重读 `liveDrafts()`。审阅条、Agent 的组队和记忆账本用它，不用去拉。
- `Engine.rebuild(path, mode:, useSnapshot:)` 只读地重建文档，测试和诊断用。
- 量前台追加耗时：`native/Tests/Kernel/bench-append.sh [条数] [快照间隔] [片段数]`（自己编优化版、拿 perf 锁，
  默认 10000、500、1000）。验证三的测量见 `Spikes/V3-journal/RESULT.md`。

## 口播转写（Workers）

`Workers` 只依赖 Foundation 和 Kernel。把原片 URL 和已存在的作品目录 URL 交给
`Transcriber.transcribe(_:in:progress:)`。进度回调在后台队列报告已经处理的素材时间（flick），
结果带逐词文字、起点、终点、置信度和可靠性。可靠性逐词判（`Word.trusted`）：词所在的 Whisper 段被工作器判为
对齐不可靠、和前一个词重叠、或紧挨着一段没有词时点的话，这个词就不可靠；Agent 只给它的文字，不按词删。句子只管
展示和分组：句末标点断，词间空档到 0.3 秒断，满 40 个词也断（口播常常没有标点）。另存两种素材时间的区间：
`uncovered`（VAD 判为说话、没被词盖住的地方，刀不能切进去）和 `silences`（按原片音量量的停顿，删词的刀口落在
这里面）。整份的 `timingTrusted` 只留着诊断，不决定能不能删。

```swift
let worker = Transcriber(configuration: .init(
    python: localPythonURL, models: localModelsURL,
    workerDirectory: transcribeScriptsURL, ffmpeg: localFFmpegURL
))
let result = try await worker.transcribe(originalURL, in: workDirectoryURL) { sourceTicks in
    // 将素材进度交给调用方。
}
let transcript = result.transcript
```

- `Transcriber.cachedTranscript(for:in:)` 直接读文字稿。分析结果在作品目录下
  `transcripts/<素材指纹>.json`，格式版本 3（旧版本的当没有，重新转）。认缓存只看指纹（和内核登记素材一样按
  固定大小抽样，含文件大小），不比修改时间：同一内容拷到别处、挪了位置不用重转。转写途中原片变了（大小、修改
  时间、指纹任一变化）不落盘。暂存文件刷盘后原子改名，作品目录刷盘后才回执。转写只读原片。
- 缓存缺失时才启动一条 Python 工作进程。经 stdin 发送一个 JSON 请求，stdout 按行回报素材进度、词和完成状态。
  沿用 60 秒主窗口和每侧最多 1 秒的上下文，按词时间中点分配到主窗口。取消会终止整个进程组，等工作进程回收后返回。
  静音按 10 毫秒一帧的能量量：比这一窗说话的音量（帧能量的 95 分位）低 25 dB 以上、或低于 -60 dBFS，连续 120 毫秒
  以上（`run.py` 的 `SILENCE_*`）。先在整窗上量长短再截到主窗口，跨窗口的两半在 Swift 这边接起来。
- 配置指向旧环境的 `.analysis-venv/bin/python3`、已安装的模型目录、本机的 FFmpeg，以及本仓库的
  `native/Workers/Transcribe/`。用同一 Python 执行 `worker.py --models <路径> --diagnose --verify --compute`
  可核对锁定修订、`installed.json` 记录的 SHA-256 及 Metal。FFmpeg 以只读方式解码本地原片的第一条音轨。
  Python 和模型由本机提供。
- 构建用 `native/scripts/build.sh Workers`。离线快测用 `native/scripts/test-workers.sh`。
  已安装真模型时，由非作者在有 Metal 权限的本机终端运行
  `native/Tests/Workers/Acceptance/run.sh <python3> <模型目录> <ffmpeg> [中文语音]`。
  脚本用 `say` 合成素材，独占性能锁测量，并保留对齐、原文、字错率、耗时、峰值内存和原片 SHA-256 证据。
- 应用里由 `App/Core/TranscriptionService.swift` 调（Agent 的 `transcribe`、`read_transcript` 经它）：按需转，
  一次一条，换作品取消。转写环境不进安装包，在作品库目录里放 `transcription.json` 指过去，例如本机：

  ```json
  {"python": "/Volumes/硬盘/剪辑agent/.local-ci/transcribe.noindex/venv/bin/python",
   "models": "/Volumes/硬盘/剪辑agent/.local-ci/transcribe.noindex/models",
   "ffmpeg": "<本机 ffmpeg 的绝对路径>", "worker": "<仓库>/native/Workers/Transcribe"}
  ```

  更新转写环境时请一起更新整个 `worker` 文件夹，包括 `offline.py`。权重只从配置中的 `models` 读取。
  缺少 `transcription.json` 时 `transcribe` 会报告未配置。所以口播转写只能说「本机跑过了」，不能说「在安装包里能用」。
- 按词删是 Agent 的 `delete_words`（翻译器在 `Agent/WordCuts.swift`）：刀口落在静音里、对齐画布帧格（Whisper 的
  词边界偏早，落在词边界上会切进字），找不到静音就拒绝这一段；往草稿里发现有的 `ripple_delete`，内核不加命令。**已知限制：刀默认作用于全部轨道，配乐会在刀口处被
  一起切断**（别的轨道上的声音也一样），以后单做。

`worker.py`、`models.lock.json`、`requirements.lock`、`resolved-requirements.lock`、`python-LICENSE.txt`、
`python-runtime-source.json`、`test_model_manifest.py` 复制自提交
`31480f0894da7cf835a48b3bccf2945fe99aeac1` 的
`outputs/project-os-harness-integration-workbench/implementation/iteration-local-analysis-20260920/product/local-analysis/`。
`worker.py` 在 S11 把每段的可靠性判定（`_trusted`）抄到这段的每个词上再删掉内部字段，好让一段坏了
不连累同一窗口里别的段。`run.py` 是按需进程的入口，启动时安装 `offline.py` 的连接守卫，再调用本地识别代码。
