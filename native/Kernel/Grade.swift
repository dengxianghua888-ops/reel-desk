// 调色：给片段套一个 LUT（三维调色表）。
//
// LUT 文件和原片一样当素材登记（import_asset，`MediaInfo.lut` 是格子边长），只读、不拷贝（不变量第 2 条）：找回、
// 换文件（relink_asset）、缺失提示、工程包清单都和原片一个路子，找不到时和缺素材一样标离线，不卡住。.cube 的解析和
// 格子大小归媒体探测，内核只存边长。LUT 素材不能放上时间线（`validateSource` 挡）。
//
// 片段的 `grade.lut` 引用 LUT 素材，算进素材的引用数（`Document.uses`）：还有片段套着就去不掉登记。set_lut 一次给
// 一组片段套上或去掉，一步撤销；和效果命令一样是拿走、放上片段，差异不加字段。合成时媒体线在片段画面加工的最前面、
// 源帧上套 LUT，`amount` 不到 1000 时和原图按比例混。
import Foundation

/// 片段的调色。以后的调色滑块（曝光、对比、饱和、色温）也加在这里。
public struct Grade: Codable, Equatable, Hashable, Sendable {
    /// LUT 素材的 id。
    public var lut: String
    /// 强度，千分比，范围见 `amountRange`：和原图按比例混，1000 是完全套上，0 等于没套。
    public var amount: Int

    public static let amountRange: ClosedRange<Int> = 0...1000

    public init(lut: String, amount: Int = 1000) {
        self.lut = lut
        self.amount = amount
    }
}

extension MediaInfo {
    /// LUT 格子边长的范围（.cube 的 LUT_3D_SIZE）。
    public static let lutSizes: ClosedRange<Int> = 2...256

    /// LUT 素材：格子边长在范围里，没有画面、声音和时长（登记时由 `Asset.validate` 调）。
    func validateLUT(_ id: String) throws {
        guard let lut else { return }
        guard Self.lutSizes.contains(lut), width == 0, height == 0, duration == 0, !hasAudio else {
            throw KernelError.invalid("LUT 素材 \(id) 的格子边长要在 \(Self.lutSizes) 之间，宽高、时长为 0，没有声音")
        }
    }
}

extension Clip {
    /// 片段用到的每个素材：素材片段的素材，套的 LUT（标题没有素材）。素材引用数、草稿冲突、Agent 读工程列的素材
    /// 都按这一处算。
    public func forEachAsset(_ body: (String) -> Void) {
        if title == nil { body(asset) }
        if let grade { body(grade.lut) }
    }

    /// 调色强度、转场时长的范围（放上片段时由 `Document.validateShape` 调）。转场放不放得下要看前后片段，
    /// 见 `Document.transitionWindow`。
    func validateGradeAndTransition() throws {
        if let grade, !Grade.amountRange.contains(grade.amount) {
            throw KernelError.invalid("片段 \(id) 的 LUT 强度超出 \(Grade.amountRange)")
        }
        if let transition, transition.duration <= 0 {
            throw KernelError.invalid("片段 \(id) 的转场时长不是正数")
        }
    }
}

extension Document {
    /// 片段套的 LUT 要是登记过的 LUT 素材。
    func validateLUT(of clip: Clip) throws {
        guard let grade = clip.grade else { return }
        guard assets[grade.lut]?.media.lut != nil else {
            throw KernelError.invalid("片段 \(clip.id) 套的 LUT \(grade.lut) 没登记或不是 LUT 素材，先 import_asset 登记 LUT 文件")
        }
    }
}

/// 给一组片段套上同一个 LUT，或去掉（lut 给空串）：一步撤销。整片套一个 LUT 也用它，把要套的片段都列上。
public struct SetLUT: EditCommand {
    public static let name = "set_lut"
    public static let action = "套用 LUT"
    public static let summary = "给一组片段套上 LUT（先用 import_asset 登记 LUT 文件），一步撤销；lut 给空串是去掉"
    public static var paramsSchema: String {
        Schema.text(Schema.object([
            "clips": ["type": "array", "items": Schema.string("片段 id"), "minItems": 1, "uniqueItems": true,
                      "description": "要套的片段，要有画面"],
            "lut": Schema.string("LUT 素材 id；空串是去掉", minLength: 0),
            "amount": Schema.integer("强度，千分比（1000 完全套上，和原图按比例混）；不给是 1000",
                                     minimum: Int64(Grade.amountRange.lowerBound),
                                     maximum: Int64(Grade.amountRange.upperBound)),
        ], required: ["clips", "lut"]))
    }

    public var clips: [String]
    public var lut: String
    public var amount: Int

    public init(clips: [String], lut: String, amount: Int = 1000) {
        self.clips = clips
        self.lut = lut
        self.amount = amount
    }

    enum CodingKeys: String, CodingKey { case clips, lut, amount }

    /// amount 不给是 1000；解码时补上，日志里的参数总是写明。
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        clips = try c.decode([String].self, forKey: .clips)
        lut = try c.decode(String.self, forKey: .lut)
        amount = try c.decodeIfPresent(Int.self, forKey: .amount) ?? 1000
    }

    /// 列出的片段里已经是这样的不动；一个都没变时报不合法（没有改动，不进日志）。LUT 和强度在放上时验。
    public func apply(to doc: inout Document) throws -> Diff {
        guard !clips.isEmpty else { throw KernelError.invalid("没给片段") }
        guard Set(clips).count == clips.count else { throw KernelError.invalid("片段重复") }
        let grade = lut.isEmpty ? nil : Grade(lut: lut, amount: amount)
        var diff = Diff()
        for id in clips {
            guard let (track, original) = doc.clip(id) else { throw KernelError.invalid("片段 \(id) 不存在") }
            try doc.requirePicture(id, for: "套 LUT")
            var edited = original
            edited.grade = grade
            guard edited != original else { continue }
            diff.removed.append(Placed(track: track, clip: original))
            diff.added.append(Placed(track: track, clip: edited))
        }
        guard !diff.added.isEmpty else { throw KernelError.invalid("这些片段已经是这样，没有改动") }
        try doc.apply(diff)
        return diff
    }
}
