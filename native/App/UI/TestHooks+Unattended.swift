// 口播助手和方法库没人在场的走法（accept.sh 的 S13、S14）：冒烟每次把一步写进 EDITING_AGENT_TEST_SPOKEN_STEP 指的文件（两行：
// 动作、参数）再发 SIGUSR2，走完报「口播步骤完成 …」，走不了报「口播失败 …」。按钮按的都是界面上那一个，按不到、
// 表单没弹出来就是走不了；打字、下拉选择、系统的打开和存储面板不走，直接给值。没给这个变量，还是人照提示点。
import Agent
import AppKit

extension TestHooks {
    var spokenStep: String? { ProcessInfo.processInfo.environment["EDITING_AGENT_TEST_SPOKEN_STEP"] }

    func smokeAssistant(ask: @escaping PreferenceConsent.Ask) -> AssistantService? {
        let service = spokenAssistant(ask: ask)
        if spokenStep != nil, let model = service?.model { service?.model = MethodSavingModel(spoken: model) }
        return service
    }

    func driveSpoken(_ editor: EditorViewController, window: NSWindow, step file: String) async {
        let step = ((try? String(contentsOfFile: file, encoding: .utf8)) ?? "").components(separatedBy: "\n")
        let argument = step[step.count - 1], url = URL(fileURLWithPath: argument)
        let assistant = editor.assistantPane.model, methods = editor.assistantPane.methods
        var ok = true
        switch step[0] {
        case "按": ok = await press(argument)
        case "导入方法":
            await methods.importFile(url)
            ok = methods.status == "已导入"
        case "启用方法": // 点开正文，再勾它那一行的「启用」
            let all = methods.records.map(\.definition), at = all.firstIndex { $0.id == argument } ?? 0
            let list = controls(NSTableView.self, NSApp.windows.first { $0.title == "方法库" }?.contentView).first
            func row() -> [NSView] { (list?.view(atColumn: 0, row: at, makeIfNecessary: true)).map { [$0] } ?? [] }
            ok = await press(all[at].name, in: row())
            ok = await press("启用", in: row()) && ok
        case "用方法": // 在助手栏的下拉里选中它，再按「用这个方法」
            assistant.selectedMethod = argument
            ok = await press("用这个方法")
            ok = await wait(20, { assistant.activeMethod?.id == argument }) && ok
        case "导出方法": // 文件名是方法的标识，和存储面板给的默认名一样
            await methods.exportFile(url.deletingPathExtension().lastPathComponent, to: url)
            ok = methods.status == "已导出"
        case "导入素材":
            editor.importSelected([url])
            let table = controls(NSTableView.self, editor.mediaPanel).first
            ok = await wait(30, { (table?.numberOfRows ?? 0) > 0 })
            editor.mediaPanel.appendItem(at: 0)
            await editor.settled()
        case "写": assistant.prompt = argument
        case "同意": // 表单问的正是这一类数据才按；不勾「以后都同意」
            func asked() -> Bool { controls(NSTextField.self, window.attachedSheet?.contentView).contains { $0.stringValue == "允许发送\(argument)给模型服务？" } }
            ok = await wait(150, { asked() || !assistant.busy }) && asked()
            if ok { ok = await press("同意") }
        case "说完": // 各步都成功、没有哪样数据没发，最后一句正是参数
            ok = await wait(60, { !assistant.busy }) && assistant.rows.last?.text == "助手：" + argument
                && assistant.rows.allSatisfy { !$0.note || $0.text.hasSuffix(" · 成功") }
        default: ok = false
        }
        report(ok ? "口播步骤完成 \(step[0]) \(argument)" : "口播失败 \(step[0]) \(argument)：\(methods.status) \(assistant.rows.map(\.text))")
    }

    /// 等叫这个名字的按钮显示出来、亮着、没被表单挡住，按一下，最多等 20 秒。SwiftUI 画的按钮不是 NSButton，经辅助功能找和按。没人在场
    /// 时应用不在前台，`NSApp.keyWindow` 是空的，产品就不弹确认框；人点按钮时它必然是按钮所在的窗口，照这样补上。
    private func press(_ title: String, in roots: @autoclosure () -> [NSView] = NSApp.windows.filter { $0.isVisible && $0.attachedSheet == nil }
        .compactMap(\.contentView)) async -> Bool {
        _ = NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true, with: "AXEnhancedUserInterface")
        return await wait(20) {
            for root in roots() {
                guard let button = find(title, root), button.value(forKey: "accessibilityEnabled") as? Bool == true else { continue }
                let key: @convention(block) (NSApplication) -> NSWindow? = { [weak window = root.window] _ in window }
                method_setImplementation(class_getInstanceMethod(NSApplication.self, #selector(getter: NSApplication.keyWindow))!, imp_implementationWithBlock(key))
                _ = button.perform(#selector(NSAccessibilityProtocol.accessibilityPerformPress))
                return true
            }
            return false
        }
    }

    private func find(_ title: String, _ node: NSObject) -> NSObject? {
        func read(_ key: String) -> Any? { node.responds(to: NSSelectorFromString(key)) ? node.value(forKey: key) : nil }
        if read("accessibilityLabel") as? String == title { return node }
        return (read("accessibilityChildren") as? [NSObject] ?? []).lazy.compactMap { self.find(title, $0) }.first
    }
}

/// 「存成方法」时应用只发用户的原话和用过的工具名：照样写成方法交回去。别的请求交给现有的脚本模型。
private struct MethodSavingModel: ModelClient {
    let spoken: any ModelClient
    func send(_ request: ModelRequest) async throws -> ModelResponse {
        guard request.tools.map(\.name) == ["submit_method"] else { return try await spoken.send(request) }
        let said = request.messages.first?.content.first?["text"]?.stringValue ?? ""
        let used = said.components(separatedBy: "用过的工具：").last?.components(separatedBy: "、") ?? []
        let method = MethodDefinition(id: "saved", name: "冒烟存成的方法", summary: "", whenToUse: "", skillMarkdown: said, tools: used,
                                      scopes: [.projectStructure, .transcripts], source: .init(version: "1"))
        let submit = ContentBlock.toolUse(id: "submit", name: "submit_method", input: try .parse(JSONEncoder().encode(method)))
        return request.messages.count == 1 ? ModelResponse(content: [submit], stopReason: "tool_use")
            : ModelResponse(content: [ContentBlock.text("整理好了")], stopReason: "end_turn")
    }
}
