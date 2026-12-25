// 本机 Unix 套接字的几个小工具，和套接字的默认位置。应用里的 MCP 服务和 stdio 小桥共用。
// 只依赖 Darwin：小桥单独编译时也带上这个文件，不加载 Foundation，启动快。
import Darwin

/// 套接字放在哪。应用（界面线）在这里 bind，小桥在这里 connect；两边只认这一处。
public enum AgentSocket {
    /// 小桥读这个环境变量拿套接字路径，没有就用默认位置。
    public static let environmentKey = "EDITING_AGENT_SOCKET"
    /// 默认位置，相对用户主目录：应用的作品库目录（内核 `Library.defaultDirectory`）里的 agent.sock。
    public static let defaultRelativePath = "Library/Application Support/剪辑Agent/agent.sock"

    public static func defaultPath(home: String) -> String {
        (home.hasSuffix("/") ? home : home + "/") + defaultRelativePath
    }

    /// 环境变量（非空）优先，其次主目录下的默认位置；两样都没有返回 nil。
    public static func resolve(environment: String?, home: String?) -> String? {
        if let e = environment, !e.isEmpty { return e }
        if let h = home, !h.isEmpty { return defaultPath(home: h) }
        return nil
    }
}

public enum UnixSocket {
    /// macOS 的 `sun_path` 是 104 字节，含结尾的 0，所以路径最多 103 字节（UTF-8）。
    public static let maxPathBytes = MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1

    /// 路径太长返回 nil。
    public static func address(_ path: String) -> sockaddr_un? {
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count <= maxPathBytes else { return nil }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in bytes.enumerated() { raw[i] = b }
            raw[bytes.count] = 0
        }
        return addr
    }

    /// 在 `addr` 上调 bind 或 connect。
    public static func withAddress<R>(_ addr: sockaddr_un, _ body: (UnsafePointer<sockaddr>, socklen_t) -> R) -> R {
        var a = addr
        return withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    /// 连上 `path`；失败返回 -1，`errno` 是失败原因（路径太长时是 ENAMETOOLONG）。
    public static func connect(_ path: String) -> Int32 {
        guard let addr = address(path) else { errno = ENAMETOOLONG; return -1 }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        let rc = withAddress(addr) { Darwin.connect(fd, $0, $1) }
        if rc != 0 {
            let e = errno
            close(fd)
            errno = e
            return -1
        }
        configure(fd)
        return fd
    }

    /// 写套接字时对端关了不发 SIGPIPE（只回 EPIPE）；子进程不继承。
    public static func configure(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }

    /// 写完为止；对端关了或出错返回 false。
    @discardableResult
    public static func writeAll(_ fd: Int32, _ bytes: UnsafeRawBufferPointer) -> Bool {
        guard var p = bytes.baseAddress else { return true }
        var left = bytes.count
        while left > 0 {
            let n = write(fd, p, left)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return false }
            p += n
            left -= n
        }
        return true
    }
}
