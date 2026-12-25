import Agent
import Testing

@MainActor
@Suite struct BuiltinMethodsTests {
    @Test func tenEnabledSkeletonsRoundTripThroughPackageValidation() throws {
        let source = try Rig(), destination = try Rig()
        defer { source.clean(); destination.clean() }
        let library = MethodHash.library(directory: source.dir.path, builtins: BuiltinMethods.spoken)
        let imported = MethodHash.library(directory: destination.dir.path)
        let tools = Set(AgentTools(endpoint: WorkEndpoint()).list().compactMap { $0["name"]?.stringValue })
        let records = try library.all()
        #expect(records.map(\.definition.name) == [
            "去口误和重复", "压成精华版", "加字幕并纠错", "去长停顿", "开头三秒钩子",
            "分段加小标题", "统一音量", "横版改竖版", "加片头片尾", "按提纲重排",
        ])
        #expect(Set(records.map(\.definition.id)).count == records.count)
        #expect(Set(records.map(\.definition.name)).count == records.count)
        for record in records {
            let definition = record.definition
            #expect(record.enabled && record.verified)
            #expect(definition.summary.contains("骨架") || definition.name.contains("骨架"))
            #expect(!definition.tools.isEmpty && Set(definition.tools).isSubset(of: tools))
            #expect(!definition.scopes.isEmpty && Set(definition.scopes).isSubset(of: Set(DataScope.allCases)))
            #expect(definition.source.version == "1")
            // 导出也核对当前账户名和作品库路径，导入再核对包格式、工具、范围、正文路径和哈希。
            let package = try library.exportPackage(definition.id)
            let roundTrip = try imported.importPackage(package)
            #expect(roundTrip.definition == definition)
            #expect(!roundTrip.enabled && !roundTrip.verified)
        }
    }

    @Test func newSkeletonDoesNotHideAnOlderImportWithTheSameID() throws {
        let rig = try Rig()
        defer { rig.clean() }
        let previous = MethodHash.library(directory: rig.dir.path)
        let builtin = try #require(BuiltinMethods.spoken.first)
        let markdown = "自定义口播处理"
        let package: JSONValue = ["method": [
            "formatVersion": 1, "id": .string(builtin.id), "name": "我自己的方法",
            "summary": "", "whenToUse": "", "skillMarkdown": .string(markdown), "tools": ["read_project"],
            "scopes": ["project_structure"], "parameters": [], "checklist": [],
            "source": ["author": "", "origin": "", "license": "", "version": "1"],
        ], "contentSHA256": .string(MethodHash.sha256(markdown))]
        try previous.importPackage(package.data)
        try previous.setEnabled(builtin.id, true)

        let upgraded = MethodHash.library(directory: rig.dir.path, builtins: BuiltinMethods.spoken)
        let records = try upgraded.all()
        #expect(records.contains { $0.definition == builtin && $0.enabled && $0.verified })
        let custom = try #require(records.first { !$0.verified })
        #expect(custom.enabled && custom.definition.skillMarkdown == markdown)
        #expect(custom.definition.id != builtin.id)
        #expect(try upgraded.all() == records)
        #expect(try previous.all().first?.definition.id == builtin.id)
        try upgraded.setEnabled(custom.definition.id, false)
        #expect(try upgraded.requireEnabled(builtin.id) == builtin)
        #expect(try previous.all().first?.definition == custom.definition)
    }
}
