// 作品列表的一行和起名规则。作品库本身是内核的 `Library`（K-1），这里只有界面要显示的那几样；
// 单独一个类型是因为计时探针要把列表经环境变量递进来，而 `Library.Item` 在内核外建不出来。
import Foundation
import Kernel

struct WorkRow: Codable, Equatable, Sendable {
    let id: String
    let name: String
    /// 最近打开时间，Unix 毫秒；新建后没打开过时等于建立时间。
    let openedAt: Int64
    /// 封面帧图片的路径（回首页时存的）；没有时为 nil。
    let cover: String?

    init(id: String, name: String, openedAt: Int64, cover: String? = nil) {
        self.id = id
        self.name = name
        self.openedAt = openedAt
        self.cover = cover
    }

    init(_ item: Library.Item) {
        self.init(id: item.id, name: item.name, openedAt: item.openedAt, cover: item.cover)
    }
}

enum WorkNames {
    static let limit = 60

    /// 用户输入的名字：去掉首尾空白，超过 60 个字截断；空的用 `fallback`。
    static func clean(_ input: String, fallback: String) -> String {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return fallback }
        return s.count > limit ? String(s.prefix(limit)) : s
    }

    /// 「未命名作品 N」，N 取没被占用的最小正整数。
    static func defaultName(existing: [String]) -> String {
        let taken = Set(existing)
        var n = 1
        while taken.contains("\(UIText.untitledWork) \(n)") { n += 1 }
        return "\(UIText.untitledWork) \(n)"
    }
}
