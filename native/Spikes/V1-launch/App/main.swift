// V1 启动实测应用入口。
// 启动顺序（关键路径尽量并行）：
//   1. main 里同步读作品库：作品列表 + 最近作品的快照和日志尾巴（几毫秒）；
//   2. 立刻在后台线程开素材、搭预览用的合成描述（最慢的一段，和窗口初始化并行）；
//   3. 主线程起 NSApplication、建窗口、画时间线；
//   4. 合成描述到了就交给播放器，定位到播放头那一帧。
import AppKit
import Foundation

/// `open` 方式拉起时和测量工具之间的回环连接；结果从这里发回。
var loopback: LoopbackClient?

/// 时间点记录：毫秒，从进程创建算起。
final class Marks {
    static let shared = Marks()
    let t0 = processStartWall()
    let tMain = wallNow()
    private var values: [String: Double] = [:]
    private var extra: [String: Any] = [:]
    private let lock = NSLock()

    @discardableResult
    func mark(_ name: String) -> Double {
        let ms = (wallNow() - t0) * 1000
        lock.lock(); defer { lock.unlock() }
        if let v = values[name] { return v }
        values[name] = ms
        return ms
    }
    func has(_ name: String) -> Bool { lock.lock(); defer { lock.unlock() }; return values[name] != nil }
    func set(_ name: String, _ value: Any) { lock.lock(); extra[name] = value; lock.unlock() }
    func dump() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        var out = extra
        out["marks"] = values
        out["proc_start_wall"] = t0
        return out
    }
}

struct Config {
    let db: String
    let out: String          // 结果 JSON；空则打印到标准输出
    let events: String       // 驻留测量的事件流（每行一条 JSON）
    let idle: Double         // 分割完成后空闲多久再量内存
    let auto: Bool           // 自动走一遍：点一下时间线、⌘B 分割、量内存、退出
    let poster: Bool         // 先显示库里存的封面帧，播放器的帧到了再盖上
    let resident: Int        // 驻留测量：关窗再被叫回来几次
    let check: String        // 自检目录：存界面截图和应显示的帧
    let background: Bool     // 不抢前台（别人占着屏幕时自检用）
    let media: Bool          // 开素材、出预览；`open` 方式拉起时读不了外接盘，只能关掉
    static func fromEnv() -> Config {
        let e = ProcessInfo.processInfo.environment
        return Config(db: e["SPIKE_DB"] ?? "", out: e["SPIKE_OUT"] ?? "", events: e["SPIKE_EVENTS"] ?? "",
                      idle: Double(e["SPIKE_IDLE"] ?? "3") ?? 3, auto: e["SPIKE_AUTO"] != "0",
                      poster: e["SPIKE_POSTER"] == "1", resident: Int(e["SPIKE_RESIDENT"] ?? "0") ?? 0,
                      check: e["SPIKE_CHECK"] ?? "", background: e["SPIKE_BACKGROUND"] == "1",
                      media: e["SPIKE_NO_MEDIA"] != "1")
    }
}

/// 启动时同步读出来的东西。
struct Boot {
    let store: Store
    let rows: [ProjectRow]
    var project: Project
    var lastSeq: Int64
    let replayed: Int
    let mediaOK: Bool
    let poster: Data?

    static func load(_ cfg: Config) throws -> Boot {
        let store: Store
        if cfg.db.hasPrefix("tcp:") {
            // `open` 方式：库字节从回环连接来（见 Loopback.swift），读进内存库
            guard let port = UInt16(cfg.db.dropFirst(4)), let link = LoopbackClient(port: port),
                  let bytes = link.receive() else { throw StoreError(description: "回环连接失败") }
            loopback = link
            store = try Store(bytes: bytes)
        } else {
            store = try Store(path: cfg.db)
        }
        let rows = try store.listProjects()
        guard let recent = (try store.state("recent")).flatMap({ Int64($0) }) ?? rows.first?.id else {
            throw StoreError(description: "作品库是空的")
        }
        let (project, lastSeq, replayed) = try store.loadProject(id: recent)
        // 素材身份：路径 + 大小 + 修改时间（设计决定第 2 条）；文件书签和抽样指纹只在对不上时才用
        var ok = true
        for m in project.media where cfg.media {
            var st = stat()
            if stat(m.path, &st) != 0 || Int64(st.st_size) != m.size { ok = false }
        }
        var poster: Data?
        if cfg.poster { poster = try store.poster(project: recent)?.jpeg }
        return Boot(store: store, rows: rows, project: project, lastSeq: lastSeq, replayed: replayed,
                    mediaOK: ok, poster: poster)
    }
}

let marks = Marks.shared
marks.mark("main")
let config = Config.fromEnv()
let boot: Boot
do {
    boot = try Boot.load(config)
} catch {
    FileHandle.standardError.write("启动失败：\(error)\n".data(using: .utf8)!)
    exit(2)
}
marks.mark("db_loaded")
marks.set("db_ms", (wallNow() - marks.tMain) * 1000)
marks.set("clips", boot.project.clipCount)
marks.set("projects", boot.rows.count)
marks.set("replayed", boot.replayed)
marks.set("media_ok", boot.mediaOK)

let mediaLoader = MediaLoader(project: boot.project)
if config.media { mediaLoader.start() }

let app = NSApplication.shared
let appDelegate = AppDelegate(config: config, boot: boot, loader: mediaLoader)
app.delegate = appDelegate
app.setActivationPolicy(.regular)
app.run()
