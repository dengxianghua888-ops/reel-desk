// 本机回环连接：`open` 方式拉起应用时用来递作品库、收结果。
// 原因：系统启动服务拉起的进程是自己的「责任进程」，读写外接盘要用户在隐私弹窗里点「允许」；
// 测试时没人点，open() 会一直卡住（`open --stdin/--stdout` 指向外接盘的文件也一样，直接启动失败 -10810）。
// 回环连接不受这条限制。直接执行时用不到。
import Darwin
import Foundation

private func loopbackAddr(_ port: UInt16) -> sockaddr_in {
    var a = sockaddr_in()
    a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    a.sin_family = sa_family_t(AF_INET)
    a.sin_port = port.bigEndian
    a.sin_addr.s_addr = inet_addr("127.0.0.1")
    return a
}

private func writeAll(_ fd: Int32, _ data: Data) {
    data.withUnsafeBytes { raw in
        var off = 0
        while off < raw.count {
            let n = write(fd, raw.baseAddress! + off, raw.count - off)
            if n <= 0 { return }
            off += n
        }
    }
}

private func readExactly(_ fd: Int32, _ count: Int) -> Data? {
    var out = Data(count: count)
    let ok = out.withUnsafeMutableBytes { raw -> Bool in
        var off = 0
        while off < count {
            let n = read(fd, raw.baseAddress! + off, count - off)
            if n <= 0 { return false }
            off += n
        }
        return true
    }
    return ok ? out : nil
}

private func readToEnd(_ fd: Int32) -> Data {
    var out = Data()
    var buf = [UInt8](repeating: 0, count: 65536)
    while true {
        let n = read(fd, &buf, buf.count)
        if n <= 0 { break }
        out.append(buf, count: n)
    }
    return out
}

/// 应用这一端：连上测量工具，收作品库字节；结束时把结果发回去。
final class LoopbackClient {
    private let fd: Int32

    init?(port: UInt16) {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var addr = loopbackAddr(port)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if rc != 0 { close(fd); return nil }
    }

    func receive() -> Data? {
        guard let head = readExactly(fd, 8) else { return nil }
        let n = head.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        return readExactly(fd, Int(UInt64(littleEndian: n)))
    }

    func sendAndClose(_ data: Data) {
        writeAll(fd, data)
        close(fd)
    }
}

/// 测量工具这一端：开一个只接一次的回环端口，发作品库字节，收结果。
final class LoopbackServer {
    let port: UInt16
    private let listener: Int32
    private let payload: Data
    private let done = DispatchSemaphore(value: 0)
    private var result = Data()

    init?(payload: Data) {
        self.payload = payload
        let lfd = socket(AF_INET, SOCK_STREAM, 0)
        guard lfd >= 0 else { return nil }
        var addr = loopbackAddr(0)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) { p -> Bool in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(lfd, $0, len) == 0 && listen(lfd, 1) == 0 && getsockname(lfd, $0, &len) == 0
            }
        }
        guard ok else { close(lfd); return nil }
        listener = lfd
        port = UInt16(bigEndian: addr.sin_port)
        Thread.detachNewThread { [self] in serve() }
    }

    private func serve() {
        let c = accept(listener, nil, nil)
        close(listener)
        if c >= 0 {
            var n = UInt64(payload.count).littleEndian
            writeAll(c, Data(bytes: &n, count: 8))
            writeAll(c, payload)
            result = readToEnd(c)
            close(c)
        }
        done.signal()
    }

    /// 等应用把结果发回来（应用退出时连接关闭）。
    func wait(timeout: Double) -> Data? {
        done.wait(timeout: .now() + timeout) == .success ? result : nil
    }
}
