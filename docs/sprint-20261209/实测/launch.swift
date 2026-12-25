// 原生启动小实测：AppKit 窗口 + SwiftUI 作品列表 + 自绘时间线 + SQLite 读作品表。
// 量：进程创建 → main → 启动完成 → 首帧上屏；空闲内存占用。
import AppKit
import SwiftUI
import SQLite3
import AVFoundation
import Observation
import Darwin

func wallNow() -> Double {
    var tv = timeval(); gettimeofday(&tv, nil)
    return Double(tv.tv_sec) + Double(tv.tv_usec) / 1e6
}
func processStart() -> Double {
    var kp = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
    sysctl(&mib, 4, &kp, &size, nil, 0)
    let tv = kp.kp_proc.p_un.__p_starttime
    return Double(tv.tv_sec) + Double(tv.tv_usec) / 1e6
}
func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1048576 : -1
}

let tMain = wallNow()
let tProc = processStart()
let env = ProcessInfo.processInfo.environment
let dbPath = env["SPIKE_DB"] ?? ""
let outPath = env["SPIKE_OUT"] ?? ""
let mediaPath = env["SPIKE_MEDIA"] ?? ""
let idleSeconds = Double(env["SPIKE_IDLE"] ?? "0") ?? 0

@Observable final class Library {
    var projects: [String] = []
    var dbMs: Double = 0
    func load() {
        let t0 = wallNow()
        var db: OpaquePointer?
        guard !dbPath.isEmpty, sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else { return }
        sqlite3_exec(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; CREATE TABLE IF NOT EXISTS projects(id INTEGER PRIMARY KEY, name TEXT, updated REAL, snapshot BLOB);", nil, nil, nil)
        var count: Int32 = 0
        var st: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT count(*) FROM projects", -1, &st, nil)
        if sqlite3_step(st) == SQLITE_ROW { count = sqlite3_column_int(st, 0) }
        sqlite3_finalize(st)
        if count == 0 {
            sqlite3_exec(db, "BEGIN", nil, nil, nil)
            let blob = [UInt8](repeating: 7, count: 256 * 1024) // 每个作品 256 KB 快照
            sqlite3_prepare_v2(db, "INSERT INTO projects(name, updated, snapshot) VALUES(?,?,?)", -1, &st, nil)
            for i in 0..<200 {
                sqlite3_reset(st)
                sqlite3_bind_text(st, 1, "作品 \(i)", -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_bind_double(st, 2, Double(i))
                sqlite3_bind_blob(st, 3, blob, Int32(blob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_step(st)
            }
            sqlite3_finalize(st)
            sqlite3_exec(db, "COMMIT", nil, nil, nil)
        }
        // 启动路径：只读列表（名字和时间），再读最近一个作品的快照
        sqlite3_prepare_v2(db, "SELECT name FROM projects ORDER BY updated DESC LIMIT 200", -1, &st, nil)
        var names: [String] = []
        while sqlite3_step(st) == SQLITE_ROW { names.append(String(cString: sqlite3_column_text(st, 0))) }
        sqlite3_finalize(st)
        sqlite3_prepare_v2(db, "SELECT snapshot FROM projects ORDER BY updated DESC LIMIT 1", -1, &st, nil)
        if sqlite3_step(st) == SQLITE_ROW { _ = sqlite3_column_bytes(st, 0) }
        sqlite3_finalize(st)
        sqlite3_close(db)
        projects = names
        dbMs = (wallNow() - t0) * 1000
    }
}

struct Sidebar: View {
    let library: Library
    var body: some View {
        List(library.projects, id: \.self) { Text($0) }
            .frame(minWidth: 220)
    }
}

final class TimelineView: NSView {
    var onFirstDraw: (() -> Void)?
    private var drawn = false
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedWhite: 0.12, alpha: 1).setFill(); bounds.fill()
        for track in 0..<4 {
            for clip in 0..<50 {
                let r = NSRect(x: CGFloat(clip) * 26 + 4, y: CGFloat(track) * 44 + 8, width: 22, height: 36)
                NSColor(calibratedHue: CGFloat(track) * 0.2 + 0.1, saturation: 0.6, brightness: 0.8, alpha: 1).setFill()
                NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4).fill()
            }
        }
        if !drawn { drawn = true; onFirstDraw?() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    let library = Library()
    var marks: [String: Double] = ["proc_to_main_ms": (tMain - tProc) * 1000]
    var player: AVPlayer?

    func applicationDidFinishLaunching(_ note: Notification) {
        marks["did_finish_launching_ms"] = (wallNow() - tProc) * 1000
        library.load()
        marks["db_ms"] = library.dbMs
        window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1280, height: 760),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "启动实测"
        let split = NSSplitView(frame: window.contentLayoutRect)
        split.isVertical = true
        let side = NSHostingView(rootView: Sidebar(library: library))
        let right = NSSplitView(); right.isVertical = false
        let preview = NSView(); preview.wantsLayer = true
        preview.layer?.backgroundColor = NSColor.black.cgColor
        if !mediaPath.isEmpty {
            let p = AVPlayer(url: URL(fileURLWithPath: mediaPath))
            let layer = AVPlayerLayer(player: p)
            layer.frame = CGRect(x: 0, y: 0, width: 960, height: 400)
            preview.layer?.addSublayer(layer)
            player = p
        }
        let timeline = TimelineView()
        timeline.onFirstDraw = { [weak self] in
            self?.marks["first_draw_ms"] = (wallNow() - tProc) * 1000
            CATransaction.flush()
            DispatchQueue.main.async { self?.firstFrameOnScreen() }
        }
        right.addArrangedSubview(preview); right.addArrangedSubview(timeline)
        split.addArrangedSubview(side); split.addArrangedSubview(right)
        window.contentView = split
        split.setPosition(240, ofDividerAt: 0)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        marks["window_ordered_ms"] = (wallNow() - tProc) * 1000
    }

    func firstFrameOnScreen() {
        marks["first_frame_ms"] = (wallNow() - tProc) * 1000
        marks["first_frame_wall"] = wallNow()
        marks["footprint_at_first_frame_mb"] = footprintMB()
        DispatchQueue.main.asyncAfter(deadline: .now() + idleSeconds) { [self] in
            marks["footprint_idle_mb"] = footprintMB()
            let data = try! JSONSerialization.data(withJSONObject: marks, options: [.sortedKeys])
            if outPath.isEmpty { print(String(data: data, encoding: .utf8)!) }
            else { try? data.write(to: URL(fileURLWithPath: outPath)) }
            NSApp.terminate(nil)
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
