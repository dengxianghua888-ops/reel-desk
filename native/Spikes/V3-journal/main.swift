// 验证三的测量程序，由 run.sh 编译调用。和快测共用 Tests/Kernel/Support 里的工作负载和强杀循环。
//
//   v3bench latency <库> <条数> [fsync|fullfsync|normal|off]   单步落盘耗时分布
//   v3bench latency-group <库> <条数> <到达间隔毫秒> [窗口毫秒 16] [每批上限 64]   攒批提交（对照方案）
//   v3bench rawsync <目录> <次数>               不经 SQLite，裸写 200 字节加 fsync / 屏障 / F_FULLFSYNC
//   v3bench probe <目录>                        静盘探针：裸写加 fsync 200 次，中位 ≤ 2 毫秒算安静
//   v3bench crash <目录> <次数> [fsync|normal|group:窗口:上限] [时间预算秒]   强杀循环
//   v3bench build <库> <步数> <片段上限>         造一个工程
//   v3bench reopen <库> <snapshot|diff-full|command-full>        在本进程里打开一次，打印毫秒
//   v3bench reopen-series <库> <方式> <次数>     每次起一个新进程打开，报中位数和最慢
import Foundation
import Kernel

func fail(_ message: String) -> Never {
    fputs("v3bench：\(message)\n", stderr)
    exit(1)
}

func millis(since t0: UInt64) -> Double {
    Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6
}

/// 最近秩法：第 ceil(p·n) 个。
func percentile(_ sorted: [Double], _ p: Double) -> Double {
    sorted[max(0, min(sorted.count - 1, Int((Double(sorted.count) * p).rounded(.up)) - 1))]
}

func f3(_ x: Double) -> String { String(format: "%.3f", x) }

func latency(path: String, count: Int, durability: Durability) throws {
    let store = try Store.open(path, options: StoreOptions(durability: durability))
    var rng = SplitMix64(seed: 42)
    func next() -> any EditCommand { Workload.next(for: store.document, seq: store.lastSeq + 1, rng: &rng) }
    for _ in 0..<200 { try store.append(next(), actor: "bench") }  // 预热，不计
    var samples: [Double] = []
    samples.reserveCapacity(count)
    var byName: [String: [Double]] = [:]
    for _ in 0..<count {
        let command = next()
        let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        try store.append(command, actor: "bench")
        let ms = millis(since: t0)
        samples.append(ms)
        byName[type(of: command).name, default: []].append(ms)
    }
    if let e = store.waitForSnapshots() { fail(e) }
    store.close()
    let s = samples.sorted()
    let over = s.filter { $0 > 1 }.count
    print("latency \(durability) n=\(count) p50=\(f3(percentile(s, 0.5))) "
          + "p95=\(f3(percentile(s, 0.95))) p99=\(f3(percentile(s, 0.99))) max=\(f3(s.last ?? 0)) "
          + "mean=\(f3(s.reduce(0, +) / Double(s.count))) over1ms=\(over) 毫秒")
    for (name, v) in byName.sorted(by: { $0.key < $1.key }) {
        let t = v.sorted()
        print("  \(name) n=\(t.count) p50=\(f3(percentile(t, 0.5))) p99=\(f3(percentile(t, 0.99)))")
    }
}

/// 攒批提交：同一个 FULL 连接，命令按 `intervalMs` 到达（0 表示一条接一条，像 Agent 批量改），满窗口或满上限
/// 提交一次。报两样：追加调用本身多久（界面等的），和从命令到达到它所在那批提交返回（发回执）等了多久。
/// 这里提交在同一个线程上做，提交期间到的命令要排队，「回执前等待」按到达时刻算，是偏大的上界；
/// 真做时提交挪到后台线程。
func latencyGroup(path: String, count: Int, intervalMs: Double, windowMs: Double, maxCount: Int) throws {
    let store = try Store.open(path)
    var rng = SplitMix64(seed: 42)
    func next() -> any EditCommand { Workload.next(for: store.document, seq: store.lastSeq + 1, rng: &rng) }
    try store.beginBatch()
    for _ in 0..<200 { try store.append(next(), actor: "bench") }  // 预热，不计
    try store.commitBatch()
    let now = { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
    let interval = UInt64(intervalMs * 1e6)
    let window = UInt64(windowMs * 1e6)
    var calls: [Double] = [], waits: [Double] = [], commits: [Double] = [], sizes: [Int] = []
    var arrivals: [UInt64] = []
    var batchStart: UInt64 = 0
    var nextArrival = now()
    var done = 0
    while done < count || !arrivals.isEmpty {
        let t = now()
        if !arrivals.isEmpty && (t - batchStart >= window || arrivals.count >= maxCount || done == count) {
            try store.commitBatch()
            let end = now()
            commits.append(Double(end - t) / 1e6)
            sizes.append(arrivals.count)
            waits += arrivals.map { Double(end - $0) / 1e6 }
            arrivals.removeAll(keepingCapacity: true)
            continue
        }
        if done < count && t >= nextArrival {
            if arrivals.isEmpty {
                try store.beginBatch()
                batchStart = t
            }
            let command = next()
            let t0 = now()
            try store.append(command, actor: "bench")
            calls.append(millis(since: t0))
            arrivals.append(interval == 0 ? t0 : nextArrival)
            nextArrival = interval == 0 ? t0 : nextArrival + interval
            done += 1
            continue
        }
        var wake = done < count ? nextArrival : UInt64.max
        if !arrivals.isEmpty { wake = min(wake, batchStart + window) }
        if wake > t { usleep(UInt32(min((wake - t) / 1000, 1_000_000))) }
    }
    if let e = store.waitForSnapshots() { fail(e) }
    store.close()
    let c = calls.sorted(), w = waits.sorted(), k = commits.sorted()
    let mean = Double(sizes.reduce(0, +)) / Double(max(1, sizes.count))
    print("latency-group 到达间隔=\(intervalMs) 窗口=\(windowMs) 上限=\(maxCount) n=\(count) 批数=\(sizes.count) "
          + "平均每批=\(String(format: "%.1f", mean)) 条")
    print("  追加调用 p50=\(f3(percentile(c, 0.5))) p99=\(f3(percentile(c, 0.99))) max=\(f3(c.last ?? 0)) 毫秒")
    print("  回执前等待 p50=\(f3(percentile(w, 0.5))) p95=\(f3(percentile(w, 0.95))) p99=\(f3(percentile(w, 0.99))) "
          + "max=\(f3(w.last ?? 0)) 毫秒")
    print("  每批提交 p50=\(f3(percentile(k, 0.5))) p99=\(f3(percentile(k, 0.99))) 毫秒")
}

/// 不经 SQLite，直接对同一块盘写 200 字节再刷盘，看盘本身刷一次要多久。
@discardableResult
func rawSync(dir: String, count: Int, onlyFsync: Bool = false) -> Double {
    var ways: [(String, (Int32) -> Int32)] = [
        ("fsync", { fsync($0) }),
        ("F_BARRIERFSYNC", { fcntl($0, F_BARRIERFSYNC) }),
        ("F_FULLFSYNC", { fcntl($0, F_FULLFSYNC) }),
    ]
    if onlyFsync { ways = Array(ways.prefix(1)) }
    var fsyncMedian = 0.0
    let bytes = [UInt8](repeating: 0x78, count: 200)
    for (label, sync) in ways {
        let path = dir + "/rawsync-\(label).bin"
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard fd >= 0 else { fail("打不开 \(path)") }
        var samples: [Double] = []
        for _ in 0..<count {
            let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            guard write(fd, bytes, bytes.count) == bytes.count, sync(fd) == 0 else { fail("\(label) 失败") }
            samples.append(millis(since: t0))
        }
        close(fd)
        unlink(path)
        let s = samples.sorted()
        if label == "fsync" { fsyncMedian = percentile(s, 0.5) }
        print("rawsync \(label) n=\(count) p50=\(f3(percentile(s, 0.5))) p95=\(f3(percentile(s, 0.95))) "
              + "max=\(f3(s.last ?? 0)) 毫秒")
    }
    return fsyncMedian
}

func crash(dir: String, iterations: Int, mode: CrashHarness.Mode, budgetSeconds: Double?) {
    let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
    let report = CrashHarness.run(executable: executable, dir: dir, iterations: iterations,
                                  delayMicros: 0...40_000, seed: 0x5EED_1000, snapshotEvery: 500,
                                  mode: mode, budgetSeconds: budgetSeconds) { i, r in
        if (i + 1) % 100 == 0 { fputs("  已杀 \(i + 1) 次，丢失或不一致 \(r.failures.count) 处\n", stderr) }
    }
    print("crash " + report.summary)
    for f in report.failures.prefix(20) { print("  " + f) }
    if !report.failures.isEmpty { exit(2) }
}

/// 造库不 fsync：库里的内容和 fsync 时一模一样，只是造得快；重开量的是读，和怎么写的无关。
func build(path: String, steps: Int, maxClips: Int) throws {
    let store = try Store.open(path, options: StoreOptions(snapshotEvery: 500, durability: .off))
    let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    try Workload.run(store, count: steps, seed: 2026, maxClips: maxClips)
    if let e = store.waitForSnapshots() { fail(e) }
    let seconds = millis(since: t0) / 1000
    let snapshotBytes = try JSONEncoder().encode(store.document).count
    print("build \(URL(fileURLWithPath: path).lastPathComponent) 步数=\(store.lastSeq) 片段=\(store.document.clipCount) "
          + "整文档 JSON=\(snapshotBytes / 1024) KB 造库用时=\(String(format: "%.1f", seconds)) 秒")
    store.close()
}

/// 打开一次，返回毫秒和起步信息。
func reopenOnce(path: String, how: String) throws -> (Double, LoadInfo, Int) {
    let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    switch how {
    case "snapshot":
        let store = try Store.open(path)
        let ms = millis(since: t0)
        defer { store.close() }
        return (ms, store.loadInfo, store.document.clipCount)
    case "diff-full", "command-full":
        let (doc, info) = try Store.load(path, mode: how == "diff-full" ? .diff : .command, useSnapshot: false)
        return (millis(since: t0), info, doc.clipCount)
    default:
        fail("不认识的打开方式 \(how)")
    }
}

func reopenSeries(path: String, how: String, times: Int) throws {
    var ms: [Double] = []
    var detail = ""
    for _ in 0..<times {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
        p.arguments = ["reopen", path, how]
        let pipe = Pipe()
        p.standardOutput = pipe
        try p.run()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        guard p.terminationStatus == 0, let first = out.split(separator: " ").first, let v = Double(first) else {
            fail("reopen 子进程失败：\(out)")
        }
        ms.append(v)
        detail = String(out.drop(while: { $0 != " " })).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let s = ms.sorted()
    print("reopen \(URL(fileURLWithPath: path).lastPathComponent) \(how) 次数=\(times) "
          + "中位=\(f3(percentile(s, 0.5))) 最快=\(f3(s.first ?? 0)) 最慢=\(f3(s.last ?? 0)) 毫秒；\(detail)")
}

let args = CommandLine.arguments
guard args.count >= 2 else { fail("缺参数，见文件头") }
do {
    switch (args[1], args.count) {
    case (CrashHarness.childFlag, _):
        CrashHarness.childMain(Array(args.dropFirst(2)))
    case ("latency", 4...5):
        let durability: Durability
        switch args.count == 5 ? args[4] : "fsync" {
        case "fsync": durability = .fsync
        case "fullfsync": durability = .fullFsync
        case "normal": durability = .normal
        case "off": durability = .off
        default: fail("落盘方式只能是 fsync、fullfsync、normal、off")
        }
        try latency(path: args[2], count: Int(args[3]) ?? 10_000, durability: durability)
    case ("latency-group", 5...7):
        try latencyGroup(path: args[2], count: Int(args[3]) ?? 2000, intervalMs: Double(args[4]) ?? 0,
                         windowMs: args.count > 5 ? Double(args[5]) ?? 16 : 16,
                         maxCount: args.count > 6 ? Int(args[6]) ?? 64 : 64)
    case ("probe", 3):
        let median = rawSync(dir: args[2], count: 200, onlyFsync: true)
        print("静盘探针：裸写加 fsync 中位 \(f3(median)) 毫秒，\(median <= 2 ? "安静" : "不安静（> 2 毫秒）")")
        exit(median <= 2 ? 0 : 3)
    case ("rawsync", 4):
        rawSync(dir: args[2], count: Int(args[3]) ?? 200)
    case ("crash", 4...6):
        guard let mode = CrashHarness.Mode(arg: args.count > 4 ? args[4] : "fsync") else { fail("落盘方式不认识") }
        crash(dir: args[2], iterations: Int(args[3]) ?? 1000, mode: mode,
              budgetSeconds: args.count > 5 ? Double(args[5]) : nil)
    case ("build", 5):
        try build(path: args[2], steps: Int(args[3]) ?? 10_000, maxClips: Int(args[4]) ?? 250)
    case ("reopen", 4):
        let (ms, info, clips) = try reopenOnce(path: args[2], how: args[3])
        print("\(ms) 快照到第 \(info.snapshotSeq) 条，重放 \(info.replayed) 条，共 \(info.lastSeq) 条，片段 \(clips) 个")
    case ("reopen-series", 5):
        try reopenSeries(path: args[2], how: args[3], times: Int(args[4]) ?? 9)
    default:
        fail("参数不对，见文件头")
    }
} catch {
    fail("\(error)")
}
