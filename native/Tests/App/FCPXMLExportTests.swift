import Foundation
import Kernel
import Testing

@Suite struct FCPXMLExportTests {
    private let clip = Clip(id: "first", asset: "media", sourceIn: 0, sourceOut: TimeBase.perSecond, start: 0)

    @Test func exportsCommittedSnapshotAndAllLossesBeforeReportingSuccess() async throws {
        let dir = try scratchDir()
        let engine = try Engine.open(dir.appendingPathComponent("project.sqlite").path)
        let asset = Asset(id: "media", path: "/placeholder/source.mov", bookmark: Data(), size: 1, modified: 0,
                          fingerprint: "fixture", media: eightSeconds)
        _ = try await engine.perform(ImportAsset(asset: asset), actor: "user")
        _ = try await engine.perform(InsertClip(track: "video", clip: clip), actor: "user")
        let export = await FCPXMLExport.capture(engine)
        let output = dir.appendingPathComponent("timeline.fcpxml")
        let second = Clip(id: "second", asset: "media", sourceIn: 0, sourceOut: TimeBase.perSecond,
                          start: 2 * TimeBase.perSecond)
        let model = try await export.write(to: output) { snapshot, staged in
            _ = try await engine.perform(InsertClip(track: "video", clip: second), actor: "user")
            #expect(!FileManager.default.fileExists(atPath: output.path))
            return try await FCPXML.write(snapshot, to: staged)
        }
        #expect(await engine.document().clipCount == 2)
        #expect(FileManager.default.fileExists(atPath: output.path), "成功必须等到目标文件发布")
        let xml = try XMLDocument(contentsOf: output, options: [.nodeLoadExternalEntitiesNever])
        #expect(try xml.nodes(forXPath: "/fcpxml/project/sequence/spine/*").map(\.name) == ["asset-clip"])
        let interop = try await FCPXML.write(export.snapshot, to: dir.appendingPathComponent("reference.fcpxml"))
        #expect(!interop.losses.isEmpty)
        #expect(model.losses == interop.losses)
        #expect(interop.losses.allSatisfy { model.text.contains($0.reason) })
        await engine.close()
    }

    @Test func collisionRequiresConfirmationAndPreservesExistingBytes() async throws {
        let dir = try scratchDir()
        let output = dir.appendingPathComponent("timeline.fcpxml")
        let before = Data("用户原有的文件".utf8)
        try before.write(to: output)
        await #expect(throws: (any Error).self) { try await FCPXMLExport(snapshot: Document()).write(to: output) }
        #expect(try Data(contentsOf: output) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == [output.lastPathComponent])

        let confirmation = try #require(FCPXMLExport.Replacement(output))
        _ = try await FCPXMLExport(snapshot: Document()).write(to: output, replacing: confirmation)
        let xml = try XMLDocument(contentsOf: output, options: [.nodeLoadExternalEntitiesNever])
        #expect(xml.rootElement()?.name == "fcpxml")
    }

    @Test func cancelledExportLeavesNoOutputOrStagingFile() async throws {
        let dir = try scratchDir()
        let output = dir.appendingPathComponent("timeline.fcpxml")
        let export = FCPXMLExport(snapshot: Document())
        await #expect(throws: CancellationError.self) {
            try await export.write(to: output) { snapshot, staged in
                let result = try await FCPXML.write(snapshot, to: staged)
                #expect(export.cancel())
                return result
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty, "取消不能留下文件")
    }

    @Test func preservesFileThatAppearsDuringExport() async throws {
        let dir = try scratchDir()
        let output = dir.appendingPathComponent("timeline.fcpxml")
        let newcomer = Data("导出途中出现的文件".utf8)
        await #expect(throws: (any Error).self) {
            try await FCPXMLExport(snapshot: Document()).write(to: output) { snapshot, staged in
                let result = try await FCPXML.write(snapshot, to: staged)
                try newcomer.write(to: output)
                return result
            }
        }
        #expect(try Data(contentsOf: output) == newcomer)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == [output.lastPathComponent])
    }

    @Test func deniedDestinationLeavesNoPartial() async throws {
        let dir = try scratchDir()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }
        let output = dir.appendingPathComponent("timeline.fcpxml")
        await #expect(throws: (any Error).self) { try await FCPXMLExport(snapshot: Document()).write(to: output) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }
}
