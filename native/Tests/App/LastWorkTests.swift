// 接着上次剪：记录的读写（记住、清掉、强杀后还在、坏文件）和冷启动自动打开的判断（目标不在、只认一次、
// 用户先点了别的不抢）。
import Foundation
import Testing

@Suite struct LastWorkTests {
    private let a = WorkRow(id: "3f2a9c1e-0000-4000-8000-00000000000a", name: "甲", openedAt: 2)
    private let b = WorkRow(id: "3f2a9c1e-0000-4000-8000-00000000000b", name: "乙", openedAt: 1)

    @Test func rememberedOnDiskUntilCleared() throws {
        let library = try scratchDir().path
        #expect(LastWork(library: library).read() == nil)
        try LastWork(library: library).write(nil) // 本来就没有
        try LastWork(library: library).write(a.id)
        try LastWork(library: library).write(b.id)
        // 进程被强杀后只剩磁盘上的东西：另起一个对象读
        #expect(LastWork(library: library).read() == b.id)
        try LastWork(library: library).write(nil)
        #expect(LastWork(library: library).read() == nil)
        #expect(!FileManager.default.fileExists(atPath: library + "/last-work"))
    }

    @Test func badFileNeverOpensAnything() throws {
        let library = try scratchDir().path
        let record = LastWork(library: library)
        try Data([0xff, 0xfe, 0x00]).write(to: URL(fileURLWithPath: record.path))
        var resume = Resume()
        #expect(resume.step(last: record.read(), works: [a], busy: false) == .stay)
        try Data("不是 id".utf8).write(to: URL(fileURLWithPath: record.path))
        var again = Resume()
        #expect(again.step(last: record.read(), works: [a], busy: false) == .forget)
        #expect(throws: (any Error).self) { try LastWork(library: library + "/没有这个目录").write(a.id) }
    }

    @Test func opensExactlyTheRememberedWorkOnce() {
        var resume = Resume()
        #expect(resume.step(last: b.id, works: [a, b], busy: false) == .open(b))
        #expect(resume.step(last: b.id, works: [a, b], busy: false) == .stay)
    }

    @Test func missingWorkIsForgottenAndUserChoiceWins() {
        var missing = Resume()
        #expect(missing.step(last: b.id, works: [a], busy: false) == .forget)
        var busy = Resume()
        #expect(busy.step(last: a.id, works: [a], busy: true) == .stay)
        #expect(busy.step(last: a.id, works: [a], busy: false) == .stay) // 过了这一次就不再抢
        var nothing = Resume()
        #expect(nothing.step(last: nil, works: [a], busy: false) == .stay)
        #expect(nothing.step(last: a.id, works: [a], busy: false) == .stay)
    }
}
