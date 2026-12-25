import Foundation
@testable import Kernel
import Testing

@Suite struct PortableProjectTests {
    static let childFlag = "--portable-project-child"
    private static let oldPath = "/Users/private-path-zqx/口播.mov"
    private static let oldBookmark = Data("private-bookmark-zqx".utf8)
    private static let oldMtime: Int64 = 1730211022334455667

    @Test func committedSnapshotRoundTripAndReplay() async throws {
        let file = try scratchDirectory("portable-source") + "/project.sqlite"
        var engine = try Engine.open(file)
        var video = importAsset().asset
        video.path = Self.oldPath
        video.bookmark = Self.oldBookmark
        video.modified = Self.oldMtime
        _ = try await engine.perform(ImportAsset(asset: video), actor: "user")
        _ = try await engine.perform(importLUT("lut"), actor: "user")
        _ = try await engine.perform(InsertClip(track: "empty", clip: clip("removed", start: 0, length: second)),
                                     actor: "user")
        _ = try await engine.perform(DeleteClip(clip: "removed", ripple: false), actor: "user")
        _ = try await engine.perform(InsertClip(track: "video", clip: clip("first", start: second, length: second)),
                                     actor: "user")
        let secondClip = clip("second", start: 4 * second, length: 2 * second, sourceIn: 3 * second)
        _ = try await engine.perform(InsertClip(track: "video", clip: secondClip), actor: "user")
        _ = try await engine.perform(SetLUT(clips: ["second"], lut: "lut", amount: 500), actor: "user")
        _ = try await engine.perform(SetKeyframe(clip: "second", property: .volume, t: second, v: 750),
                                     actor: "user")
        _ = try await engine.perform(AddText(track: "title", id: "title", start: second, end: 3 * second,
                                           title: Title(text: "片头", size: 64)), actor: "user")
        await engine.close()
        // clip-v4 的插入不推断画布。保留完整现行效果差异，构造仍能打开的未定画布工程。
        try rawExec(file, "UPDATE journal SET diff = json_remove(diff, '$.cv')", durable: false)
        engine = try Engine.open(file)
        let source = await engine.document()
        let seq = await engine.lastSeq
        let draft = SetVolume(clip: "first", volume: 100)
        _ = try await engine.performInDraft(name: SetVolume.name, params: CanonicalJSON.encode(draft), actor: "agent:x")
        let pinned = try await engine.portableSnapshot()
        #expect(pinned.sourceSeq == seq)
        #expect(pinned.state.canvas == nil && source.canvas == nil)
        #expect(pinned.state.tracks == source.tracks)
        #expect(pinned.state.tracks.map(\.id) == ["empty", "video", "title"])
        #expect(pinned.state.tracks.first?.clips.isEmpty == true)
        #expect(pinned.state.assets.map(\.id) == ["a1", "lut"])
        #expect(pinned.state.assets.first?.label == "口播.mov")
        #expect(pinned.state.assets.first?.media == video.media)
        #expect(pinned.state.assets.first?.byteCount == video.size)
        #expect(pinned.state.assets.first?.fingerprint == video.fingerprint)
        let fields = Set(Mirror(reflecting: try #require(pinned.state.assets.first)).children.compactMap(\.label))
        #expect(fields == ["id", "label", "media", "byteCount", "fingerprint"])
        let encoded = try CanonicalJSON.string(RestoreProjectState(state: pinned.state))
        #expect(!encoded.contains(Self.oldPath))
        #expect(!encoded.contains(Self.oldBookmark.base64EncodedString()))
        #expect(!encoded.contains(String(Self.oldMtime)))
        _ = try await engine.perform(SetCanvas(width: 1080, height: 1920, frameDuration: FrameDuration(ticks: second / 30)),
                                     actor: "user")
        let latest = try await engine.portableSnapshot()
        #expect(latest.state.canvas != nil && latest.sourceSeq == seq + 1)
        #expect(try await engine.portableSnapshot(at: seq) == pinned)
        await #expect(throws: KernelError.self) { _ = try await engine.portableSnapshot(at: seq + 2) }
        await engine.close()

        let library = try Library.open(try scratchDirectory("portable-round-trip"))
        let item = try await library.createProject(fromSnapshot: pinned, name: "便携工程", relink: [], probe: {
            (item: Library.Item, _: Bool) throws in
            #expect(try library.list().isEmpty)
            #expect(try library.deleted().isEmpty)
            #expect(try rawInt(library.directory + "/library.sqlite", "SELECT count(*) FROM package_imports") == 1)
            #expect(throws: KernelError.self) { _ = try library.open(item.id) }
        })
        let imported = try library.open(item.id)
        let restored = await imported.document()
        #expect(try await imported.portableSnapshot().state == pinned.state)
        for asset in restored.assets.values {
            guard case .missing = AssetCheck.status(asset) else {
                Issue.record("导入素材应为缺片")
                continue
            }
            #expect(asset.bookmark.isEmpty)
        }
        let entries = try await imported.entries(after: 0, limit: 10)
        #expect(entries.map(\.name) == ["restore_project_state", "set_undo_floor"])
        #expect(entries.allSatisfy { $0.actor == "import" })
        #expect(imported.loadInfo.snapshotSeq == 2)
        #expect(try Engine.rebuild(imported.path, mode: .diff, useSnapshot: false).0 == restored)
        #expect(try Engine.rebuild(imported.path, mode: .command, useSnapshot: false).0 == restored)
        #expect(await imported.undoFloor == 2)
        #expect(await imported.atUndoFloor)
        _ = try await imported.perform(SplitClip(clip: "second", at: 5 * second, newID: "cut"), actor: "user")
        #expect(try await imported.undo(actor: "user") != nil)
        #expect(await imported.document() == restored)
        #expect(try await imported.undo(actor: "user") == nil)
        await imported.close()
    }

    @Test func seedRequiresImportActorAndFreshStage() async throws {
        let root = try scratchDirectory("portable-seed-guard")
        let command = RestoreProjectState(state: Self.crashSnapshot.state)
        let regular = try Engine.open(root + "/regular.sqlite")
        await #expect(throws: KernelError.self) { _ = try await regular.perform(command, actor: "import") }
        #expect(await regular.lastSeq == 0)
        await regular.close()

        var options = StoreOptions()
        options.packageImportStage = true
        let staging = try Engine.open(root + "/staging.sqlite", options: options)
        for actor in ["user", "agent:test"] {
            await #expect(throws: KernelError.self) { _ = try await staging.perform(command, actor: actor) }
        }
        await #expect(throws: KernelError.self) {
            _ = try await staging.perform(name: RestoreProjectState.name, params: CanonicalJSON.encode(command),
                                          actor: "import")
        }
        #expect(await staging.lastSeq == 0)
        _ = try await staging.perform(SetCanvas(width: 1080, height: 1920, frameDuration: FrameDuration(ticks: second / 30)),
                                      actor: "user")
        await #expect(throws: KernelError.self) { _ = try await staging.perform(command, actor: "import") }
        #expect(await staging.document().canvas != nil)
        _ = try await staging.undo(actor: "user")
        #expect(await staging.document() == Document())
        await #expect(throws: KernelError.self) { _ = try await staging.perform(command, actor: "import") }
        #expect(await staging.lastSeq == 2)
        await staging.close()
    }

    @Test func rejectsInvalidDefinitionsWithoutLeavingAProject() async throws {
        let library = try Library.open(try scratchDirectory("portable-invalid"))
        let hanging = Track(id: "dangling", clips: [clip("c", start: 0, length: second)])
        let overflow = Track(id: "overflow", clips: [Clip(id: "t", asset: "", sourceIn: 0, sourceOut: second,
                                                         start: .max, title: Title(text: "标题", size: 64))])
        let duplicate = Track(id: "dup")
        for tracks in [[hanging], [overflow], [duplicate, duplicate]] {
            let snapshot = PortableProjectSnapshot(sourceSeq: 1, state: .init(canvas: nil, tracks: tracks, assets: []))
            await #expect(throws: KernelError.self) { _ = try await library.createProject(fromSnapshot: snapshot, name: "无效") }
        }
        #expect(try library.list().isEmpty)
        #expect(try rawInt(library.directory + "/library.sqlite", "SELECT count(*) FROM package_imports") == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: library.directory + "/projects").isEmpty)
    }

    @Test func materialCanBeRelinkedWithoutWritingIt() async throws {
        let dir = try scratchDirectory("portable-relink")
        let path = dir + "/接收端.mov"
        try Data("fake video bytes".utf8).write(to: URL(fileURLWithPath: path))
        let before = try fileState(path)
        let identity = try FileIdentity.read(path)
        let asset = PortableProjectAsset(id: "a1", label: "剪辑素材", media: importAsset().asset.media,
                                         byteCount: identity.size, fingerprint: identity.fingerprint)
        let canvas = Canvas(width: 1080, height: 1920, frameDuration: FrameDuration(ticks: second / 30))
        let snapshot = PortableProjectSnapshot(sourceSeq: 1, state: .init(canvas: canvas, tracks: [], assets: [asset]))
        let library = try Library.open(dir + "/library")
        let item = try await library.createProject(fromSnapshot: snapshot, name: "重连",
                                                   relink: [RelinkAsset(id: asset.id, identity: identity)])
        let opened = try library.open(item.id)
        let linked = try #require(await opened.document().assets[asset.id])
        #expect(AssetCheck.status(linked) == .available(path: path))
        #expect(try fileState(path) == before)
        #expect(await opened.undoFloor == 3)
        let document = await opened.document()
        #expect(document.canvas == canvas)
        #expect(try Engine.rebuild(opened.path, mode: .command, useSnapshot: false).0 == document)
        await opened.close()
    }

    @Test func attachmentIsWrittenBeforePublication() async throws {
        let root = try scratchDirectory("portable-attachment")
        let library = try Library.open(root)
        let attachment = Data("评论".utf8)
        let item = try await library.createProject(fromSnapshot: Self.crashSnapshot, name: "带评论", beforePublish: { stage in
            #expect(try library.list().isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: root + "/projects").isEmpty)
            let file = URL(fileURLWithPath: stage + "/attachment.json")
            try attachment.write(to: file)
            let duringImport = try Library.open(root)
            defer { duringImport.close() }
            #expect(try duringImport.list().isEmpty)
            #expect(try Data(contentsOf: file) == attachment)
        })
        #expect(try library.list().map(\.id) == [item.id])
        #expect(try Data(contentsOf: URL(fileURLWithPath: library.projectDirectory(item.id) + "/attachment.json")) == attachment)
    }

    @Test func attachmentFailureCancelsImport() async throws {
        let root = try scratchDirectory("portable-attachment-failure")
        let library = try Library.open(root)
        await #expect(throws: KernelError.self) {
            _ = try await library.createProject(fromSnapshot: Self.crashSnapshot, name: "失败", beforePublish: { stage in
                try Data([1]).write(to: URL(fileURLWithPath: stage + "/attachment.json"))
                throw KernelError.invalid("测试中止")
            })
        }
        #expect(try library.list().isEmpty)
        #expect(try rawInt(root + "/library.sqlite", "SELECT count(*) FROM package_imports") == 0)
        for folder in ["projects", "package-import"] {
            #expect(try FileManager.default.contentsOfDirectory(atPath: root + "/" + folder).isEmpty)
        }
    }

    @Test func directoryExportFailureCleansStageAndPreservesDestination() throws {
        let root = try scratchDirectory("atomic-directory")
        let target = root + "/target"
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: false)
        #expect(throws: KernelError.invalid("「\(target)」已经有了，不覆盖")) {
            try AtomicFileExport.writeDirectory(to: target) { _ in Issue.record("占用目标时不应运行写入") }
        }
        #expect(throws: KernelError.invalid("测试中止")) {
            try AtomicFileExport.writeDirectory(to: root + "/failed") { stage in
                try Data([1]).write(to: URL(fileURLWithPath: stage + "/entry"))
                throw KernelError.invalid("测试中止")
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root) == ["target"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: target).isEmpty)
    }

    @Test(arguments: ["before", "after", "attachment", "attachment-without-marker"])
    func forceKillAtPublication(when: String) async throws {
        let afterRename = when == "after"
        let root = try scratchDirectory("portable-kill")
        try CrashHarness.killAtCheckpoint([Self.childFlag, root, when])

        let db = root + "/library.sqlite"
        #expect(try rawInt(db, "SELECT count(*) FROM package_imports") == 1)
        let staging = root + "/package-import"
        if when.hasPrefix("attachment") {
            let files = try FileManager.default.subpathsOfDirectory(atPath: staging)
            #expect(files.contains { $0.hasSuffix("/attachment.json") })
            #expect(files.contains { $0.hasSuffix("/.writing-package-attachments") } == (when == "attachment"))
        }
        let reopened = try Library.open(root)
        #expect(try rawInt(db, "SELECT count(*) FROM package_imports") == 0)
        let items = try reopened.list()
        #expect(items.count == (afterRename ? 1 : 0))
        if afterRename {
            let engine = try reopened.open(try #require(items.first).id)
            #expect(try await engine.portableSnapshot().state == Self.crashSnapshot.state)
            #expect(await engine.undoFloor == 2)
            #expect(await engine.atUndoFloor)
            await engine.close()
        } else {
            #expect(try FileManager.default.contentsOfDirectory(atPath: root + "/projects").isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: staging).isEmpty)
            _ = try await reopened.createProject(fromSnapshot: Self.crashSnapshot, name: "重试")
            #expect(try reopened.list().count == 1)
            #expect(try FileManager.default.contentsOfDirectory(atPath: root + "/package-import").isEmpty)
        }
    }

    @Test func failedStageRemovalIsRetriedOnNextOpen() throws {
        let root = try scratchDirectory("portable-cleanup-retry")
        try Library.open(root).close()
        let stage = root + "/package-import/" + UUID().uuidString.lowercased()
        let file = stage + "/attachment.json"
        let fm = FileManager.default
        try fm.createDirectory(atPath: stage, withIntermediateDirectories: true)
        try Data([1]).write(to: URL(fileURLWithPath: file))
        let id = (stage as NSString).lastPathComponent
        let db = root + "/library.sqlite"
        try rawExec(db, """
            INSERT INTO projects(id, name, created_at, opened_at) VALUES ('\(id)', '待清理', 0, 0);
            INSERT INTO package_imports VALUES ('\(id)', 0);
            """)
        try #require(chflags(file, UInt32(UF_IMMUTABLE)) == 0)
        defer { if fm.fileExists(atPath: file) { _ = chflags(file, 0) } }
        let first = try Library.open(root)
        #expect(try first.list().isEmpty && first.deleted().isEmpty)
        #expect(try rawInt(db, "SELECT count(*) FROM package_imports") == 0)
        #expect(fm.fileExists(atPath: file))
        first.close()
        try #require(chflags(file, 0) == 0)
        let second = try Library.open(root)
        #expect(try second.list().isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: root + "/package-import").isEmpty)
        second.close()
    }

    static func importInChild(_ args: [String]) async -> Int32 {
        do {
            guard args.count == 2 else { return 1 }
            let library = try Library.open(args[0])
            let afterRename = args[1] == "after"
            let when = args[1]
            let killWhileHidden: @Sendable () throws -> Void = {
                let secondHandle = try Library.open(library.directory)
                guard try secondHandle.list().isEmpty else { throw KernelError.invalid("导入尚未完成却已可见") }
                secondHandle.close()
                CrashHarness.holdForKill()
            }
            _ = try await library.createProject(fromSnapshot: crashSnapshot, name: "强杀", relink: [],
                                                 beforePublish: { stage in
                if when.hasPrefix("attachment") {
                    try Data([1]).write(to: URL(fileURLWithPath: stage + "/attachment.json"))
                    if when == "attachment-without-marker" {
                        // 模拟验证探针中 attachment 已写入、标记丢失的落盘状态。
                        try FileManager.default.removeItem(atPath: stage + "/.writing-package-attachments")
                    }
                    try killWhileHidden()
                }
            },
                                                 probe: { _, renamed in
                if !when.hasPrefix("attachment"), renamed == afterRename { try killWhileHidden() }
            })
            return 2
        } catch {
            print(error)
            return 3
        }
    }

    private static let crashSnapshot = PortableProjectSnapshot(
        sourceSeq: 9, state: .init(canvas: nil, tracks: [Track(id: "empty")], assets: []))

}
