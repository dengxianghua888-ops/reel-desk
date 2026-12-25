// 盘的物理下限（bench.sh disk）：同一块盘上，顺序读完源片、顺序写同样大小的文件（写完 fsync）、边读边写，各要几秒。
// 读写都开 F_NOCACHE、缓冲按页对齐，不经页缓存；读之前先把源片从页缓存里清掉（msync MS_INVALIDATE），
// 再用 rusage 核实真的从盘上读了这么多字节。写出来的文件测完就删。
import Darwin
import Foundation

extension MediaBench {
    /// `disk <源片> <目录> [块 KB]`
    static func disk(_ source: String, dir: String, blockKB: Int) throws {
        let block = blockKB * 1024
        let size = try fileSize(source)
        let before = residency(source)
        evict(source)
        emit(["item": "disk-cache", "file": (source as NSString).lastPathComponent, "mb": r3(mb(size)),
              "resident_before": r3(before), "resident_after_evict": r3(residency(source))])

        let r = try timed { try readAll(source, block: block) }
        emitIO("read", block: blockKB, bytes: size, seconds: r.seconds, disk: r.disk)

        let written = dir + "/disk-write-\(getpid())"
        defer { unlink(written) }
        var sync = 0.0
        let w = try timed { sync = try writeAll(written, bytes: size, block: block) }
        emitIO("write+fsync", block: blockKB, bytes: size, seconds: w.seconds, disk: w.disk, extra: ["fsync_s": r3(sync)])

        evict(written)
        let back = try timed { try readAll(written, block: block) }
        emitIO("read-back", block: blockKB, bytes: size, seconds: back.seconds, disk: back.disk)

        // 边读边写：一条线程读源片，一条线程写新文件，各自顺序；纯剪切、拼段导出就是这个样子。
        evict(source)
        let other = dir + "/disk-both-\(getpid())"
        defer { unlink(other) }
        let both = try timed { try concurrently(read: source, write: other, bytes: size, block: block) }
        emitIO("read+write", block: blockKB, bytes: 2 * size, seconds: both.seconds, disk: both.disk,
               extra: ["read_s": r3(both.value.read), "write_s": r3(both.value.write)])
    }

    /// 把 `path` 从页缓存里清掉（只丢干净的页，不写文件）。导出计时 `cold` 也用它。
    static func evict(_ path: String) {
        mapped(path) { p, len in _ = msync(p, len, MS_INVALIDATE) }
    }

    /// `path` 有多少比例在页缓存里。
    static func residency(_ path: String) -> Double {
        var fraction = 0.0
        mapped(path) { p, len in
            let page = Int(getpagesize()), pages = (len + page - 1) / page
            var vec = [CChar](repeating: 0, count: pages)
            guard mincore(p, len, &vec) == 0 else { return }
            fraction = Double(vec.filter { Int32($0) & MINCORE_INCORE != 0 }.count) / Double(pages)
        }
        return fraction
    }

    private static func mapped(_ path: String, _ body: (UnsafeMutableRawPointer, Int) -> Void) {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size > 0 else { return }
        let len = Int(st.st_size)
        guard let p = mmap(nil, len, PROT_READ, MAP_SHARED, fd, 0), p != MAP_FAILED else { return }
        defer { munmap(p, len) }
        body(p, len)
    }

    private static func fileSize(_ path: String) throws -> Int {
        var st = stat()
        guard stat(path, &st) == 0 else { throw SampleError(description: "读不到 \(path)") }
        return Int(st.st_size)
    }

    private static func mb(_ bytes: Int) -> Double { Double(bytes) / 1_048_576 }

    private static func emitIO(_ what: String, block: Int, bytes: Int, seconds: Double, disk: UInt64,
                               extra: [String: Any] = [:]) {
        var fields: [String: Any] = ["item": "disk", "op": what, "block_kb": block, "mb": r3(mb(bytes)),
                                     "seconds": r3(seconds), "mb_per_s": r3(mb(bytes) / seconds),
                                     "disk_read_mb": r3(Double(disk) / 1_048_576)]
        fields.merge(extra) { a, _ in a }
        emit(fields)
    }

    /// 计时，并记下这期间本进程真从盘上读了多少字节。
    private static func timed<T>(_ body: () throws -> T) rethrows -> (value: T, seconds: Double, disk: UInt64) {
        let d0 = diskBytesRead(), t0 = now()
        let v = try body()
        return (v, now() - t0, diskBytesRead() - d0)
    }

    private static func buffer(_ block: Int) -> UnsafeMutableRawPointer {
        let p = UnsafeMutableRawPointer.allocate(byteCount: block, alignment: Int(getpagesize()))
        memset(p, 0x5A, block)
        return p
    }

    private static func readAll(_ path: String, block: Int) throws {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw SampleError(description: "打不开 \(path)") }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        let buf = buffer(block)
        defer { buf.deallocate() }
        while true {
            let n = read(fd, buf, block)
            guard n >= 0 else { throw SampleError(description: "读 \(path) 出错（\(errno)）") }
            if n == 0 { return }
        }
    }

    /// 顺序写 `bytes` 字节，写完 fsync；返回 fsync 花的秒数。
    private static func writeAll(_ path: String, bytes: Int, block: Int) throws -> Double {
        let fd = open(path, O_CREAT | O_WRONLY | O_TRUNC, 0o600)
        guard fd >= 0 else { throw SampleError(description: "建不了 \(path)") }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        let buf = buffer(block)
        defer { buf.deallocate() }
        var left = bytes
        while left > 0 {
            let n = write(fd, buf, min(block, left))
            guard n > 0 else { throw SampleError(description: "写 \(path) 出错（\(errno)）") }
            left -= n
        }
        let t = now()
        guard fsync(fd) == 0 else { throw SampleError(description: "fsync \(path) 出错（\(errno)）") }
        return now() - t
    }

    private static func concurrently(read source: String, write path: String, bytes: Int,
                                     block: Int) throws -> (read: Double, write: Double) {
        let box = ResultBox()
        let group = DispatchGroup()
        let t0 = now()
        DispatchQueue.global().async(group: group) {
            box.set(read: Result { try readAll(source, block: block); return now() - t0 })
        }
        DispatchQueue.global().async(group: group) {
            box.set(write: Result { _ = try writeAll(path, bytes: bytes, block: block); return now() - t0 })
        }
        group.wait()
        return try box.get()
    }
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var read: Result<Double, Error>?
    private var write: Result<Double, Error>?

    func set(read r: Result<Double, Error>) { lock.withLock { read = r } }
    func set(write w: Result<Double, Error>) { lock.withLock { write = w } }

    func get() throws -> (read: Double, write: Double) {
        try lock.withLock {
            guard let read, let write else { throw SampleError(description: "边读边写没跑完") }
            return (try read.get(), try write.get())
        }
    }
}
