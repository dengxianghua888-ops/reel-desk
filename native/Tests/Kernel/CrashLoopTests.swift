// 短崩溃循环：子进程不停经 Engine 追加（夹着撤销、重做），父进程随机时刻 kill -9，重开核对报过成功的
// 一条不少。
// 本文件超过快测单文件 5 秒的建议：50 次起子进程、等第一条提交、随机时刻杀、重开核对，每轮都有真实
// fsync，省不掉。盘空闲时几秒；外接机械盘被别的作业占满时（12-10 实测 fsync 中位 110 毫秒）要几十秒。
// 快测 50 次（协作规则定的），夜跑 1000 次（Tests/Kernel/nightly.sh）。
import Foundation
import Kernel
import Testing

@Suite struct CrashLoopTests {
    @Test func fiftyKillsLoseNothing() async throws {
        let dir = try scratchDirectory("crash")
        let executable = try #require(Bundle.main.executablePath)
        let iterations = Load.pick(quick: 50, nightly: 1000)
        let report = await CrashHarness.run(executable: executable, dir: dir, iterations: iterations,
                                            delayMicros: 0...20_000, seed: 0xC0FFEE, snapshotEvery: 50)
        print(report.summary)
        #expect(report.failures.isEmpty, "\(report.failures.prefix(5))")
        #expect(report.iterations == iterations)
        // 等了信号的那些轮，都要杀在已有回执之后，否则这个测试测不到东西。
        #expect(report.iterationsWithReceipts >= report.iterations - report.earlyKills)
        #expect(report.earlyKills > 0 && report.earlyKills < report.iterations)
        #expect(report.undos > 0)
    }

    /// 父进程没了（快测超时被闹钟杀掉时就是这样），子进程自己退出，不留下一直写盘的孤儿。
    @Test func orphanedChildExitsOnItsOwn() async throws {
        let dir = try scratchDirectory("crash-orphan")
        // shell 报出自己刚派生的进程。该进程在 start 前阻塞，原地 exec 成真正的 crash-child。
        // 先向内核登记其退出事件，随后才准它启动；之后不再按 PID 查询或发信号。
        let sh = Process(), release = Pipe(), ready = Pipe()
        var sockets: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
        let peer = FileHandle(fileDescriptor: sockets[1], closeOnDealloc: true)
        let control = FileHandle(fileDescriptor: sockets[0], closeOnDealloc: true)
        defer { try? control.close() } // 异常退出时只通知这一个测试进程停止，不会误伤后来复用 PID 的进程。
        var yes: Int32 = 1
        try #require(setsockopt(sockets[0], SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0)
        try #require(fcntl(sockets[0], F_SETFD, FD_CLOEXEC) == 0)
        try #require(fcntl(sockets[1], F_SETFD, FD_CLOEXEC) == 0)
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = ["-c", """
            (IFS= read -r start <&2 && [ "$start" = start ] || exit 69
             exec "$@" 0<&2 3>&1 1>/dev/null 2>/dev/null) &
            printf '%s\\n' "$!" >&2
            exec 1>&- 2>&-
            IFS= read -r release || :
            """, "sh", try #require(Bundle.main.executablePath), CrashHarness.childFlag,
            dir + "/p.sqlite", dir + "/receipts.txt", "1", "50", CrashHarness.orphanLease]
        sh.standardInput = release.fileHandleForReading
        sh.standardOutput = ready.fileHandleForWriting
        sh.standardError = peer
        try sh.run()
        defer { try? release.fileHandleForWriting.close() }
        try peer.close()
        try ready.fileHandleForWriting.close()
        // 只有 shell 写 PID，此时被观察的进程还没收到 start。
        var digits = [UInt8]()
        while true {
            let byte = try #require(try control.read(upToCount: 1)?.first)
            if byte == 10 { break }
            try #require((48...57).contains(byte) && digits.count < 10)
            digits.append(byte)
        }
        let pid = try #require(pid_t(String(decoding: digits, as: UTF8.self)))
        try #require(pid > 1)
        let queue = kqueue()
        try #require(queue >= 0)
        defer { close(queue) }
        var change = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
                            fflags: UInt32(NOTE_EXIT), data: 0, udata: nil)
        try #require(kevent(queue, &change, 1, nil, 0, nil) == 0)
        try control.write(contentsOf: Data("start\n".utf8))
        try #require(try ready.fileHandleForReading.read(upToCount: 1) == Data("r".utf8))
        // 真实引擎已提交并 fsync 首条回执，先确认子进程尚在，再让它的父进程正常退出。
        var event = kevent(), zero = timespec()
        try #require(kevent(queue, nil, 0, &event, 1, &zero) == 0)
        try release.fileHandleForWriting.close()
        sh.waitUntilExit()
        try #require(sh.terminationStatus == 0)
        let deadline = DispatchTime.now().uptimeNanoseconds + 10_000_000_000
        var count: Int32
        repeat {
            let now = DispatchTime.now().uptimeNanoseconds
            let ns = now < deadline ? Int(deadline - now) : 0
            var remaining = timespec(tv_sec: ns / 1_000_000_000, tv_nsec: ns % 1_000_000_000)
            count = kevent(queue, nil, 0, &event, 1, &remaining)
        } while count < 0 && errno == EINTR
        try #require(count >= 0)
        let exited = count == 1 && event.ident == UInt(pid) && event.filter == EVFILT_PROC
            && event.flags & UInt16(EV_ERROR) == 0 && event.fflags & UInt32(NOTE_EXIT) != 0
        #expect(exited, "成了孤儿的子进程 10 秒后还在跑")
        if exited {
            #expect(try control.read(upToCount: 1) == Data("o".utf8), "子进程没有经过父进程变化的退出分支")
        }
    }
}
