// 文档模型和命令：只依赖标准库（不认识界面和媒体框架）。
// 时间单位是 1/600 秒（tick），和系统媒体框架常用的时间刻度一致。
import Foundation

let ticksPerSecond: Int64 = 600

struct MediaRef: Codable {
    var id: Int
    var path: String
    var size: Int64
    var mtime: Double
    var duration: Int64
}

enum TrackKind: String, Codable { case video, audio, text }

struct Clip: Codable, Equatable {
    var id: Int
    var start: Int64      // 时间线上的起点
    var duration: Int64
    var sourceIn: Int64   // 素材里的入点
    var media: Int        // MediaRef.id；文字片段为 0
    var label: String
    var end: Int64 { start + duration }
}

struct Track: Codable {
    var id: Int
    var kind: TrackKind
    var name: String
    var clips: [Clip]
}

struct Project: Codable {
    var id: Int64
    var name: String
    var playhead: Int64
    var nextClipId: Int
    var media: [MediaRef]
    var tracks: [Track]

    var duration: Int64 { tracks.map { $0.clips.last?.end ?? 0 }.max() ?? 0 }
    var clipCount: Int { tracks.reduce(0) { $0 + $1.clips.count } }

    /// 主轨：第一条视频轨。
    var mainTrackIndex: Int? { tracks.firstIndex { $0.kind == .video } }

    func clipIndex(track ti: Int, at t: Int64) -> Int? {
        tracks[ti].clips.firstIndex { $0.start <= t && t < $0.end }
    }
}

/// 命令：改工程的唯一入口。日志里存的就是它。
enum Command: Codable, Equatable {
    case split(track: Int, clip: Int, at: Int64)
    case rename(track: Int, clip: Int, label: String)

    var name: String {
        switch self {
        case .split: return "split"
        case .rename: return "rename"
        }
    }
}

enum CommandError: Error { case noSuchTrack, noSuchClip, outOfRange }

extension Project {
    /// 执行一条命令，返回受影响的片段 id。
    @discardableResult
    mutating func apply(_ cmd: Command) throws -> [Int] {
        switch cmd {
        case let .split(trackId, clipId, at):
            guard let ti = tracks.firstIndex(where: { $0.id == trackId }) else { throw CommandError.noSuchTrack }
            guard let ci = tracks[ti].clips.firstIndex(where: { $0.id == clipId }) else { throw CommandError.noSuchClip }
            var left = tracks[ti].clips[ci]
            guard left.start < at, at < left.end else { throw CommandError.outOfRange }
            let cut = at - left.start
            var right = left
            right.id = nextClipId
            nextClipId += 1
            right.start = at
            right.duration = left.duration - cut
            right.sourceIn = left.sourceIn + cut
            left.duration = cut
            tracks[ti].clips[ci] = left
            tracks[ti].clips.insert(right, at: ci + 1)
            return [left.id, right.id]
        case let .rename(trackId, clipId, label):
            guard let ti = tracks.firstIndex(where: { $0.id == trackId }) else { throw CommandError.noSuchTrack }
            guard let ci = tracks[ti].clips.firstIndex(where: { $0.id == clipId }) else { throw CommandError.noSuchClip }
            tracks[ti].clips[ci].label = label
            return [clipId]
        }
    }
}

/// 造一个「真实形态」的作品：4 条轨道（字幕、主视频、人声、音乐），片段引用同一条素材。
/// clipsPerTrack 依次对应四条轨道。用固定种子，结果可复现。
func makeProject(id: Int64, name: String, media: MediaRef, clipsPerTrack: [Int], seed: UInt64) -> Project {
    var rng = seed
    func next() -> UInt64 { rng = rng &* 6364136223846793005 &+ 1442695040888963407; return rng >> 33 }
    let layout: [(TrackKind, String)] = [(.text, "字幕"), (.video, "主视频"), (.audio, "人声"), (.audio, "音乐")]
    var nextId = 1
    var tracks: [Track] = []
    let mainCount = max(clipsPerTrack[1], 1)
    // 主轨平均 4.5 秒一段；其他轨道铺满同样长度
    let total = Int64(mainCount) * Int64(4.5 * Double(ticksPerSecond))
    for (k, (kind, tname)) in layout.enumerated() {
        let n = max(clipsPerTrack[k], 1)
        var clips: [Clip] = []
        var cursor: Int64 = 0
        let avg = total / Int64(n)
        for i in 0..<n {
            let jitter = Int64(next() % UInt64(max(avg / 2, 1))) - avg / 4
            var dur = max(avg + jitter, ticksPerSecond / 2)
            if i == n - 1 { dur = max(total - cursor, ticksPerSecond / 2) }
            let maxIn = max(media.duration - dur - ticksPerSecond, 1)
            let sourceIn = kind == .text ? 0 : Int64(next() % UInt64(maxIn))
            let label = kind == .text ? "第 \(i + 1) 句字幕" : "\(tname) \(i + 1)"
            clips.append(Clip(id: nextId, start: cursor, duration: dur, sourceIn: sourceIn,
                              media: kind == .text ? 0 : media.id, label: label))
            nextId += 1
            cursor += dur
        }
        tracks.append(Track(id: k + 1, kind: kind, name: tname, clips: clips))
    }
    var p = Project(id: id, name: name, playhead: 0, nextClipId: nextId, media: [media], tracks: tracks)
    // 播放头放在时间线 61.8% 处的主轨片段中间，不落在刀口上
    if let mi = p.mainTrackIndex, let ci = p.clipIndex(track: mi, at: total * 618 / 1000) {
        let c = p.tracks[mi].clips[ci]
        p.playhead = c.start + c.duration / 3
    }
    return p
}
