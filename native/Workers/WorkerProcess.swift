import Foundation

struct WorkerCommand: Sendable {
    let executable: String
    let arguments: [String]
}

/// 只在本次任务活着时保存进程组号。取消和回收共用锁，防止向已回收的 PID 发信号。
final class WorkerLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var pid: pid_t?

    func cancel() {
        lock.withLock {
            cancelled = true
            killGroup()
        }
    }

    func checkCancellation() throws {
        try lock.withLock {
            if cancelled { throw CancellationError() }
        }
    }

    fileprivate func start(_ spawn: () throws -> pid_t) throws -> pid_t {
        try lock.withLock {
            if cancelled { throw CancellationError() }
            let child = try spawn()
            pid = child
            return child
        }
    }

    fileprivate func stop() { lock.withLock { killGroup() } }

    private func killGroup() {
        if let pid { _ = kill(-pid, SIGKILL) }
    }

    fileprivate func reap(_ child: pid_t) throws -> WorkerExit {
        // waitid 等退出但留下 PID，拿锁后再回收，取消方不会碰到复用的 PID。
        var info = siginfo_t()
        var waited: Int32
        repeat { waited = waitid(P_PID, id_t(child), &info, WEXITED | WNOWAIT) }
        while waited == -1 && errno == EINTR
        return try lock.withLock {
            defer { pid = nil }
            guard waited == 0 else { throw processError("等待工作进程", errno) }
            var status: Int32 = 0
            var reaped: pid_t
            // 进程崩溃时，解码子进程也随这一笔任务清理掉。
            killGroup()
            repeat { reaped = waitpid(child, &status, 0) }
            while reaped == -1 && errno == EINTR
            guard reaped == child else { throw processError("回收工作进程", errno) }
            return WorkerExit(status: status)
        }
    }
}

struct WorkerExit {
    let status: Int32
    var success: Bool { status == 0 }
    var signal: Int32 { status & 0x7f }
    var description: String {
        return signal == 0 ? "退出码 \((status >> 8) & 0xff)" : "信号 \(signal)"
    }
}

enum WorkerProcess {
    // Native dependencies can reach Darwin without going through Python.
    // Deny IP sockets and requests to the system DNS resolver before exec.
    private static let sandbox = "/usr/bin/sandbox-exec"
    private static let offlineProfile = """
        (version 1)
        (allow default)
        (deny network* (local ip "*:*") (remote ip "*:*") (with send-signal SIGKILL))
        (deny network-outbound
            (remote unix-socket (literal "/private/var/run/mDNSResponder") (literal "/var/run/mDNSResponder"))
            (with send-signal SIGKILL))
        """

    static func run(_ command: WorkerCommand, request: Data, scratch: URL, lifetime: WorkerLifetime,
                    line: (Data) throws -> Void) throws -> (WorkerExit, String) {
        let input = Pipe()
        let output = Pipe()
        let log = scratch.appendingPathComponent("stderr")
        let logFD = open(log.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard logFD >= 0 else { throw processError("创建工作进程日志", errno) }
        let stderr = FileHandle(fileDescriptor: logFD, closeOnDealloc: true)
        let sink = input.fileHandleForWriting
        guard fcntl(sink.fileDescriptor, F_SETNOSIGPIPE, 1) >= 0 else { throw processError("配置工作进程输入", errno) }
        let child = try lifetime.start {
            try spawn(command, stdin: input.fileHandleForReading.fileDescriptor,
                      stdout: output.fileHandleForWriting.fileDescriptor, stderr: logFD)
        }
        var reaped = false
        defer {
            if !reaped {
                lifetime.stop()
                _ = try? lifetime.reap(child)
            }
        }
        try input.fileHandleForReading.close()
        try output.fileHandleForWriting.close()
        // 工作进程启动时崩溃也要读到它的退出状态和 stderr。
        try write(request, to: sink.fileDescriptor)
        try sink.close()
        let complete = try readLines(output.fileHandleForReading.fileDescriptor, lifetime: lifetime, line: line)
        let exit = try lifetime.reap(child)
        reaped = true
        try lifetime.checkCancellation()
        if exit.success && !complete { throw TranscriptionError.worker("工作进程输出了不完整的 JSON 行") }
        let size = try stderr.seekToEnd()
        try stderr.seek(toOffset: size > 8192 ? size - 8192 : 0)
        return (exit, String(decoding: try stderr.readToEnd() ?? Data(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func write(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
                if count > 0 {
                    offset += count
                } else if count < 0 && errno == EINTR {
                    continue
                } else if count < 0 && errno == EPIPE {
                    return
                } else {
                    throw processError("写工作进程输入", count == 0 ? EIO : errno)
                }
            }
        }
    }

    private static func readLines(_ fd: Int32, lifetime: WorkerLifetime, line: (Data) throws -> Void) throws -> Bool {
        var buffer = [UInt8](repeating: 0, count: 32_768)
        var pending = Data()
        while true {
            try lifetime.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw processError("读工作进程输出", errno)
            }
            pending.append(contentsOf: buffer.prefix(count))
            while let end = pending.firstIndex(of: 10) {
                try line(Data(pending[..<end]))
                pending.removeSubrange(...end)
            }
            guard pending.count <= 4_194_304 else { throw TranscriptionError.worker("工作进程的 JSON 行过长") }
        }
        try lifetime.checkCancellation()
        return pending.isEmpty
    }

    private static func spawn(_ command: WorkerCommand, stdin: Int32, stdout: Int32, stderr: Int32) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        try requireSuccess(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try requireSuccess(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try requireSuccess(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)))
        try requireSuccess(posix_spawnattr_setpgroup(&attributes, 0))
        try requireSuccess(posix_spawn_file_actions_adddup2(&actions, stdin, STDIN_FILENO))
        try requireSuccess(posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO))
        try requireSuccess(posix_spawn_file_actions_adddup2(&actions, stderr, STDERR_FILENO))

        let args = ([sandbox, "-p", offlineProfile, command.executable] + command.arguments).map { strdup($0) }
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.lowercased().hasSuffix("_proxy") }
        for key in ["HF_HUB_OFFLINE", "TRANSFORMERS_OFFLINE", "HF_HUB_DISABLE_TELEMETRY",
                    "ORT_DISABLE_TELEMETRY", "PIP_DISABLE_PIP_VERSION_CHECK"] {
            environment[key] = "1"
        }
        let env = environment.map { strdup("\($0.key)=\($0.value)") }
        defer { (args + env).forEach { free($0) } }
        guard !args.contains(nil), !env.contains(nil) else { throw processError("构造工作进程参数", ENOMEM) }
        var child: pid_t = 0
        try requireSuccess(posix_spawn(&child, sandbox, &actions, &attributes, args + [nil], env + [nil]))
        return child
    }

    private static func requireSuccess(_ code: Int32) throws {
        guard code == 0 else { throw processError("启动工作进程", code) }
    }
}

private func processError(_ step: String, _ code: Int32) -> TranscriptionError {
    .worker("\(step)失败：\(String(cString: strerror(code)))")
}
