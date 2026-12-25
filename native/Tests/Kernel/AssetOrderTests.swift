// 素材按 id 的有序索引：`Document.assetIDs(after:limit:)` 按页读素材，不漏不重；登记、撤销登记、一组里后面
// 失败时撤回、解码、detached 以后，有序的 id 都和素材表对得上。
import Foundation
@testable import Kernel
import Testing

@Suite struct AssetOrderTests {
    @Test func assetIDsPageInOrderAndFollowTheTable() throws {
        var doc = Document()
        let ids = ["b", "a", "d", "c", "e", "素材2", "素材10"]
        var imports: [Diff] = []
        for id in ids { imports.append(try importAsset(id).apply(to: &doc)) }
        func all(_ d: Document) -> [String] { Array(d.assetIDs(limit: .max)) }
        #expect(all(doc) == ids.sorted())
        #expect(Array(doc.assetIDs(after: "b", limit: 2)) == ["c", "d"])
        #expect(Array(doc.assetIDs(after: "bb", limit: 2)) == ["c", "d"])
        #expect(doc.assetIDs(after: ids.max()!, limit: 5).isEmpty && doc.assetIDs(limit: 0).isEmpty)
        var seen: [String] = [], after = ""
        while case let page = doc.assetIDs(after: after, limit: 3), let last = page.last {
            seen += page
            after = last
        }
        #expect(seen == ids.sorted())

        // 撤销登记 c（反向差异去掉素材）；一组里登记 x 以后再登记已有的 a 失败，x 撤回
        try doc.apply(imports[3].inverted())
        let left = ids.sorted().filter { $0 != "c" }
        #expect(all(doc) == left && doc.assets["c"] == nil)
        let x = importAsset("x").asset, a = try #require(doc.assets["a"])
        #expect(throws: KernelError.self) { try doc.apply(Diff(addedAssets: [x, a])) }
        #expect(all(doc) == left)
        try doc.apply(imports[3])
        #expect(all(doc) == ids.sorted())

        let decoded = try JSONDecoder().decode(Document.self, from: JSONEncoder().encode(doc))
        #expect(all(decoded) == ids.sorted() && all(doc.detached()) == ids.sorted())
        #expect(doc.assetOrder == doc.assets.keys.sorted())
    }
}
