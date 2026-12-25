// 接着上次剪：记住正在编辑的作品，冷启动回到它。记录是作品库根目录下的小文件 last-work，内容只有作品 id；
// 不进工程库，不进任何导出。在作品库的门上读写（AppModel）。
import Foundation

struct LastWork: Sendable {
    let path: String

    init(library: String) { path = library + "/last-work" }

    /// 没有记录、读不出来都是 nil。
    func read() -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

    /// 记下作品；nil 是清掉。整份写好再换上。
    func write(_ id: String?) throws {
        if let id {
            try Data(id.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        } else {
            do { try FileManager.default.removeItem(atPath: path) } catch CocoaError.fileNoSuchFile {}
        }
    }
}

/// 冷启动要不要自动打开上次的作品。整个进程只回答一次。
struct Resume {
    enum Step: Equatable { case stay, open(WorkRow), forget }
    private var asked = false

    /// `busy`：用户已经点了别的（在打开、开着编辑页、在导旧作品）。
    mutating func step(last: String?, works: [WorkRow], busy: Bool) -> Step {
        guard !asked else { return .stay }
        asked = true
        guard !busy, let last else { return .stay }
        return works.first { $0.id == last }.map(Step.open) ?? .forget
    }
}
