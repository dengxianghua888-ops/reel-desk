// 测试素材：8 秒 4K 样片（外盘固定目录，只读），加 ffmpeg 现造的几秒小样（放在这次运行的 TMPDIR 里）。
// 小样每种只造一次，几个测试并行要同一种时共用。
import Foundation
import Kernel

struct SampleError: Error, CustomStringConvertible {
    let description: String
}

enum Env {
    static func value(_ key: String) -> String? {
        ProcessInfo.processInfo.environment[key].flatMap { $0.isEmpty ? nil : $0 }
    }
    static var fixtures: URL {
        URL(fileURLWithPath: value("EDITING_AGENT_FIXTURES") ?? "/Volumes/硬盘/剪辑agent/.local-ci/fixtures/sprint-20261209")
    }
    static var ffmpeg: String { value("EDITING_AGENT_FFMPEG") ?? "/Users/dengxianghua/.local/bin/ffmpeg" }
    static var python: String { value("EDITING_AGENT_PYTHON") ?? "/usr/bin/python3" }

    /// 这次运行的临时目录（test-media.sh 指到外盘）。没有 TMPDIR 就报错，不退回 /tmp。
    static func scratch(_ name: String) throws -> URL {
        guard let base = value("TMPDIR") else { throw SampleError(description: "没有 TMPDIR；请用 native/scripts/test-media.sh 跑") }
        let dir = URL(fileURLWithPath: base).appendingPathComponent("media-\(name)-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

/// 跑一个外部程序，等它结束；非零退出时带上 stderr 尾巴。逐帧解码也可要求 stderr 为空。
@discardableResult
func run(_ exe: String, _ args: [String], requireSilentStderr: Bool = false) async throws -> Data {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    let out = Pipe(), err = Pipe()
    p.standardOutput = out
    p.standardError = err
    let done = AsyncStream<Void>.makeStream()
    p.terminationHandler = { _ in done.continuation.finish() }
    try p.run()
    async let stdout = Task.detached { out.fileHandleForReading.readDataToEndOfFile() }.value
    async let stderr = Task.detached { err.fileHandleForReading.readDataToEndOfFile() }.value
    for await _ in done.stream {}
    let (o, e) = await (stdout, stderr)
    guard p.terminationStatus == 0, !requireSilentStderr || e.isEmpty else {
        let tail = String(decoding: e.suffix(2000), as: UTF8.self)
        let reason = p.terminationStatus == 0 ? "报告解码错误" : "退出码 \(p.terminationStatus)"
        throw SampleError(description: "\((exe as NSString).lastPathComponent) \(reason)：\(tail)")
    }
    return o
}

enum Sample: String, CaseIterable, Sendable {
    /// 640×360 H.264（无 B 帧，关键帧每 0.5 秒），变帧（41.7 / 25 毫秒交替），6 秒；
    /// 48k 单声道 440 Hz 正弦 AAC，第 94 包（96256 个采样，asetpts 里的 N 是已过的采样数）后时间戳空 512 个采样（和 10 分钟样片的空洞同一种）。
    case edit
    /// 640×360 H.264 30 帧 2 秒，显示时逆时针转 90 度；44.1k 双声道 AAC。
    case rotated
    /// 320×180 HEVC Main10，带 HLG / BT.2020 标记，25 帧 1 秒，没有声音。
    case hlg
    /// 只有声音的 WAV：48k 单声道 16 位 PCM，3 秒；前 24000 个采样是 0，之后是 0.25 × cos(2π·440·t)（第 24000 个是 0.25）。
    case tone

    static let editGapAt = 94.0 * 1024 / 48000   // 空洞起点（秒），约 2.005
    static let editGap = 512.0 / 48000          // 空洞长（秒）

    /// 外盘的 8 秒 4K 样片：HEVC Main10、变帧、矩阵 BT.2020、48k 单声道 AAC。只读。
    static var fourK: URL { Env.fixtures.appendingPathComponent("sample-4k-8s.mov") }

    var arguments: [String] {
        let lavfi = ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi"]
        switch self {
        case .edit:
            return lavfi + ["-i", "testsrc2=size=640x360:rate=30:duration=6",
                            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=6",
                            "-af", "asetnsamples=n=1024:p=0,asetpts='PTS+gte(N\\,96256)*512/SR/TB'",
                            "-vf", "settb=1/90000,setpts='(N+0.25*mod(N\\,2))/30/TB'",
                            "-fps_mode", "passthrough", "-enc_time_base:v", "1/90000", "-video_track_timescale", "90000",
                            "-c:v", "libx264", "-preset", "ultrafast", "-bf", "0", "-g", "15", "-pix_fmt", "yuv420p",
                            "-c:a", "aac", "-b:a", "128k"]
        case .rotated:
            return lavfi + ["-i", "testsrc2=size=640x360:rate=30:duration=2",
                            "-f", "lavfi", "-i", "sine=frequency=330:sample_rate=44100:duration=2", "-ac", "2",
                            "-c:v", "libx264", "-preset", "ultrafast", "-bf", "0", "-g", "30", "-pix_fmt", "yuv420p",
                            "-c:a", "aac"]
        case .hlg:
            return lavfi + ["-i", "testsrc2=size=320x180:rate=25:duration=1",
                            "-c:v", "libx265", "-preset", "ultrafast", "-pix_fmt", "yuv420p10le",
                            "-x265-params", "log-level=error:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc",
                            "-color_primaries", "bt2020", "-color_trc", "arib-std-b67", "-colorspace", "bt2020nc",
                            "-tag:v", "hvc1"]
        case .tone:
            return lavfi + ["-i", "aevalsrc=exprs='if(gte(n\\,24000)\\,0.25*cos(2*PI*440*t)\\,0)':s=48000:d=3", "-c:a", "pcm_s16le"]
        }
    }

    func url() async throws -> URL { try await SampleFactory.shared.make(self) }
}

actor SampleFactory {
    static let shared = SampleFactory()
    private var made: [Sample: Task<URL, Error>] = [:]

    func make(_ s: Sample) async throws -> URL {
        if let t = made[s] { return try await t.value }
        let t = Task<URL, Error> {
            let dir = try Env.scratch("sample")
            let out = dir.appendingPathComponent(s.rawValue + (s == .tone ? ".wav" : ".mov"))
            if s == .rotated {
                let plain = dir.appendingPathComponent("plain.mp4")
                try await run(Env.ffmpeg, s.arguments + [plain.path])
                try await run(Env.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y", "-display_rotation", "90",
                                           "-i", plain.path, "-c", "copy", out.path])
            } else {
                try await run(Env.ffmpeg, s.arguments + [out.path])
            }
            return out
        }
        made[s] = t
        return try await t.value
    }
}

let second = TimeBase.perSecond

/// 秒 → flick（测试里写起来方便）。
func ticks(_ seconds: Double) -> Ticks { Ticks((seconds * Double(second)).rounded()) }
