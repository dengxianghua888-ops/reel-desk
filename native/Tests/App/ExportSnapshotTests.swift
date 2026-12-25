// 导出拿的文档不和内核共用存储（对照：直接拿的两份快照是同一块）；拿着它再编辑一次，它还是那一刻的。真的引擎。
import Foundation
import Kernel
import Testing

private func base<T>(_ a: [T]) -> UnsafeRawPointer? { a.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress) } }

@Suite struct ExportSnapshotTests {
    @Test func exportDocumentSharesNoStorageWithTheKernel() async throws {
        let engine = try Engine.open(try scratchDir().appendingPathComponent("工程.db").path)
        let id = try FileIdentity.read(try sample("导出快照素材.mov", bytes: 64).path)
        _ = try await engine.perform(ImportAsset(id: "a", identity: id, media: eightSeconds), actor: "user")
        let c = Clip(id: "c", asset: "a", sourceIn: 0, sourceOut: 1, start: 0)
        _ = try await engine.perform(InsertClip(track: "v1", clip: c), actor: "user")
        let exported = await engine.exportDocument()
        let shared = await engine.document(), again = await engine.document()
        #expect(base(shared.tracks) == base(again.tracks))
        #expect(base(shared.tracks[0].clips) == base(again.tracks[0].clips))
        #expect(exported == shared && base(exported.tracks) != base(shared.tracks))
        #expect(base(exported.tracks[0].clips) != base(shared.tracks[0].clips))
        _ = try await engine.perform(DeleteClip(clip: "c", ripple: false), actor: "user")
        let now = await engine.document().clipCount
        #expect(exported.clipCount == 1 && now == 0)
        await engine.close()
    }
}
