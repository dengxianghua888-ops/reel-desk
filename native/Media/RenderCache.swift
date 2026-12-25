// 一个作品的渲染缓存：<作品目录>/render-cache/<键前两位>/<键>.mov，只有画面。文件在就算命中（读时再核对盖满整段）。
//
// - 能重建的东西：目录标成不进备份（isExcludedFromBackup），不碰格式升级前的留底。
// - 写：先写 `<键>.partial`，fsync，再改名成 `<键>.mov`。打开时把残留的 .partial 清掉（上次写到一半被杀）。
// - 命中时把修改时间改成现在，只给回收排先后用。
// - 回收：超过上限（默认 20 GB）按修改时间从旧到新删到上限以内；每段开写前查卷上的空闲，低于下限（默认 10 GB）先回收，
//   还不够就不写（后台停下，等下一次触发）。只看自己这个作品的目录，不扫别的作品。
// - 一个作品同一时间只开一个 RenderCache（应用里每个打开的作品一个）。
import Foundation
import Kernel
import os

public final class RenderCache: Sendable {
    public let directory: URL
    /// 这个作品的缓存最多占多少字节。
    public let limit: Int64
    /// 卷上至少留这么多空闲，低于它就不写缓存。
    public let floor: Int64
    /// 分段的目标粒度（后台渲和导出拼段用同一个）。
    public let segmentLength: Ticks
    private let free: @Sendable () -> Int64?
    /// 导出拼段开着的缓存段：现在几个、最多时几个、一共开过几次。
    private let opened = OSAllocatedUnfairLock(initialState: (now: 0, peak: 0, total: 0))

    public struct Entry: Sendable, Equatable {
        public let key: String
        public let url: URL
        public let bytes: Int64
        public let lastUse: Date
    }

    /// `projectDirectory` 是作品目录（内核 Library.projectDirectory）。`freeSpace` 默认查缓存所在卷的可用空间（测试可替换）。
    /// `segmentLength` 默认 10 秒，测试用短片时调小。
    public init(projectDirectory: URL, limit: Int64 = 20 << 30, floor: Int64 = 10 << 30,
                segmentLength: Ticks = SegmentPlan.maxLength, freeSpace: (@Sendable () -> Int64?)? = nil) throws {
        let dir = projectDirectory.appendingPathComponent("render-cache", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var marked = dir
        try marked.setResourceValues(values)
        directory = dir
        self.limit = limit
        self.floor = floor
        self.segmentLength = segmentLength
        free = freeSpace ?? {
            let v = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            return v?.volumeAvailableCapacityForImportantUsage
        }
        for f in files() where f.pathExtension == "partial" { try? FileManager.default.removeItem(at: f) }
    }

    /// 键对应的文件位置（不管在不在）。
    public func url(for key: String) -> URL {
        directory.appendingPathComponent(String(key.prefix(2)), isDirectory: true).appendingPathComponent("\(key).mov")
    }

    /// 命中就返回文件并把它记成刚用过。
    func lookup(_ key: String) -> URL? {
        let u = url(for: key)
        guard FileManager.default.fileExists(atPath: u.path) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: u.path)
        return u
    }

    func contains(_ key: String) -> Bool { FileManager.default.fileExists(atPath: url(for: key).path) }

    func pieceOpened() { opened.withLock { $0.now += 1; $0.peak = max($0.peak, $0.now); $0.total += 1 } }
    func pieceClosed() { opened.withLock { $0.now -= 1 } }
    /// 导出拼段同时开着的缓存段最多几个、一共开过几次（核对内存不随成片长度涨用）。
    var openedPieces: (peak: Int, total: Int) { opened.withLock { ($0.peak, $0.total) } }

    /// 坏了的缓存（读不出、没盖满）删掉。
    func discard(_ key: String) { try? FileManager.default.removeItem(at: url(for: key)) }

    /// 写一段之前：先按上限回收；空闲低于下限再回收。`keeping` 里的键（当前时间线的段）不回收：回收了马上又得
    /// 渲回来，没完没了。`refused` 是还不够时不写的原因，`dropped` 是删了几段。
    public func reserve(keeping: Set<String> = []) -> (refused: String?, dropped: Int) {
        let all = entries()
        var used = all.reduce(0) { $0 + $1.bytes }
        var spare = all.filter { !keeping.contains($0.key) }[...]
        var dropped = 0
        func drop() -> Int64 {
            let e = spare.removeFirst()
            try? FileManager.default.removeItem(at: e.url)
            dropped += 1
            used -= e.bytes
            return e.bytes
        }
        while used > limit, !spare.isEmpty { _ = drop() }
        if used > limit {
            return ("渲染缓存到了 \(Self.gb(limit)) 的上限，剩下的都是当前时间线的段，后面的段先不渲", dropped)
        }
        guard var space = free() else { return (nil, dropped) }
        while space < floor, !spare.isEmpty { space += drop() }
        if space < floor {
            return ("卷上只剩 \(space >> 20) MB，低于 \(Self.gb(floor)) 的下限，渲染缓存停写", dropped)
        }
        return (nil, dropped)
    }

    static func gb(_ bytes: Int64) -> String {
        bytes >= 1 << 30 ? "\(bytes >> 30) GB" : "\(max(1, bytes >> 20)) MB"
    }

    /// 写段用的临时文件和改名：写完调用 `commit`。
    func partial(for key: String) throws -> URL {
        let final = url(for: key)
        try FileManager.default.createDirectory(at: final.deletingLastPathComponent(), withIntermediateDirectories: true)
        let p = final.deletingPathExtension().appendingPathExtension("partial")
        try? FileManager.default.removeItem(at: p)
        return p
    }

    func commit(_ partial: URL, key: String) throws {
        let fd = open(partial.path, O_RDONLY)
        guard fd >= 0 else { throw MediaError.failed("缓存段打不开：\(partial.lastPathComponent)") }
        let synced = fsync(fd)
        close(fd)
        guard synced == 0 else { throw MediaError.failed("缓存段落盘失败：\(String(cString: strerror(errno)))") }
        guard rename(partial.path, url(for: key).path) == 0 else {
            throw MediaError.failed("缓存段改名失败：\(String(cString: strerror(errno)))")
        }
    }

    /// 缓存里的段，从最久没用到最近用过。
    public func entries() -> [Entry] {
        files().compactMap { f -> Entry? in
            guard f.pathExtension == "mov",
                  let v = try? f.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return nil }
            return Entry(key: f.deletingPathExtension().lastPathComponent, url: f, bytes: Int64(v.fileSize ?? 0),
                         lastUse: v.contentModificationDate ?? .distantPast)
        }
        .sorted { ($0.lastUse, $0.key) < ($1.lastUse, $1.key) }
    }

    private func files() -> [URL] {
        let fm = FileManager.default
        let shards = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return shards.flatMap { (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
    }
}
