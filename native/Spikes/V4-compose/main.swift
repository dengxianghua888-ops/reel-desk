// V4 验证 · 入口。一次跑一种测量，结果以一行 JSON 打到标准输出。
//   v4 preview     --src 片 [--canvas 4k|1080] [--fps 30] [--seconds 20] [--blur region|full] [--plain 1] [--ci-mem MB]
//   v4 bench       --src 片 [--canvas 4k|1080] [--seconds 10] [--blur region|full]
//   v4 consistency --src 片 --out 目录
// 命令行程序里不用 Task {} 加信号量等主线程（会死锁）：Task.detached 加 RunLoop.main.run()，完了 exit。
import Foundation

var opts: [String: String] = [:]
let argv = CommandLine.arguments
var i = 2
while i + 1 < argv.count, argv[i].hasPrefix("--") { opts[String(argv[i].dropFirst(2))] = argv[i + 1]; i += 2 }
let mode = argv.count > 1 ? argv[1] : ""
guard let srcPath = opts["src"], ["preview", "bench", "consistency"].contains(mode) else {
    log("用法：v4 preview|bench|consistency --src 片 [--canvas 4k|1080] [--fps 30] [--seconds 20] [--blur region|full] [--out 目录]")
    exit(2)
}

var spec = Spec(src: URL(fileURLWithPath: srcPath))
if opts["canvas"] == "1080" { spec.canvas = CGSize(width: 1920, height: 1080) }
if let f = opts["fps"], let v = Int32(f) { spec.fps = v }
spec.fullBlur = opts["blur"] == "full"
spec.plain = opts["plain"] == "1"
if let m = opts["ci-mem"], let v = Int(m) { V4Compositor.ciMemoryLimitMB = v }
let seconds = Double(opts["seconds"] ?? "") ?? (mode == "bench" ? 10 : 20)

Task.detached {
    do {
        var r: [String: Any]
        switch mode {
        case "preview":
            spec.duration = seconds + 10   // 留出起播余量
            r = try await preview(spec, seconds: seconds)
        case "bench":
            spec.duration = seconds
            r = try await bench(spec)
        default:
            spec.duration = 4.5   // ProRes 4444 导出慢，段取短
            let out = URL(fileURLWithPath: opts["out"] ?? FileManager.default.currentDirectoryPath)
            r = try await consistency(spec, outDir: out)
        }
        r["mem_end_mb"] = r2(footprintMB())
        let data = try JSONSerialization.data(withJSONObject: r, options: [.sortedKeys])
        print(String(data: data, encoding: .utf8)!)
        exit(0)
    } catch {
        log("失败：\(error)")
        exit(1)
    }
}
RunLoop.main.run()
