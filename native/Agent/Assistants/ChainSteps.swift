// 编剧和分镜链（Chain.swift）每一步怎么交：给模型的步骤说明、交结果的工具参数结构，和交来以后的核对。
// 核对只看交来的这一份（加上按 id 查素材在不在），花费跟稿子段数、镜头数走。
import Foundation
import Kernel

enum ChainSteps {
    struct Rejected: Error, Equatable {
        var problems: [String]
    }

    static let maxBeats = 60
    static let maxShots = 200
    /// 一段、一个镜头最长几秒。
    static let maxSeconds = 600.0

    static let commonRules = """
        通用规则：
        - 只读，不改工程。工程数据发给你要用户同意，用户没同意的部分不会给你：不要反复要，换别的办法。
        - 结果用这一步说的那个工具交；不合格会告诉你哪里不对，改了再交。交成功后用一两句话说你做了什么。
        - 用用户的语言写。
        """

    static let writeRules = """
        现在写稿，用 submit_script 交：title 是片名；beats 是分段，每段 text 写要说的话，seconds 写大约几秒\
        （可以有小数）。最多 \(maxBeats) 段。

        """

    static let storyboardRules = """
        现在出镜头表，稿子的每一段至少一个镜头，用 submit_shots 交：shots 里每个镜头写 beat（对着稿子哪一段的 id）、\
        visual（要什么画面，写到能照着拍或找）、seconds（大约几秒）。最多 \(maxShots) 个镜头。

        """

    static let footageRules = """
        现在给每个镜头配素材。用 read_assets 一页一页看登记过的素材：limit 不超过 50，more 为真时 after 填 next \
        接着读，不要一次要全部；放上时间线的可以用 read_project 看。每个镜头挑一段合适的素材，没有就记成缺口。\
        用 submit_footage 交：shots 里每个镜头一条，写 shot（镜头 id）、asset（素材 id，没有合适的填 null）、\
        note（为什么选它；缺口写缺什么、怎么补拍或找）。每个镜头都要交，只交一次。

        """

    static let scriptTool: (name: String, schema: JSONValue) = ("submit_script", [
        "type": "object", "additionalProperties": false, "required": ["title", "beats"],
        "properties": [
            "title": ["type": "string"],
            "beats": ["type": "array", "minItems": 1, "maxItems": .int(Int64(maxBeats)), "items": [
                "type": "object", "additionalProperties": false, "required": ["text", "seconds"],
                "properties": ["text": ["type": "string"], "seconds": secondsSchema]]],
        ]])

    static let shotsTool: (name: String, schema: JSONValue) = ("submit_shots", [
        "type": "object", "additionalProperties": false, "required": ["shots"],
        "properties": [
            "shots": ["type": "array", "minItems": 1, "maxItems": .int(Int64(maxShots)), "items": [
                "type": "object", "additionalProperties": false, "required": ["beat", "visual", "seconds"],
                "properties": ["beat": ["type": "string"], "visual": ["type": "string"], "seconds": secondsSchema]]],
        ]])

    static let footageTool: (name: String, schema: JSONValue) = ("submit_footage", [
        "type": "object", "additionalProperties": false, "required": ["shots"],
        "properties": [
            "shots": ["type": "array", "minItems": 1, "items": [
                "type": "object", "additionalProperties": false, "required": ["shot", "asset", "note"],
                "properties": ["shot": ["type": "string"], "asset": ["type": ["string", "null"]], "note": ["type": "string"]]]],
        ]])

    static let secondsSchema: JSONValue = ["type": "number", "exclusiveMinimum": 0, "maximum": .double(maxSeconds)]

    // MARK: 核对

    static func script(_ input: JSONValue) -> Result<Script, Rejected> {
        var problems: [String] = []
        let title = text(input["title"], "title", &problems)
        let items = input["beats"]?.arrayValue ?? []
        if items.isEmpty || items.count > maxBeats { problems.append("beats 要有 1 到 \(maxBeats) 段") }
        let beats = items.prefix(maxBeats).enumerated().map { i, b in
            Script.Beat(id: "b\(i + 1)", text: text(b["text"], "第 \(i + 1) 段的 text", &problems),
                        seconds: seconds(b["seconds"], "第 \(i + 1) 段", &problems))
        }
        return problems.isEmpty ? .success(Script(title: title, beats: beats)) : .failure(Rejected(problems: problems))
    }

    static func shots(_ input: JSONValue, script: Script) -> Result<[Shot], Rejected> {
        var problems: [String] = []
        let items = input["shots"]?.arrayValue ?? []
        if items.isEmpty || items.count > maxShots { problems.append("shots 要有 1 到 \(maxShots) 个") }
        let beatIDs = Set(script.beats.map(\.id))
        let shots = items.prefix(maxShots).enumerated().map { i, s in
            let beat = s["beat"]?.stringValue ?? ""
            if !beatIDs.contains(beat) { problems.append("第 \(i + 1) 个镜头的 beat「\(beat)」不是稿子里的段") }
            return Shot(id: "s\(i + 1)", beat: beat, visual: text(s["visual"], "第 \(i + 1) 个镜头的 visual", &problems),
                        seconds: seconds(s["seconds"], "第 \(i + 1) 个镜头", &problems))
        }
        let covered = Set(shots.map(\.beat))
        let uncovered = script.beats.map(\.id).filter { !covered.contains($0) }
        if !uncovered.isEmpty { problems.append("这些段没有镜头：\(uncovered.joined(separator: "、"))") }
        return problems.isEmpty ? .success(shots) : .failure(Rejected(problems: problems))
    }

    /// `registered` 按 id 查素材登记了没有。
    static func footage(_ input: JSONValue, shots: [Shot], registered: (String) -> Bool) -> Result<[Shot], Rejected> {
        var problems: [String] = []
        var out = shots
        var seen = Set<String>()
        let index = Dictionary(shots.enumerated().map { ($1.id, $0) }) { a, _ in a }
        for (i, item) in (input["shots"]?.arrayValue ?? []).enumerated() {
            let id = item["shot"]?.stringValue ?? ""
            guard let k = index[id] else {
                problems.append("第 \(i + 1) 条的 shot「\(id)」不是镜头表里的")
                continue
            }
            guard seen.insert(id).inserted else {
                problems.append("镜头 \(id) 交了不止一次")
                continue
            }
            let asset = item["asset"]?.stringValue
            let note = item["note"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let asset, !registered(asset) { problems.append("镜头 \(id) 的素材「\(asset)」没登记") }
            if asset == nil, note.isEmpty { problems.append("镜头 \(id) 是缺口，note 要写缺什么、怎么补") }
            out[k].asset = asset
            out[k].note = note.isEmpty ? nil : note
        }
        let missing = shots.map(\.id).filter { !seen.contains($0) }
        if !missing.isEmpty { problems.append("这些镜头没交：\(missing.joined(separator: "、"))") }
        return problems.isEmpty ? .success(out) : .failure(Rejected(problems: problems))
    }

    static func text(_ v: JSONValue?, _ name: String, _ problems: inout [String]) -> String {
        let s = v?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if s.isEmpty { problems.append("\(name) 不能空") }
        return s
    }

    static func seconds(_ v: JSONValue?, _ name: String, _ problems: inout [String]) -> Double {
        let n: Double?
        switch v {
        case .int(let i)?: n = Double(i)
        case .double(let d)?: n = d
        default: n = nil
        }
        guard let n, n > 0, n <= maxSeconds else {
            problems.append("\(name)的 seconds 要大于 0、不超过 \(Int(maxSeconds))")
            return 0
        }
        return n
    }
}
