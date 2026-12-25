// V6 验证 · 本机 Unix 套接字和读写小工具。应用、小桥、探针共用；只依赖 Darwin。
import Darwin

func withSockaddr<R>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> R) -> R? {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    let cap = MemoryLayout.size(ofValue: addr.sun_path)
    guard bytes.count < cap else { return nil }  // macOS 上路径最多 103 字节
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        for (i, b) in bytes.enumerated() { raw[i] = b }
        raw[bytes.count] = 0
    }
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    return withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
}

/// 连上应用的套接字；失败返回 -1。
func connectUnix(_ path: String) -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return -1 }
    let rc = withSockaddr(path) { connect(fd, $0, $1) } ?? -1
    if rc != 0 { close(fd); return -1 }
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    return fd
}

/// 写完为止；对端关了返回 false。
@discardableResult
func writeAll(_ fd: Int32, _ bytes: UnsafeRawBufferPointer) -> Bool {
    var off = 0
    while off < bytes.count {
        let n = write(fd, bytes.baseAddress! + off, bytes.count - off)
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { return false }
        off += n
    }
    return true
}

@discardableResult
func writeLine(_ fd: Int32, _ line: [UInt8]) -> Bool {
    var b = line
    b.append(10)
    return b.withUnsafeBytes { writeAll(fd, $0) }
}

/// 按行读（MCP 的 stdio 传输就是一行一条 JSON）。
final class LineReader {
    let fd: Int32
    private var buf: [UInt8] = []
    private var chunk = [UInt8](repeating: 0, count: 1 << 16)
    init(_ fd: Int32) { self.fd = fd }

    /// 返回下一行（不含换行）和读到它时的时刻；对端关了返回 nil。
    func next() -> (line: ArraySlice<UInt8>, at: UInt64)? {
        while true {
            if let nl = buf.firstIndex(of: 10) {
                let line = ArraySlice(Array(buf[..<nl]))
                buf.removeSubrange(...nl)
                return (line, lastRead)
            }
            let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress!, $0.count) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            lastRead = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            buf.append(contentsOf: chunk[0..<n])
        }
    }
    private var lastRead: UInt64 = 0
}
