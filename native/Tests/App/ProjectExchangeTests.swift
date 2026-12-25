import Agent
import Foundation
import Kernel
import Testing

@Suite struct ProjectExchangeTests {
    private let title = "测试作品"
    private let folderMarker = "ZXQ-私人目录"
    private let fileMarker = "zxq-username.mov"
    private let comments: [ProjectExchange.Comment] = [
        .init(id: "c1", at: 705_600_001, end: nil, text: "这帧🎥"),
        .init(id: "c2", at: 2_116_800_001, end: 2_822_400_001, text: "拉长 e\u{301} 的停顿"),
    ]

    private func snapshot() -> PortableProjectSnapshot {
        let movie = PortableProjectAsset(id: "movie", label: fileMarker, media: eightSeconds, byteCount: 10, fingerprint: "movie-fp")
        var lutMedia = eightSeconds
        (lutMedia.width, lutMedia.height, lutMedia.duration, lutMedia.hasAudio, lutMedia.lut) = (0, 0, 0, false, 17)
        let lut = PortableProjectAsset(id: "lut", label: "look.cube", media: lutMedia, byteCount: 20, fingerprint: "lut-fp")
        var keys = KeyframeSet()
        keys[.volume] = [.init(t: 1, v: 700)]
        let first = Clip(id: "first", asset: "movie", sourceIn: 0, sourceOut: 705_600_000, start: 0)
        let second = Clip(id: "second", asset: "movie", sourceIn: 600, sourceOut: 1_411_200_000, start: 2_116_800_000,
                          keys: keys, grade: Grade(lut: "lut"))
        let caption = Clip(id: "caption", asset: "", sourceIn: 0, sourceOut: 1_411_200_000, start: 1,
                           title: Title(text: "标题🎞️", size: 40))
        return .init(sourceSeq: 17, state: .init(canvas: nil, tracks: [.init(id: "empty"), .init(id: "video", clips: [first, second]),
                                                                    .init(id: "titles", clips: [caption])], assets: [lut, movie]))
    }

    @Test func roundTripIntoANewLibrary() async throws {
        let path = try scratchDir().appendingPathComponent("first.editingproject")
        let original = snapshot()
        try ProjectExchange.write(original, title: title, comments: comments, keepFilenames: true, to: path,
                                  privacy: .init(), sha256: MethodHash.sha256Bytes)
        let checked = try await ProjectPackageCore.preflight(path)
        #expect(checked.snapshot == original)
        let library = try Library.open(try scratchDir().path)
        let item = try await ProjectPackageCore.importProject(checked, into: library)
        let engine = try library.open(item.id)
        let received = try await engine.portableSnapshot()
        #expect(received.state == original.state)
        #expect(await engine.atUndoFloor)
        let restored = try #require(ReviewStore(library: library, project: item.id).all().first)
        #expect(restored.comments.map(\.at) == comments.map(\.at))
        #expect(restored.comments.map(\.end) == comments.map(\.end))
        #expect(restored.comments.map { Array($0.observation.utf8) } == comments.map { Array($0.text.utf8) })

        // 改动之后仍能固定最初导入的提交导出。
        _ = try await engine.perform(SetVolume(clip: "first", volume: 500), actor: "user")
        let again = path.deletingLastPathComponent().appendingPathComponent("again.editingproject")
        try await ProjectPackageCore.exportProject(engine, at: received.sourceSeq, title: item.name,
                                                   comments: restored.comments.map(ProjectExchange.Comment.init), keepFilenames: true, to: again)
        for name in ["project.json", "comments.json"] {
            #expect(try Data(contentsOf: path.appendingPathComponent(name)) == Data(contentsOf: again.appendingPathComponent(name)))
        }
        await engine.close()
    }

    @Test func fileNamesAreOptInAndLocalAssetFieldsNeverCross() async throws {
        let root = try scratchDir()
        let engine = try Engine.open(root.appendingPathComponent("source.sqlite").path)
        let asset = Asset(id: "video", path: "/Users/anon/\(folderMarker)/\(fileMarker)", bookmark: Data("private-bookmark-qd".utf8),
                          size: 120, modified: 1730211022334455667, fingerprint: "public-fp", media: eightSeconds)
        _ = try await engine.perform(ImportAsset(asset: asset), actor: "user")
        let clip = Clip(id: "clip", asset: asset.id, sourceIn: 0, sourceOut: 5 * TimeBase.perSecond, start: 0)
        let receipt = try await engine.perform(InsertClip(track: "video", clip: clip), actor: "user")
        for keep in [false, true] {
            let target = root.appendingPathComponent("\(keep).editingproject")
            try await ProjectPackageCore.exportProject(engine, at: receipt.seq, title: title, comments: comments,
                                                       keepFilenames: keep, to: target)
            let files = try FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: nil)
            for file in files {
                let publicText = try String(contentsOf: file, encoding: .utf8)
                #expect(publicText.contains(fileMarker) == (keep && file.lastPathComponent == "project.json"))
                for sentinel in [folderMarker, "/Users/anon", asset.bookmark.base64EncodedString(), String(asset.modified), "\"path\"", "\"bookmark\""] {
                    #expect(!publicText.contains(sentinel))
                }
            }
            let checked = try await ProjectPackageCore.preflight(target)
            #expect(checked.snapshot.state.assets.map(\.label) == (keep ? [fileMarker] : ["素材 1"]))
        }
        await engine.close()
    }

    @Test func portableTextRejectsAccountAndPathWithField() throws {
        let root = try scratchDir()
        let url = root.appendingPathComponent("private.editingproject")
        let privacy = PortableText(account: "zxq-username")
        #expect(throws: (any Error).self) {
            do {
                try ProjectExchange.write(snapshot(), title: title, comments: comments, keepFilenames: true, to: url,
                                          privacy: privacy, sha256: MethodHash.sha256Bytes)
            } catch {
                #expect(String(describing: error).contains("assets[1].label"))
                throw error
            }
        }
        let privateComment = ProjectExchange.Comment(id: "c1", at: 0, end: nil, text: "%2FVolumes%2FSecret")
        #expect(throws: (any Error).self) {
            do {
                try ProjectExchange.write(snapshot(), title: title, comments: [privateComment], keepFilenames: false, to: url,
                                          privacy: privacy, sha256: MethodHash.sha256Bytes)
            } catch {
                #expect(String(describing: error).contains("comments.json[0].text"))
                throw error
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func cancellationAfterStagingRemovesTheWholePackage() async throws {
        let root = try scratchDir()
        let url = root.appendingPathComponent("cancelled.editingproject")
        let source = snapshot()
        let task = Task {
            try ProjectExchange.write(source, title: title, comments: comments, keepFilenames: false, to: url,
                                      privacy: .init(), sha256: { bytes in
                withUnsafeCurrentTask { $0?.cancel() }
                return MethodHash.sha256Bytes(bytes)
            })
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func preflightAndImportUseThePinnedContents() async throws {
        let root = try scratchDir()
        let url = root.appendingPathComponent("selected.editingproject")
        let moved = root.appendingPathComponent("moved.editingproject")
        let expected = snapshot()
        try ProjectExchange.write(expected, title: title, comments: comments, keepFilenames: true, to: url,
                                  privacy: .init(), sha256: MethodHash.sha256Bytes)
        let contents = try ProjectExchange.read(url, sha256: { bytes in
            let fm = FileManager.default
            if !fm.fileExists(atPath: moved.path) {
                #expect(throws: Never.self) {
                    try fm.moveItem(at: url, to: moved)
                    try fm.createSymbolicLink(at: url, withDestinationURL: moved)
                }
            }
            return MethodHash.sha256Bytes(bytes)
        })
        #expect(contents.snapshot == expected)
        await #expect(throws: (any Error).self) { _ = try await ProjectPackageCore.preflight(url) }
        try FileManager.default.removeItem(at: moved)
        let library = try Library.open(try scratchDir().path)
        let imported = try await ProjectPackageCore.importProject(contents, into: library)
        #expect(try library.list().map(\.id) == [imported.id])
    }

    enum Damage: String, CaseIterable {
        case hash, extraItem, symlink, unknownField, newerVersion, pathLabel, missingAsset, oversize, badSize, tooManyEntries
    }

    @Test(arguments: Damage.allCases)
    func rejectsBadPackage(_ damage: Damage) async throws {
        let root = try scratchDir()
        let url = root.appendingPathComponent("bad.editingproject")
        try ProjectExchange.write(snapshot(), title: title, comments: comments, keepFilenames: false, to: url,
                                  privacy: .init(), sha256: MethodHash.sha256Bytes)
        let manifest = url.appendingPathComponent("manifest.json")
        let project = url.appendingPathComponent("project.json")
        var header = try readObject(manifest)
        var entries = try #require(header["entries"] as? [[String: Any]])
        let index = try #require(entries.firstIndex { $0["name"] as? String == "project.json" })
        switch damage {
        case .hash: entries[index]["sha256"] = String(repeating: "0", count: 64)
        case .extraItem: try Data().write(to: url.appendingPathComponent(".stray"))
        case .symlink:
            let external = root.appendingPathComponent("external.json")
            try FileManager.default.moveItem(at: project, to: external)
            try FileManager.default.createSymbolicLink(at: project, withDestinationURL: external)
        case .newerVersion: header["version"] = 2
        case .badSize: entries[index]["byteCount"] = 1
        case .oversize: entries[index]["byteCount"] = ProjectExchange.maxProjectBytes + 1
        case .tooManyEntries: entries.append(entries[index])
        case .unknownField, .pathLabel, .missingAsset:
            var body = try readObject(project)
            var assets = try #require(body["assets"] as? [[String: Any]])
            if damage == .unknownField { assets[0]["unexpected"] = "unknown" }
            if damage == .pathLabel { assets[0]["label"] = "folder/movie.mov" }
            if damage == .missingAsset { assets[0]["id"] = "other-asset" }
            body["assets"] = assets
            let data = try JSONSerialization.data(withJSONObject: body)
            try data.write(to: project)
            entries[index]["byteCount"] = data.count
            entries[index]["sha256"] = MethodHash.sha256Bytes(data)
        }
        header["entries"] = entries
        try JSONSerialization.data(withJSONObject: header).write(to: manifest)
        await #expect(throws: (any Error).self) { _ = try await ProjectPackageCore.preflight(url) }
    }

    private func readObject(_ url: URL) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }
}
