// 时间线几何：时间↔横坐标、切片和二分、命中测试、吸附、拖动和裁切的夹取、剃刀；1 万片段时量一次可见区
// 重绘（切片加布局）和一次命中测试的耗时。文档在内存里直接套命令造，不开引擎。
import CoreGraphics
import Foundation
import Kernel
import Testing

private let second = TimeBase.perSecond

/// 一条视频轨 v1：n 个 1 秒的片段，间隔 `gap`；`text` 为真时再加一条文字轨 t1，一段 0–2 秒的标题。
private func timelineDoc(clips n: Int, gap: Ticks = 0, text: Bool = false) throws -> Document {
    var doc = Document()
    let f = try sample("片段素材.mov", bytes: 256)
    _ = try ImportAsset(id: "a", identity: try FileIdentity.read(f.path), media: eightSeconds).apply(to: &doc)
    for i in 0..<n {
        let c = Clip(id: "c\(i)", asset: "a", sourceIn: second, sourceOut: 2 * second, start: Ticks(i) * (second + gap))
        _ = try InsertClip(track: "v1", clip: c).apply(to: &doc)
    }
    if text {
        let title = Title(text: "标题", size: 80)
        _ = try AddText(track: "t1", id: "txt", start: 0, end: 2 * second, title: title).apply(to: &doc)
    }
    return doc
}

private let tenThousand: Document = try! timelineDoc(clips: 10_000)

/// 跑 `n` 次取中位，毫秒。
private func medianMs(_ n: Int = 9, _ body: () -> Void) -> Double {
    let clock = ContinuousClock()
    let runs = (0..<n).map { _ in
        let d = clock.measure(body)
        return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }.sorted()
    return runs[n / 2]
}

@Suite struct TimelineScaleTests {
    @Test func timeAndPointsRoundTrip() {
        let s = TimelineScale(origin: 10 * second, pointsPerSecond: 100)
        #expect(s.x(10 * second) == 0 && s.x(11 * second) == 100)
        #expect(s.time(250) == 12 * second + second / 2)
        #expect(s.visible(width: 300) == (10 * second)..<(13 * second))
    }

    @Test func zoomKeepsTheTimeUnderTheCursor() {
        let s = TimelineScale(origin: 4 * second, pointsPerSecond: 50)
        let z = s.zoomed(by: 2, at: 100)
        #expect(z.pointsPerSecond == 100 && z.time(100) == s.time(100))
        // 不缩到 0 之前
        #expect(TimelineScale(origin: 0, pointsPerSecond: 50).zoomed(by: 0.5, at: 10).origin == 0)
        #expect(TimelineScale.fit(duration: 20 * second, width: 1000).pointsPerSecond == 1000 * 0.95 / 20)
    }

    @Test func timecode() {
        #expect(Timecode.string(3723 * second + 12 * (second / 25), frame: second / 25) == "01:02:03:12")
        #expect(Timecode.ruler(65 * second, step: second, frame: second / 30) == "1:05")
        #expect(Timecode.ruler(3725 * second, step: 5 * second, frame: second / 30) == "1:02:05")
        #expect(Timecode.ruler(5 * second + 12 * (second / 30), step: second / 10, frame: second / 30) == "0:05:12")
        #expect(Timecode.ruler(5 * second + 45 * (second / 60), step: second / 60, frame: second / 60) == "0:05:45")
    }
}

@Suite struct TimelineSliceTests {
    @Test func sliceHoldsExactlyTheClipsTouchingTheRange() throws {
        let doc = try timelineDoc(clips: 50, gap: second / 2, text: true)
        let all = doc.tracks[0].clips
        for (lo, hi) in [(0.0, 3.0), (7.2, 9.9), (40.0, 80.0), (100.0, 120.0)] {
            let range = Ticks(lo * Double(second))..<Ticks(hi * Double(second))
            let slice = TimelineSlice.make(doc, range: range, columns: 1000)
            let want = all.filter { $0.end > range.lowerBound && $0.start < range.upperBound }.map(\.id)
            #expect(slice.tracks[0].clips.map(\.clip.id) == want)
            #expect(!slice.tracks[0].sampled)
        }
        let slice = TimelineSlice.make(doc, range: 0..<(5 * second), columns: 500)
        #expect(slice.tracks.map(\.kind) == [.video, .text])
        #expect(slice.tracks[1].clips.first?.name == "标题")
        #expect(slice.tracks[0].clips.first?.name == "片段素材.mov")
        #expect(slice.tracks[0].clips.first?.sourceLength == eightSeconds.duration)
        #expect(slice.duration == 49 * (second + second / 2) + second)
    }

    /// 缩得很小时每列只取一个代表：切片大小跟视口宽度走，不跟片段数走。
    @Test func denseRangesAreSampledPerColumn() {
        let slice = TimelineSlice.make(tenThousand, range: 0..<(10_000 * second), columns: 800)
        let clips = slice.tracks[0].clips
        #expect(slice.tracks[0].sampled)
        #expect(clips.count <= 800 && clips.count > 700)
        #expect(zip(clips, clips.dropFirst()).allSatisfy { $0.clip.start < $1.clip.start })
    }
}

@Suite struct TimelineLayoutTests {
    private func layout(_ doc: Document, _ scale: TimelineScale) -> TimelineLayout {
        TimelineLayout(slice: TimelineSlice.make(doc, range: TimelineSlice.wanted(for: scale.visible(width: 1000)),
                                                 columns: 3000), scale: scale)
    }

    @Test func hitsBodyEdgesRulerAndEmpty() throws {
        let doc = try timelineDoc(clips: 4, gap: second, text: true)
        let l = layout(doc, TimelineScale(origin: 0, pointsPerSecond: 100))
        let y = TimelineMetrics.ruler + 10
        // c1 在 2–3 秒，即 200–300 点
        #expect(l.hit(CGPoint(x: 250, y: y)) == .clip(track: "v1", id: "c1", part: .body))
        #expect(l.hit(CGPoint(x: 202, y: y)) == .clip(track: "v1", id: "c1", part: .inEdge))
        #expect(l.hit(CGPoint(x: 303, y: y)) == .clip(track: "v1", id: "c1", part: .outEdge))
        #expect(l.hit(CGPoint(x: 150, y: y)) == .empty(track: "v1", at: second + second / 2))
        #expect(l.hit(CGPoint(x: 50, y: 5)) == .ruler(second / 2))
        let textY = TimelineMetrics.ruler + TimelineMetrics.videoRow + TimelineMetrics.rowGap + 5
        #expect(l.hit(CGPoint(x: 100, y: textY)) == .clip(track: "t1", id: "txt", part: .body))
        #expect(l.visible(width: 450).map(\.item.clip.id) == ["c0", "c1", "c2", "txt"])
    }

    /// 两段挨着（剪过一刀）：剪点左边是前一段的出点，右边是后一段的入点，两边都够得着。
    @Test func adjacentClipsEachKeepTheirOwnHandle() throws {
        let l = layout(try timelineDoc(clips: 3), TimelineScale(origin: 0, pointsPerSecond: 100))
        let y = TimelineMetrics.ruler + 10
        // c0 在 0–100 点，c1 在 100–200 点
        #expect(l.hit(CGPoint(x: 97, y: y)) == .clip(track: "v1", id: "c0", part: .outEdge))
        #expect(l.hit(CGPoint(x: 100, y: y)) == .clip(track: "v1", id: "c1", part: .inEdge))
        #expect(l.hit(CGPoint(x: 104, y: y)) == .clip(track: "v1", id: "c1", part: .inEdge))
        #expect(l.hit(CGPoint(x: 150, y: y)) == .clip(track: "v1", id: "c1", part: .body))
        #expect(l.hit(CGPoint(x: 196, y: y)) == .clip(track: "v1", id: "c1", part: .outEdge))
        #expect(l.hit(CGPoint(x: 203, y: y)) == .clip(track: "v1", id: "c2", part: .inEdge))
    }

    /// 轨道多了放不下：竖着滚，刻度尺不动；滚到底最后一条轨道点得到，滚动有上下限。
    @Test func tracksScrollVerticallyUnderTheRuler() throws {
        var doc = try timelineDoc(clips: 1)
        for i in 1...8 {
            _ = try AddText(track: "t\(i)", id: "x\(i)", start: 0, end: second,
                            title: Title(text: "字", size: 80), x: 500, y: 500).apply(to: &doc)
        }
        var l = layout(doc, TimelineScale(origin: 0, pointsPerSecond: 100))
        let height: CGFloat = 200
        #expect(try #require(l.rows.last).y > height)  // 不滚够不着
        let most = l.maxScroll(height: height)
        #expect(most == TimelineMetrics.ruler + l.contentHeight - height)
        l.scrollY = most
        let last = try #require(l.rows.last)
        #expect(last.y + last.height + TimelineMetrics.rowGap == height)
        #expect(l.hit(CGPoint(x: 50, y: last.y + 5)) == .clip(track: "t8", id: "x8", part: .body))
        #expect(l.hit(CGPoint(x: 50, y: 5)) == .ruler(second / 2))  // 刻度尺不跟着滚
        #expect(l.row(at: TimelineMetrics.ruler - 1) == nil)        // 滚到刻度尺底下的行点不到
        #expect(l.maxScroll(height: 2000) == 0)
    }

    @Test func rulerMarksAreAtLeastSixtyPointsApart() throws {
        let l = layout(try timelineDoc(clips: 1), TimelineScale(origin: 0, pointsPerSecond: 25))
        // 1000 点是 40 秒；每秒 25 点时，隔 60 点以上最小的一档是 5 秒（125 点）
        let (step, marks) = l.ticks(width: 1000)
        #expect(step == 5 * second)
        #expect(marks == stride(from: 0, to: 40 * second, by: Int(5 * second)).map { $0 })
    }
}

@Suite struct TimelineEditTests {
    private let scale = TimelineScale(origin: 0, pointsPerSecond: 100)

    private func item(_ doc: Document, _ id: String) -> SliceClip {
        TimelineSlice.make(doc, range: 0..<(100 * second), columns: 3000).clip(id)!.clip
    }

    @Test func moveSnapsTheNearerEdgeAndQuantizesToFrames() throws {
        let doc = try timelineDoc(clips: 3, gap: second)           // c0 0–1，c1 2–3，c2 4–5
        let slice = TimelineSlice.make(doc, range: 0..<(100 * second), columns: 3000)
        let snapper = Snapper(slice: slice, excluding: "c1", playhead: 7 * second)
        let c1 = item(doc, "c1")
        // 往左 95 点：起点到 1.05 秒，离 c0 的终点 1 秒只差 5 点，贴上
        #expect(TimelineEdit.move(c1, dx: -95, scale: scale, snapper: snapper) == (start: second, guide: second))
        // 不吸附：按帧（1/25 秒）取整
        let free = TimelineEdit.move(c1, dx: -95, scale: scale, snapper: nil)
        #expect(free.guide == nil && free.start % (second / 25) == 0)
        // 往右 395 点：终点到 6.95 秒，贴到播放头 7 秒
        #expect(TimelineEdit.move(c1, dx: 395, scale: scale, snapper: snapper) == (start: 6 * second, guide: 7 * second))
        // 不到 0 之前
        #expect(TimelineEdit.move(c1, dx: -900, scale: scale, snapper: nil).start == 0)
    }

    @Test func trimIsClampedByNeighborsSourceAndOneFrame() throws {
        let doc = try timelineDoc(clips: 3, gap: second)
        let track = TimelineSlice.make(doc, range: 0..<(100 * second), columns: 3000).tracks[0]
        let c1 = item(doc, "c1")                                   // 素材 [1, 2) 秒，8 秒长
        let n = TimelineEdit.neighbors(of: "c1", in: track)
        #expect(n.before == second && n.after == 4 * second)
        let frame = second / 25
        // 出点往后拉 3 秒：不波纹时压到 c2（4 秒），夹到 1 秒
        #expect(TimelineEdit.trim(c1, edge: .outEdge, dx: 300, ripple: false, neighbors: n, scale: scale, snapper: nil).by == second)
        // 波纹时只受素材长限制（出点 2 秒 → 最多到 8 秒）
        #expect(TimelineEdit.trim(c1, edge: .outEdge, dx: 900, ripple: true, neighbors: n, scale: scale, snapper: nil).by == 6 * second)
        // 入点往前：素材入点只有 1 秒可放
        #expect(TimelineEdit.trim(c1, edge: .inEdge, dx: -300, ripple: true, neighbors: n, scale: scale, snapper: nil).by == -second)
        // 不波纹时还不能压到 c0 的终点（1 秒）
        #expect(TimelineEdit.trim(c1, edge: .inEdge, dx: -300, ripple: false, neighbors: n, scale: scale, snapper: nil).by == -second)
        // 至少留一帧
        #expect(TimelineEdit.trim(c1, edge: .inEdge, dx: 500, ripple: false, neighbors: n, scale: scale, snapper: nil).by == second - frame)
        #expect(TimelineEdit.trim(c1, edge: .outEdge, dx: -500, ripple: false, neighbors: n, scale: scale, snapper: nil).by == frame - second)
    }

    /// 静图登记 3 秒，出点能拖到 20 秒，内核也收；普通视频仍夹在素材时长（8 秒）。
    @Test func stillsStretchPastTheirDefaultLength() throws {
        var doc = try timelineDoc(clips: 1)
        var photo = eightSeconds
        (photo.still, photo.hasAudio, photo.frameDuration, photo.duration) = (true, false, 0, 3 * second)
        _ = try ImportAsset(id: "p", identity: try FileIdentity.read(try sample("照片.png", bytes: 64).path), media: photo).apply(to: &doc)
        _ = try InsertClip(track: "v2", clip: Clip(id: "p1", asset: "p", sourceIn: 0, sourceOut: 3 * second, start: 0)).apply(to: &doc)
        let by = { (id: String) in
            TimelineEdit.trim(item(doc, id), edge: .outEdge, dx: 1700, ripple: false, neighbors: (nil, nil), scale: scale, snapper: nil).by
        }
        #expect(by("p1") == 17 * second && by("c0") == 6 * second)
        _ = try TrimClip(clip: "p1", edge: .outPoint, by: by("p1"), ripple: false).apply(to: &doc)
        #expect(doc.track("v2")?.end == 20 * second)
    }

    @Test func razorSplitsInsideOnFrames() throws {
        let doc = try timelineDoc(clips: 2, gap: second)
        let c1 = item(doc, "c1")                                   // 2–3 秒
        // 2.6 秒处是片段里第 15 帧（每帧 1/25 秒）；2.5 秒是 12.5 帧，取整到 13 帧
        #expect(TimelineEdit.split(c1, x: 260, scale: scale) == 2 * second + 15 * (second / 25))
        #expect(TimelineEdit.split(c1, x: 250, scale: scale) == 2 * second + 13 * (second / 25))
        #expect(TimelineEdit.split(c1, x: 200.5, scale: scale) == nil)   // 取整后落在起点上
        #expect(TimelineEdit.split(c1, x: 350, scale: scale) == nil)
        // 帧格从时间线 0 起：起点不在帧格上的片段，剃刀、拖动也对到帧格上
        var off = c1
        off.clip.start = 2 * second + second / 100
        #expect(TimelineEdit.split(off, x: 260, scale: scale) == 2 * second + 15 * (second / 25))
        #expect(TimelineEdit.move(off, dx: 100, scale: scale, snapper: nil).start == 3 * second)
        // 按 S 切在剃刀同一处
        let one = TimelineSlice(range: 0..<(9 * second), tracks: [SliceTrack(id: "v1", kind: .video, clips: [off], sampled: false)],
                                duration: 9 * second)
        #expect(TimelineIntent.split(at: 2 * second + 15 * (second / 25), selected: "c1", in: one)
                == .split(clip: "c1", offset: 15 * (second / 25) - second / 100))
    }
}

/// 不变量第 1 条：1 万片段的工程，重切、可见区重绘的布局、命中测试的耗时由视图宽度决定，不随片段数涨。
/// 两种缩放：放大到看得见十几个片段；缩到最小、1 万个全在视口里。
@Suite struct TimelineScaleWithTenThousandClipsTests {
    private let width: CGFloat = 1200

    private func measure(_ scale: TimelineScale, _ label: String) -> (boxes: [ClipBox], hit: TimelineHit) {
        let range = TimelineSlice.wanted(for: scale.visible(width: width))
        var slice = TimelineSlice.empty
        let sliceMs = medianMs { slice = TimelineSlice.make(tenThousand, range: range, columns: Int(width) * 3) }
        let layout = TimelineLayout(slice: slice, scale: scale)
        var boxes: [ClipBox] = []
        let redrawMs = medianMs { boxes = layout.visible(width: width) }
        var hit = TimelineHit.empty(track: nil, at: 0)
        let hitMs = medianMs { hit = layout.hit(CGPoint(x: 600, y: TimelineMetrics.ruler + 20)) }
        print("1 万片段，\(label)：重切 \(sliceMs) 毫秒，可见区重绘 \(redrawMs) 毫秒，命中测试 \(hitMs) 毫秒，\(boxes.count) 块")
        // 重切在后台、只在滚出余量或缩放时做；重绘和命中在主线程、每帧都可能做（一帧 16 毫秒）
        #expect(sliceMs < 8, "重切 \(sliceMs) 毫秒")
        #expect(redrawMs < 2, "可见区重绘 \(redrawMs) 毫秒")
        #expect(hitMs < 0.1, "命中测试 \(hitMs) 毫秒")
        #expect(boxes.count <= Int(width), "\(boxes.count) 块")
        if case .clip = hit {} else { Issue.record("没点中片段：\(hit)") }
        return (boxes, hit)
    }

    @Test func zoomedInSeesAFewClips() {
        let (boxes, _) = measure(TimelineScale(origin: 5000 * second, pointsPerSecond: 100), "放大")
        #expect(boxes.count == 12 && boxes.allSatisfy { $0.count == 1 })   // 12 秒宽，正好 12 个 1 秒的片段
    }

    @Test func zoomedOutSeesAllTenThousand() {
        let scale = TimelineScale.fit(duration: 10_000 * second, width: width)
        #expect(scale.visible(width: width).upperBound >= 10_000 * second)
        let (boxes, _) = measure(scale, "缩到最小")
        // 片段比像素还窄，挨着的并成一块画
        #expect(boxes.count < 10 && boxes.contains { $0.count > 100 })
    }
}
