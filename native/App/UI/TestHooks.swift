// 只给测试和冒烟用的钩子，全靠环境变量打开，界面上没有入口（计时探针另见 LaunchProbe.swift）：
// - EDITING_AGENT_OPEN_WORK=<名字>：作品列表读出来后打开这个名字的作品，没有就新建。给了它就是测试模式：
//   SIGUSR1 回首页（收到 SIGUSR1、SIGTERM 时先让预览开始重组，重组还在飞就回首页、退出）；SIGUSR2 把素材栏
//   第一个素材接到时间线末尾，用模拟的事件剪一刀、拖一段、改标题的字、拖边缘裁切、波纹删除；往标准错误报几行（窗口
//   排上、首帧上屏、窗口可见、Agent 服务已开、预览出画、首页贴上封面、界面剪拖完成），冒烟脚本据此核对，没过
//   时留在现场看卡在哪一步。
// - EDITING_AGENT_TEST_AUTO_ADOPT=1：给上面自动打开的那个作品以 user 身份开「自动采用」（冒烟没人点采用）。
// - EDITING_AGENT_TEST_EXPORT=<文件路径>：SIGUSR2 那一套做完后，用编辑页的导出（不弹存储面板）导到这个路径，
//   再导一次到同一个路径（等于在面板里点了「替换」），应当被拒绝、原文件不动。冒烟给的是外盘临时目录里的路径，
//   不写进真的「影片」文件夹。
// - 导出之后接着审阅条：以 user 身份关掉自动采用，等冒烟以 Agent 身份提两份建议，审阅条出来后采用第一份、
//   丢掉第二份（见 `driveReview`）。
import Agent
import AppKit
import Kernel

@MainActor
final class TestHooks {
    /// 测试模式（给了 `EDITING_AGENT_OPEN_WORK`）。
    let enabled: Bool
    private var openWork: String?
    private let autoAdopt: Bool
    /// 界面导出写到哪儿（只在测试模式下有）。
    private let exportURL: URL?
    private let spokenExport: String?
    private let methodBody: String?
    private let styleMedia: String?
    private let fcpxmlMedia: String?
    func fcpxmlDestination(named filename: String) -> URL? {
        fcpxmlMedia.map {
            URL(fileURLWithPath: $0).deletingLastPathComponent().appendingPathComponent("out", isDirectory: true)
                .appendingPathComponent(filename)
        }
    }
    private var styleStage = 0
    private let comparisonMedia: String?
    var comparisonStage = 0
    /// 自动打开的作品 id（开自动采用只对它）。
    private var autoOpenedID: String?
    private var listening = false
    private var wiredWork: String?
    private var startupFailed = false
    private(set) var previewsShown = 0
    private var reportedVisible = false
    /// 回首页以后首页贴上过封面（没贴上就在 `homeShown` 的诊断里报）。
    private var coverShown = false

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        openWork = environment["EDITING_AGENT_OPEN_WORK"].flatMap { $0.isEmpty ? nil : $0 }
        enabled = openWork != nil
        autoAdopt = environment["EDITING_AGENT_TEST_AUTO_ADOPT"] == "1"
        exportURL = enabled ? environment["EDITING_AGENT_TEST_EXPORT"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil } : nil
        spokenExport = enabled ? environment["EDITING_AGENT_TEST_SPOKEN_EXPORT"].flatMap { $0.hasPrefix("/") ? $0 : nil } : nil
        styleMedia = enabled ? environment["EDITING_AGENT_TEST_STYLE_CARD"] : nil
        fcpxmlMedia = enabled ? environment["EDITING_AGENT_TEST_FCPXML"] : nil
        comparisonMedia = enabled ? environment["EDITING_AGENT_TEST_THREE_VERSIONS"] : nil
        methodBody = spokenExport != nil ? environment["EDITING_AGENT_TEST_METHOD_BODY"] : nil
    }

    /// 包冒烟只在测试模式下注入模型、内存钥匙串和独立偏好域。
    func spokenAssistant(ask: @escaping PreferenceConsent.Ask) -> AssistantService? {
        guard spokenExport != nil || styleMedia != nil || comparisonMedia != nil || fcpxmlMedia != nil else { return nil }
        guard let defaults = UserDefaults(suiteName: "com.editing-agent.smoke.\(UUID())") else {
            preconditionFailure("不能创建冒烟偏好域")
        }
        let log: @Sendable (String) -> Void = { FileHandle.standardError.write(Data("助手冒烟：\($0)\n".utf8)) }
        let model: any ModelClient = comparisonMedia != nil ? ThreeVersionsSmokeModel()
            : SpokenSmokeModel(path: spokenExport ?? "", methodBody: methodBody, report: log)
        return AssistantService(preferences: AssistantPreferences(defaults), keys: MemoryKeyStore(),
                                ask: ask, model: model, log: log)
    }

    /// 给冒烟截图定位实际通过界面打开的方法库窗口。
    func methodLibraryShown(_ window: NSWindow) {
        guard methodBody != nil else { return }
        report("方法库窗口 \(window.windowNumber)")
    }

    /// 测试模式下往标准错误报一行（冒烟读应用的日志）。
    func report(_ line: String) {
        guard enabled else { return }
        FileHandle.standardError.write(Data("剪辑Agent：\(line)\n".utf8))
    }

    func startupFailure(_ reason: @autoclosure () -> String) {
        guard enabled, !startupFailed else { return }
        startupFailed = true
        report("作品就绪失败 \(reason().replacingOccurrences(of: "\n", with: " "))")
    }

    func agentListening() {
        guard enabled else { return }
        report("Agent 服务已开")
        listening = true
        reportReadyWork()
    }

    func editorWired(_ id: String, editor: EditorViewController?, agent: AgentService) {
        guard enabled, id == autoOpenedID, !startupFailed else { return }
        guard let editor, editor.work.id == id, let target = try? agent.endpoint.current(),
              target.id == id, target.engine === editor.engine, agent.assistant.session != nil else {
            return startupFailure("编辑器与 Agent 尚未接到作品 \(id)")
        }
        report("作品已接线 \(id)")
        wiredWork = id
        reportReadyWork()
    }

    private func reportReadyWork() {
        guard listening, !startupFailed, let id = wiredWork else { return }
        wiredWork = nil
        report("作品就绪 \(id)")
    }

    func editorClosing(_ id: String) {
        guard enabled, wiredWork == id else { return }
        startupFailure("作品 \(id) 在就绪前关闭")
    }

    /// 首页贴上了一张封面：报一行（冒烟等它）。
    func coverShownOnHome(_ id: String) {
        coverShown = true
        report("首页已贴封面 \(id)")
    }

    /// 测试模式下回了首页：窗口排到最前、排一次版、显示一次，首页照产品原来那条路走（表格要那一行、读封面、
    /// 报已贴）。窗口被别的窗口盖住时表格不显示、不要行，冒烟就等不到。10 秒还没贴上，报一行首页诊断（窗口
    /// 被盖住没有、是不是 key、表格可见的行），冒烟没等到时带上它。
    func homeShown(_ window: NSWindow, _ home: HomeViewController) {
        guard enabled else { return }
        coverShown = false
        window.orderFrontRegardless()
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self, weak window, weak home] in
            guard let self, !self.coverShown, let window, let home else { return }
            let visible = window.occlusionState.contains(.visible)
            self.report("首页诊断 窗口\(visible ? "没被盖住" : "被盖住了") key \(window.isKeyWindow) "
                        + "应用在前台 \(NSApp.isActive) " + home.tableDiagnosis)
        }
    }

    /// 主窗口排上了：报一行，第一帧上屏再报一行。
    func windowOrdered(_ window: NSWindow) {
        guard enabled, let view = window.contentView else { return }
        report("窗口排上 \(window.windowNumber)")
        afterNextPresent(view) { [weak self] in self?.report("首帧上屏") }
    }

    /// 窗口第一次可见（没被挡住、在当前桌面上）。
    func windowVisible() {
        guard enabled, !reportedVisible else { return }
        reportedVisible = true
        report("窗口可见")
    }

    /// 预览出了画面：报第几次，和预览区在窗口截图（`screencapture -l <窗口号>`）里的像素位置（左上角原点）。
    func previewShown(_ view: NSView) {
        guard enabled, let window = view.window else { return }
        previewsShown += 1
        let r = view.convert(view.bounds, to: nil)
        let s = window.backingScaleFactor, h = window.frame.height
        let px = [r.minX, h - r.maxY, r.width, r.height].map { Int(($0 * s).rounded()) }
        report("预览出画 \(previewsShown) 窗口 \(window.windowNumber) 区域 \(px.map(String.init).joined(separator: ","))")
    }

    /// 作品列表读出来以后调：要自动打开的作品在列表里就打开，没有就新建再打开。只做一次。
    func openRequestedWork(_ model: AppModel, open: @escaping @MainActor (WorkRow) -> Void,
                           failed: @escaping @MainActor (String) -> Void) {
        guard let name = openWork else { return }
        if case .failed(let error) = model.listState { return startupFailure("读取作品列表：\(error)") }
        guard case .loaded = model.listState else { return }
        openWork = nil
        if let w = model.works.first(where: { $0.name == name }) {
            autoOpenedID = w.id
            open(w)
            return
        }
        model.create(name: name) { [weak self] result in
            switch result {
            case .success(let w):
                self?.autoOpenedID = w.id
                open(w)
            case .failure(let e):
                self?.startupFailure("新建作品：\(e)")
                failed(UIText.createFailed("\(e)"))
            }
        }
    }

    /// SIGUSR2：在编辑页走一遍用户的操作：素材栏第一个素材接到时间线末尾（等于双击那一行，insert_clip）；
    /// 时间线上用模拟的鼠标事件，剃刀点在第一条视频轨最后一个片段（刚接上的）的中间（split_clip），再用选择
    /// 工具把切出的右半段往右拖 60 点（move_clip）；再点选第一个文字片段，
    /// 在属性栏的文字框里改成 `editedText` 回车（edit_text），X 填 `editedX` 回车（set_transform）；最后点选
    /// 拖开的右半段，把不透明度从 90% 拖到 50% 松手（拖的过程中只变数字，松手一条 set_transform），蒙版选椭圆
    /// （set_mask），模糊强度填 20（set_blur），在刻度尺上把播放头点到它中间、点不透明度的 ◆（set_keyframe）。
    /// 拖右半段的入点把手（trim_clip），再选中左半段按 ⇧⌫（ripple_delete）。每步等命令
    /// 做完、时间线换上新切片。做完报「界面剪拖完成 <切的片段> <拖的片段> <改字的片段>」，做不了报
    /// 「界面剪拖失败 <原因>」。
    func driveTimeline(_ editor: EditorViewController?) {
        guard enabled else { return }
        guard let editor, let window = editor.view.window else { return report("界面剪拖失败 不在编辑页") }
        if let fcpxmlMedia {
            Task { await driveFCPXML(editor, window: window, media: URL(fileURLWithPath: fcpxmlMedia)) }
            return
        }
        if let comparisonMedia {
            Task { await driveThreeVersions(editor, window: window, media: comparisonMedia) }
            return
        }
        if let styleMedia {
            Task { await driveStyleCard(editor, window: window, media: styleMedia) }
            return
        }
        if spokenExport != nil, let spokenStep { Task { await driveSpoken(editor, window: window, step: spokenStep) }; return }
        Task { @MainActor in
            let pane = editor.timeline, canvas = pane.canvas
            await editor.settled()
            editor.mediaPanel.appendItem(at: 0)
            await editor.settled()
            guard let (cut, at) = canvas.visibleClip(.video, last: true) else {
                return report("界面剪拖失败 时间线上看不到视频片段")
            }
            pane.pickRazor(nil)
            send(.leftMouseDown, canvas, at)
            send(.leftMouseUp, canvas, at)
            await editor.settled()
            guard let (moved, from) = canvas.visibleClip(.video, last: true), moved != cut else {
                return report("界面剪拖失败 剪完没多出右半段")
            }
            pane.pickSelect(nil)
            send(.leftMouseDown, canvas, from)
            for dx in [2.0, 10, 30, 60] { send(.leftMouseDragged, canvas, CGPoint(x: from.x + dx, y: from.y)) }
            send(.leftMouseUp, canvas, CGPoint(x: from.x + 60, y: from.y))
            await editor.settled()
            guard let (title, spot) = canvas.visibleClip(.text, last: false) else {
                return report("界面剪拖失败 时间线上看不到文字片段")
            }
            send(.leftMouseDown, canvas, spot)
            send(.leftMouseUp, canvas, spot)
            guard editor.properties.enterText(Self.editedText) else { return report("界面剪拖失败 属性栏没有文字框") }
            await editor.settled()
            let effects = editor.properties.effects
            guard let x = effects.rows[.x], let opacity = effects.rows[.opacity] else {
                return report("界面剪拖失败 属性栏没有画面的控件")
            }
            x.enter(Self.editedX)
            await editor.settled()
            guard let (again, back) = canvas.visibleClip(.video, last: true), again == moved else {
                return report("界面剪拖失败 看不到拖开的右半段")
            }
            send(.leftMouseDown, canvas, back)
            send(.leftMouseUp, canvas, back)
            guard !opacity.isHidden, effects.window != nil else { return report("界面剪拖失败 选中视频后没有不透明度") }
            let midway = opacity.drag(through: [900, 800, 700, 600, 500])
            guard midway == "70" else { return report("界面剪拖失败 拖到一半数字框是「\(midway)」，应为 70") }
            await editor.settled()
            let shapes = effects.shapes
            guard !shapes.isHidden else { return report("界面剪拖失败 选中视频后没有蒙版、模糊") }
            shapes.mask.pick(.ellipse)
            await editor.settled()
            shapes.blurAmount.enter("20")
            await editor.settled()
            guard let (_, mid) = canvas.visibleClip(.video, last: true) else {
                return report("界面剪拖失败 看不到拖开的右半段")
            }
            let ruler = CGPoint(x: mid.x, y: TimelineMetrics.ruler / 2)
            send(.leftMouseDown, canvas, ruler)
            send(.leftMouseUp, canvas, ruler)
            guard opacity.clickDiamond() else { return report("界面剪拖失败 播放头点到右半段上，◆ 还是灰的") }
            await editor.settled()
            opacity.scrollToVisible(opacity.bounds) // 截图时看得见
            guard let window = canvas.window,
                  let row = canvas.slice.tracks.first(where: { $0.kind == .video }),
                  let right = row.clips.first(where: { $0.clip.id == moved })?.clip,
                  let left = row.clips.first(where: { $0.clip.id == cut })?.clip else {
                return report("界面剪拖失败 看不到要裁切和波纹删除的片段")
            }
            let edge = CGPoint(x: TimelineMetrics.header + canvas.scale.x(right.start) + 1, y: mid.y)
            let trimmed = CGPoint(x: edge.x + canvas.scale.pointsPerSecond / 2, y: edge.y)
            let leftCenter = CGPoint(x: TimelineMetrics.header + canvas.scale.x(left.start + left.duration / 2), y: mid.y)
            guard canvas.bounds.contains(edge), canvas.bounds.contains(trimmed), canvas.bounds.contains(leftCenter) else {
                return report("界面剪拖失败 裁切或波纹删除的操作点不在时间线内")
            }
            send(.leftMouseDown, canvas, edge)
            send(.leftMouseDragged, canvas, trimmed)
            send(.leftMouseUp, canvas, trimmed)
            await editor.settled()
            send(.leftMouseDown, canvas, leftCenter)
            send(.leftMouseUp, canvas, leftCenter)
            guard let delete = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .shift,
                                                timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, characters: "\u{7f}",
                                                charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51) else {
                return report("界面剪拖失败 造不出 ⇧⌫ 键盘事件")
            }
            window.sendEvent(delete)
            await editor.settled()
            report("界面剪拖完成 \(cut) \(moved) \(title)")
            await driveExport(editor)
            await driveReview(editor)
        }
    }

    /// 编辑页的导出导到 `EDITING_AGENT_TEST_EXPORT`：报「界面导出完成」；再导一次到同一个文件，应当被导出拒绝，
    /// 报「界面导出拒绝 <导出说的原因>」。哪一步不对报「界面导出失败 <原因>」。
    private func driveExport(_ editor: EditorViewController) async {
        guard let url = exportURL else { return }
        switch await editor.exportControl.export(to: url) {
        case .done: report("界面导出完成")
        case .failed(let why): return report("界面导出失败 \(why)")
        case .cancelled: return report("界面导出失败 被取消了")
        }
        switch await editor.exportControl.export(to: url) {
        case .failed(let why): report("界面导出拒绝 \(why)")
        case .done: report("界面导出失败 同名文件没被拒绝")
        case .cancelled: report("界面导出失败 被取消了")
        }
    }

    /// 审阅条：以 user 身份关掉自动采用，报「界面审阅等建议」；冒烟这时以 Agent 身份提两份建议。等审阅条自己
    /// 出来（内核的草稿事件刷新它），报「界面审阅条出来 <id> <改了什么的第一行的动作>」；第一份点采用，轮到第二份
    /// 点丢掉，等条子收起，把自动采用开回来，报「界面审阅完成 <采用的 id> <丢掉的 id> <丢掉它的执行者>」。哪一步不对报「界面审阅失败
    /// <原因>」。
    private func driveReview(_ editor: EditorViewController) async {
        do { _ = try await editor.engine.setAutoAdopt(false, actor: "user") } catch {
            return report("界面审阅失败 关不掉自动采用：\(error)")
        }
        report("界面审阅等建议")
        let strip = editor.timeline.review
        guard await wait(30, { strip.item != nil }), let first = strip.item else {
            return report("界面审阅失败 30 秒没等到审阅条出来")
        }
        let what = ReviewItems.changes(first).first?.action ?? ""
        report("界面审阅条出来 \(first.id) \(what)")
        try? await Task.sleep(for: .milliseconds(400)) // 截图时看得见
        guard strip.click(adopt: true) else { return report("界面审阅失败 采用是灰的") }
        await editor.settled()
        guard await wait(10, { strip.item.map { $0.id != first.id } ?? false }), let next = strip.item,
              strip.click(adopt: false) else {
            return report("界面审阅失败 采用之后没轮到第二份")
        }
        await editor.settled()
        guard await wait(10, { strip.item == nil && strip.isHidden }) else {
            return report("界面审阅失败 丢掉之后审阅条没收起")
        }
        let by = (try? await editor.engine.draft(next.id))?.closedBy ?? "不知道"
        // 冒烟后面几步按开着自动采用走：关掉的以 user 身份开回来。不开回来，再拉起时开自动采用要多记一条日志，
        // 预览跟着重载，这时退出就可能存不上新的封面帧
        if autoAdopt { await turnOnAutoAdopt(editor.engine) }
        report("界面审阅完成 \(first.id) \(next.id) \(by)")
    }

    func controls<T: NSView>(_ type: T.Type, _ root: NSView?) -> [T] {
        guard let root else { return [] }
        return (root as? T).map { [$0] } ?? root.subviews.flatMap { controls(type, $0) }
    }

    private func driveStyleCard(_ editor: EditorViewController, window: NSWindow, media: String) async {

        let strip = editor.timeline.review
        switch (media, styleStage) {
        case ("reopen", _):
            let before = await editor.engine.document()
            guard before.canvas?.width == 1080, before.canvas?.height == 1920,
                  before.tracks.flatMap(\.clips).contains(where: { $0.title?.text == "风格卡冒烟标题" }) else {
                return report("风格卡失败 重开后缺竖版画布或标题")
            }
            editor.undo(nil)
            await editor.settled()
            let after = await editor.engine.document()
            guard after.canvas?.width == 640, after.canvas?.height == 360,
                  after.clipCount == 1, after.tracks.first?.clips.first?.volume == 1000 else {
                return report("风格卡失败 一次撤销没有还原")
            }
        case (_, 0):
            let table = controls(NSTableView.self, editor.mediaPanel).first
            editor.importSelected([URL(fileURLWithPath: media)])
            guard await wait(30, { (table?.numberOfRows ?? 0) > 0 }) else { return report("风格卡失败 导入") }
            editor.mediaPanel.appendItem(at: 0)
            await editor.settled()
            let canvas = editor.timeline.canvas
            guard let (_, point) = canvas.visibleClip(.video, last: false),
                  let menu = NSApp.mainMenu?.item(withTitle: UIText.menuEdit)?.submenu,
                  let entry = menu.item(withTitle: "风格卡…") else { return report("风格卡失败 没有片段或菜单") }
            send(.leftMouseDown, canvas, point)
            send(.leftMouseUp, canvas, point)
            menu.performActionForItem(at: menu.index(of: entry))
            guard await wait(10, { window.attachedSheet != nil }), let sheet = window.attachedSheet?.contentView else {
                return report("风格卡失败 未打开试做表单：\(editor.banner.message ?? "选中片段 \(canvas.selection ?? "无")")")
            }
            guard let picker = controls(NSPopUpButton.self, sheet).first, picker.item(withTitle: "竖版口播") != nil,
                  let field = controls(NSTextField.self, sheet).first(where: \.isEditable),
                  let trial = controls(NSButton.self, sheet).first(where: { $0.title == "试做" }) else {
                return report("风格卡失败 试做表单缺卡片、标题输入框或试做按钮")
            }
            picker.selectItem(withTitle: "竖版口播")
            field.stringValue = "风格卡冒烟标题"
            trial.performClick(nil)
            guard await wait(15, { strip.item?.styleStart != nil && editor.banner.message == "已生成建议" }),
                  await wait(15, { previewsShown > 0 }) else { return report("风格卡失败 未生成可预览的建议") }
        case (_, 1):
            for title in ["看建议", "看原版", "看建议"] {
                let count = previewsShown
                guard let button = controls(NSButton.self, strip).first(where: { $0.title == title && !$0.isHidden }) else {
                    return report("风格卡失败 缺按钮 \(title)")
                }
                button.performClick(nil)
                guard await wait(15, { previewsShown > count }) else { return report("风格卡失败 无法预览 \(title)") }
            }
        default:
            guard strip.click(adopt: true) else { return report("风格卡失败 不能采用") }
            await editor.settled()
        }
        styleStage += 1
        report("风格卡步骤完成 \(styleStage)")
    }

    /// 每 0.1 秒看一次，最多 `seconds` 秒。
    func wait(_ seconds: Int, _ ok: () -> Bool) async -> Bool {
        for _ in 0..<(seconds * 10) {
            if ok() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return ok()
    }

    /// 测试钩子在属性栏里改成的字、填的 X（冒烟核对日志里的 edit_text、set_transform）。
    static let editedText = "界面改的字"
    static let editedX = "25"

    /// 造一个鼠标事件交给窗口（和真点一样经命中测试分到视图上）；`p` 是 `view` 里的坐标。
    private func send(_ type: NSEvent.EventType, _ view: NSView, _ p: CGPoint) {
        guard let window = view.window,
              let e = NSEvent.mouseEvent(with: type, location: view.convert(p, to: nil), modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                         clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else { return }
        window.sendEvent(e)
    }

    /// 这个作品要不要先开自动采用。
    func adoptsAutomatically(_ id: String) -> Bool { autoAdopt && id == autoOpenedID }

    /// 以 user 身份开自动采用（已开着就不再记日志）。失败只报一行，Agent 照样接上（提交后就停在待审）。
    func turnOnAutoAdopt(_ engine: Engine) async {
        do {
            if await !engine.autoAdopt { _ = try await engine.setAutoAdopt(true, actor: "user") }
        } catch {
            startupFailure("开启自动采用：\(error)")
        }
    }
}

/// 收一个信号，当成主队列上的事件处理（不在信号处理函数里做事）。返回的源要留着，丢了就不收了。
@MainActor func watchSignal(_ sig: Int32, _ handler: @escaping @MainActor () -> Void) -> DispatchSourceSignal {
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    signal(sig, SIG_IGN)
    src.setEventHandler { MainActor.assumeIsolated { handler() } }
    src.resume()
    return src
}
