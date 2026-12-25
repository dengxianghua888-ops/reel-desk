import Agent
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MethodLibraryPage: View {
    @ObservedObject var model: MethodLibraryModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button("导入方法…", action: importFile).disabled(model.busy)
                    .help("选择单文件 JSON 方法包或 SKILL.md")
                Text(model.busy ? "正在读写方法库…" : model.status).textSelection(.enabled)
            }
            HSplitView {
                List(model.records, id: \.definition.id) { record in
                    let method = record.definition
                    VStack(alignment: .leading, spacing: 6) {
                        Button { model.openBody(method.id) } label: {
                            Text(verbatim: method.name).font(.headline)
                        }
                        Text(record.verified ? "内置" : "未验证").font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: method.summary)
                        LabeledContent("什么时候用", value: method.whenToUse.isEmpty ? "未注明" : method.whenToUse)
                        LabeledContent("作者", value: method.source.author.isEmpty ? "未注明" : method.source.author)
                        LabeledContent("许可", value: method.source.license.isEmpty ? "未注明" : method.source.license)
                        LabeledContent("出处", value: method.source.origin.isEmpty ? "未注明" : method.source.origin)
                        LabeledContent("版本", value: method.source.version)
                        HStack {
                            Toggle("启用", isOn: Binding(get: { record.enabled }, set: { enabled in
                                Task { await model.setEnabled(method.id, enabled, confirm: confirmExternal) }
                            }))
                            .disabled(model.busy || !model.canToggle(method.id))
                            Button("导出…") { export(method) }.disabled(model.busy)
                        }
                        if !model.canToggle(method.id) {
                            Text("打开正文后可启用。").font(.caption).foregroundStyle(.secondary)
                        }
                    }.padding(.vertical, 6)
                }.frame(minWidth: 265, idealWidth: 285)
                if let detail = model.detail {
                    MethodDetails(method: detail).id(detail.id).frame(minWidth: 360)
                } else {
                    Text("选择方法查看正文").foregroundStyle(.secondary)
                        .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .padding(12)
        .frame(minWidth: 660, minHeight: 450)
        .task { await model.refresh() }
    }

    private func confirmExternal() async -> Bool {
        guard let window = NSApp.keyWindow else { return false }
        let alert = NSAlert()
        alert.messageText = "这个方法来自外部，确认看过正文"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "确认启用")
        return await alert.beginSheetModal(for: window) == .alertSecondButtonReturn
    }

    private func importFile() {
        guard let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json, UTType(filenameExtension: "md") ?? .plainText]
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            Task { await model.importFile(url) }
        }
    }

    private func export(_ method: MethodDefinition) {
        guard let window = NSApp.keyWindow else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = method.id + ".json"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            Task { await model.exportFile(method.id, to: url) }
        }
    }
}

struct MethodDetails: View {
    let method: MethodDefinition

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: method.name).font(.headline)
                LabeledContent("工具", value: method.tools.isEmpty ? "无" : method.tools.joined(separator: "、"))
                let scopes = method.scopes.map(\.title).joined(separator: "、")
                LabeledContent("最多发送的范围", value: scopes.isEmpty ? "无" : scopes)
                details("可填参数", method.parameters.map { "\($0.name)：\($0.description)" })
                details("验收清单", method.checklist)
                Text("正文").font(.headline)
                Text(verbatim: method.skillMarkdown).frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
            .textSelection(.enabled)
        }
    }

    private func details(_ title: String, _ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.headline)
            Text(verbatim: lines.isEmpty ? "无" : lines.joined(separator: "\n"))
        }
    }
}
