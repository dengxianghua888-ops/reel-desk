// 冷启动测量工具（measure.sh 调用），和 native/App/Core 一起编，链内核（造库用 Kernel.Library）。
//   bench seed --library 目录 --works 200
//   bench launch --app 剪辑Agent.app --mode direct|open --runs N --work 目录 --label 名
//                [--library 目录] [--inline] [--hold 秒] [--resident]
//   bench windows            打印屏幕上各窗口的所属进程（看系统授权提示在不在）
//   bench report --work 目录
// 应用在计时模式下把结果经分布式通知发回来（见 App/UI/LaunchProbe.swift）。
import CoreGraphics
import Foundation
import Kernel

let argv = CommandLine.arguments
func opt(_ name: String, _ def: String? = nil) -> String {
    if let i = argv.firstIndex(of: name), i + 1 < argv.count { return argv[i + 1] }
    if let def { return def }
    die("缺参数 \(name)")
}
func flag(_ name: String) -> Bool { argv.contains(name) }
func die(_ s: String) -> Never { FileHandle.standardError.write(Data((s + "\n").utf8)); exit(1) }
func now() -> Double { Date().timeIntervalSince1970 }
let fm = FileManager.default

func writeJSON(_ obj: Any, _ path: String) {
    if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .prettyPrinted]) {
        try? d.write(to: URL(fileURLWithPath: path))
    }
}
func readJSON(_ path: String) -> [String: Any]? {
    guard let d = fm.contents(atPath: path) else { return nil }
    return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
}

// MARK: 收应用发回的结果

var inbox: [[String: Any]] = []
DistributedNotificationCenter.default().addObserver(
    forName: Notification.Name("com.editing-agent.native.dev.probe"), object: nil, queue: .main
) { n in
    guard let s = n.object as? String,
          let o = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] else { return }
    inbox.append(o)
}

func waitFor(run: String, phase: String, timeout: Double) -> [String: Any]? {
    let deadline = now() + timeout
    while now() < deadline {
        if let i = inbox.firstIndex(where: { $0["run"] as? String == run && $0["phase"] as? String == phase }) {
            return inbox.remove(at: i)
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005))
    }
    return nil
}

@discardableResult
func spawn(_ exe: String, _ args: [String], env: [String: String] = [:], log: String? = nil) -> Process {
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
    return p
}

/// 等应用进程退出；超时就杀掉（只杀这个包里的可执行文件）。
func waitGone(pid: Int?, app: String, timeout: Double = 10) {
    let deadline = now() + timeout
    if let pid {
        while now() < deadline, kill(pid_t(pid), 0) == 0 { usleep(20_000) }
        if kill(pid_t(pid), 0) != 0 { return }
    }
    let k = spawn("/usr/bin/pkill", ["-9", "-f", app + "/Contents/MacOS/"])
    k.waitUntilExit()
}

// MARK: launch

func launchSeries() {
    let app = opt("--app"), mode = opt("--mode"), runs = Int(opt("--runs", "11"))!
    let dir = opt("--work") + "/" + opt("--label")
    let library = opt("--library", "")
    try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    var env: [String: String] = ["EDITING_AGENT_LIBRARY_DIR": library]
    if flag("--inline") {
        // `open` 拉起的进程读外接盘会卡在系统授权提示上：作品列表直接递进去，应用不读盘
        guard let lib = try? Library.open(library), let items = try? lib.list(),
              let data = try? JSONEncoder().encode(items.map(WorkRow.init)) else { die("读不出作品列表") }
        lib.close()
        env["EDITING_AGENT_PROBE_WORKS"] = data.base64EncodedString()
    }
    if flag("--hold") { env["EDITING_AGENT_PROBE_HOLD"] = opt("--hold") }
    if flag("--resident") { env["EDITING_AGENT_PROBE_RESIDENT"] = "1" }
    let exe = app + "/Contents/MacOS/EditingAgent"
    for r in 0..<runs {
        let tag = String(format: "run-%02d", r)
        let id = "\(opt("--label"))-\(tag)-\(UUID().uuidString.prefix(8))"
        var e = env
        e["EDITING_AGENT_PROBE"] = id
        usleep(1_500_000) // 让上一个进程的收尾和系统缓存回写落定
        let t = now()
        if mode == "direct" {
            spawn(exe, [], env: e, log: "\(dir)/\(tag).log")
        } else {
            var args = ["-n"]
            for (k, v) in e.sorted(by: { $0.key < $1.key }) { args += ["--env", "\(k)=\(v)"] }
            spawn("/usr/bin/open", args + [app], log: "\(dir)/\(tag).log")
        }
        let timeout = flag("--hold") ? Double(opt("--hold"))! + 20 : 40
        var during: [String] = []
        if flag("--hold") {
            usleep(UInt32(Double(opt("--hold"))! * 500_000))
            during = windowOwners()
        }
        guard var res = waitFor(run: id, phase: "launch", timeout: timeout) else {
            print("\(tag)：没收到结果（看 \(tag).log）")
            waitGone(pid: nil, app: app, timeout: 0)
            continue
        }
        res["launcher"] = mode
        res["launch_wall"] = t
        if let ps = res["proc_start_wall"] as? Double { res["launch_to_proc_ms"] = (ps - t) * 1000 }
        if !during.isEmpty { res["windows_during"] = during }
        if flag("--resident") { resident(app: app, id: id, into: &res) }
        writeJSON(res, "\(dir)/\(tag).json")
        waitGone(pid: res["pid"] as? Int, app: app)
        if flag("--hold") { res["windows_after"] = windowOwners(); writeJSON(res, "\(dir)/\(tag).json") }
        let m = res["marks"] as? [String: Double] ?? [:]
        func f(_ k: String) -> String { m[k].map { String(format: "%5.0f", $0) } ?? "    -" }
        print("\(tag) [\(mode)] 首帧\(f("first_frame")) 列表\(f("list_shown")) 点击\(f("click_handled"))"
            + " 可操作\(f("ready")) 毫秒；内存 \(String(format: "%.1f", res["footprint_mb"] as? Double ?? -1)) MB；"
            + "主线程最长间隔 \(String(format: "%.0f", res["main_max_gap_ms"] as? Double ?? -1)) 毫秒；"
            + "作品库 \(res["library_state"] ?? "-")")
    }
}

/// 驻留：应用关窗后等 3 秒，`open` 一次（系统发「重新打开」事件，同点程序坞图标），量窗口回来。
func resident(app: String, id: String, into res: inout [String: Any]) {
    guard let closed = waitFor(run: id, phase: "closed", timeout: 10) else { res["resident_error"] = "没关窗"; return }
    res["hidden_footprint_mb"] = closed["footprint_mb"]
    res["hidden_visible"] = closed["visible"]
    usleep(3_000_000)
    let t = now()
    spawn("/usr/bin/open", [app]).waitUntilExit()
    guard let back = waitFor(run: id, phase: "reopen", timeout: 10),
          let ev = back["event_wall"] as? Double, let shown = back["shown_wall"] as? Double else {
        res["resident_error"] = "叫不回窗口"
        return
    }
    res["reopen_ms"] = (shown - t) * 1000
    res["reopen_in_app_ms"] = (shown - ev) * 1000
    res["reopen_key"] = back["key"]
}

// MARK: windows

func windowOwners() -> [String] {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    return Array(Set(list.compactMap { $0[kCGWindowOwnerName as String] as? String })).sorted()
}

// MARK: report

func median(_ xs: [Double]) -> Double {
    let s = xs.sorted()
    guard !s.isEmpty else { return .nan }
    return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
}

func report() {
    let work = opt("--work")
    let labels = ((try? fm.contentsOfDirectory(atPath: work)) ?? []).filter { !$0.contains(".") }.sorted()
    func mk(_ k: String) -> ([String: Any]) -> Double? { { ($0["marks"] as? [String: Double])?[k] } }
    func num(_ k: String) -> ([String: Any]) -> Double? { { $0[k] as? Double } }
    let metrics: [(String, ([String: Any]) -> Double?)] = [
        ("冷启动到可操作（首帧、窗口可见、列表上屏、点击处理完，取最晚）", mk("ready")),
        ("`open` 命令 → 可操作", { r in
            guard r["launcher"] as? String == "open", let l = r["launch_to_proc_ms"] as? Double,
                  let c = mk("ready")(r) else { return nil }
            return l + c }),
        ("空闲 3 秒后内存 MB（phys_footprint）", num("footprint_mb")),
        ("空闲时主线程最长间隔（毫秒，心跳 50）", num("main_max_gap_ms")),
        ("　进程创建 → main", mk("main")),
        ("　→ 作品列表读出", mk("library_loaded")),
        ("　→ didFinishLaunching", mk("did_finish_launching")),
        ("　→ 窗口排上", mk("window_ordered")),
        ("　→ 首帧上屏", mk("first_frame")),
        ("　→ 窗口可见", mk("window_visible")),
        ("　→ 列表上屏", mk("list_shown")),
        ("　→ 点击处理完", mk("click_handled")),
        ("　→ 作品库转「等待」（超过 1 秒没读出）", mk("library_waiting")),
        ("`open` 命令 → 进程创建", num("launch_to_proc_ms")),
        ("驻留：`open` → 窗口回来", num("reopen_ms")),
        ("驻留：应用内（收到事件 → 上屏）", num("reopen_in_app_ms")),
        ("驻留：关窗后内存 MB", num("hidden_footprint_mb")),
    ]
    var md = "| 系列 | 指标 | 第一次 | 中位 | 最大 | 次数 |\n|---|---|---:|---:|---:|---:|\n"
    for label in labels {
        let dir = work + "/" + label
        let files = ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".json") }.sorted()
        let runs = files.compactMap { readJSON(dir + "/" + $0) }
        guard let first = runs.first else { continue }
        let rest = Array(runs.dropFirst())
        for (name, f) in metrics {
            let xs = rest.compactMap(f)
            guard f(first) != nil || !xs.isEmpty else { continue }
            md += String(format: "| %@ | %@ | %.1f | %.1f | %.1f | %d |\n", label, name, f(first) ?? .nan,
                         median(xs), xs.max() ?? .nan, xs.count)
        }
        let states = runs.map { "\($0["finish"] ?? "-")/\($0["library_state"] ?? "-")" }
        md += "| \(label) | 结束方式/作品库状态 | \(states.first ?? "-") | \(Set(states.dropFirst()).sorted().joined(separator: " ")) | — | \(runs.count) |\n"
    }
    print(md)
    try? md.write(toFile: work + "/summary.md", atomically: true, encoding: .utf8)
}

// MARK: seed

func seed() {
    let n = Int(opt("--works", "200"))!
    do {
        let lib = try Library.open(opt("--library"))
        defer { lib.close() }
        let items = try lib.create(names: (1...n).map { "样例作品 \($0)" })
        // --media 文件…：给「样例作品 N」登记几个素材（自检截图用）。测量工具不链媒体线，媒体属性是占位值。
        if let i = argv.firstIndex(of: "--media"), let top = items.last {
            let files = Array(argv[(i + 1)...].prefix { !$0.hasPrefix("--") })
            let engine = try lib.open(top.id)
            let done = DispatchSemaphore(value: 0)
            Task {
                let info = MediaInfo(duration: TimeBase.perSecond, width: 0, height: 0, frameDuration: 0,
                                     variableFrameRate: false, codec: "", bitDepth: 0, transfer: "", primaries: "",
                                     matrix: "", rotation: 0, hasAudio: false)
                do {
                    for f in files {
                        let cmd = ImportAsset(id: UUID().uuidString.lowercased(), identity: try FileIdentity.read(f),
                                              media: info)
                        _ = try await engine.perform(cmd, actor: "bench")
                    }
                } catch { die("登记素材失败：\(error)") }
                await engine.close()
                done.signal()
            }
            done.wait()
        }
    } catch { die("造库失败：\(error)") }
    print("造好 \(n) 个作品：\(opt("--library"))")
}

switch argv.dropFirst().first {
case "seed": seed()
case "launch": launchSeries()
case "windows": print(windowOwners().joined(separator: "\n"))
case "report": report()
default: die("用法：bench seed|launch|windows|report …")
}
