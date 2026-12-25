// 用正式的 WAL + synchronous=FULL 追加命令（含撤销、重做），另将每条已返回的「序号 内容指纹」写回执并 fsync。
// 快测保留 50 次真实强杀。约五分之一从启动起算随机切点，其余等第一条回执后随机杀。每轮重开逐条核对。
import Foundation
import Kernel
import Testing

enum CrashHarness {
    static let childFlag = "--crash-child"
    static let orphanLease = "orphan-lease"
    /// 子进程第一条提交成功后往这个文件描述符写一个字节。
    static let readyFD: Int32 = 3

    /// 子进程停在发布或事务检查点，父进程负责强杀。父进程先退出时，管道 EOF 也会解除阻塞。
    static func holdForKill() -> Never {
        guard write(STDOUT_FILENO, "r", 1) == 1 else { exit(69) }
        var byte: UInt8 = 0
        while read(STDIN_FILENO, &byte, 1) < 0 && errno == EINTR {}
        exit(69)
    }

    static func killAtCheckpoint(_ args: [String]) throws {
        let child = Process(), ready = Pipe(), hold = Pipe()
        child.executableURL = URL(fileURLWithPath: try #require(Bundle.main.executablePath))
        child.arguments = args
        child.standardOutput = ready
        child.standardInput = hold
        try child.run()
        let reached = (try? ready.fileHandleForReading.read(upToCount: 1)) == Data("r".utf8)
        let killed = reached && kill(child.processIdentifier, SIGKILL) == 0
        if !killed { hold.fileHandleForWriting.closeFile() }
        child.waitUntilExit()
        if killed { hold.fileHandleForWriting.closeFile() }
        try #require(killed, "没有在子进程的检查点发出强杀")
        try #require(child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL)
    }

    struct Report {
        var iterations = 0
        /// 核对过的回执条数（每一条都是报过成功的修改）。
        var receipts = 0
        /// 子进程至少报过一次成功才被杀的轮数。
        var iterationsWithReceipts = 0
        /// 从起子进程算起随机杀的轮数。
        var earlyKills = 0
        var lastSeq: Int64 = 0
        var undos = 0
        var maxReopenMillis = 0.0
        var seconds = 0.0
        var finalCheck = ""
        var failures: [String] = []
        private var phases: [String: Double] = [:]

        mutating func mark(_ phase: String, since tick: inout UInt64) {
            let now = DispatchTime.now().uptimeNanoseconds
            phases[phase, default: 0] += Double(now - tick) / 1e9
            tick = now
        }

        var summary: String {
            "强杀 \(iterations) 次（\(earlyKills) 次从启动算起随机，其余等第一条提交后随机），"
                + "核对回执 \(receipts) 条（\(iterationsWithReceipts) 轮杀在追加中），库里共 \(lastSeq) 条、"
                + "其中撤销重做 \(undos) 条，重开最慢 \(String(format: "%.1f", maxReopenMillis)) 毫秒，"
                + "用时 \(String(format: "%.1f", seconds)) 秒；回执丢失或不一致 \(failures.count) 处。\(finalCheck) "
                + phases.sorted(by: { $0.key < $1.key }).map { "\($0.key) \(String(format: "%.3f", $0.value)) 秒" }.joined(separator: "，")
        }
    }

    /// 回执里的内容指纹：命令名加差异。
    static func fingerprint(name: String, diff: String) -> UInt64 { fnv1a(Array("\(name)\n\(diff)".utf8)) }

    // MARK: 子进程

    /// 参数：库路径、回执路径、种子、快照间隔。不会返回，被杀为止。
    static func childMain(_ args: [String]) async -> Never {
        let guardedOrphan = args.count == 5 && args.last == orphanLease
        guard args.count == 4 || guardedOrphan, let seed = UInt64(args[2]), let every = Int(args[3]) else { exit(64) }
        // 父进程可能已经关掉了信号管道的读端；写它不能把自己弄死，要死只能死在 kill -9 上。
        signal(SIGPIPE, SIG_IGN)
        // 父进程没了（比如快测超 90 秒被闹钟杀掉）就没人来杀了：每步先看一眼，成了孤儿就自己退出，不能一直写盘。
        let parent = getppid()
        guard parent != 1 else { exit(0) }
        let engine: Engine
        do {
            engine = try Engine.open(args[0], options: StoreOptions(snapshotEvery: every))
        } catch {
            fputs("crash-child：打开失败：\(error)\n", stderr)
            exit(65)
        }
        let fd = open(args[1], O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard fd >= 0 else { exit(66) }
        var ready = fcntl(readyFD, F_GETFD) != -1
        var rng = SplitMix64(seed: seed)
        while true {
            guard getppid() == parent else {
                if guardedOrphan { _ = write(STDIN_FILENO, "o", 1) }
                exit(0)
            }
            if guardedOrphan {
                // 专属 socket 由观察者持有到退出断言完成。失败或观察者退出后，停止此合成库的负载。
                var byte: UInt8 = 0
                let n = recv(STDIN_FILENO, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
                if n >= 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) { exit(70) }
            }
            do {
                let step = Workload.step(for: await engine.document(), seq: await engine.lastSeq + 1,
                                         canUndo: await engine.canUndo, canRedo: await engine.canRedo, rng: &rng)
                let result: (String, Receipt?)
                switch step {
                case .command(let command):
                    result = (type(of: command).name, try await engine.perform(command, actor: "crash-child"))
                case .undo: result = ("undo", try await engine.undo(actor: "crash-child"))
                case .redo: result = ("redo", try await engine.redo(actor: "crash-child"))
                }
                // 走到这里这一步已经返回，也就是已经报过成功。
                let (name, receipt) = result
                guard let receipt else { continue }
                let line = Array("\(receipt.seq) \(fingerprint(name: name, diff: receipt.diff))\n".utf8)
                guard write(fd, line, line.count) == line.count, fsync(fd) == 0 else { exit(68) }
                if ready {
                    _ = write(readyFD, "r", 1)
                    close(readyFD)
                    ready = false
                }
            } catch {
                fputs("crash-child：追加失败：\(error)\n", stderr)
                exit(67)
            }
        }
    }

    // MARK: 父进程

    /// 在 `dir` 里跑 `iterations` 轮。`executable` 必须能以 `childFlag` 起子进程。
    static func run(executable: String, dir: String, iterations: Int, delayMicros: ClosedRange<UInt32>,
                    seed: UInt64, snapshotEvery: Int) async -> Report {
        var report = Report()
        let db = dir + "/crash.sqlite"
        let receipts = dir + "/receipts.txt"
        var rng = SplitMix64(seed: seed)
        let started = Date()
        for i in 0..<iterations {
            var tick = DispatchTime.now().uptimeNanoseconds
            unlink(receipts)
            let early = Int.random(in: 0..<5, using: &rng) == 0
            var pipeFDs: [Int32] = [-1, -1]
            guard pipe(&pipeFDs) == 0 else {
                report.failures.append("第 \(i) 轮建不了管道")
                break
            }
            _ = fcntl(pipeFDs[0], F_SETFD, FD_CLOEXEC)
            // 写端挪到 10 号以上，免得它本身就是 3 号，dup2 成了空操作、执行时又被关掉。
            let writeEnd = fcntl(pipeFDs[1], F_DUPFD_CLOEXEC, 10)
            close(pipeFDs[1])
            let args = [childFlag, db, receipts, String(seed &+ UInt64(i)), String(snapshotEvery)]
            let pid = spawn(executable, args, readyWriteFD: writeEnd)
            close(writeEnd)
            report.mark("1. 启动", since: &tick)
            guard pid > 0 else {
                close(pipeFDs[0])
                report.failures.append("第 \(i) 轮起不了子进程")
                break
            }
            if early {
                report.earlyKills += 1
            } else {
                // 等第一条提交成功的信号；子进程先死了会读到文件尾，同样返回。
                var byte: UInt8 = 0
                while read(pipeFDs[0], &byte, 1) < 0 && errno == EINTR {}
            }
            close(pipeFDs[0])
            usleep(UInt32.random(in: delayMicros, using: &rng))
            report.mark("2. 就绪及随机切点", since: &tick)
            kill(pid, SIGKILL)
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            report.mark("3. 强杀及回收", since: &tick)
            if status & 0x7F != SIGKILL {
                report.failures.append("第 \(i) 轮子进程不是被杀的：退出码 \((status >> 8) & 0xFF)，信号 \(status & 0x7F)")
            }
            await verify(iteration: i, db: db, receipts: receipts, snapshotEvery: snapshotEvery, into: &report)
            report.iterations = i + 1
            if report.failures.count > 20 { break }
        }
        // 收尾：快照加差异打开的结果，要和不用快照、从头重新执行每条命令的结果一样。
        do {
            let (fast, info) = try Engine.rebuild(db, mode: .diff, useSnapshot: true)
            let (slow, _) = try Engine.rebuild(db, mode: .command, useSnapshot: false)
            if fast == slow {
                report.finalCheck = "收尾核对：快照加差异和从头重放 \(info.lastSeq) 条命令的结果一致。"
            } else {
                report.failures.append("收尾核对：快照加差异和从头重放命令的结果不一致")
            }
        } catch {
            report.failures.append("收尾核对失败：\(error)")
        }
        report.undos = Int((try? rawInt(db, "SELECT count(*) FROM journal WHERE name IN ('undo', 'redo')")) ?? 0)
        report.seconds = Date().timeIntervalSince(started)
        return report
    }

    private static func verify(iteration i: Int, db: String, receipts: String, snapshotEvery: Int,
                               into report: inout Report) async {
        var tick = DispatchTime.now().uptimeNanoseconds
        do {
            let engine = try Engine.open(db, options: StoreOptions(snapshotEvery: snapshotEvery))
            report.maxReopenMillis = max(report.maxReopenMillis, Double(DispatchTime.now().uptimeNanoseconds - tick) / 1e6)
            report.mark("4. 重开", since: &tick)
            defer { report.mark("5. 读取及校验回执", since: &tick) }
            let acked = readReceipts(receipts)
            if !acked.isEmpty { report.iterationsWithReceipts += 1 }
            let last = await engine.lastSeq
            report.lastSeq = last
            let entries = if let low = acked.first?.seq, low <= last {
                try await engine.entries(after: low - 1, limit: Int(last - low + 1))
            } else { [JournalEntry]() }
            let found = Dictionary(uniqueKeysWithValues: entries.map { ($0.seq, fingerprint(name: $0.name, diff: $0.diff)) })
            await engine.close()
            for (seq, hash) in acked {
                report.receipts += 1
                switch found[seq] {
                case nil: report.failures.append("第 \(i) 轮：报过成功的第 \(seq) 条不在库里")
                case let h? where h != hash: report.failures.append("第 \(i) 轮：第 \(seq) 条内容和回执不一致")
                default: break
                }
            }
        } catch {
            report.failures.append("第 \(i) 轮重开失败：\(error)")
        }
    }

    /// 只认以换行结尾的完整行；子进程可能死在写回执的半路上。
    static func readReceipts(_ path: String) -> [(seq: Int64, hash: UInt64)] {
        guard let data = FileManager.default.contents(atPath: path), !data.isEmpty else { return [] }
        var lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        lines.removeLast()  // 最后一个换行之后的部分（完整时是空串，不完整时是半行）
        return lines.compactMap { line in
            let parts = line.split(separator: " ")
            guard parts.count == 2, let seq = Int64(parts[0]), let hash = UInt64(parts[1]) else { return nil }
            return (seq, hash)
        }
    }

    /// 起子进程，把 `readyWriteFD` 接到子进程的 3 号描述符上。
    static func spawn(_ executable: String, _ args: [String], readyWriteFD: Int32) -> pid_t {
        let argv = ([executable] + args).map { strdup($0) } + [nil]
        let env = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawn_file_actions_adddup2(&actions, readyWriteFD, readyFD)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            argv.forEach { free($0) }
            env.forEach { free($0) }
        }
        var pid: pid_t = 0
        return posix_spawn(&pid, executable, &actions, nil, argv, env) == 0 ? pid : -1
    }
}
