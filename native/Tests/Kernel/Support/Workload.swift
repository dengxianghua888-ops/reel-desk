// 测试和测量共用的工作负载：根据当前文档随机生成一条一定合法的命令。
// 同一个种子、同一份文档，生成的命令完全一样。新片段 id 取自序号，跨进程、跨重开都唯一。
import Foundation
import Kernel

/// 确定性的随机数（SplitMix64）。
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

enum Workload {
    static let tracks = ["v1", "v2", "a1"]
    static let second = TimeBase.perSecond

    /// 生成下一条命令。先登记三个素材；之后片段数在 `minClips`…`maxClips` 之间来回。
    static func next(for doc: Document, seq: Int64, rng: inout SplitMix64,
                     minClips: Int = 30, maxClips: Int = 250) -> any EditCommand {
        if doc.assets.count < assets { return ImportAsset(asset: asset("a\(doc.assets.count + 1)")) }
        let n = doc.clipCount
        let roll = Int.random(in: 0..<100, using: &rng)
        if n < minClips || roll < 12 { return insert(doc, seq: seq, rng: &rng) }
        if roll < 15 { return text(doc, seq: seq, rng: &rng) }
        if n > maxClips || roll < 30 { return delete(doc, rng: &rng) }
        if roll < 55, let split = split(doc, seq: seq, rng: &rng) { return split }
        if roll < 65, let trim = trim(doc, rng: &rng) { return trim }
        if roll < 72 { return rippleDelete(doc, seq: seq, rng: &rng) }
        return move(doc, rng: &rng)
    }

    static let assets = 3

    static func asset(_ id: String) -> Asset {
        let media = MediaInfo(duration: 120 * second, width: 1920, height: 1080, frameDuration: second / 25,
                              variableFrameRate: false, codec: "avc1", bitDepth: 8, transfer: "BT.709",
                              primaries: "BT.709", matrix: "BT.709", rotation: 0, hasAudio: true)
        return Asset(id: id, path: "/片/\(id).mp4", bookmark: Data(), size: 1_000_000, modified: 1,
                     fingerprint: "f-\(id)", media: media)
    }

    /// 剪短一截（剪短一定合法）；片段太短就不剪。
    static func trim(_ doc: Document, rng: inout SplitMix64) -> TrimClip? {
        let (_, clip) = randomClip(doc, rng: &rng)
        guard clip.duration >= 2 else { return nil }
        let cut = Ticks.random(in: 1..<clip.duration, using: &rng)
        let head = Bool.random(using: &rng)
        return TrimClip(clip: clip.id, edge: head ? .inPoint : .outPoint, by: head ? cut : -cut,
                        ripple: Bool.random(using: &rng))
    }

    /// 从某个片段里起，删一段不超过它长度的时间；一半作用于它所在的轨道，一半作用于全部轨道。
    static func rippleDelete(_ doc: Document, seq: Int64, rng: inout SplitMix64) -> RippleDelete {
        let (track, clip) = randomClip(doc, rng: &rng)
        let start = clip.start + Ticks.random(in: 0..<clip.duration, using: &rng)
        let end = start + Ticks.random(in: 1...clip.duration, using: &rng)
        return RippleDelete(start: start, end: end, tracks: Bool.random(using: &rng) ? [track] : [],
                            newID: "r\(seq)")
    }

    /// 在文字轨道末尾加一段标题。
    static func text(_ doc: Document, seq: Int64, rng: inout SplitMix64) -> AddText {
        let start = (doc.track("t1")?.end ?? 0) + Ticks.random(in: 0...second, using: &rng)
        return AddText(track: "t1", id: "c\(seq)", start: start,
                       end: start + Ticks.random(in: second...(5 * second), using: &rng),
                       title: Title(text: "第 \(seq) 条", size: Int.random(in: 24...96, using: &rng)), x: 500, y: 850)
    }

    static func randomClip(_ doc: Document, rng: inout SplitMix64) -> (track: String, clip: Clip) {
        let nonEmpty = doc.tracks.filter { !$0.clips.isEmpty }
        let track = nonEmpty[Int.random(in: 0..<nonEmpty.count, using: &rng)]
        return (track.id, track.clips[Int.random(in: 0..<track.clips.count, using: &rng)])
    }

    static func insert(_ doc: Document, seq: Int64, rng: inout SplitMix64) -> InsertClip {
        let track = tracks[Int.random(in: 0..<tracks.count, using: &rng)]
        let gap = Ticks.random(in: 0...(2 * second), using: &rng)
        let sourceIn = Ticks.random(in: 0...(30 * second), using: &rng)
        let length = Ticks.random(in: second...(20 * second), using: &rng)
        let clip = Clip(id: "c\(seq)", asset: "a\(Int.random(in: 1...assets, using: &rng))",
                        sourceIn: sourceIn, sourceOut: sourceIn + length,
                        start: (doc.track(track)?.end ?? 0) + gap)
        return InsertClip(track: track, clip: clip)
    }

    static func split(_ doc: Document, seq: Int64, rng: inout SplitMix64) -> SplitClip? {
        let (_, clip) = randomClip(doc, rng: &rng)
        guard clip.duration >= 2 else { return nil }
        let at = clip.start + Ticks.random(in: 1..<clip.duration, using: &rng)
        return SplitClip(clip: clip.id, at: at, newID: "c\(seq)")
    }

    static func delete(_ doc: Document, rng: inout SplitMix64) -> DeleteClip {
        let (_, clip) = randomClip(doc, rng: &rng)
        return DeleteClip(clip: clip.id, ripple: Bool.random(using: &rng))
    }

    /// 移到某条已有轨道的末尾之后（排除自己），一定不重叠。
    static func move(_ doc: Document, rng: inout SplitMix64) -> MoveClip {
        let (_, clip) = randomClip(doc, rng: &rng)
        let target = doc.tracks[Int.random(in: 0..<doc.tracks.count, using: &rng)]
        let end = target.clips.filter { $0.id != clip.id }.last?.end ?? 0
        let gap = Ticks.random(in: 0...second, using: &rng)
        return MoveClip(clip: clip.id, track: target.id, start: end + gap)
    }

    /// 生成下一步：大多是命令，偶尔撤销或重做（栈空时换成命令）。
    static func step(for doc: Document, seq: Int64, canUndo: Bool, canRedo: Bool, rng: inout SplitMix64,
                     minClips: Int = 30, maxClips: Int = 250) -> Step {
        let roll = Int.random(in: 0..<100, using: &rng)
        if roll < 6, canUndo { return .undo }
        if roll < 9, canRedo { return .redo }
        return .command(next(for: doc, seq: seq, rng: &rng, minClips: minClips, maxClips: maxClips))
    }

    /// 在 `engine` 上追加 `count` 条随机命令。
    static func run(_ engine: Engine, count: Int, seed: UInt64, maxClips: Int = 250) async throws {
        var rng = SplitMix64(seed: seed)
        for _ in 0..<count {
            let command = next(for: await engine.document(), seq: await engine.lastSeq + 1, rng: &rng,
                               minClips: min(30, maxClips / 2), maxClips: maxClips)
            _ = try await engine.perform(command, actor: "test")
        }
    }
}

enum Step {
    case command(any EditCommand)
    case undo
    case redo
}

/// FNV-1a 64 位，用来在回执里标记一条命令的内容。
func fnv1a(_ bytes: some Sequence<UInt8>) -> UInt64 {
    var h: UInt64 = 0xCBF2_9CE4_8422_2325
    for b in bytes { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01B3 }
    return h
}
