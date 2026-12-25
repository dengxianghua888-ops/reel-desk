// 时间线：AppKit 自绘。点一下选片段，⌘B（菜单「编辑 > 分割」）在播放头处分割。
import AppKit

final class TimelineView: NSView {
    var project: Project
    var selectedClip: Int?
    /// 发命令：时间线不直接改工程，只把命令交出去（不变量：改工程只走命令）。
    var onCommand: ((Command) -> Void)?
    var onClick: (() -> Void)?
    private var drawHooks: [() -> Void] = []

    let headerWidth: CGFloat = 76
    let rulerHeight: CGFloat = 24
    let trackHeight: CGFloat = 44
    let trackGap: CGFloat = 6

    init(project: Project) {
        self.project = project
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// 下一次画完后执行一次。
    func afterNextDraw(_ f: @escaping () -> Void) { drawHooks.append(f) }

    private var span: Int64 { max(project.duration, ticksPerSecond) }
    private var scale: CGFloat { (bounds.width - headerWidth - 12) / CGFloat(span) }
    func x(_ t: Int64) -> CGFloat { headerWidth + 4 + CGFloat(t) * scale }
    func trackY(_ i: Int) -> CGFloat { rulerHeight + 6 + CGFloat(i) * (trackHeight + trackGap) }

    func hit(_ p: NSPoint) -> (track: Int, clip: Int)? {
        for (ti, _) in project.tracks.enumerated() where p.y >= trackY(ti) && p.y < trackY(ti) + trackHeight {
            let t = Int64((p.x - headerWidth - 4) / scale)
            if let ci = project.clipIndex(track: ti, at: t) { return (ti, ci) }
        }
        return nil
    }

    /// 播放头所在的主轨片段中心（给自动点击用，窗口坐标）。
    func playheadPointInWindow() -> NSPoint? {
        guard let mi = project.mainTrackIndex else { return nil }
        return convert(NSPoint(x: x(project.playhead), y: trackY(mi) + trackHeight / 2), to: nil)
    }

    private static let colors: [TrackKind: NSColor] = [
        .text: NSColor(calibratedRed: 0.85, green: 0.62, blue: 0.25, alpha: 1),
        .video: NSColor(calibratedRed: 0.30, green: 0.52, blue: 0.88, alpha: 1),
        .audio: NSColor(calibratedRed: 0.32, green: 0.70, blue: 0.48, alpha: 1),
    ]
    private static let labelAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.white,
    ]
    private static let headerAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor(calibratedWhite: 0.72, alpha: 1),
    ]

    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedWhite: 0.11, alpha: 1).setFill()
        bounds.fill()
        drawRuler()
        for (ti, track) in project.tracks.enumerated() {
            let y = trackY(ti)
            NSColor(calibratedWhite: 0.15, alpha: 1).setFill()
            NSRect(x: 0, y: y, width: bounds.width, height: trackHeight).fill()
            (track.name as NSString).draw(at: NSPoint(x: 10, y: y + trackHeight / 2 - 7), withAttributes: Self.headerAttrs)
            let color = Self.colors[track.kind] ?? .gray
            for clip in track.clips {
                let r = NSRect(x: x(clip.start), y: y + 3, width: max(CGFloat(clip.duration) * scale - 1, 1),
                               height: trackHeight - 6)
                guard r.intersects(dirtyRect) else { continue }
                color.setFill()
                let path = NSBezierPath(roundedRect: r, xRadius: 3, yRadius: 3)
                path.fill()
                if clip.id == selectedClip {
                    NSColor.white.setStroke(); path.lineWidth = 2; path.stroke()
                }
                if r.width > 44 {
                    (clip.label as NSString).draw(in: r.insetBy(dx: 4, dy: 3), withAttributes: Self.labelAttrs)
                }
            }
        }
        let px = x(project.playhead)
        NSColor.systemRed.setFill()
        NSRect(x: px - 0.5, y: 0, width: 1.5, height: bounds.height).fill()
        let hooks = drawHooks
        drawHooks.removeAll()
        hooks.forEach { $0() }
    }

    private func drawRuler() {
        NSColor(calibratedWhite: 0.17, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: rulerHeight).fill()
        NSColor(calibratedWhite: 0.45, alpha: 1).setFill()
        let step = 10 * ticksPerSecond
        var t: Int64 = 0
        while t <= span {
            let major = t % (60 * ticksPerSecond) == 0
            NSRect(x: x(t), y: major ? 8 : 15, width: 1, height: major ? 16 : 9).fill()
            if major {
                let label = String(format: "%d:00", Int(t / ticksPerSecond / 60)) as NSString
                label.draw(at: NSPoint(x: x(t) + 3, y: 4), withAttributes: Self.headerAttrs)
            }
            t += step
        }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let (ti, ci) = hit(p) { selectedClip = project.tracks[ti].clips[ci].id } else { selectedClip = nil }
        window?.makeFirstResponder(self)
        needsDisplay = true
        onClick?()
    }

    /// 菜单「编辑 > 分割」（⌘B）。选中的片段跨过播放头就分它，否则分主轨上播放头处的片段。
    @objc func splitAtPlayhead(_ sender: Any?) {
        let t = project.playhead
        for track in project.tracks {
            if let sel = selectedClip, let c = track.clips.first(where: { $0.id == sel }), c.start < t, t < c.end {
                onCommand?(.split(track: track.id, clip: c.id, at: t)); return
            }
        }
        if let mi = project.mainTrackIndex, let ci = project.clipIndex(track: mi, at: t) {
            let c = project.tracks[mi].clips[ci]
            if c.start < t { onCommand?(.split(track: project.tracks[mi].id, clip: c.id, at: t)) }
        }
    }
}

/// 等下一次屏幕刷新（显示链路回调）。画完的内容在这之前已经提交给窗口服务器，
/// 所以把这一刻当作「上屏」——比主线程空转一次更保守，最多晚一帧。
final class PresentWaiter: NSObject {
    private static var live: [PresentWaiter] = []
    private let block: () -> Void
    private var link: CADisplayLink?

    init(view: NSView, _ block: @escaping () -> Void) {
        self.block = block
        super.init()
        let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        PresentWaiter.live.append(self)
    }

    @objc private func tick(_ l: CADisplayLink) {
        l.invalidate()
        PresentWaiter.live.removeAll { $0 === self }
        block()
    }
}
