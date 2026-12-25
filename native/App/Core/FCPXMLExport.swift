import Darwin
import Foundation
import Kernel
import Synchronization

final class FCPXMLExport: Sendable {
    /// The save panel records this before asking whether to replace the file.
    struct Replacement: Equatable, Sendable {
        let url: URL
        private let device: dev_t
        private let inode: ino_t
        private let changedSeconds: Int
        private let changedNanoseconds: Int

        init?(_ url: URL) {
            let url = url.standardizedFileURL
            var entry = stat()
            guard lstat(url.path, &entry) == 0, entry.st_mode & S_IFMT == S_IFREG else { return nil }
            self.url = url
            (device, inode) = (entry.st_dev, entry.st_ino)
            (changedSeconds, changedNanoseconds) = (entry.st_ctimespec.tv_sec, entry.st_ctimespec.tv_nsec)
        }

        func isSameFile(as path: String) -> Bool {
            var entry = stat()
            return stat(path, &entry) == 0 && entry.st_dev == device && entry.st_ino == inode
        }
    }

    private enum Phase { case writing, cancelled, publishing }
    private let phase = Mutex(Phase.writing)
    let snapshot: Document

    init(snapshot: Document) { self.snapshot = snapshot }

    @MainActor static func capture(_ engine: Engine) async -> FCPXMLExport {
        // Enqueue the read from the menu action before yielding. Copy off both UI and engine queues.
        let committed = await engine.document()
        return await Task.detached { FCPXMLExport(snapshot: committed.detached()) }.value
    }

    func cancel() -> Bool {
        phase.withLock {
            guard $0 == .writing else { return false }
            $0 = .cancelled
            return true
        }
    }

    @concurrent func write(to destination: URL, replacing: Replacement? = nil,
                           using writer: @Sendable (Document, URL) async throws -> FCPXML.Result = {
                               try await FCPXML.write($0, to: $1)
                           }) async throws -> FCPXMLLossList {
        try Task.checkCancellation()
        let url = destination.standardizedFileURL
        guard url.isFileURL, url.pathExtension.lowercased() == "fcpxml" else {
            throw KernelError.invalid("请选择本地 .fcpxml 文件")
        }
        guard replacing == Replacement(url) else { throw KernelError.invalid("同名文件已存在或已变动，请重新选择保存位置") }
        let parent = url.deletingLastPathComponent()
        let path = Self.canonical(url)
        guard !snapshot.assets.values.contains(where: {
            Self.canonical(URL(fileURLWithPath: $0.path)) == path || replacing?.isSameFile(as: $0.path) == true
        }) else { throw KernelError.invalid("输出位置是已登记的原片") }
        var template = Array(parent.appendingPathComponent(".editing-agent-fcpxml-XXXXXX").path.utf8CString)
        guard let temporary = mkdtemp(&template).map({ String(cString: $0) }) else { throw Self.ioError("创建导出暂存目录") }
        let directory = URL(fileURLWithPath: temporary, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let staged = directory.appendingPathComponent("timeline.fcpxml")
        let result = try await writer(snapshot, staged)
        let fd = open(parent.path, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { throw Self.ioError("打开导出目录") }
        defer { close(fd) }
        guard replacing == Replacement(url) else { throw KernelError.invalid("导出位置已变动，请重新选择") }
        try phase.withLock {
            try Task.checkCancellation()
            guard $0 == .writing else { throw CancellationError() }
            $0 = .publishing
        }
        let published = replacing == nil ? renamex_np(staged.path, url.path, UInt32(RENAME_EXCL)) : rename(staged.path, url.path)
        guard published == 0 else { throw Self.ioError("发布 FCPXML") }
        guard fsync(fd) == 0 else { throw Self.ioError("同步导出目录") }
        return FCPXMLLossList(losses: result.losses)
    }

    private static func ioError(_ action: String) -> KernelError {
        .io("\(action)失败：\(String(cString: strerror(errno)))")
    }

    private static func canonical(_ url: URL) -> URL {
        url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent)
    }
}

struct FCPXMLLossList: Sendable {
    let losses: [FCPXML.Loss]
    let text: String

    init(losses: [FCPXML.Loss]) {
        self.losses = losses
        text = losses.isEmpty ? "没有记录到损失。" : losses.map { loss in
            let action = switch loss.action {
            case .omitted: "省略"
            case .approximated: "近似"
            case .relink: "需重新关联"
            }
            let details = [loss.track.map { "轨道 \($0)" }, loss.clip.map { "片段 \($0)" },
                           loss.mediaRef, loss.property?.rawValue].compactMap { $0 }
            return (["[\(action)]"] + details + [loss.reason]).joined(separator: " ")
        }.joined(separator: "\n")
    }
}
