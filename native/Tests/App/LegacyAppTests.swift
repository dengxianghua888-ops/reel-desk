// 导入旧作品的入口：旧版在不在跑只认进程表里的 bundle id（表是注入的，不看真的进程表）；新版自己的 bundle id
// （从 package.sh 读）和旧版不一样，表里只有新版时不算旧版在跑。旧版的数据目录从作品库目录推，有旧库才出入口；
// 测试用临时目录，不碰真的应用支持目录。结果按作品一行，最上面一句总数。
import Foundation
import Kernel
import Testing

@Suite struct LegacyAppTests {
    @Test func onlyTheOldBundleIDCountsAsTheOldVersionRunning() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../scripts/package.sh").standardizedFileURL
        let script = try String(contentsOf: package, encoding: .utf8)
        let line = try #require(script.split(separator: "\n").first { $0.hasPrefix("BUNDLE_ID=") })
        let mine = String(line.dropFirst("BUNDLE_ID=".count))
        #expect(mine == "com.editing-agent.native.dev" && mine != LegacyApp.bundleID)

        let others: [String?] = [mine, nil, "com.apple.finder", "local.editing-agent.v2", "local.editing-agent"]
        #expect(!LegacyApp.running(others) && LegacyApp.hint(others) == nil)
        #expect(LegacyApp.running(others + ["local.editing-agent.v1"]))
        #expect(LegacyApp.hint([nil, "local.editing-agent.v1"]) == UIText.legacyRunning)
    }

    @Test func entryShowsOnlyWhenTheLibraryHasOldData() throws {
        let library = try scratchDir().path
        let old = LegacyApp.dataDirectory(library: library)
        #expect(old == library + "/data" && LegacyApp.dataDirectory(library: library + "/") == old)
        #expect(!LegacyCopy.isLegacyDirectory(old))
        try FileManager.default.createDirectory(atPath: old + "/product", withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: old + "/product/workspace-product.sqlite", contents: Data()))
        #expect(LegacyCopy.isLegacyDirectory(old))
    }

    @Test func eachOldWorkGetsOneRowAndTheTopLineCounts() {
        let w = LegacyWork(id: "w1", name: "开场", project: "毕业片", revision: "r1")
        let names = ["p1": "毕业片 · 开场"]
        #expect(LegacyApp.row(w, .imported(project: "p1"), losses: ["转场「溶解」导不进来"], note: "另导了一份",
                              names: names)
            == LegacyRow(title: "毕业片 · 开场", result: "导成了「毕业片 · 开场」", failed: false,
                         details: ["转场「溶解」导不进来", "另导了一份"]))
        let bare = LegacyWork(id: "w2", name: "片尾", project: "", revision: "r2")
        #expect(LegacyApp.row(bare, .alreadyImported(project: "gone"), losses: [], note: nil, names: names)
            == LegacyRow(title: "片尾", result: "以前导过", failed: false, details: []))
        #expect(LegacyApp.row(bare, .skipped, losses: ["格式 v9 认不得"], note: nil, names: [:]).result == UIText.legacySkipped)
        let failed = LegacyApp.row(bare, .failed("磁盘满了"), losses: [], note: nil, names: [:])
        #expect(failed.failed && failed.result == UIText.legacyWorkFailed("磁盘满了"))
        #expect(LegacyApp.summary([.imported(project: "a"), .imported(project: "b"), .failed("x")]) == "导成 2 个，没导成 1 个")
        #expect(LegacyApp.summary([]) == UIText.legacyNothing)
    }

    @Test func progressSaysWhichWorkOfHowMany() {
        let w = LegacyWork(id: "w1", name: "开场", project: "毕业片", revision: "r1")
        var asked = 0
        let names = { () -> [String: String] in asked += 1; return [:] }
        #expect(LegacyApp.step(LegacyImportProgress(stage: .copying, index: 0, total: 0, work: nil), names: names)
            == .status(UIText.legacyCopying))
        #expect(LegacyApp.step(LegacyImportProgress(stage: .importing, index: 3, total: 12, work: w), names: names)
            == .status("正在导入第 3 个，共 12 个：毕业片 · 开场"))
        #expect(asked == 0) // 只在导完一个时才查作品名
    }
}
