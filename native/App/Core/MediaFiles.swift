// 素材文件：打开作品时核对原文件还在不在、是不是登记的那个；导入时读身份、探测、交给内核登记。
// 核对只调内核的 `AssetCheck`（素材判定只此一处，第 8 条），界面不另写一套。碰用户文件的活（stat、解析书签、
// 读身份）只在素材的 FileGate 队列上做，主线程不碰（外接盘授权会卡住它）。原片只读（不变量第 1、2 条）。
import Foundation
import Kernel
import UniformTypeIdentifiers

enum MediaKind: Sendable {
    case video, audio, image, other

    init(path: String) {
        let type = UTType(filenameExtension: (path as NSString).pathExtension)
        if type?.conforms(to: .movie) == true || type?.conforms(to: .video) == true {
            self = .video
        } else if type?.conforms(to: .audio) == true {
            self = .audio
        } else if type?.conforms(to: .image) == true {
            self = .image
        } else {
            self = .other
        }
    }

    var label: String {
        switch self {
        case .video: return UIText.kindVideo
        case .audio: return UIText.kindAudio
        case .image: return UIText.kindImage
        case .other: return UIText.kindOther
        }
    }
}

enum MediaFiles {
    /// 素材栏的清单：按文件名排，逐个用内核的 `AssetCheck.status` 核对。会碰盘，在素材的门上调。
    static func statuses(_ assets: some Collection<Asset>) -> [(Asset, AssetStatus)] {
        assets.sorted {
            let a = ($0.path as NSString).lastPathComponent, b = ($1.path as NSString).lastPathComponent
            return a.localizedStandardCompare(b) == .orderedAscending
        }.map { ($0, AssetCheck.status($0)) }
    }
}

/// 导入用户在打开面板里选中的文件：一个文件一条 `ImportAsset` 命令，经 `Engine` 登记（不变量第 4 条）。
enum MediaImport {
    struct Failure: Equatable, Sendable {
        let name: String
        let reason: String
        /// 登记时写不进去才有（SaveStatus.message，横幅上的话）；读不了、探测不了、内核拒绝都是 nil。
        let unsaved: String?
    }

    struct Outcome: Equatable, Sendable {
        /// 新登记的素材 id。
        var imported: [String] = []
        /// 已经登记过、跳过的文件名。
        var skipped: [String] = []
        var failed: [Failure] = []
    }

    /// 媒体探测：时长、宽高、编码……由媒体线提供（`MediaFacts` 转 `MediaInfo`），界面不自己写。
    typealias Probe = @Sendable (URL) async throws -> MediaInfo

    /// 身份在素材门上读（可能等外接盘授权，超过 1 秒调 `onSlow`），媒体属性用 `probe`，拼成 `ImportAsset`
    /// 交给 `engine`，每条返回时已落盘。同一路径、或大小和指纹都一样的，算已经登记过，跳过。
    static func run(_ urls: [URL], into engine: Engine, gate: FileGate, probe: Probe,
                    onSlow: @escaping @Sendable () -> Void) async -> Outcome {
        var out = Outcome()
        var (paths, prints) = await known(in: engine)
        let identities = await readIdentities(urls, gate: gate, onSlow: onSlow)
        for (url, identity) in zip(urls, identities) {
            let name = url.lastPathComponent
            do {
                let id = try identity.get()
                let print = "\(id.size)/\(id.fingerprint)"
                if paths.contains(id.path) || prints.contains(print) {
                    out.skipped.append(name)
                    continue
                }
                let media = try await probe(url)
                let assetID = UUID().uuidString.lowercased()
                _ = try await engine.perform(ImportAsset(id: assetID, identity: id, media: media), actor: "user")
                paths.insert(id.path)
                prints.insert(print)
                out.imported.append(assetID)
            } catch {
                out.failed.append(Failure(name: name, reason: "\(error)", unsaved: SaveStatus.message(error)))
            }
        }
        return out
    }

    /// 导入计划（Agent 的 import_media 用）：身份在素材的门上读，`doc`（草稿此刻的文档）里登记过的
    /// （同路径，或大小和指纹都一样）就复用，没登记过才探测、拼一条 `ImportAsset`。只出计划，不改工程。
    static func plan(_ url: URL, in doc: Document, gate: FileGate,
                     probe: Probe) async throws -> (asset: Asset, command: ImportAsset?) {
        let id = try await readIdentities([url], gate: gate, onSlow: {})[0].get()
        if let found = doc.assets.values.first(where: {
            $0.path == id.path || ($0.size == id.size && $0.fingerprint == id.fingerprint)
        }) {
            return (found, nil)
        }
        let cmd = ImportAsset(id: UUID().uuidString.lowercased(), identity: id, media: try await probe(url))
        return (cmd.asset, cmd)
    }

    /// 已登记素材的路径和「大小/指纹」。文档副本只在这里用一下就放掉：一直拿着它，下一条命令会让内核
    /// 写时复制整份素材表（耗时随素材数涨，不变量第 1 条）。
    private static func known(in engine: Engine) async -> (paths: Set<String>, prints: Set<String>) {
        let assets = await engine.document().assets.values
        return (Set(assets.map(\.path)), Set(assets.map { "\($0.size)/\($0.fingerprint)" }))
    }

    private static func readIdentities(_ urls: [URL], gate: FileGate,
                                       onSlow: @escaping @Sendable () -> Void) async -> [Result<FileIdentity, Error>] {
        await withCheckedContinuation { cont in
            gate.run({ urls.map { u in Result { try FileIdentity.read(u.path) } } }, onSlow: onSlow) { result in
                switch result {
                case .success(let ids): cont.resume(returning: ids)
                case .failure(let e): cont.resume(returning: urls.map { _ in .failure(e) })
                }
            }
        }
    }
}
