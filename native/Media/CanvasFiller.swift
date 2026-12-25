// 合成底轨用随包的一秒黑片撑满时间线；合成指令不取这条轨的画面。
import AVFoundation
import CoreMedia
import CryptoKit
import Foundation

enum CanvasFiller {
    // App 的资源目录以及命令行测试程序旁的 Resources 均由构建脚本安装。
    private static let movie = Result {
        let bundle = Bundle.main
        let resources = bundle.bundleURL.pathExtension == "app" ? bundle.resourceURL
            : bundle.executableURL?.deletingLastPathComponent().appendingPathComponent("Resources", isDirectory: true)
        guard let resources else { throw MediaError.failed("找不到合成底片资源目录") }
        return try movieURL(in: resources)
    }

    static func movieURL(in resources: URL) throws -> URL {
        let url = resources.appendingPathComponent("Media/canvas-black-1.mov", isDirectory: false)
        let expected = "715fdadfa4a86cf50daa84bacb0e203c5820040306221867a2fe1a7eec3722b9"
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true, info.fileSize == 777,
              let bytes = try? Data(contentsOf: url),
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == expected else {
            throw MediaError.failed("合成底片资源缺失或损坏：canvas-black-1.mov")
        }
        return url
    }

    /// 往空的合成视频轨 `track` 里铺 [0, duration) 的底。
    static func lay(_ track: AVMutableCompositionTrack, until duration: CMTime, catalog: SourceCatalog) async throws {
        guard let video = try await catalog.source(try movie.get()).video else {
            throw MediaError.failed("合成底片没有画面")
        }
        let second = CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 1))
        do {
            try track.insertTimeRange(second, of: video, at: .zero)
        } catch {
            throw MediaError.failed("合成底片放不进去：\(error.localizedDescription)")
        }
        track.scaleTimeRange(second, toDuration: duration)
    }
}
