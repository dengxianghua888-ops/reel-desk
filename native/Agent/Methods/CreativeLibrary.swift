// 把创作包装进作品库，再逐条读出来。条目存在 Kernel/CreativeStore.swift 的 creative.sqlite 里；
// 三个旧库只借 `decodeCreativeItem` 校验正文，它不读写文件，所以旧库的 JSON 不会变。
import Foundation
import Kernel

public struct CreativeLibrary: Sendable {
    public struct Receipt: Sendable, Equatable {
        public let kind: CreativeItem.Kind
        public let originalID, localID: String
        /// false 是这份内容以前装过，`localID` 是原来那个。
        public let isNew: Bool
    }

    /// 能直接用的定义，ID 已换成本机 ID。模板这一版没有正文类型，只能保存和再导出。
    public enum Definition: Sendable, Equatable {
        case method(MethodDefinition), style(StyleCardV1), assistant(AssistantDefinition), template
    }

    public struct Installed: Sendable {
        public let localID: String
        /// 包里原样的条目，再导出用它。
        public let item: CreativeItem
        public let definition: Definition
        public let enabled: Bool
    }

    private let directory, accountName: String
    private let registered: Set<String>
    private let store: CreativeStore

    /// `directory` 是作品库目录，`registered` 是现在能用的工具名。
    public init(directory: String, registered: Set<String>, accountName: String = NSUserName()) {
        self.directory = directory
        self.registered = registered
        self.accountName = accountName
        store = CreativeStore(directory: directory)
    }

    /// 先查完整包和全部正文，再碰库文件：一条不合格就整包拒绝，什么也不写。返回时已落盘，回执按包内顺序；
    /// 同一个包再导一遍，回的是原来的本机 ID。新装的一律停用。
    public func importPackage(_ data: Data) throws -> [Receipt] {
        let items = try CreativePackageCodec.inspect(data).items
        let entries = try items.map { item -> CreativeStore.Entry in
            let localID = (item.kind == .assistant ? "a" : item.kind.rawValue) + "-" + UUID().uuidString.lowercased()
            _ = try definition(of: item, localID: localID, account: accountName)
            return (item.contentSHA256, item.kind.rawValue, localID, item.json.data)
        }
        return try zip(items, store.add(entries)).map {
            Receipt(kind: $0.kind, originalID: $0.id, localID: $1.localID, isNew: $1.isNew)
        }
    }

    /// 装好的条目，按导入先后。读不懂的（比如用到的工具改了名）单独列出来，不影响别的。
    public func items() throws -> (installed: [Installed], unreadable: [(localID: String, reason: String)]) {
        var installed: [Installed] = [], unreadable: [(localID: String, reason: String)] = []
        for row in try store.items() {
            do {
                let item = try CreativeItem.decode(CreativeItem.parseEnvelope(row.envelope), kinds: Set(CreativeItem.Kind.allCases))
                // 不查本机账户名：换了 Mac 或改了账户名，装好的条目照样要读得出。
                let definition = try definition(of: item, localID: row.localID, account: "")
                installed.append(Installed(localID: row.localID, item: item, definition: definition, enabled: row.enabled))
            } catch {
                unreadable.append((row.localID, error.localizedDescription))
            }
        }
        return (installed, unreadable)
    }

    public func setEnabled(_ localID: String, _ enabled: Bool) throws {
        if enabled, try items().installed.first(where: { $0.localID == localID })?.item.kind ?? .template == .template {
            throw MethodError("enabled", "不能启用：没有这个条目，或者它是模板、读不懂")
        }
        try store.setEnabled(localID, enabled)
    }

    private func definition(of item: CreativeItem, localID: String, account: String) throws -> Definition {
        switch item.kind {
        case .method:
            var method = try MethodLibrary(directory: directory, registered: registered, accountName: account,
                                           sha256: { CreativeItem.sha256(Data($0.utf8)) }).decodeCreativeItem(item)
            method.id = localID
            return .method(method)
        case .style:
            let card = try StyleCardLibrary(directory: directory, accountName: account).decodeCreativeItem(item)
            return .style(StyleCardV1(id: localID, revision: card.revision, name: card.name, summary: card.summary,
                                      preset: card.preset))
        case .assistant:
            var assistant = try AssistantLibrary(directory: directory, registered: registered,
                                                 accountName: account).decodeCreativeItem(item)
            assistant.id = localID
            return .assistant(assistant)
        case .template: return .template
        }
    }
}
