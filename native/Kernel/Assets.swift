// 素材登记：素材就是硬盘上那个文件（方案第 4 节第 2 条），工程里只记身份和媒体属性，不转码、不拷贝。
//
// 身份 = 路径、大小、修改时间、抽样指纹（开头、中间、结尾各 64 KB 加文件大小，不读整个文件），再加一个
// 系统文件书签（文件挪了位置还能找回）。原片只读打开（不变量第 2 条），耗时和文件大小无关（第 1 条）。
//
// 媒体属性（时长、宽高、帧率、HDR 标记……）内核读不出来，也不该读（第 7 条，内核不认识媒体框架），
// 由调用方用媒体线的探测填进 `MediaInfo`。`import_asset` 只记录调用方给的值，所以重放不碰文件系统。
//
// 导入的写法：
//   let identity = try FileIdentity.read(path)          // 内核：大小、修改时间、指纹、书签
//   let media = try await probe(path)                   // 媒体线：MediaInfo
//   try await engine.perform(ImportAsset(id: "a1", identity: identity, media: media), actor: "user")
import Foundation

/// 媒体属性，由媒体线的探测填。
public struct MediaInfo: Codable, Equatable, Hashable, Sendable {
    /// 时长，flick。
    public var duration: Ticks
    public var width: Int
    public var height: Int
    /// 标称一帧多长，flick（23.976、29.97 这些都是整数）；没有画面时为 0。
    public var frameDuration: Ticks
    /// 是否变帧率。
    public var variableFrameRate: Bool
    /// 编码，四字符码，如 "hvc1"、"avc1"、"apch"。
    public var codec: String
    public var bitDepth: Int
    /// 传递函数，如 "BT.709"、"HLG"、"PQ"。
    public var transfer: String
    /// 色域（原色），如 "BT.709"、"BT.2020"、"P3"。
    public var primaries: String
    /// 矩阵，如 "BT.709"、"BT.2020-NCL"。
    public var matrix: String
    /// 画面要顺时针转多少度才是正的：0、90、180、270。
    public var rotation: Int
    public var hasAudio: Bool
    /// 静态图（照片、贴纸）：放上时间线的片段长短不受 `duration` 限制，没有帧率。
    public var still: Bool
    /// LUT（三维调色表，.cube）的格子边长，如 33；由媒体探测解析文件得到。有它就是 LUT 素材：没有画面、声音和时长，
    /// 不能放上时间线，只能用 set_lut 套到片段上（Grade.swift）。不是 LUT 为 nil，不写进编码。
    public var lut: Int?

    public init(duration: Ticks, width: Int, height: Int, frameDuration: Ticks, variableFrameRate: Bool,
                codec: String, bitDepth: Int, transfer: String, primaries: String, matrix: String, rotation: Int,
                hasAudio: Bool, still: Bool = false, lut: Int? = nil) {
        self.duration = duration
        self.width = width
        self.height = height
        self.frameDuration = frameDuration
        self.variableFrameRate = variableFrameRate
        self.codec = codec
        self.bitDepth = bitDepth
        self.transfer = transfer
        self.primaries = primaries
        self.matrix = matrix
        self.rotation = rotation
        self.hasAudio = hasAudio
        self.still = still
        self.lut = lut
    }

    enum CodingKeys: String, CodingKey {
        case duration, width, height, frameDuration, variableFrameRate, codec, bitDepth, transfer, primaries, matrix
        case rotation, hasAudio, still, lut
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        duration = try c.decode(Ticks.self, forKey: .duration)
        width = try c.decode(Int.self, forKey: .width)
        height = try c.decode(Int.self, forKey: .height)
        frameDuration = try c.decode(Ticks.self, forKey: .frameDuration)
        variableFrameRate = try c.decode(Bool.self, forKey: .variableFrameRate)
        codec = try c.decode(String.self, forKey: .codec)
        bitDepth = try c.decode(Int.self, forKey: .bitDepth)
        transfer = try c.decode(String.self, forKey: .transfer)
        primaries = try c.decode(String.self, forKey: .primaries)
        matrix = try c.decode(String.self, forKey: .matrix)
        rotation = try c.decode(Int.self, forKey: .rotation)
        hasAudio = try c.decode(Bool.self, forKey: .hasAudio)
        still = try c.decodeIfPresent(Bool.self, forKey: .still) ?? false
        lut = try c.decodeIfPresent(Int.self, forKey: .lut)
    }

    /// 不是静态图时不写 still，不是 LUT 时不写 lut，老素材编码出来和以前一样。
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(duration, forKey: .duration)
        try c.encode(width, forKey: .width)
        try c.encode(height, forKey: .height)
        try c.encode(frameDuration, forKey: .frameDuration)
        try c.encode(variableFrameRate, forKey: .variableFrameRate)
        try c.encode(codec, forKey: .codec)
        try c.encode(bitDepth, forKey: .bitDepth)
        try c.encode(transfer, forKey: .transfer)
        try c.encode(primaries, forKey: .primaries)
        try c.encode(matrix, forKey: .matrix)
        try c.encode(rotation, forKey: .rotation)
        try c.encode(hasAudio, forKey: .hasAudio)
        if still { try c.encode(still, forKey: .still) }
        try c.encodeIfPresent(lut, forKey: .lut)
    }
}

/// 一个登记过的素材。
public struct Asset: Codable, Equatable, Hashable, Sendable {
    public var id: String
    /// 导入时的原片路径。
    public var path: String
    /// 系统文件书签；JSON 里是 base64。做不出书签时为空。
    public var bookmark: Data
    /// 字节数。
    public var size: Int64
    /// 修改时间，Unix 纳秒。
    public var modified: Int64
    /// 抽样指纹，16 位十六进制。
    public var fingerprint: String
    public var media: MediaInfo

    public init(id: String, path: String, bookmark: Data, size: Int64, modified: Int64, fingerprint: String,
                media: MediaInfo) {
        self.id = id
        self.path = path
        self.bookmark = bookmark
        self.size = size
        self.modified = modified
        self.fingerprint = fingerprint
        self.media = media
    }

    func validate() throws {
        guard !id.isEmpty, !path.isEmpty, !fingerprint.isEmpty else {
            throw KernelError.invalid("素材的 id、路径、指纹不能为空")
        }
        guard size >= 0, media.lut != nil || media.duration > 0, media.width >= 0, media.height >= 0,
              media.frameDuration >= 0, [0, 90, 180, 270].contains(media.rotation) else {
            throw KernelError.invalid("素材 \(id) 的大小、时长、宽高、帧长或旋转不合法")
        }
        try media.validateLUT(id)
    }
}

/// 原片的身份：读文件得到，不改文件。
public struct FileIdentity: Sendable, Equatable {
    public let path: String
    public let size: Int64
    /// 修改时间，Unix 纳秒。
    public let modified: Int64
    public let fingerprint: String
    public let bookmark: Data

    /// 每段抽样多少字节。
    static let sample = 64 * 1024

    /// 只读打开原片，取大小、修改时间、抽样指纹，再做一个文件书签。只读开头、中间、结尾三小段。
    public static func read(_ path: String) throws -> FileIdentity {
        try Task.checkCancellation()
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw KernelError.invalid("打不开原片 \(path)：errno \(errno)") }
        defer { close(fd) }
        var st = stat()
        try Task.checkCancellation()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw KernelError.invalid("\(path) 不是普通文件")
        }
        let size = Int64(st.st_size)
        var bytes = withUnsafeBytes(of: size.littleEndian) { Array($0) }
        var buffer = [UInt8](repeating: 0, count: sample)
        for offset in sampleOffsets(size: size) {
            try Task.checkCancellation()
            let n = pread(fd, &buffer, sample, off_t(offset))
            guard n >= 0 else { throw KernelError.invalid("读原片 \(path) 失败：errno \(errno)") }
            bytes += buffer.prefix(n)
        }
        let modified = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
        try Task.checkCancellation()
        let bookmark = (try? URL(fileURLWithPath: path).bookmarkData()) ?? Data()
        try Task.checkCancellation()
        return FileIdentity(path: path, size: size, modified: modified,
                            fingerprint: SnapshotFile.hex(fnv1a(bytes)), bookmark: bookmark)
    }

    /// 三段的起点：开头、正中、结尾；文件小于三段时有重叠，照样确定。
    static func sampleOffsets(size: Int64) -> [Int64] {
        let s = Int64(sample)
        return [0, max(0, size / 2 - s / 2), max(0, size - s)]
    }

    /// 按书签找回文件现在的位置；找不到返回 nil。`stale` 为真时应当重做书签。
    public static func resolve(_ bookmark: Data) -> (path: String, stale: Bool)? {
        var stale = false
        guard !Task.isCancelled, !bookmark.isEmpty,
              let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        return (url.path, stale)
    }
}

// MARK: - 命令

/// 登记一个素材。素材 id 由调用方给（重放要确定），时长等媒体属性由媒体线探测后给。
public struct ImportAsset: EditCommand {
    public static let name = "import_asset"
    public static let action = "导入素材"
    public static let summary = "登记一个素材（原片只读，不转码不拷贝）：身份由内核读文件得到，媒体属性由媒体探测给"
    public static var paramsSchema: String {
        let media = Schema.object([
            "duration": Schema.ticks("时长；LUT 为 0"),
            "width": Schema.integer("宽，像素", minimum: 0),
            "height": Schema.integer("高，像素", minimum: 0),
            "frameDuration": Schema.ticks("标称一帧多长；没有画面为 0"),
            "variableFrameRate": Schema.boolean("是否变帧率"),
            "codec": Schema.string("编码四字符码，如 hvc1", minLength: 0),
            "bitDepth": Schema.integer("位深", minimum: 0),
            "transfer": Schema.string("传递函数，如 BT.709、HLG、PQ", minLength: 0),
            "primaries": Schema.string("色域，如 BT.709、BT.2020", minLength: 0),
            "matrix": Schema.string("矩阵，如 BT.709", minLength: 0),
            "rotation": Schema.integer("顺时针旋转角度：0、90、180、270", minimum: 0, maximum: 270),
            "hasAudio": Schema.boolean("有没有音频"),
            "still": Schema.boolean("静态图（照片、贴纸）：片段长短不受时长限制；不是静态图可以不写"),
            "lut": Schema.integer("LUT 的格子边长（如 33），媒体探测解析 .cube 得到；不是 LUT 不写",
                                  minimum: Int64(MediaInfo.lutSizes.lowerBound), maximum: Int64(MediaInfo.lutSizes.upperBound)),
        ], required: ["duration", "width", "height", "frameDuration", "variableFrameRate", "codec", "bitDepth",
                      "transfer", "primaries", "matrix", "rotation", "hasAudio"],
           description: "媒体属性，由媒体探测填")
        let asset = Schema.object([
            "id": Schema.string("素材 id，工程里唯一"),
            "path": Schema.string("原片路径"),
            "bookmark": Schema.string("系统文件书签，base64；做不出时为空串", minLength: 0),
            "size": Schema.integer("文件字节数", minimum: 0),
            "modified": Schema.integer("修改时间，Unix 纳秒"),
            "fingerprint": Schema.string("抽样指纹"),
            "media": media,
        ])
        return Schema.text(Schema.object(["asset": asset]))
    }

    public var asset: Asset

    public init(asset: Asset) { self.asset = asset }

    public init(id: String, identity: FileIdentity, media: MediaInfo) {
        asset = Asset(id: id, path: identity.path, bookmark: identity.bookmark, size: identity.size,
                      modified: identity.modified, fingerprint: identity.fingerprint, media: media)
    }

    public func apply(to doc: inout Document) throws -> Diff {
        let diff = Diff(addedAssets: [asset])
        try doc.apply(diff)
        return diff
    }
}
