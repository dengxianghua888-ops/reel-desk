import Agent
import Foundation
import Kernel

enum ProjectPackageCore {
    private static let sourceSequenceFile = "package-source-seq"

    @concurrent static func exportProject(_ engine: Engine, at seq: Int64, title: String, comments: [ProjectExchange.Comment],
                                          keepFilenames: Bool, to url: URL) async throws {
        let captured = try await engine.portableSnapshot(at: seq)
        let directory = URL(fileURLWithPath: engine.path).deletingLastPathComponent()
        let provenance = directory.appendingPathComponent(sourceSequenceFile)
        var snapshot = captured
        // An unchanged imported snapshot keeps its source sequence. Later edits use the receiving journal's sequence.
        if seq > 0, FileManager.default.fileExists(atPath: provenance.path),
           let entry = try await engine.entries(after: seq - 1, limit: 1).first,
           entry.seq == seq, entry.name == "set_undo_floor", entry.actor == "import" {
            let value = try String(contentsOf: provenance, encoding: .utf8)
            guard let sourceSeq = Int64(value), sourceSeq >= 0 else { throw KernelError.invalid("工程包来源序号无效") }
            snapshot = .init(sourceSeq: sourceSeq, state: captured.state)
        }
        try Task.checkCancellation()
        let privacy = PortableText(excluding: [directory.path, directory.standardizedFileURL.path], account: NSUserName())
        try ProjectExchange.write(snapshot, title: title, comments: comments, keepFilenames: keepFilenames, to: url,
                                  privacy: privacy, sha256: MethodHash.sha256Bytes)
    }

    @concurrent static func preflight(_ url: URL) async throws -> ProjectExchange.Contents {
        try ProjectExchange.read(url, sha256: MethodHash.sha256Bytes)
    }

    @concurrent static func importProject(_ contents: ProjectExchange.Contents, into library: Library,
                                          name: String? = nil, relink: [RelinkAsset] = []) async throws -> Library.Item {
        try Task.checkCancellation()
        return try await library.createProject(fromSnapshot: contents.snapshot, name: name ?? contents.title, relink: relink,
                                               beforePublish: { stage in
            try ReviewStore(workDirectory: stage).saveSharedComments(contents.comments.map { ($0.id, $0.at, $0.end, $0.text) })
            let provenance = URL(fileURLWithPath: stage).appendingPathComponent(sourceSequenceFile)
            try Data(String(contents.snapshot.sourceSeq).utf8).write(to: provenance)
        })
    }
}
