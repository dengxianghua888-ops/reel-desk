// 剪辑器说明（native/Agent/Skill/SKILL.md）里提到的每个工具名都要在 tools/list 里，改名时说明不跟着漂；
// 反过来，内核登记的每条命令也都要在说明里写到。
// 约定：说明里反引号括起来、整个是小写蛇形名的（如 `read_project`）就是工具名；参数名不加反引号，
// 服务名 `editing-agent` 带连字符，不算。
import Agent
import Foundation
import Testing

enum SkillDoc {
    /// 本文件在 native/Tests/Agent/，说明在 native/Agent/Skill/。
    static let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Agent/Skill/SKILL.md").standardized.path
    static let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    /// 提到的工具名，去重，按出现顺序。
    static let toolNames: [String] = text.matches(of: /`([a-z][a-z0-9_]*)`/).map { String($0.1) }
        .reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
}

@Suite struct SkillTests {
    @Test(arguments: SkillDoc.toolNames)
    func mentionedToolIsListed(_ name: String) async throws {
        let listed = try await Rig(start: false).tools.list().compactMap { $0["name"]?.stringValue }
        #expect(listed.contains(name), "SKILL.md 提到的 \(name) 不在 tools/list 里")
    }

    @Test func skillHasFrontmatterAndCoversCoreTools() {
        let head = SkillDoc.text.split(separator: "\n", maxSplits: 4).map(String.init)
        #expect(head.first == "---" && head.contains("name: editing-agent"), "读不到或格式不对：\(SkillDoc.path)")
        #expect(head.contains { $0.hasPrefix("description: ") && $0.count > 40 })
        // 上面逐个核对；这里保证核心几件确实写到了（也防解析出空表、逐个核对什么都没测）。
        let core = ["read_project", "read_assets", "read_changes", "read_journal", "read_frame", "undo", "redo", "import_media",
                    "export_video", "insert_clip", "split_clip", "delete_clip", "propose", "read_draft", "rebase_draft",
                    "discard_draft"]
        let missing = core.filter({ !SkillDoc.toolNames.contains($0) })
        #expect(missing == [], "SKILL.md 没写到：\(missing)")
    }

    /// 内核登记的每条命令都要在说明里写到：内核加了命令，说明不会悄悄落下。
    @Test func everyRegisteredCommandIsMentioned() async throws {
        let commands = try await Rig(start: false).endpoint.commands.map(\.name)
        let missing = commands.filter { !SkillDoc.toolNames.contains($0) }
        #expect(!commands.isEmpty && missing == [], "SKILL.md 没写到这些登记的命令：\(missing)")
    }
}
