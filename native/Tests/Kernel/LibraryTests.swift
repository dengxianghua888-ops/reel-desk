// 作品库：新建、改名、封面、打开（最近打开的排前面）、标记删除（文件不动）、找回；1000 个作品列表一次查出。
import Foundation
import Kernel
import Testing

@Suite struct LibraryTests {
    @Test func createRenameOpenDeleteRestore() async throws {
        let dir = try scratchDirectory("library")
        let library = try Library.open(dir)
        let a = try library.create(name: "旅行 vlog")
        let b = try library.create(name: "口播 0310")
        #expect(Set(try library.list().map(\.id)) == [a.id, b.id])
        try library.rename(a.id, to: "旅行 vlog 终版")
        try library.setCover(a.id, path: library.projectDirectory(a.id) + "/cover.jpg")
        let engine = try library.open(a.id)
        _ = try await engine.perform(importAsset(), actor: "user")
        await engine.close()
        let first = try #require(try library.list().first)
        #expect(first.id == a.id && first.name == "旅行 vlog 终版" && first.cover?.hasSuffix("/cover.jpg") == true)
        #expect(first.openedAt >= first.createdAt)

        // 删除只做标记：不在列表里，文件原样在，删了的不能改、不能开、不能再删。
        try library.delete(a.id)
        #expect(try library.list().map(\.id) == [b.id])
        #expect(try library.deleted().map(\.id) == [a.id])
        #expect(FileManager.default.fileExists(atPath: library.projectPath(a.id)))
        #expect(throws: KernelError.self) { try library.rename(a.id, to: "x") }
        #expect(throws: KernelError.self) { _ = try library.open(a.id) }
        #expect(throws: KernelError.self) { try library.delete(a.id) }
        try library.restore(a.id)
        #expect(throws: KernelError.self) { try library.restore(a.id) }
        let reopened = try library.open(a.id)
        #expect(await reopened.document().assets.keys.sorted() == ["a1"])
        await reopened.close()
        #expect(throws: KernelError.self) { try library.create(name: "  ") }
        #expect(throws: KernelError.self) { try library.rename("没有这个", to: "x") }
        library.close()
        #expect(throws: KernelError.self) { _ = try library.list() }

        let again = try Library.open(dir)
        #expect(try again.list().map(\.id) == [a.id, b.id])
        again.close()
    }

    /// 开发期的旧工程（片段引用没登记的素材）：作品照常在列表里；打开报错，带作品名和素材 id；
    /// 工程库文件的字节和修改时间都不变，打开时间也不记。
    @Test func devEraProjectStaysListedButDoesNotOpen() async throws {
        let library = try Library.open(try scratchDirectory("library-dev-era"))
        let item = try library.create(name: "早期试剪")
        try FileManager.default.createDirectory(atPath: library.projectDirectory(item.id), withIntermediateDirectories: true)
        try await writeDevEraProject(library.projectPath(item.id), diffFormat: "clip-v2")
        let (bytes, modified) = try fileState(library.projectPath(item.id))
        do {
            _ = try library.open(item.id)
            Issue.record("开发期的旧工程应当打不开")
        } catch let KernelError.corrupt(message) {
            #expect(message.contains("早期试剪") && message.contains("开发期") && message.contains("素材 x"), "\(message)")
        }
        #expect(try library.list() == [item])
        let after = try fileState(library.projectPath(item.id))
        #expect(after.0 == bytes && after.1 == modified, "工程库文件被改了")
        library.close()
    }

    /// 列表是一次带索引的查询：1000 个作品时也是毫秒级。只打印数，不卡阈值（计时要在性能锁里量）。
    @Test func listingAThousandIsOneQuery() throws {
        let library = try Library.open(try scratchDirectory("library-1000"))
        func median() throws -> Double {
            var samples: [Double] = []
            for _ in 0..<21 {
                let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                _ = try library.list()
                samples.append(Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6)
            }
            return samples.sorted()[10]
        }
        _ = try library.create(names: (0..<10).map { "作品 \($0)" })
        let ten = try median()
        _ = try library.create(names: (10..<1000).map { "作品 \($0)" })
        let thousand = try median()
        #expect(try library.list().count == 1000)
        print("作品库列表一次查询：10 个 \(String(format: "%.3f", ten)) 毫秒，1000 个 \(String(format: "%.3f", thousand)) 毫秒（中位）")
        library.close()
    }
}
