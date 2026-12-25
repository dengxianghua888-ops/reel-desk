// v1bench：造库、按两种方式反复启动应用、驻留时叫回窗口、汇总。
//   v1bench seed --db 库 --media 样片
//   v1bench launch --app V1Launch.app --mode direct|open --db 库 --runs N --work 目录 --label 名 [--poster] [--check]
//   v1bench resident --app V1Launch.app --db 库 --runs N --work 目录 --label 名 [--gap 秒]
//   v1bench report --work 目录
import Foundation

let argv = CommandLine.arguments
func opt(_ name: String, _ def: String? = nil) -> String {
    if let i = argv.firstIndex(of: name), i + 1 < argv.count { return argv[i + 1] }
    if let def { return def }
    die("缺参数 \(name)")
}
func flag(_ name: String) -> Bool { argv.contains(name) }
func die(_ s: String) -> Never { FileHandle.standardError.write((s + "\n").data(using: .utf8)!); exit(1) }
func readJSON(_ path: String) -> [String: Any]? {
    guard let d = FileManager.default.contents(atPath: path) else { return nil }
    return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
}
let fm = FileManager.default

/// 起一个子进程，等它退出；超时就杀掉（连同应用本身）。
@discardableResult
func runProcess(_ exe: String, _ args: [String], env: [String: String] = [:], log: String? = nil,
                timeout: Double = 60, wait: Bool = true) -> Process {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
    if let log {
        fm.createFile(atPath: log, contents: nil)
        let fh = FileHandle(forWritingAtPath: log)
        p.standardOutput = fh
        p.standardError = fh
    }
    do { try p.run() } catch { die("起不来 \(exe)：\(error)") }
    guard wait else { return p }
    let deadline = Date().addingTimeInterval(timeout)
    while p.isRunning && Date() < deadline { usleep(5_000) }
    if p.isRunning {
        FileHandle.standardError.write("超时，杀掉 \(exe)\n".data(using: .utf8)!)
        p.terminate()
        killApp()
    }
    return p
}
func killApp() { runProcess("/usr/bin/pkill", ["-x", "V1Launch"], timeout: 5) }

func freshDB(from pristine: String, to db: String) {
    for s in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: db + s) }
    do { try fm.copyItem(atPath: pristine, toPath: db) } catch { die("复制作品库失败：\(error)") }
}

func ms(_ r: [String: Any], _ k: String) -> Double? { (r["marks"] as? [String: Double])?[k] }

// MARK: launch：每次一个新进程，从进程创建量到可操作、到切完第一刀

func launchSeries() {
    let app = opt("--app"), mode = opt("--mode"), pristine = opt("--db")
    let runs = Int(opt("--runs", "11"))!
    let dir = opt("--work") + "/" + opt("--label")
    try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let exe = app + "/Contents/MacOS/V1Launch"
    for r in 0..<runs {
        let tag = String(format: "run-%02d", r)
        let db = "\(dir)/\(tag).db", out = "\(dir)/\(tag).json"
        freshDB(from: pristine, to: db)
        try? fm.removeItem(atPath: out)
        var env = ["SPIKE_DB": db, "SPIKE_OUT": out, "SPIKE_IDLE": "3"]
        if flag("--poster") { env["SPIKE_POSTER"] = "1" }
        if flag("--check") { env["SPIKE_CHECK"] = dir }
        if flag("--background") { env["SPIKE_BACKGROUND"] = "1" }
        for (i, a) in argv.enumerated() where a == "--set" && i + 1 < argv.count {  // 对照实验用的开关
            let kv = argv[i + 1].split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { env[kv[0]] = kv[1] }
        }
        usleep(1_500_000) // 让上一个进程的收尾和系统缓存回写落定
        let t = wallNow()
        if mode == "direct" {
            runProcess(exe, [], env: env, log: "\(dir)/\(tag).log")
        } else {
            // 系统启动服务拉起的进程是自己的「责任进程」，读外接盘要用户在隐私弹窗里点允许，测试时没人点，
            // open() 会一直卡住。所以库文件由 open 接到标准输入（应用读进内存库），结果从标准输出写回，不开素材。
            guard let bytes = fm.contents(atPath: db), let server = LoopbackServer(payload: bytes) else { die("回环端口开不了") }
            env["SPIKE_DB"] = "tcp:\(server.port)"
            env["SPIKE_OUT"] = nil
            env["SPIKE_NO_MEDIA"] = "1"
            var args = flag("--background") ? ["-W", "-g"] : ["-W"]
            for (k, v) in env.sorted(by: { $0.key < $1.key }) { args += ["--env", "\(k)=\(v)"] }
            runProcess("/usr/bin/open", args + [app], log: "\(dir)/\(tag).log")
            if let d = server.wait(timeout: 5), !d.isEmpty { fm.createFile(atPath: out, contents: d) }
        }
        guard var res = readJSON(out) else { print("\(tag)：没有结果（看 \(tag).log）"); continue }
        res["launcher"] = mode
        res["launch_wall"] = t
        if let ps = res["proc_start_wall"] as? Double { res["launch_to_proc_ms"] = (ps - t) * 1000 }
        writeJSON(res, to: out)
        for s in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: db + s) }
        func f(_ k: String) -> String { ms(res, k).map { String(format: "%6.0f", $0) } ?? "     -" }
        print("\(tag) [\(mode)] 首帧\(f("first_frame")) 可点\(f("click_handled")) 预览\(f("preview_frame"))"
            + " 切完\(f("split_drawn")) 毫秒；空闲内存 \(String(format: "%.1f", res["footprint_idle_mb"] as? Double ?? -1)) MB")
    }
}

// MARK: resident：关窗不退出，再 `open` 一次把窗口叫回来

func residentSeries() {
    let app = opt("--app"), pristine = opt("--db")
    let runs = Int(opt("--runs", "10"))!, gap = Double(opt("--gap", "3"))!
    let dir = opt("--work") + "/" + opt("--label")
    try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let db = dir + "/resident.db", out = dir + "/launch.json", events = dir + "/events.jsonl"
    freshDB(from: pristine, to: db)
    for f in [out, events] { try? fm.removeItem(atPath: f) }
    var env = ["SPIKE_DB": db, "SPIKE_OUT": out, "SPIKE_EVENTS": events, "SPIKE_RESIDENT": String(runs), "SPIKE_IDLE": "1"]
    if flag("--background") { env["SPIKE_BACKGROUND"] = "1" }
    // 直接执行拉起（读得了外接盘）；之后用 `open` 叫回窗口，叫回本身不读盘
    let host = runProcess(app + "/Contents/MacOS/V1Launch", [], env: env, log: dir + "/app.log", wait: false)

    func lines() -> [[String: Any]] {
        guard let s = try? String(contentsOfFile: events, encoding: .utf8) else { return [] }
        return s.split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
    }
    func waitFor(_ type: String, _ k: Int, timeout: Double) -> [String: Any]? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let l = lines().first(where: { $0["type"] as? String == type && $0["k"] as? Int == k }) { return l }
            usleep(20_000)
        }
        return nil
    }
    var results: [[String: Any]] = []
    for k in 1...runs {
        guard let closed = waitFor("closed", k - 1, timeout: 60) else { print("等不到第 \(k - 1) 次关窗"); break }
        usleep(UInt32(gap * 1_000_000))
        let t = wallNow()
        runProcess("/usr/bin/open", flag("--background") ? ["-g", app] : [app], timeout: 10)
        let tOpenDone = wallNow()
        guard let shown = waitFor("shown", k, timeout: 10) else { print("第 \(k) 次叫不回窗口"); break }
        usleep(300_000)
        let visible = lines().first { $0["type"] as? String == "visible" && $0["k"] as? Int == k }
        var r: [String: Any] = ["k": k, "open_cmd_ms": (tOpenDone - t) * 1000,
                                "event_ms": ((shown["event_wall"] as! Double) - t) * 1000,
                                "shown_ms": ((shown["shown_wall"] as! Double) - t) * 1000,
                                "in_app_ms": ((shown["shown_wall"] as! Double) - (shown["event_wall"] as! Double)) * 1000,
                                "key": shown["key"] ?? false, "hidden_footprint_mb": closed["footprint_mb"] ?? -1]
        if let v = visible?["wall"] as? Double { r["visible_ms"] = (v - t) * 1000 }
        r["back_ms"] = max(r["shown_ms"] as! Double, r["visible_ms"] as? Double ?? 0)
        results.append(r)
        print(String(format: "叫回 %2d：open 起到窗口回来 %.0f 毫秒（应用收到事件 %.0f，应用内 %.1f）；关窗驻留时内存 %.1f MB",
                     k, r["back_ms"] as! Double, r["event_ms"] as! Double, r["in_app_ms"] as! Double,
                     closed["footprint_mb"] as? Double ?? -1))
    }
    let deadline = Date().addingTimeInterval(20)
    while host.isRunning && Date() < deadline { usleep(50_000) }
    if host.isRunning { host.terminate(); killApp() }
    writeJSON(["runs": results, "gap_s": gap], to: dir + "/resident.json")
    for s in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: db + s) }
}

// MARK: report：中位和最大（不含第一次），第一次单列

func median(_ xs: [Double]) -> Double {
    let s = xs.sorted()
    guard !s.isEmpty else { return .nan }
    return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
}

/// 冷启动到可操作：首帧上屏（刷新回调）、窗口服务器报可见、投进去的点击处理完，三者取最晚。
func coldReady(_ r: [String: Any]) -> Double? {
    guard let a = ms(r, "first_frame"), let b = ms(r, "click_handled") else { return nil }
    return max(a, b, ms(r, "window_visible") ?? 0)
}

func report() {
    let work = opt("--work")
    let labels = ((try? fm.contentsOfDirectory(atPath: work)) ?? []).sorted()
    var md = "| 系列 | 指标 | 第一次 | 中位 | 最大 | 次数 |\n|---|---|---:|---:|---:|---:|\n"
    let metrics: [(String, ([String: Any]) -> Double?)] = [
        ("冷启动到可操作（首帧上屏、窗口可见、点击已处理，取最晚）", coldReady),
        ("重开到能切第一刀（预览出画面 + 分割重画上屏）", { r in
            r["launcher"] as? String == "open" ? nil : ms(r, "split_drawn") }), // open 方式不开素材
        ("　进程创建 → main", { ms($0, "main") }),
        ("　读作品库（列表 + 快照 + 重放日志）", { $0["db_ms"] as? Double }),
        ("　→ didFinishLaunching", { ms($0, "did_finish_launching") }),
        ("　→ 窗口排上（makeKeyAndOrderFront 返回）", { ms($0, "window_ordered") }),
        ("　→ 首帧上屏", { ms($0, "first_frame") }),
        ("　→ 窗口可见（窗口服务器通知）", { ms($0, "window_visible") }),
        ("　→ 素材轨道读完", { ms($0, "asset_loaded") }),
        ("　→ 合成描述搭好", { ms($0, "comp_built") }),
        ("　→ 播放器可播放", { ms($0, "item_ready") }),
        ("　→ 精确定位完成", { ms($0, "seek_done") }),
        ("　→ 预览出画面", { ms($0, "preview_frame") }),
        ("　分割：按键 → 重画上屏", { r in
            guard let a = ms(r, "split_posted"), let b = ms(r, "split_drawn") else { return nil }
            return b - a }),
        ("　分割命令（改文档 + 写日志）", { $0["command_ms"] as? Double }),
        ("`open` 命令 → 进程创建", { $0["launch_to_proc_ms"] as? Double }),
        ("`open` 命令 → 可操作", { r in
            guard r["launcher"] as? String == "open", let l = r["launch_to_proc_ms"] as? Double,
                  let c = coldReady(r) else { return nil }
            return l + c }),
        ("空闲 3 秒后内存 MB（phys_footprint）", { $0["footprint_idle_mb"] as? Double }),
    ]
    for label in labels {
        let dir = work + "/" + label
        if let res = readJSON(dir + "/resident.json"), let runs = res["runs"] as? [[String: Any]] {
            for (name, key) in [("驻留：`open` → 窗口回来（刷新回调和可见通知取晚）", "back_ms"),
                                ("驻留：`open` → 应用收到叫回事件", "event_ms"),
                                ("驻留：应用内（收到事件 → 上屏）", "in_app_ms"), ("驻留：关窗后内存 MB", "hidden_footprint_mb")] {
                let xs = runs.compactMap { $0[key] as? Double }
                md += String(format: "| %@ | %@ | — | %.1f | %.1f | %d |\n", label, name, median(xs), xs.max() ?? .nan, xs.count)
            }
            continue
        }
        let files = ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasPrefix("run-") && $0.hasSuffix(".json") }.sorted()
        let runs = files.compactMap { readJSON(dir + "/" + $0) }
        guard let first = runs.first else { continue }
        let rest = Array(runs.dropFirst())
        for (name, f) in metrics {
            let xs = rest.compactMap(f)
            guard let v0 = f(first) ?? xs.first else { continue }
            md += String(format: "| %@ | %@ | %.1f | %.1f | %.1f | %d |\n", label, name, f(first) ?? .nan, median(xs), xs.max() ?? .nan, xs.count)
            _ = v0
        }
        let keyOK = rest.filter { $0["key_at_first_frame"] as? Bool == true }.count
        let timeouts = runs.filter { $0["timeout"] != nil }.count
        let fallback = runs.filter { $0["split_fallback"] != nil }.count
        md += "| \(label) | 首帧时窗口是键盘焦点 / 超时 / ⌘B 走兜底 | — | \(keyOK)/\(rest.count) | \(timeouts) 次超时 | \(fallback) 次兜底 |\n"
    }
    print(md)
    try? md.write(toFile: work + "/summary.md", atomically: true, encoding: .utf8)
}

switch argv.dropFirst().first {
case "seed":
    let sem = DispatchSemaphore(value: 0)
    let db = opt("--db"), media = opt("--media")
    Task.detached {
        do { try await seedLibrary(db: db, mediaPath: media) } catch { die("造库失败：\(error)") }
        sem.signal()
    }
    sem.wait()
case "launch": launchSeries()
case "resident": residentSeries()
case "report": report()
default: die("用法：v1bench seed|launch|resident|report …")
}
