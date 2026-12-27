// 时间线画布：刻度尺、轨道头、片段、播放头、吸附线；点选、拖动、裁切、剃刀、快捷键（11 E4–E8）。
// 只发意图（TimelineIntent），不碰引擎。画的、点的都是切片（TimelineSlice）里的片段，按时间二分，不随工程
// 变大变慢（不变量第 1 条）。拖动和裁切过程中只画预览（原位置虚线框、跟手的半透明块、吸附线、新时长），
// 松手才发一个意图；Esc 取消，回到原位。拖动中到的新切片先放着，松手再换上（11 E7：拖动时提交暂缓）。
// 按下到松手占着前台（ForegroundActivity，开着自动采用时 Agent 的建议排队）；松手发了命令的，等命令做完、
// 换上做完之后的切片再放，你这一步先进日志，排着的建议再按顺序并进来。
import AppKit
import Kernel

@MainActor
final class TimelineView: NSView {
    enum Tool { case select, razor }

    private(set) var slice = TimelineSlice.empty
    var scale = TimelineScale() {
        didSet { if scale != oldValue { needsDisplay = true; onViewport?() } }
    }
    var selection: String? {
        didSet { if selection != oldValue { needsDisplay = true; onSelect?(selection) } }
    }
    var playhead: Ticks = 0 { didSet { if playhead != oldValue { needsDisplay = true } } }
    /// 轨道区竖着滚了多少（轨道多了放不下时；刻度尺不动）。
    private(set) var scrollY: CGFloat = 0
    var tool = Tool.select { didSet { if tool != oldValue { onTool?(tool) } } }
    var ripple = false
    var snapping = true

    var onIntent: (@MainActor (TimelineIntent) -> Void)?
    var onSelect: (@MainActor (String?) -> Void)?
    var onSeek: (@MainActor (Ticks) -> Void)?
    var onViewport: (@MainActor () -> Void)?
    var onTool: (@MainActor (Tool) -> Void)?
    var onTogglePlay: (@MainActor () -> Void)?
    var onFit: (@MainActor () -> Void)?

    /// 按住一个片段：还没动（`started` 为假）、在拖、在裁。
    private struct Grab {
        let from: CGPoint
        let track: String
        let kind: TrackKind
        let item: SliceClip
        let part: ClipPart
        let neighbors: (before: Ticks?, after: Ticks?)
        var snapper: Snapper?
        var started = false
        var start: Ticks
        var target: String
        var by: Ticks = 0
        var guide: Ticks?
        var blocked = false

        var held: HeldClip {
            HeldClip(item: item, part: part, track: track, target: target, start: start, by: by, guide: guide,
                     blocked: blocked)
        }
    }
    private enum Drag { case clip(Grab), scrub }
    private var drag: Drag?
    /// 松手发出去、新切片还没回来时接着画松手时的样子，免得片段先跳回原处再跳过去。
    private var committed: Grab?
    private var deferred: (slice: TimelineSlice, settled: Bool)?
    private var hover: String?
    private var tracking: NSTrackingArea?
    private var hold: ForegroundActivity.Token?


    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.group)
        setAccessibilityLabel(UIText.timelinePlaceholder)
    }
    required init?(coder: NSCoder) { fatalError("不用 nib") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// 片段区（轨道头右边）多宽。
    var clipWidth: CGFloat { max(bounds.width - TimelineMetrics.header, 1) }
    var visibleRange: Range<Ticks> { scale.visible(width: clipWidth) }
    private var layout: TimelineLayout { TimelineLayout(slice: slice, scale: scale, scrollY: scrollY) }

    override func setFrameSize(_ size: NSSize) {
        let changed = size.width != frame.width
        super.setFrameSize(size)
        scroll(to: scrollY)
        if changed { onViewport?() }
    }

    /// 竖着滚到 `y`（夹在 0 和放得下的范围里）。
    private func scroll(to y: CGFloat) {
        let clamped = min(max(y, 0), layout.maxScroll(height: bounds.height))
        if clamped != scrollY {
            scrollY = clamped
            needsDisplay = true
        }
    }

    /// 换上新切片。`settled` 为真表示它已经包含了松手发出的那几条命令。
    func show(_ new: TimelineSlice, settled: Bool) {
        if drag != nil {
            deferred = (new, settled || deferred?.settled == true)
            return
        }
        slice = new
        scroll(to: scrollY)
        if settled {
            committed = nil
            letGo()
        }
        needsDisplay = true
    }

    /// 松手发出的命令没做成：收起松手时的样子。
    func dropCommitted() {
        committed = nil
        letGo()
        needsDisplay = true
    }

    /// 按下：占前台。
    private func takeHold() {
        hold?.release()
        hold = ForegroundActivity.shared.begin("拖动时间线")
    }

    /// 放前台：不在拖、也没有等着做完的松手命令了才放。
    private func letGo() {
        guard drag == nil, committed == nil else { return }
        hold?.release()
        hold = nil
    }

    private func endDrag() {
        drag = nil
        if let d = deferred {
            deferred = nil
            show(d.slice, settled: d.settled)
        }
        letGo()
        needsDisplay = true
    }

    // MARK: 鼠标

    /// 事件位置，换成片段区坐标（x 从轨道头右边算）。
    private func local(_ e: NSEvent) -> CGPoint {
        let p = convert(e.locationInWindow, from: nil)
        return CGPoint(x: p.x - TimelineMetrics.header, y: p.y)
    }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        let p = local(e)
        guard p.x >= 0 else { return }
        switch layout.hit(p) {
        case .ruler(let t):
            takeHold()
            drag = .scrub
            onSeek?(t)
        case let .clip(track, id, part):
            guard let row = slice.tracks.first(where: { $0.id == track }),
                  let item = row.clips.first(where: { $0.clip.id == id }) else { return }
            selection = id
            if tool == .razor {
                if let at = TimelineEdit.split(item, x: p.x, scale: scale) {
                    onIntent?(.split(clip: id, offset: at - item.clip.start))
                }
                return
            }
            takeHold()
            drag = .clip(Grab(from: p, track: track, kind: row.kind, item: item, part: part,
                              neighbors: TimelineEdit.neighbors(of: id, in: row),
                              start: item.clip.start, target: track))
        case .empty:
            selection = nil
        }
    }

    override func mouseDragged(with e: NSEvent) {
        let p = local(e)
        switch drag {
        case .scrub:
            onSeek?(max(0, scale.time(p.x)))
        case .clip(var g):
            let dx = p.x - g.from.x
            if !g.started {
                guard hypot(dx, p.y - g.from.y) > TimelineMetrics.dragStart else { return }
                g.started = true
                g.snapper = Snapper(slice: slice, excluding: g.item.clip.id, playhead: playhead)
            }
            let snapper = snapping && !e.modifierFlags.contains(.command) ? g.snapper : nil
            if g.part == .body {
                (g.start, g.guide) = TimelineEdit.move(g.item, dx: dx, scale: scale, snapper: snapper)
                if let row = layout.row(at: p.y), row.track.kind == g.kind { g.target = row.track.id }
                let target = slice.tracks.first { $0.id == g.target }
                g.blocked = target.map {
                    !TimelineEdit.fits(g.item.clip.id, start: g.start, length: g.item.clip.duration, on: $0)
                } ?? false
            } else {
                (g.by, g.guide) = TimelineEdit.trim(g.item, edge: g.part, dx: dx, ripple: ripple, neighbors: g.neighbors,
                                                    scale: scale, snapper: snapper)
            }
            drag = .clip(g)
            needsDisplay = true
        case nil:
            break
        }
    }

    override func mouseUp(with e: NSEvent) {
        defer { endDrag() }
        guard case .clip(let g)? = drag, g.started else { return }
        let id = g.item.clip.id
        if g.part == .body {
            guard !g.blocked, g.start != g.item.clip.start || g.target != g.track else { return }
            committed = g
            onIntent?(.move(clip: id, track: g.target, by: g.start - g.item.clip.start))
        } else if g.by != 0 {
            committed = g
            onIntent?(.trim(clip: id, edge: g.part, by: g.by, ripple: ripple))
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard tracking == nil else { return }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                               owner: self)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseMoved(with e: NSEvent) {
        let p = local(e)
        var id: String?
        var cursor = NSCursor.arrow
        if p.x >= 0, case let .clip(_, cid, part) = layout.hit(p) {
            id = cid
            if tool == .razor { cursor = .crosshair } else if part != .body { cursor = .resizeLeftRight }
        }
        cursor.set()
        if id != hover {
            hover = id
            needsDisplay = true
        }
    }

    override func mouseExited(with e: NSEvent) {
        hover = nil
        NSCursor.arrow.set()
        needsDisplay = true
    }

    /// 滚轮：竖着滚轨道；按住 ⇧ 或触控板横着划平移时间；按住 ⌘ 或 ⌥ 缩放。
    override func scrollWheel(with e: NSEvent) {
        let fine = e.hasPreciseScrollingDeltas
        let (dx, dy) = (e.scrollingDeltaX, e.scrollingDeltaY)
        if e.modifierFlags.contains(.command) || e.modifierFlags.contains(.option) {
            scale = scale.zoomed(by: exp(Double(dy) * (fine ? 0.01 : 0.1)), at: local(e).x)
        } else if e.modifierFlags.contains(.shift) || abs(dx) > abs(dy) {
            let d = dx != 0 ? dx : dy
            scale = scale.panned(by: -(fine ? d : d * 10))
        } else {
            scroll(to: scrollY - (fine ? dy : dy * 10))
        }
    }

    override func magnify(with e: NSEvent) {
        scale = scale.zoomed(by: 1 + Double(e.magnification), at: local(e).x)
    }

    // MARK: 键盘（11 E7：⌫ 删除，⇧⌫ 波纹删除，S 在播放头处分割，方向键换选中，Esc 取消拖动）

    override func keyDown(with e: NSEvent) {
        let mods = e.modifierFlags.intersection([.command, .control, .option])
        guard mods.isEmpty else { return super.keyDown(with: e) }
        let shift = e.modifierFlags.contains(.shift)
        switch e.keyCode {
        case 53: cancel()
        case 51, 117: deleteSelection(ripple: shift)
        case 123: step(-1)
        case 124: step(1)
        case 49: onTogglePlay?()
        default:
            switch e.charactersIgnoringModifiers?.lowercased() {
            case "s": splitAtPlayhead()
            case "a": tool = .select
            case "b": tool = .razor
            case "z" where shift: onFit?()
            default: super.keyDown(with: e)
            }
        }
    }

    private func cancel() {
        if drag != nil { endDrag() } else { selection = nil }
    }

    func deleteSelection(ripple: Bool) {
        guard let id = selection else { return }
        onIntent?(ripple ? .rippleDelete(clip: id) : .delete(clip: id))
        selection = nil
    }

    func splitAtPlayhead() {
        if let i = TimelineIntent.split(at: playhead, selected: selection, in: slice) { onIntent?(i) }
    }

    /// 选中同一轨道上的前一个或后一个片段；没选中时选第一个看得见的。
    private func step(_ d: Int) {
        guard let id = selection, let hit = slice.clip(id),
              let i = hit.track.clips.firstIndex(where: { $0.clip.id == id }) else {
            selection = layout.visible(width: clipWidth).first?.item.clip.id
            return
        }
        let j = i + d
        if hit.track.clips.indices.contains(j) { selection = hit.track.clips[j].clip.id }
    }

    // MARK: 画（画法在 TimelinePainter.swift）

    override func draw(_ dirtyRect: NSRect) {
        TimelinePainter(layout: layout, bounds: bounds, clipWidth: clipWidth, selection: selection, hover: hover,
                        playhead: playhead, ripple: ripple, held: activeGrab?.held).paint()
        LaunchProbe.shared.timelineDrawn(self)
    }

    /// 正在拖或裁的，或者松手后等新切片的那一个。
    private var activeGrab: Grab? {
        if case .clip(let g)? = drag, g.started { return g }
        return committed
    }

    // MARK: 测试钩子用

    /// 第一条 `kind` 轨上看得见的第一个（`last` 为假）或最后一个片段的 id 和框中心（视图坐标）。
    func visibleClip(_ kind: TrackKind, last: Bool) -> (id: String, center: CGPoint)? {
        guard let track = slice.tracks.first(where: { $0.kind == kind }) else { return nil }
        let boxes = layout.visible(width: clipWidth).filter { $0.track == track.id && $0.count == 1 }
        guard let box = last ? boxes.last : boxes.first else { return nil }
        let r = box.rect.intersection(NSRect(x: 0, y: 0, width: clipWidth, height: bounds.height))
        return (box.item.clip.id, CGPoint(x: r.midX + TimelineMetrics.header, y: r.midY))
    }
}
