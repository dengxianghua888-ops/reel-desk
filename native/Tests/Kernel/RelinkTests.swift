// 素材找回和重新关联：relink_asset 换文件（同一个文件直接换；不一样要 force 加原因），进日志、能撤销、
// 重开一样；AssetCheck 认出原处、挪了、换了、找不回。
import Foundation
import Kernel
import Testing

@Suite struct RelinkTests {
    @Test func cancelledIdentityReadEndsBeforeOpeningTheSource() async throws {
        let path = try scratchDirectory("cancelled-identity") + "/absent"
        let read = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try FileIdentity.read(path)
        }
        await #expect(throws: CancellationError.self) { try await read.value }
    }

    /// 同一个文件挪了位置：换登记，片段不动；不一样的文件带 force 和原因才换，原因和新身份进日志；
    /// 撤销、重做、重开工程都对得上。
    @Test func relinkChangesTheIdentityAndIsJournaled() async throws {
        let path = try scratchDirectory("relink") + "/p.sqlite"
        let engine = try Engine.open(path)
        _ = try await engine.perform(importAsset(), actor: "user")
        _ = try await engine.perform(InsertClip(track: "v1", clip: clip("a", start: 0, length: second)), actor: "user")
        let original = await engine.document()
        var changes = engine.changes().makeAsyncIterator()

        _ = try await engine.perform(relink("a1"), actor: "user")
        #expect(await changes.next()?.range == .some(nil))  // 换素材文件：时间段算不出，当整条变了
        #expect(await engine.document().assets["a1"]?.path == "/新/a1.mov")
        #expect(await engine.document().tracks == original.tracks)
        let forced = relink("a1", path: "/新/重拍.mov", size: 7, fingerprint: "ff", force: true, reason: "原片损坏，换成重导出的")
        let receipt = try await engine.perform(forced, actor: "user")
        let moved = await engine.document()
        #expect(moved.assets["a1"] == forced.apply(asset: original.assets["a1"]!))
        let entry = try #require(try await engine.entries(after: receipt.seq - 1, limit: 1).first)
        #expect(entry.name == "relink_asset" && entry.params.contains("原片损坏") && entry.diff.contains("重拍"))

        _ = try await engine.undo(actor: "user")
        _ = try await engine.undo(actor: "user")
        #expect(await engine.document() == original)
        _ = try await engine.redo(actor: "user")
        _ = try await engine.redo(actor: "user")
        #expect(await engine.document() == moved)
        await engine.close()
        let reopened = try Engine.open(path)
        #expect(await reopened.document() == moved)
        await reopened.close()
        let (rebuilt, _) = try Engine.rebuild(path, mode: .command, useSnapshot: false)
        #expect(rebuilt == moved)
    }

    /// 真文件：原处 → 碰过修改时间（指纹一样，还算原处）→ 挪走（书签找到）→ 原处放了别的文件（换了）→
    /// 两处都没了（找不回）。只有换了、找不回的算问题。
    @Test func assetCheckTellsWhereTheFileIs() throws {
        let dir = try scratchDirectory("asset-check")
        let here = dir + "/原片.mov", there = dir + "/挪到这.mov"
        try Data(repeating: 7, count: 300_000).write(to: URL(fileURLWithPath: here))
        let asset = ImportAsset(id: "a1", identity: try FileIdentity.read(here), media: importAsset().asset.media).asset
        var doc = Document()
        _ = try ImportAsset(asset: asset).apply(to: &doc)
        #expect(AssetCheck.status(asset) == .available(path: here))

        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
                                              ofItemAtPath: here)
        #expect(AssetCheck.status(asset) == .available(path: here))
        try FileManager.default.moveItem(atPath: here, toPath: there)
        #expect(AssetCheck.status(asset) == .moved(path: there))
        #expect(AssetCheck.problems(in: doc).isEmpty)

        try Data(repeating: 8, count: 1000).write(to: URL(fileURLWithPath: here))
        try FileManager.default.removeItem(atPath: there)
        guard case .changed(here, let why) = AssetCheck.status(asset) else {
            Issue.record("原处换了文件应当是 changed：\(AssetCheck.status(asset))")
            return
        }
        #expect(why.contains("登记的路径上的文件换了"))
        try FileManager.default.removeItem(atPath: here)
        guard case .missing(let gone) = AssetCheck.status(asset) else {
            Issue.record("两处都没了应当是 missing：\(AssetCheck.status(asset))")
            return
        }
        #expect(gone.contains("登记的路径上没有文件"))
        #expect(AssetCheck.problems(in: doc).map(\.asset.id) == ["a1"])
    }

    /// 草稿剪了用到 a1 的片段，基线之后用户把 a1 换成了别的文件：采用时报冲突，不并进去（重跑的差异一样，
    /// 剪的却不是预览时那个文件）。没碰 a1 片段的草稿不受影响。
    @Test func draftOnARelinkedAssetConflicts() async throws {
        let engine = try Engine.open(try scratchDirectory("relink-draft") + "/p.sqlite")
        _ = try await engine.perform(importAsset(), actor: "user")
        _ = try await engine.perform(InsertClip(track: "v1", clip: clip("a", start: 0, length: 4 * second)), actor: "user")
        for (actor, command) in [("agent:a 1.0", SplitClip(clip: "a", at: second, newID: "a2") as any EditCommand),
                                 ("agent:b 1.0", AddText(track: "t1", id: "t", start: 0, end: second,
                                                          title: Title(text: "片头", size: 64), x: 500, y: 900))] {
            _ = try await engine.performInDraft(name: type(of: command).name, params: CanonicalJSON.encode(command),
                                                actor: actor)
        }
        _ = try await engine.perform(relink("a1", size: 7, fingerprint: "ff", force: true, reason: "换成重导出的"),
                                     actor: "user")
        guard case .conflicts(_, let found) = try await engine.propose(actor: "agent:a 1.0", title: "切一刀").outcome else {
            Issue.record("剪的素材换了文件，应当冲突")
            return
        }
        #expect(found.first?.target == "a1" && found.first?.reason.contains("换了文件") == true, "\(found)")
        guard case .pending = try await engine.propose(actor: "agent:b 1.0", title: "加片头").outcome else {
            Issue.record("没碰 a1 的草稿不该冲突")
            return
        }
        await engine.close()
    }
}
