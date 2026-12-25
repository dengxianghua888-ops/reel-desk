import Agent
import AppKit
import SwiftUI

struct AssistantPane: View {
    @ObservedObject var model: AssistantPaneModel
    @ObservedObject var methods: MethodLibraryModel
    let showMethods: () -> Void
    var send: (() -> Void)?
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("剪辑助手").font(.headline)
                Spacer()
                Button("方法库…", action: showMethods)
            }
            Picker("方法", selection: $model.selectedMethod) {
                Text("选择已启用的方法").tag("")
                ForEach(methods.enabledMethods, id: \.id) { Text(verbatim: $0.name).tag($0.id) }
            }
            HStack {
                Button("用这个方法", action: chooseMethod)
                    .disabled(!model.canUseMethod || !methods.enabledMethods.contains { $0.id == model.selectedMethod })
                Button("存成方法", action: saveMethod)
                    .disabled(!model.canSaveMethod)
                    .help("用当前模型整理你的消息和用过的工具名")
            }
            if let method = model.activeMethod {
                HStack {
                    Text(verbatim: method.name).lineLimit(1)
                    Spacer()
                    Button("新会话", action: model.newConversation).disabled(model.busy)
                }
            }
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if model.rows.isEmpty {
                            Text("说说你想怎么剪这件作品。").foregroundStyle(.secondary)
                        }
                        ForEach(model.rows) { row in
                            Text(row.text).font(row.note ? .caption : .body)
                                .foregroundStyle(row.note ? .secondary : .primary)
                                .textSelection(.enabled)
                        }
                        if model.busy {
                            Text(model.activity).font(.caption).foregroundStyle(.secondary)
                        }
                        Color.clear.frame(height: 1).id("末尾")
                    }
                }
                .onChange(of: model.rows.count) { scroll.scrollTo("末尾", anchor: .bottom) }
                .onChange(of: model.activity) { scroll.scrollTo("末尾", anchor: .bottom) }
            }
            HStack {
                TextField("告诉助手你想怎么剪", text: $model.prompt)
                    .textFieldStyle(.roundedBorder).onSubmit { send?() }.disabled(model.busy)
                if model.busy { Button("停止", action: model.stop) }
                else { Button("发送") { send?() }.disabled(!model.canSend) }
            }
        }
        .padding(12)
        .background(Color(nsColor: Theme.panel))
        .task { await methods.refresh() }
        .onChange(of: methods.enabledMethods.map(\.id)) { _, ids in
            if !ids.contains(model.selectedMethod) { model.selectedMethod = "" }
            if let method = model.parameterMethod, !ids.contains(method.id) { model.parameterMethod = nil }
        }
        .sheet(isPresented: Binding(get: { model.parameterMethod != nil }, set: { if !$0 { model.parameterMethod = nil } })) {
            if let method = model.parameterMethod {
                VStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: method.name).font(.headline)
                    ScrollView {
                        ForEach(method.parameters.indices, id: \.self) { index in
                            TextField(method.parameters[index].name, text: $model.parameters[index])
                            Text(verbatim: method.parameters[index].description).foregroundStyle(.secondary)
                        }
                    }
                    HStack {
                        Button("取消") { model.parameterMethod = nil }
                        Button("开始新会话") {
                            let values = model.parameters
                            model.parameterMethod = nil
                            Task { await model.useMethod(method.id, values: values, in: methods) }
                        }.disabled(model.parameters.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                    }
                }.padding().frame(width: 400, height: 280)
            }
        }
    }

    private func chooseMethod() {
        guard let method = methods.enabledMethods.first(where: { $0.id == model.selectedMethod }) else { return }
        if method.parameters.isEmpty {
            Task { await model.useMethod(method.id, values: [], in: methods) }
        } else {
            model.parameters = Array(repeating: "", count: method.parameters.count)
            model.parameterMethod = method
        }
    }

    private func saveMethod() {
        guard let window = NSApp.keyWindow else { return }
        model.saveMethod(in: methods) { method in
            let alert = NSAlert()
            alert.messageText = "把这段会话存成方法？"
            let preview = NSHostingView(rootView: MethodDetails(method: method))
            preview.frame = NSRect(x: 0, y: 0, width: 420, height: 310)
            alert.accessoryView = preview
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "确认保存")
            let sheet = alert.window
            let response = await withTaskCancellationHandler {
                guard !Task.isCancelled else { return NSApplication.ModalResponse.cancel }
                return await alert.beginSheetModal(for: window)
            } onCancel: {
                Task { @MainActor in
                    if window.sheets.contains(sheet) { window.endSheet(sheet, returnCode: .cancel) }
                }
            }
            return response == .alertSecondButtonReturn
        }
    }
}

@MainActor
enum AssistantConsent {
    static func ask(_ scopes: Set<DataScope>, in window: NSWindow, stop: () -> Void) async -> [DataScope: ConsentChoice] {
        var choices: [DataScope: ConsentChoice] = [:]
        for scope in scopes.sorted() {
            if Task.isCancelled { break }
            let alert = NSAlert()
            alert.messageText = "允许发送\(scope.title)给模型服务？"
            switch scope {
            case .frames: alert.informativeText = "会发送助手请求的时间点上，作品预览的一帧截图。"
            case .transcripts: alert.informativeText = "会发送助手读取的口播文字和对应的时间，以及转写状态。"
            case .projectStructure: alert.informativeText = "会发送工具读取的轨道、片段、工程文字和编辑记录等信息。"
            case .mediaPaths: alert.informativeText = "会发送素材或成片在这台 Mac 上的路径等位置信息。"
            }
            alert.addButton(withTitle: "不同意")
            alert.addButton(withTitle: "同意")
            alert.addButton(withTitle: "停止这轮")
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "以后这一类都同意"
            let sheet = alert.window
            let response = await withTaskCancellationHandler {
                guard !Task.isCancelled else { return NSApplication.ModalResponse.cancel }
                return await alert.beginSheetModal(for: window)
            } onCancel: {
                Task { @MainActor in
                    if window.sheets.contains(sheet) { window.endSheet(sheet, returnCode: .cancel) }
                }
            }
            if response == .alertThirdButtonReturn {
                stop()
                return [:]
            }
            if response == .alertSecondButtonReturn {
                choices[scope] = alert.suppressionButton?.state == .on ? .always : .session
            }
        }
        return choices
    }
}

struct AssistantSettingsPage: View {
    @ObservedObject var model: AssistantSettingsModel
    @ObservedObject var preferences: AssistantPreferences
    let library: String
    let gate: FileGate
    var body: some View {
        Form {
            Section("模型服务") {
                SecureField("密钥", text: $model.keyInput).disabled(model.updatingKey)
                HStack {
                    Text(model.keyStatus).foregroundStyle(.secondary)
                    Spacer()
                    Button("存入钥匙串") { Task { await model.saveKey() } }.disabled(model.keyInput.isEmpty)
                    Button("删除密钥") { Task { await model.deleteKey() } }
                }.disabled(model.updatingKey)
                TextField("模型名", text: $preferences.modelName)
                Toggle("模型拒绝时自动换模型", isOn: $preferences.fallbacks)
                Text("换上的模型按它自己的价格计费。").foregroundStyle(.secondary)
            }
            Section("以后都同意") {
                if preferences.alwaysAllowed.isEmpty { Text("没有已记住的同意范围。").foregroundStyle(.secondary) }
                ForEach(preferences.alwaysAllowed.sorted(), id: \.self) { scope in
                    LabeledContent(scope.title) { Button("清除") { model.clearAlways(scope) } }
                }
            }
            Section("转写环境") {
                Text("请选择可信的转写环境，包含 venv/bin/python、models、worker 和 ffmpeg。应用不会下载任何文件。")
                    .foregroundStyle(.secondary)
                Button("选择转写环境文件夹…", action: chooseFolder)
                if !model.transcriptionStatus.isEmpty { Text(model.transcriptionStatus) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 510, height: 480)
        .task { await model.refreshKey() }
    }
    private func chooseFolder() {
        guard let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let folder = panel.url else { return }
            Task { await model.configureTranscription(folder, library: library, gate: gate) }
        }
    }
}
