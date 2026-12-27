# App

界面线（Claude 执行）：窗口、时间线、预览、各面板、审阅条、记录面板、中文用语；见推进计划第 2 节。
用语、流程、状态照 `docs/current/方案-20261115/10-交互与UI设计规范.md` 和 `11-组件规范.md`，组件用 AppKit 做。

## 现在有什么（U-1 到 U-3）

- 一个主窗口，首页和编辑器在同一个窗口里切换（编辑器左上角「返回」）。首页的作品列表是 AppKit 表格
  （V1：比 SwiftUI 列表冷启动快约 50 毫秒），只建看得见的行。新建作品 → 输入名字 → 直接进编辑器。
  右键菜单和「文件」菜单：打开、改名、移到最近删除（横幅里能撤销）。
- 作品库是内核的 `Library`（`Library.defaultDirectory`，即 `~/Library/Application Support/剪辑Agent/`）；
  `EDITING_AGENT_LIBRARY_DIR` 可改，测试和计时一律用外盘临时目录。删除只做标记，没有清除。
- 打开作品用 `library.open(id)` 拿到它的 `Engine`；回首页或退出时 `close`：先等编辑页的命令链做完，再关引擎
  （退出等它关完）。
- 编辑器：顶栏、左栏「素材」、预览、属性栏、时间线。素材清单从 `engine.document().assets` 读；导入一个文件
  一条 `ImportAsset` 命令（`Core/MediaFiles.swift` 的 `MediaImport`）。「记录」按钮是占位，标着「下一单做」。
- 导出（`UI/ExportControl.swift`）：顶栏「导出」弹存储面板，默认「影片/剪辑Agent/<作品名>-<时间>.mp4」，原画质
  （能纯剪切就纯剪切）。在后台导，顶栏显示进度，按钮变「取消导出」；导完横幅给「在访达中显示」。选到素材文件、
  对已有的文件点了「替换」，都由媒体线的 `Exporter` 开工前拒绝（第 2 条，界面和 Agent 只在那一处拦），报错用它的
  说明文字。导出期间拿前台令牌「导出」。离开编辑页时取消；退出时取消并等它收拾完再退。
- 刷新只有一条路（`Core/DocumentFollower.swift`）：订阅内核的变更流 `Engine.changes()`，主线每提交一次（界面的
  命令、撤销重做、导入，Agent 的建议并进来，包括拿着前台令牌时排队、松手后才并进来的）就重组预览、重切时间线
  （属性栏跟着切片走）、更新撤销重做；素材表变了（加了、删了、换了文件）才重读素材栏。慢了内核会并成一次，只追最新。
- 时间线（`UI/TimelinePane.swift` 工具条和取切片，`UI/TimelineView.swift` 画和手势，几何在 `Core/Timeline*.swift`）：
  - 只发意图（`Core/TimelineIntent.swift`），排进编辑页的命令链（`Core/EditQueue.swift`），轮到时按当前文档定位
    成已登记的命令（split_clip、move_clip、trim_clip、ripple_delete、delete_clip、add_text，属性栏改字是
    edit_text），以 user 身份一条接一条交给引擎。意图只带片段 id 和相对量，前面的命令挪过时间线也落在对的片段
    上；片段不在了就丢掉这一条并提示。加文字放在哪条文字轨也是轮到时按文档二分查。拖动和裁切过程中只画预览，
    松手发一条，一个手势一步撤销；Esc 取消。拖动中到的新切片松手再换上。
  - 两段挨着时，指针落在哪段里就用哪段的裁切把手。轨道多了竖着滚（滚轮），⇧ 或触控板横划平移时间，⌘/⌥ 缩放。
  - 前台占用（内核的 `ForegroundActivity.shared`）：时间线按下到松手、预览播放期间各拿一个令牌（开着自动采用
    时 Agent 的建议排队）。松手发了命令的，等命令做完、换上新切片再放，你这一步先进日志。
  - 不长期拿文档（#138）：文档变了、视图滚出切片左右各一屏的余量、或缩放变了，在后台任务里取一次文档，按时间
    二分切出要的那段，随即放掉。画、点、吸附都只用切片；一列像素里落了好几个片段时合成一块画，耗时由视图
    宽度决定，不随片段数涨（快测里 1 万片段量两种缩放）。
  - 键盘：⌫ 删除，⇧⌫ 波纹删除，S 在播放头处分割，A 选择、B 剃刀，←→ 换选中，空格播放暂停，⇧Z 适合窗口；
    按住 ⌘ 拖动临时不吸附。点刻度尺定位播放头，预览跟着定位；播放中播放头跟着走。
- 素材栏双击一行（或右键「加到时间线末尾」）：素材整段接到第一条视频轨末尾（insert_clip）。右键「叠在画面上（播放头处）」：
  从播放头起放到第一条视频轨之上、那段时间空着的视频轨，没有就在最上面新开一条；没有画面的素材不能选。
- 属性栏（`UI/PropertiesPanel.swift`）：选中片段显示素材名、入点、出点、时长、位置；标题片段的文字能改（回车
  发 edit_text）。没选中显示作品的时长和片段数。
- 撤销、重做（顶栏和 ⌘Z、⌘⇧Z）：`engine.undo/redo(actor: "user")`，排在还没做完的命令后面；没有可撤销的就灰掉，
  提示写栈顶的动作名（`Engine.undoTop.action`，「撤销：分割片段 ⌘Z」）。
- 预览（`UI/PreviewPane.swift`）：媒体线的 `PreviewController.player` 挂在 AVPlayerLayer 上，只在打开作品时建，
  首页冷启动不碰。打开时先贴上次的封面帧，合成出画再换成播放器的画面；文档变了（界面导入、Agent 的命令）
  重新组装，同一时刻只组装一份，只追最新。文档副本只在组装那一下用（#138 的写时复制边界）。只有时间线真的
  变了（`EngineChange.range` 不空，或算不出）才重组，登记素材、开关设置不重组。标题是合成里的一层（媒体线的
  合成器，#203），预览不另叠图层。
- 封面帧（`Core/CoverFrame.swift`）：回首页、从编辑页直接退出时，按文档直接取播放头那一帧（媒体线的
  `FrameGrabber`），不看预览这时有没有画面；最多等 5 秒，没取到旧封面留着。取到了在作品库的门上整份写进
  `projectDirectory(id)/cover.jpg`，再 `library.setCover`。同一个作品按请求先后写；退出等还没写完的（不经
  主队列，见 `FileGate.value`）。首页每行先贴封面缩略图，看得见的行才在门上读图。
- 外接 Agent（`UI/AgentService.swift`、`Core/AgentLink.swift`）：主窗口排上后，主线程下一圈才在作品库目录里开 MCP 套接字
  `<作品库>/agent.sock`，退出时关（连接断开、套接字删掉）。endpoint 是转发器 `WorkEndpoint`，每样一行转给当前
  打开的作品的 `Engine`：Agent 的命令和导入进它自己的草稿，`propose` 后由用户采用（或工程开着自动采用）才
  并进工程。没打开作品时命令类工具回「先在剪辑 Agent 里打开一个作品」，读的工具给空工程（seq 0）。换作品
  只换目标，在途的调用拿着开始时那个 Engine 做完。建议并进工程后编辑器跟着变更流刷新。审阅条（界面上采用）是
  第二阶段的事。
  - `read_frame`：`FrameGrabber` 按工具层给的文档取一帧（默认是 Agent 的草稿，`source: project` 时是工程）。
  - `import_media`：只出计划（`AssetImporter.plan`）：身份在素材的门上读、拼 `ImportAsset`（草稿里登记过的
    文件复用），再加一条 `InsertClip` 放到工具层算好的轨道和位置；由工具层放进 Agent 的草稿。
  - `export_video`：`Exporter` 写完才返回；不给 path 写 `~/Movies/剪辑Agent/<作品名>-<时间>.mp4`。
    结果里 duration 是成片时长，elapsed 是导出用时（都是秒）。
  - `transcribe`、`read_transcript`：`Core/TranscriptionService.swift`。按需转写，一条队，一次一个 Workers 的
    转写进程，换作品（`AgentService.attach`）时取消、清队。文字稿在作品目录 `transcripts/<指纹>.json`，不进日志；
    读之前用 `AssetCheck` 在素材的门上核对原片，最近 8 份留在内存里。转写环境不进安装包：作品库目录里放
    `transcription.json`，写 python、models、ffmpeg、worker 四个绝对路径（见 `native/README.md`「口播转写」）。
- 关窗不退出，点程序坞图标把窗口叫回来。退出（含 SIGTERM）先停 Agent 服务，在编辑页的存封面帧，再关作品。

| 目录 | 是什么 |
|---|---|
| `main.swift` | 入口：先在后台读作品列表，再起 NSApplication |
| `Core/` | 只依赖 Foundation、内核、Agent 接口和 Workers：文件门、素材核对和导入、Agent 转发器和导入、转写服务、时间线几何和意图、作品行和起名、界面文字表。快测编的就是这些 |
| `UI/` | AppKit 和媒体：主窗口（`AppDelegate`）、菜单、首页、编辑器、素材栏、预览、属性栏、时间线、横幅、Agent 服务、测试钩子（`TestHooks`）、计时探针 |

## 外接盘的系统授权提示

应用经系统启动服务拉起（双击、程序坞、`open`）后第一次读外接盘上的文件，系统会弹「想访问可移除宗卷上的
文件」；没人答复之前，那次 `open()` 一直不返回（V1 实测）。做法：

1. **主线程从不碰用户文件。** 作品库的读写、打开作品，核对素材、读原片身份，都排到 `Core/FileGate.swift` 的
   串行队列（GCD）上，结果回到主线程。作品库和素材各一条门：素材卡在外接盘上时，首页、新建作品照常能用。
   也不在 Swift 并发线程池里同步等：读原片身份（内核 `FileIdentity.read`，同步）放在门上，媒体探测是
   异步的，命令交给 `Engine`（actor，自己的队列）。所以没用媒体线的 `importAsset(id:path:)`，它在异步函数里
   同步读身份，卡住时占着线程池的线程。
2. **启动不等作品库。** `main.swift` 一开始就在门上读列表，和窗口初始化并行；窗口先出来，列表到了再填。
3. **等太久就说清楚。** 超过 1 秒没回来，区域顶部出横幅（11 S11）：正在等待读取磁盘、作品没有受影响、
   系统弹了提示就点「允许」，带「打开隐私设置」按钮。回来以后横幅自动收起。卡住的系统调用没法取消，界面不假装能取消。
4. **只碰用户选中的文件。** 导入走系统打开面板；内核只读开头、中间、结尾三小段做指纹，加文件书签，不复制
   （不变量第 1、2 条）。打开作品时核对原路径，不在再解析书签，文件挪了也能找回。
5. 包里写了 `NSRemovableVolumesUsageDescription`，系统提示里会说明为什么要访问。


## 构建、打包、测试

```bash
native/scripts/package.sh                 # 编应用和小桥、拼「剪辑Agent.app」（带 Skill）、临时签名、打 zip、报大小
native/scripts/package.sh --out <外盘目录>  # 默认放外盘归档目录 native-packages/<北京日期>-<提交>/
native/scripts/smoke-agent.sh             # 外接 Agent 冒烟：打包，拉起应用，经小桥剪一刀、导出、加标题看预览、
                                          # 回首页和直接退出各存封面帧；驱动在 Tests/App/Smoke/；沙箱外跑
native/scripts/test-app.sh                # 快测：Core 的单元测试（链内核、Agent 和 Workers），沙箱外跑
native/Tests/App/Launch/measure.sh        # 冷启动、`open`、驻留叫回、重开切第一刀计时；拿性能锁和屏幕锁，沙箱外跑
```

包里：`Contents/MacOS/EditingAgent`（应用）、`Contents/MacOS/editing-agent-bridge`（外接 Agent 的小桥，
接入见 `native/Agent/README.md`）、`Contents/Resources/Skill/SKILL.md`（给外接 Agent 的说明）。

只给测试和计时用的环境变量（界面上没有入口）：

| 变量 | 作用 |
|---|---|
| `EDITING_AGENT_LIBRARY_DIR` | 作品库目录（Agent 套接字跟着放进去，路径不超过 103 字节）；测试一律指到外盘临时目录 |
| `EDITING_AGENT_OPEN_WORK=<名字>` | 列表读出来后打开这个名字的作品，没有就新建。给了它就是测试模式：SIGUSR1 回首页；SIGUSR2 把素材栏第一个素材接到时间线末尾，用模拟的鼠标事件在时间线上剃刀剪一刀、拖开右半段，再点选标题在属性栏改字，做完报「界面剪拖完成 <剪的> <拖的> <改字的>」（失败报「界面剪拖失败 <原因>」）；往标准错误报「窗口排上 <窗口号>」「首帧上屏」「窗口可见」「Agent 服务已开」「预览出画 <第几次> 窗口 <窗口号> 区域 <x>,<y>,<宽>,<高>」（预览区在 `screencapture -l` 窗口截图里的像素位置）和「首页已贴封面 <id>」 |
| `EDITING_AGENT_TEST_AUTO_ADOPT=1` | 给上面自动打开的作品以 user 身份开「自动采用」（冒烟没人点采用） |
| `EDITING_AGENT_TEST_SPOKEN_STEP=<文件>` | 和 `EDITING_AGENT_TEST_SPOKEN_EXPORT` 一起给：每来一次 SIGUSR2，照文件里写的（两行：动作、参数）替人走一步口播助手或方法库，见 `UI/TestHooks+Unattended.swift` |
| `EDITING_AGENT_PROBE…` | 计时探针，见 `UI/LaunchProbe.swift` |

应用用到 `Kernel`、`Media`、`Agent` 哪个模块（`import`），`package.sh` 就调 `build.sh` 编哪个再链接。
计时探针（`UI/LaunchProbe.swift`）只在 `EDITING_AGENT_PROBE` 有值时工作，结果经分布式通知发给测量工具。
