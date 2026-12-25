// 旧作品导入的测试用旧版数据目录（K-14a、K-14b 共用），都在测试自己的临时目录里现造，不碰真的 ~/Library。
// 样本 Fixtures/legacy-v07-revision.json 是从冻结树 scripts/fixtures/v07-baseline/real-pause-adopted.json 里
// 复制出来的「采用后」那个版本。
// 造旧库的三条连接不等落盘（synchronous=OFF）：这是测试前提，写进去的字节一样，-wal 里照样留着没并回去的；
// 省下的是机械盘上每条插入一次 fsync。导入写的新作品、作品库走产品连接，照常落盘。
import Foundation
@testable import Kernel
import Testing

/// 现造的旧版数据目录：样本作品、回收站里的一个工程、原处引用的音乐、作品上挂的转场和字幕样式。
struct LegacyFixture {
    static let video = "402d0294-b06a-447d-88f0-3cef88edc76d", music = "4286ab8f-d30d-4a49-ba52-47e19dcf6e93"
    static let videoHash = String(repeating: "a1", count: 32), musicHash = String(repeating: "b2", count: 32)

    let root: String
    let sample: [String: Any]
    let db: Connection

    init(_ name: String) throws {
        root = try scratchDirectory(name)
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/legacy-v07-revision.json")
        sample = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        try FileManager.default.createDirectory(atPath: root + "/product", withIntermediateDirectories: true)
        db = try Connection(path: root + "/product/workspace-product.sqlite")
        try db.exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=OFF; CREATE TABLE entities(namespace TEXT NOT NULL, type TEXT NOT NULL, "
                    + "id TEXT NOT NULL, data TEXT NOT NULL, PRIMARY KEY(namespace, type, id))")
        try put("project", ["id": sample["projectId"]!, "name": "口播", "status": "active"])
        try put("work", ["id": sample["workId"]!, "projectId": sample["projectId"]!, "name": "主片",
                         "headRevisionId": sample["id"]!])
        try put("revision", sample)
        try put("project", ["id": "p-trash", "name": "删掉的", "status": "trash"])
        try put("work", ["id": "w-trash", "projectId": "p-trash", "name": "主片", "headRevisionId": "r-trash"])
        try put("assetVersion", ["id": Self.video, "blobHash": Self.videoHash, "bytes": 1000, "kind": "video",
                                 "name": "pause-composite.mp4", "mediaFacts": ["durationSeconds": 15.6, "width": 1280,
                                 "height": 720, "fps": 30, "hasAudio": true, "codec": "h264"]])
        try put("assetVersion", ["id": Self.music, "blobHash": Self.musicHash, "bytes": 2000, "kind": "audio",
                                 "name": "music-220hz.wav", "mediaFacts": ["durationSeconds": 4, "hasAudio": true]])
        let l2 = try Connection(path: root + "/product/l2-assets.sqlite")
        try l2.exec("PRAGMA synchronous=OFF; CREATE TABLE l2_source_locations (blob_hash TEXT, path_key TEXT, real_path TEXT, state TEXT, "
                    + "verified_at TEXT); INSERT INTO l2_source_locations VALUES ('\(Self.musicHash)', 'k', "
                    + "'/Users/someone/音乐/music-220hz.wav', 'ok', '2026-09-08')")
        let commands = try Connection(path: root + "/c-command.sqlite")
        try commands.exec("PRAGMA synchronous=OFF; CREATE TABLE c_command_work (work_id TEXT PRIMARY KEY, body TEXT, updated_at TEXT)")
        let q = try commands.prepare("INSERT INTO c_command_work VALUES (?1, ?2, '')")
        try q.bind(1, sample["workId"] as! String)
        try q.bind(2, ##"{"revision": 2, "undo": [], "redo": [], "state": {"effects": {"##
                      + ##""subtitleStyles": {"17ffa741-b3a1-4ed4-a1b2-dbbf506be537:0:new:0": {"color": "#ffff00"}}, "##
                      + ##""transitions": {"ffd6e212-0127-41ef-8c03-66717152e333": {"kind": "crossfade", "durationTicks": 12000, "##
                      + ##""toClipId": "method-edit-25e71838-f4a1-447f-9bf4-e75b923495ce:1:new:1"}}}}}"##)
        _ = try q.step()
    }

    func put(_ type: String, _ record: [String: Any]) throws {
        let q = try db.prepare("INSERT INTO entities VALUES ('product', ?1, ?2, ?3)")
        try q.bind(1, type)
        try q.bind(2, record["id"] as! String)
        try q.bindText(3, JSONSerialization.data(withJSONObject: record))
        _ = try q.step()
    }

    /// 像旧版没正常退出时留下的数据目录：库连同还没并回去的 -wal、-shm，没有程序开着。另有一个文档单独存的作品
    /// 「旁白」和一份拷进旧版的素材（blobs）。`at` 不给时放在新建的临时目录里。
    static func crashed(_ name: String, at path: String? = nil) throws -> String {
        let f = try LegacyFixture(name)
        var revision = f.sample
        let body = try #require(revision["document"])
        revision["document"] = nil
        let ref = String(repeating: "d4", count: 32)
        revision["id"] = "r-ref"
        revision["documentRef"] = ref
        try f.put("revision", revision)
        try f.put("work", ["id": "w-ref", "projectId": f.sample["projectId"]!, "name": "旁白", "headRevisionId": "r-ref"])
        let fm = FileManager.default
        let old = try path.map { $0 } ?? scratchDirectory(name + "-old")
        func put(_ data: Data, _ item: String) throws {
            try fm.createDirectory(atPath: ((old + "/" + item) as NSString).deletingLastPathComponent,
                                   withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: old + "/" + item))
        }
        for item in LegacyCopy.databases.flatMap({ [$0, $0 + "-wal", $0 + "-shm"] })
        where fm.fileExists(atPath: f.root + "/" + item) {
            try put(Data(contentsOf: URL(fileURLWithPath: f.root + "/" + item)), item)  // f.db 还开着：-wal 里有没并回去的
        }
        try put(JSONSerialization.data(withJSONObject: body), "product/product/documents/d4/" + ref)
        try put(Data("画面".utf8), "product/product/blobs/a1/" + Self.videoHash)
        return old
    }

    /// 目录下全部文件的内容，按相对路径；子目录记成空内容，路径带 /。
    static func contents(_ directory: String) throws -> [String: Data] {
        let fm = FileManager.default
        var out: [String: Data] = [:]
        for case let item as String in fm.enumerator(atPath: directory) ?? FileManager.DirectoryEnumerator() {
            var folder: ObjCBool = false
            _ = fm.fileExists(atPath: directory + "/" + item, isDirectory: &folder)
            out[folder.boolValue ? item + "/" : item] = folder.boolValue
                ? Data() : try Data(contentsOf: URL(fileURLWithPath: directory + "/" + item))
        }
        return out
    }
}
