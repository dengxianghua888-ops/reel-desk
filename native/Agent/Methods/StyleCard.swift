import Foundation
import Kernel

/// 可分享的卡片定义。用户选择、标题文案和草稿身份属于本次试做。
public struct StyleCardV1: Codable, Sendable, Equatable {
    public struct Placement: Codable, Sendable, Equatable {
        public let x, y: Int
        enum CodingKeys: String, CodingKey, CaseIterable { case x, y }

        public init(x: Int, y: Int) { self.x = x; self.y = y }
    }

    public struct Preset: Codable, Sendable, Equatable {
        public let canvasWidth, canvasHeight: Int
        public let titleDurationTicks: Ticks
        public let titlePlacement: Placement
        public let titleSize, volumePermille: Int
        enum CodingKeys: String, CodingKey, CaseIterable {
            case canvasWidth, canvasHeight, titleDurationTicks, titlePlacement, titleSize, volumePermille
        }

        public init(canvasWidth: Int, canvasHeight: Int, titleDurationTicks: Ticks, titlePlacement: Placement,
                    titleSize: Int, volumePermille: Int) {
            self.canvasWidth = canvasWidth
            self.canvasHeight = canvasHeight
            self.titleDurationTicks = titleDurationTicks
            self.titlePlacement = titlePlacement
            self.titleSize = titleSize
            self.volumePermille = volumePermille
        }
    }

    public let id: String
    public let revision: Int
    public let name, summary: String
    public let preset: Preset
    enum CodingKeys: String, CodingKey, CaseIterable { case id, revision, name, summary, preset }

    public init(id: String, revision: Int, name: String, summary: String, preset: Preset) {
        self.id = id
        self.revision = revision
        self.name = name
        self.summary = summary
        self.preset = preset
    }

    public static func verticalSpeech(accountName: String = NSUserName()) throws -> Self {
        try StyleCardV1(id: "vertical-speech", revision: 1, name: "竖版口播",
                        summary: "把画布设为竖版，在片段开头加标题，并调整原声音量。",
                        preset: Preset(canvasWidth: 1080, canvasHeight: 1920, titleDurationTicks: 2 * TimeBase.perSecond,
                                       titlePlacement: Placement(x: 500, y: 240), titleSize: 72, volumePermille: 900))
            .validated(accountName: accountName)
    }

    /// S23 可以把创作包里的卡片 body 交给同一个严格解码入口。
    public static func decode(_ json: JSONValue, accountName: String = NSUserName(),
                              excluding privateText: [String] = []) throws -> Self {
        try MethodFormat.fields(json, Set(CodingKeys.allCases.map(\.stringValue)))
        if let preset = json["preset"] {
            try MethodFormat.fields(preset, Set(Preset.CodingKeys.allCases.map(\.stringValue)), at: "preset")
            if let placement = preset["titlePlacement"] {
                try MethodFormat.fields(placement, Set(Placement.CodingKeys.allCases.map(\.stringValue)),
                                        at: "preset.titlePlacement")
            }
        }
        return try MethodFormat.decode(Self.self, json.data).validated(accountName: accountName, excluding: privateText)
    }

    @discardableResult
    public func validated(accountName: String = NSUserName(), excluding privateText: [String] = []) throws -> Self {
        guard id.utf8.count <= 80, id.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._+\-]*\z"#,
                                             options: .regularExpression) != nil else {
            throw MethodError("id", "须为 1–80 个字母、数字或 . _ + -，以字母或数字开头")
        }
        guard revision > 0 else { throw MethodError("revision", "修订号须为正整数") }
        guard Self.validText(name, limit: 80), !name.contains(where: \.isNewline) else {
            throw MethodError("name", "须为 1–80 个字，不可换行")
        }
        guard Self.validText(summary, limit: 500) else { throw MethodError("summary", "须为 1–500 个字") }
        let p = preset
        guard [p.canvasWidth, p.canvasHeight].allSatisfy({ (16...8192).contains($0) && $0 % 2 == 0 }) else {
            throw MethodError("preset.canvas", "宽高须为 16–8192 之间的偶数")
        }
        guard (1...(60 * TimeBase.perSecond)).contains(p.titleDurationTicks) else {
            throw MethodError("preset.titleDurationTicks", "须大于零且不超过 60 秒")
        }
        guard [p.titlePlacement.x, p.titlePlacement.y].allSatisfy((0...1000).contains) else {
            throw MethodError("preset.titlePlacement", "横纵位置须在 0–1000 之间")
        }
        guard (1...1000).contains(p.titleSize) else { throw MethodError("preset.titleSize", "字号须在 1–1000 之间") }
        guard ClipProperty.volume.range.contains(p.volumePermille) else {
            throw MethodError("preset.volumePermille", "音量须在 0–4000 之间")
        }
        try MethodFormat.portable(["id": .string(id), "name": .string(name), "summary": .string(summary)],
                                  excluding: privateText, account: accountName)
        return self
    }

    static func validText(_ text: String, limit: Int) -> Bool {
        text.utf8.count <= 4 * limit && text.count <= limit && !text.utf8.contains(0)
            && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
