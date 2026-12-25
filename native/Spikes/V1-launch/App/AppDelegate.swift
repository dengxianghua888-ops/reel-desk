// 主窗口、菜单、自动走查（点一下、⌘B 分割、量内存）和驻留测量。
import AppKit
import AVFoundation
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let cfg: Config
    let store: Store
    let rows: [ProjectRow]
    let loader: MediaLoader
    let posterData: Data?
    var project: Project
    var seq: Int64
    var window: NSWindow!
    var timeline: TimelineView!
    var preview: PreviewController!

    private var interactive = false
    private var frameShown = false
    private var splitPosted = false
    private var splitDrawn = false
    private var finished = false
    private var reopenCount = 0

    init(config: Config, boot: Boot, loader: MediaLoader) {
        cfg = config
        store = boot.store
        rows = boot.rows
        project = boot.project
        seq = boot.lastSeq
        posterData = boot.poster
        self.loader = loader
        super.init()
        frameShown = !config.media // 不开素材时不等预览
    }

    // MARK: 启动

    func applicationWillFinishLaunching(_ notification: Notification) {
        Marks.shared.mark("will_finish_launching")
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.mainMenu = buildMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Marks.shared.mark("did_finish_launching")
        buildWindow()
        window.makeKeyAndOrderFront(nil)
        if !cfg.background { NSApp.activate() }
        Marks.shared.mark("window_ordered")
        loader.onReady = { [weak self] comp in
            guard let self else { return }
            self.preview.load(comp, at: self.project.playhead)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self, !self.finished else { return }
            Marks.shared.set("timeout", true)
            self.finish()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private func buildMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "分割", action: #selector(TimelineView.splitAtPlayhead(_:)), keyEquivalent: "b")
        editItem.submenu = edit
        main.addItem(editItem)
        let winItem = NSMenuItem()
        let win = NSMenu(title: "窗口")
        win.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        winItem.submenu = win
        main.addItem(winItem)
        return main
    }

    private func buildWindow() {
        let frame = NSRect(x: 0, y: 0, width: 1440, height: 900)
        window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.title = project.name
        window.delegate = self
        window.center()

        let split = NSSplitView(frame: frame)
        split.isVertical = true
        split.dividerStyle = .thin
        // SPIKE_SIDEBAR：swiftui（默认）| appkit | none，对照 SwiftUI 列表在启动路径上的开销
        let side: NSView
        switch ProcessInfo.processInfo.environment["SPIKE_SIDEBAR"] {
        case "appkit": side = AppKitProjectList(rows: rows, current: project.id)
        case "none": side = NSView()
        default: side = NSHostingView(rootView: ProjectListView(rows: rows, current: project.id))
        }
        Marks.shared.set("sidebar", ProcessInfo.processInfo.environment["SPIKE_SIDEBAR"] ?? "swiftui")
        side.frame = NSRect(x: 0, y: 0, width: 260, height: frame.height)
        let right = NSSplitView(frame: NSRect(x: 0, y: 0, width: frame.width - 260, height: frame.height))
        right.isVertical = false
        right.dividerStyle = .thin

        let pv = PreviewView(frame: NSRect(x: 0, y: 0, width: frame.width - 260, height: 540))
        preview = PreviewController(view: pv)
        if let posterData { preview.showPoster(posterData) }
        preview.setTimecode(project.playhead)
        preview.onFrame = { [weak self] in self?.previewFrameShown() }

        timeline = TimelineView(project: project)
        timeline.frame = NSRect(x: 0, y: 0, width: frame.width - 260, height: 360)
        timeline.onCommand = { [weak self] cmd in self?.perform(cmd) }
        timeline.onClick = { [weak self] in self?.clicked() }
        timeline.afterNextDraw { [weak self] in self?.afterPresent { self?.firstFrame() } }

        right.addArrangedSubview(pv)
        right.addArrangedSubview(timeline)
        split.addArrangedSubview(side)
        split.addArrangedSubview(right)
        split.setHoldingPriority(NSLayoutConstraint.Priority(rawValue: 260), forSubviewAt: 0)
        window.contentView = split
        split.setPosition(260, ofDividerAt: 0)
        right.setPosition(540, ofDividerAt: 0)
        window.makeFirstResponder(timeline)
    }

    /// 等这一轮提交送出后的下一次屏幕刷新。
    private func afterPresent(_ f: @escaping () -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            _ = PresentWaiter(view: self.timeline, f)
        }
    }

    // MARK: 自动走查

    private func firstFrame() {
        let m = Marks.shared
        m.mark("first_frame")
        m.set("key_at_first_frame", window.isKeyWindow)
        m.set("active_at_first_frame", NSApp.isActive)
        m.set("footprint_first_frame_mb", footprintMB())
        if posterData != nil { m.mark("preview_poster") }
        guard cfg.auto, let p = timeline.playheadPointInWindow() else { return }
        // 模拟一次真实点击：事件进应用的事件队列，由窗口分发给时间线
        let ts = ProcessInfo.processInfo.systemUptime
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ts,
                                          windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                          clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) {
                NSApp.postEvent(e, atStart: false)
            }
        }
        m.mark("click_posted")
    }

    private func clicked() {
        guard !interactive else { return }
        interactive = true
        Marks.shared.mark("click_handled")
        maybeSplit()
    }

    private func previewFrameShown() {
        frameShown = true
        maybeSplit()
        maybeFinish()
    }

    /// 能看到画面（播放器的帧，或封面帧模式下的封面）且能点了，就按 ⌘B。
    private func maybeSplit() {
        guard cfg.auto, interactive, !splitPosted, frameShown || posterData != nil else { return }
        splitPosted = true
        Marks.shared.mark("split_posted")
        let ts = ProcessInfo.processInfo.systemUptime
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: .command, timestamp: ts,
                                        windowNumber: window.windowNumber, context: nil, characters: "b",
                                        charactersIgnoringModifiers: "b", isARepeat: false, keyCode: 11) {
                NSApp.postEvent(e, atStart: false)
            }
        }
        // 应用不在前台时（自检用 open -g 起）快捷键找不到响应者；兜底直接发动作，并记下来。
        // 正式测量里这一项必须没有。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, !Marks.shared.has("split_applied") else { return }
            Marks.shared.set("split_fallback", true)
            NSApp.sendAction(#selector(TimelineView.splitAtPlayhead(_:)), to: self.timeline, from: nil)
        }
    }

    /// 执行命令：改文档、追加日志（落盘才算成功）、重画时间线。
    private func perform(_ cmd: Command) {
        let t0 = wallNow()
        do {
            try project.apply(cmd)
            seq += 1
            try store.append(project: project.id, seq: seq, actor: "user", command: cmd)
        } catch {
            Marks.shared.set("command_error", "\(error)")
            return
        }
        let m = Marks.shared
        m.set("command_ms", (wallNow() - t0) * 1000)
        m.mark("split_applied")
        m.set("clips_after_split", project.clipCount)
        timeline.project = project
        timeline.needsDisplay = true
        timeline.afterNextDraw { [weak self] in
            self?.afterPresent {
                m.mark("split_drawn")
                self?.splitDrawn = true
                self?.maybeFinish()
            }
        }
    }

    private func maybeFinish() {
        guard cfg.auto, splitDrawn, frameShown, !finished else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + cfg.idle) { [weak self] in self?.finish() }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        let m = Marks.shared
        m.set("footprint_idle_mb", footprintMB())
        m.set("idle_s", cfg.idle)
        m.set("window_number", window.windowNumber)
        m.set("pid", Int(getpid()))
        if !cfg.check.isEmpty { writeCheckImages() }
        let out = m.dump()
        if let link = loopback, let d = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]) {
            link.sendAndClose(d)
            loopback = nil
        } else if cfg.out.isEmpty {
            if let d = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys, .prettyPrinted]) {
                print(String(decoding: d, as: UTF8.self))
                fflush(stdout)
            }
        } else {
            writeJSON(out, to: cfg.out)
        }
        if cfg.resident > 0 {
            closeForResident()
        } else {
            // 自检模式多留几秒，让外面截个屏
            DispatchQueue.main.asyncAfter(deadline: .now() + (cfg.check.isEmpty ? 0 : 3)) { NSApp.terminate(nil) }
        }
    }

    // MARK: 驻留：关窗不退出，再点图标把窗口叫回来

    private func closeForResident() {
        window.close()
        if !cfg.background { NSApp.deactivate() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in
            appendJSONLine(["type": "closed", "k": reopenCount, "wall": wallNow(), "footprint_mb": footprintMB()],
                           to: cfg.events)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard cfg.resident > 0, !window.isVisible else { return true }
        reopenCount += 1
        let k = reopenCount
        let tEvent = wallNow()
        window.makeKeyAndOrderFront(nil)
        afterPresent { [self] in
            appendJSONLine(["type": "shown", "k": k, "event_wall": tEvent, "shown_wall": wallNow(),
                            "key": window.isKeyWindow, "visible": window.occlusionState.contains(.visible)],
                           to: cfg.events)
            if k >= cfg.resident {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.closeForResident() }
            }
        }
        return false
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard window.occlusionState.contains(.visible) else { return }
        if !Marks.shared.has("window_visible") { Marks.shared.mark("window_visible") }
        if reopenCount > 0 {
            appendJSONLine(["type": "visible", "k": reopenCount, "wall": wallNow()], to: cfg.events)
        }
    }

    // MARK: 自检：存界面截图（不含视频层）和播放头处应显示的帧

    private func writeCheckImages() {
        let dir = cfg.check
        if let v = window.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/ui.png"))
        }
        guard let comp = loader.composition else { return }
        let gen = AVAssetImageGenerator(asset: comp)
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        gen.maximumSize = CGSize(width: 960, height: 540)
        let t = CMTime(value: project.playhead, timescale: CMTimeScale(ticksPerSecond))
        let sem = DispatchSemaphore(value: 0)
        gen.generateCGImageAsynchronously(for: t) { img, _, _ in
            if let img {
                let rep = NSBitmapImageRep(cgImage: img)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/frame.png"))
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 10)
    }
}
