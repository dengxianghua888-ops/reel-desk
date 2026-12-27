// 计时探针：只在环境变量 EDITING_AGENT_PROBE=<本次编号> 时工作，平时每个方法都直接返回。
//
// 记的时间点都从进程创建（内核记的启动时刻）算起，单位毫秒：
//   main → did_finish_launching → window_ordered → first_frame（窗口排上后下一次屏幕刷新）
//   window_visible（窗口服务器报可见） list_shown（作品列表有行并已上屏） click_handled（投进去的一次点击被列表处理完）
// 可操作 = 四者取最晚（口径同 V1）。之后空闲 3 秒量 phys_footprint，空闲期间每 50 毫秒看一次主线程，记最长间隔。
// 结果经系统的分布式通知发回测量工具（`open` 拉起的进程写不了外接盘，见 Tests/App/Launch/measure.sh）。
//
// EDITING_AGENT_PROBE_WORKS：base64 的作品列表 JSON，给 `open` 方式用，不读盘。
// EDITING_AGENT_PROBE_HOLD=<秒>：不等列表，到点就交结果（量「作品库读不出来时界面卡不卡」）。
// EDITING_AGENT_PROBE_RESIDENT=1：交完结果不退出，关窗驻留，等一次「重新打开」事件，量窗口叫回来多快。
// EDITING_AGENT_PROBE_CUT=1：量「冷启动到切完第一刀」。作品库里记着上次的作品，应用自己回去；时间线一上屏就替人切一刀，切完就退：
//   reopened（编辑页换上） timeline_shown（时间线上屏，能切了） cut_pressed cut_saved（命令返回，已落盘）
//   cut_drawn（画出了两段） cut_shown（两段的时间线上屏） cover_shown（封面帧上屏） real_frame（播放器真帧上屏）
import AppKit
import Kernel

@MainActor
final class LaunchProbe {
    static let shared = LaunchProbe()
    static let notification = Notification.Name("com.editing-agent.native.dev.probe")

    let run: String?
    var enabled: Bool { run != nil }
    let inlineWorks: [WorkRow]?
    private let hold: Double?
    private let resident: Bool
    private let cuts: Bool
    private let t0: Double
    private var marks: [String: Double] = [:]
    private var extra: [String: String] = [:]
    private var clickPoint: (() -> NSPoint?)?
    private weak var window: NSWindow?
    private var finishing = false
    private var lastBeat = 0.0
    private var maxGap = 0.0

    private init() {
        let env = ProcessInfo.processInfo.environment
        run = env["EDITING_AGENT_PROBE"].flatMap { $0.isEmpty ? nil : $0 }
        t0 = run == nil ? 0 : Self.processStart()
        hold = env["EDITING_AGENT_PROBE_HOLD"].flatMap(Double.init)
        resident = env["EDITING_AGENT_PROBE_RESIDENT"] == "1"
        cuts = run != nil && env["EDITING_AGENT_PROBE_CUT"] == "1"
        if run != nil, let b64 = env["EDITING_AGENT_PROBE_WORKS"], let data = Data(base64Encoded: b64) {
            inlineWorks = try? JSONDecoder().decode([WorkRow].self, from: data)
        } else {
            inlineWorks = nil
        }
    }

    func mark(_ name: String) {
        guard enabled, marks[name] == nil else { return }
        marks[name] = (Self.wallNow() - t0) * 1000
    }

    func note(_ key: String, _ value: String) {
        guard enabled else { return }
        extra[key] = value
    }

    /// 窗口排上之后调：等下一次屏幕刷新记首帧，再往事件队列里投一次点击。
    func windowOrdered(_ window: NSWindow, clickPoint: @escaping () -> NSPoint?) {
        guard enabled, let view = window.contentView else { return }
        self.window = window
        self.clickPoint = clickPoint
        mark("window_ordered")
        if let hold {
            startHeartbeat()
            DispatchQueue.main.asyncAfter(deadline: .now() + hold) { self.finish(reason: "hold") }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { self.finish(reason: "timeout") }
        }
        DispatchQueue.main.async {
            afterNextPresent(view) {
                self.mark("first_frame")
                self.maybeClick()
            }
        }
    }

    /// 作品列表有了行之后调（重画上屏后记 list_shown）。
    func listReloaded(_ view: NSView) {
        guard enabled, marks["list_shown"] == nil else { return }
        afterNextPresent(view) { self.mark("list_shown"); self.maybeClick(); self.maybeIdle() }
    }

    func clickHandled() {
        guard enabled, marks["click_handled"] == nil else { return }
        mark("click_handled")
        maybeIdle()
    }

    func windowVisible() { mark("window_visible"); maybeIdle() }

    /// 首帧和作品列表都上屏了，才往事件队列里投一次点击（列表比首帧晚到时，早点会点在空表上）。
    /// 记下点的那一刻窗口是不是前台（不是前台时 AppKit 把它当激活点击，不选中行）。
    private func maybeClick() {
        guard !cuts, marks["first_frame"] != nil, marks["list_shown"] != nil, marks["click_posted"] == nil,
              let window, let p = clickPoint?() else { return }
        note("key_at_click", "\(window.isKeyWindow)")
        note("active_at_click", "\(NSApp.isActive)")
        click(window, at: p) { NSApp.postEvent($0, atStart: false) }
        mark("click_posted")
    }

    private func click(_ window: NSWindow, at p: NSPoint, _ deliver: @MainActor (NSEvent) -> Void) {
        let ts = ProcessInfo.processInfo.systemUptime
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ts,
                                          windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                          clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) {
                deliver(e)
            }
        }
    }

    /// EDITING_AGENT_PROBE_OPEN=1（自检截图用）：列表有了以后 1 秒打开第一个作品。
    var opensFirstWork: Bool { enabled && ProcessInfo.processInfo.environment["EDITING_AGENT_PROBE_OPEN"] == "1" }

    /// 四个点都到了：记「可操作」，空闲 3 秒，期间看主线程，再量内存、交结果。
    private func maybeIdle() {
        guard hold == nil, marks["ready"] == nil else { return }
        let need = ["first_frame", "window_visible", "list_shown", "click_handled"]
        guard need.allSatisfy({ marks[$0] != nil }) else { return }
        marks["ready"] = need.compactMap { marks[$0] }.max()
        startHeartbeat()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.finish(reason: "idle") }
    }

    // MARK: 切第一刀（EDITING_AGENT_PROBE_CUT=1）

    /// `view` 上这次的改动上屏后记一笔；`ready` 还不成立就再等下一次刷新。
    func presented(_ name: String, on view: NSView, when ready: @escaping @MainActor () -> Bool = { true },
                   then next: @escaping @MainActor () -> Void = {}) {
        guard cuts, marks[name] == nil else { return }
        afterNextPresent(view) {
            guard ready() else { return self.presented(name, on: view, when: ready, then: next) }
            self.mark(name)
            next()
            guard self.marks["cut_shown"] != nil, self.marks["real_frame"] != nil else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.finish(reason: "cut") } // 留给「窗口可见」的通知
        }
    }

    /// 时间线画了一遍：第一次画出那一段，等它上屏就切；切完画出两段，再等上屏。
    func timelineDrawn(_ canvas: TimelineView) {
        guard cuts else { return }
        let clips = canvas.slice.tracks.flatMap(\.clips)
        if clips.count == 1, marks["timeline_drawn"] == nil {
            mark("timeline_drawn")
            presented("timeline_shown", on: canvas, then: { self.cut(clips[0].clip, on: canvas) })
        } else if clips.count == 2, marks["cut_drawn"] == nil {
            mark("cut_drawn")
            presented("cut_shown", on: canvas)
        }
    }

    /// 用户切第一刀的两下：点刻度尺把播放头放到片段中间（重开后它在 0，切不了），再按 S。事件交给窗口，走产品自己的分割。
    private func cut(_ clip: Clip, on canvas: TimelineView) {
        guard let window = canvas.window else { return }
        let x = TimelineMetrics.header + canvas.scale.x(clip.start + clip.duration / 2)
        mark("cut_pressed")
        click(window, at: canvas.convert(NSPoint(x: x, y: TimelineMetrics.ruler / 2), to: nil), window.sendEvent)
        if let s = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                    windowNumber: window.windowNumber, context: nil, characters: "s",
                                    charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1) { window.sendEvent(s) }
    }

    private func startHeartbeat() {
        lastBeat = Self.wallNow()
        let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                let now = Self.wallNow()
                self.maxGap = max(self.maxGap, now - self.lastBeat)
                self.lastBeat = now
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func finish(reason: String) {
        guard enabled, !finishing else { return }
        finishing = true
        send(["phase": "launch", "finish": reason, "marks": marks, "footprint_mb": Self.footprintMB(),
              "main_max_gap_ms": maxGap * 1000, "active_at_finish": NSApp.isActive])
        guard resident, reason == "idle", let window else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.terminate(nil) }
            return
        }
        // 驻留：关窗、让出前台，1 秒后报「关好了」和此时的内存，等测量工具 `open` 一次（同点程序坞图标）
        window.performClose(nil)
        NSApp.deactivate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            self.send(["phase": "closed", "footprint_mb": Self.footprintMB(), "visible": window.isVisible])
        }
    }

    /// 驻留模式下收到「重新打开」事件时调，窗口排上之后再调 `reopened`。
    func reopenEvent() -> Double { Self.wallNow() }

    func reopened(_ window: NSWindow, eventWall: Double) {
        guard enabled, resident, let view = window.contentView else { return }
        afterNextPresent(view) {
            self.send(["phase": "reopen", "event_wall": eventWall, "shown_wall": Self.wallNow(),
                       "key": window.isKeyWindow])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.terminate(nil) }
        }
    }

    private func send(_ fields: [String: Any]) {
        var out: [String: Any] = ["run": run ?? "", "pid": Int(getpid()), "proc_start_wall": t0,
                                  "window_number": window?.windowNumber ?? 0]
        for (k, v) in extra { out[k] = v }
        for (k, v) in fields { out[k] = v }
        guard let data = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]) else { return }
        DistributedNotificationCenter.default().postNotificationName(
            Self.notification, object: String(decoding: data, as: UTF8.self), userInfo: nil,
            deliverImmediately: true)
    }

    // MARK: 时钟和内存

    nonisolated static func wallNow() -> Double {
        var ts = timespec()
        clock_gettime(CLOCK_REALTIME, &ts)
        return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1e9
    }

    /// 进程创建时刻（内核记的 p_starttime），墙上时钟秒。
    nonisolated static func processStart() -> Double {
        var kp = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &kp, &size, nil, 0) == 0 else { return wallNow() }
        let tv = kp.kp_proc.p_un.__p_starttime
        return Double(tv.tv_sec) + Double(tv.tv_usec) / 1e6
    }

    /// 本进程的 phys_footprint（MB），和活动监视器「内存」一栏同口径。
    nonisolated static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }
}

/// 等这一轮提交送出后的下一次屏幕刷新，执行一次 `block`。
@MainActor func afterNextPresent(_ view: NSView, _ block: @escaping @MainActor () -> Void) {
    PresentWaiter.start(view, block)
}

@MainActor
private final class PresentWaiter: NSObject {
    private static var live: [PresentWaiter] = []
    private let block: @MainActor () -> Void

    static func start(_ view: NSView, _ block: @escaping @MainActor () -> Void) {
        let w = PresentWaiter(block)
        let link = view.displayLink(target: w, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        live.append(w)
    }

    private init(_ block: @escaping @MainActor () -> Void) {
        self.block = block
    }

    @objc private func tick(_ link: CADisplayLink) {
        link.invalidate()
        PresentWaiter.live.removeAll { $0 === self }
        block()
    }
}
