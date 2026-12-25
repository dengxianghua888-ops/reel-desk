// 时间线画布的画法：轨道头、刻度尺、片段（一列像素里落了几个就合成一块；选中的那个画出关键帧的小菱形）、
// 拖着或裁着的预览（原位置虚线框、跟手的半透明块、裁切边和新时长）、吸附线、播放头。每次重画时按视图那一刻的
// 状态建一个，只读不改；画的都是切片里的片段，耗时由视图宽度决定（不变量第 1 条）。
import AppKit
import Kernel

/// 拖着或裁着的那一个片段，画预览要的几样。
struct HeldClip {
    let item: SliceClip
    let part: ClipPart
    /// 按下时在哪条轨道（裁切的预览画在这条上）。
    let track: String
    /// 拖到了哪条轨道、哪个位置。
    let target: String
    let start: Ticks
    /// 裁了多少。
    let by: Ticks
    let guide: Ticks?
    let blocked: Bool
}

@MainActor
struct TimelinePainter {
    let layout: TimelineLayout
    let bounds: NSRect
    let clipWidth: CGFloat
    let selection: String?
    let hover: String?
    let playhead: Ticks
    let ripple: Bool
    let held: HeldClip?

    private var scale: TimelineScale { layout.scale }

    private static let videoColor = Theme.rgb(0x35537F)
    private static let textColor = Theme.rgb(0x2C6E62)
    private static let guideColor = Theme.rgb(0xFACC15)
    private static let label: [NSAttributedString.Key: Any] = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        return [.font: Theme.font(11), .foregroundColor: Theme.foreground, .paragraphStyle: p]
    }()
    private static let rulerLabel: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular), .foregroundColor: Theme.muted,
    ]

    func paint() {
        Theme.panel.setFill()
        bounds.fill()
        let l = layout
        let rows = l.rows
        let below = NSRect(x: 0, y: TimelineMetrics.ruler, width: bounds.width, height: bounds.height - TimelineMetrics.ruler)
        NSGraphicsContext.saveGraphicsState()
        below.clip() // 轨道往上滚时不压到刻度尺
        drawHeaders(rows)
        NSGraphicsContext.restoreGraphicsState()
        if rows.isEmpty {
            let s = UIText.previewEmpty as NSString
            let size = s.size(withAttributes: Self.rulerLabel)
            s.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: bounds.midY - size.height / 2),
                   withAttributes: Self.rulerLabel)
        }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: NSRect(x: TimelineMetrics.header, y: 0, width: clipWidth, height: bounds.height)).addClip()
        let shift = NSAffineTransform()
        shift.translateX(by: TimelineMetrics.header, yBy: 0)
        shift.concat()
        NSGraphicsContext.saveGraphicsState()
        NSRect(x: 0, y: TimelineMetrics.ruler, width: clipWidth, height: bounds.height).clip()
        let active = held
        for box in l.visible(width: clipWidth) { drawClip(box, held: box.count == 1 && box.item.clip.id == active?.item.clip.id) }
        if let active { drawHeld(active, rows: rows) }
        NSGraphicsContext.restoreGraphicsState()
        Theme.card.setFill()
        NSRect(x: 0, y: 0, width: clipWidth, height: TimelineMetrics.ruler).fill()
        drawRuler(l)
        drawGuide()
        drawPlayhead()
        NSGraphicsContext.restoreGraphicsState()
        Theme.card.setFill()
        NSRect(x: 0, y: 0, width: TimelineMetrics.header, height: TimelineMetrics.ruler).fill()
    }

    private func drawHeaders(_ rows: [TrackRow]) {
        var counts: [TrackKind: Int] = [:]
        for row in rows {
            counts[row.track.kind, default: 0] += 1
            Theme.card.setFill()
            NSRect(x: 0, y: row.y, width: TimelineMetrics.header - 1, height: row.height).fill()
            let name = row.track.kind == .text ? UIText.trackText : UIText.trackVideo
            ("\(name) \(counts[row.track.kind] ?? 1)" as NSString)
                .draw(at: NSPoint(x: 12, y: row.y + row.height / 2 - 7), withAttributes: Self.label)
        }
    }

    private func drawRuler(_ l: TimelineLayout) {
        let (step, marks) = l.ticks(width: clipWidth)
        Theme.border.setFill()
        for t in marks {
            let x = scale.x(t).rounded()
            NSRect(x: x, y: TimelineMetrics.ruler - 6, width: 1, height: 6).fill()
            (Timecode.ruler(t, step: step, frame: l.slice.frame) as NSString).draw(at: NSPoint(x: x + 3, y: 4), withAttributes: Self.rulerLabel)
        }
    }

    private func color(for item: SliceClip) -> NSColor {
        item.clip.title != nil ? Self.textColor : Self.videoColor
    }

    private func drawClip(_ box: ClipBox, held: Bool) {
        let r = box.rect.insetBy(dx: 0, dy: 1)
        let id = box.item.clip.id
        if held {
            // 原位置留虚线框
            let path = NSBezierPath(rect: r.insetBy(dx: 0.5, dy: 0.5))
            path.setLineDash([4, 3], count: 2, phase: 0)
            Theme.muted.setStroke()
            path.stroke()
            return
        }
        var fill = color(for: box.item)
        if box.count == 1, id == hover { fill = fill.blended(withFraction: 0.12, of: .white) ?? fill }
        fill.setFill()
        if r.width > 6 {
            NSBezierPath(roundedRect: r, xRadius: 3, yRadius: 3).fill()
        } else {
            r.fill()
        }
        guard box.count == 1 else { return }
        if r.width > 40 {
            let text = NSRect(x: max(r.minX, 0) + 6, y: r.minY + 4, width: r.maxX - max(r.minX, 0) - 12, height: 14)
            (box.item.name as NSString).draw(with: text, options: [.usesLineFragmentOrigin], attributes: Self.label)
        }
        if id == selection {
            NSColor.white.setStroke()
            let path = NSBezierPath(rect: r.insetBy(dx: 1, dy: 1))
            path.lineWidth = 2
            path.stroke()
            drawKeys(box.item.clip, in: r)
        }
    }

    /// 选中片段的关键帧：底边上的小菱形（各项合在一起，挨得不到 3 点的只画一个）。只找看得见的那一段，按 3 点
    /// 跳着找，花的工夫由视图宽度决定。
    private func drawKeys(_ c: Clip, in r: NSRect) {
        let y = r.maxY - 7, d: CGFloat = 4
        let from = scale.time(max(r.minX, 0) - d), to = scale.time(min(r.maxX, clipWidth) + d) + 1
        Theme.warning.setFill()
        for t in EffectField.keyTimes(c, from: from, to: to, gap: scale.ticks(3)) {
            let x = scale.x(t).rounded()
            let p = NSBezierPath()
            p.move(to: NSPoint(x: x, y: y - d))
            p.line(to: NSPoint(x: x + d, y: y))
            p.line(to: NSPoint(x: x, y: y + d))
            p.line(to: NSPoint(x: x - d, y: y))
            p.close()
            p.fill()
        }
    }

    /// 拖着的半透明块，或裁切后的样子（边缘高亮、新时长）；再加吸附线。
    private func drawHeld(_ g: HeldClip, rows: [TrackRow]) {
        let c = g.item.clip
        if g.part == .body {
            guard let row = rows.first(where: { $0.track.id == g.target }) else { return }
            let x0 = scale.x(g.start), x1 = scale.x(g.start + c.duration)
            let r = NSRect(x: x0, y: row.y + 1, width: max(x1 - x0, 1), height: row.height - 2)
            (g.blocked ? Theme.destructive : color(for: g.item)).withAlphaComponent(0.6).setFill()
            NSBezierPath(roundedRect: r, xRadius: 3, yRadius: 3).fill()
            NSColor.white.setStroke()
            NSBezierPath(rect: r.insetBy(dx: 1, dy: 1)).stroke()
        } else if let row = rows.first(where: { $0.track.id == g.track }) {
            let inEdge = g.part == .inEdge
            let start = inEdge && !ripple ? c.start + g.by : c.start
            let length = c.duration + (inEdge ? -g.by : g.by)
            let x0 = scale.x(start), x1 = scale.x(start + length)
            let r = NSRect(x: x0, y: row.y + 1, width: max(x1 - x0, 1), height: row.height - 2)
            color(for: g.item).setFill()
            NSBezierPath(roundedRect: r, xRadius: 3, yRadius: 3).fill()
            Theme.warning.setFill()
            NSRect(x: inEdge ? r.minX : r.maxX - 2, y: r.minY, width: 2, height: r.height).fill()
            let text = "\(UIText.propDuration) \(Timecode.string(length, frame: g.item.frame))" as NSString
            text.draw(at: NSPoint(x: max(r.minX, 0) + 6, y: r.maxY - 16), withAttributes: Self.label)
        }
    }

    /// 吸附线：贯穿刻度尺和轨道。
    private func drawGuide() {
        guard let guide = held?.guide else { return }
        Self.guideColor.setFill()
        NSRect(x: scale.x(guide).rounded() - 0.5, y: 0, width: 1.5, height: bounds.height).fill()
    }

    private func drawPlayhead() {
        let x = scale.x(playhead).rounded()
        guard x >= -6, x <= clipWidth + 6 else { return }
        NSColor.white.setFill()
        NSRect(x: x - 0.5, y: 0, width: 1, height: bounds.height).fill()
        let handle = NSBezierPath()
        handle.move(to: NSPoint(x: x - 5, y: 0))
        handle.line(to: NSPoint(x: x + 5, y: 0))
        handle.line(to: NSPoint(x: x + 5, y: 10))
        handle.line(to: NSPoint(x: x, y: 15))
        handle.line(to: NSPoint(x: x - 5, y: 10))
        handle.close()
        handle.fill()
    }
}
