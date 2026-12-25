import Agent
import AppKit
import Kernel

extension TestHooks {
    func driveThreeVersions(_ editor: EditorViewController, window: NSWindow, media: String) async {
        func find<T: NSView>(_ root: NSView?, _ match: (T) -> Bool) -> T? {
            guard let root, !root.isHidden else { return nil }
            if let view = root as? T, match(view) { return view }
            return root.subviews.compactMap { find($0, match) }.first
        }

        func click(_ title: String, in view: NSView?) -> Bool {
            guard let button = find(view, { (button: NSButton) in button.title == title && button.isEnabled }) else { return false }
            button.performClick(nil)
            return true
        }

        func duration() async -> Ticks { await editor.engine.document().tracks.map(\.end).max() ?? 0 }

        let pane = editor.comparisonPane
        let second = TimeBase.perSecond
        switch (media, comparisonStage) {
        case ("reopen", _):
            guard await duration() == 3 * second else { return report("三版失败 重开后主线不是第二版") }
            editor.undo(nil)
            await editor.settled()
            guard await duration() == 4 * second else { return report("三版失败 一次撤销没有恢复") }
        case (_, 0):
            editor.importSelected([URL(fileURLWithPath: media)])
            guard await wait(30, { find(editor.mediaPanel, { (table: NSTableView) in table.numberOfRows > 0 }) != nil })
            else { return report("三版失败 导入") }
            editor.mediaPanel.appendItem(at: 0)
            await editor.settled()
            guard await duration() == 4 * second, click("助手", in: editor.view), click("出三版", in: editor.view)
            else { return report("三版失败 缺素材或入口") }
            editor.assistantPane.model.prompt = "给这段素材三个不同的剪法"
            editor.sendAssistantPrompt()
            guard await wait(15, { window.attachedSheet != nil }), click("同意", in: window.attachedSheet?.contentView)
            else { return report("三版失败 未收到结构授权") }
            _ = await wait(30, {
                editor.comparisons.columns.compactMap(\.image).count == 3 ||
                    editor.comparisons.columns.contains { $0.frameError != nil }
            })
            let columns = editor.comparisons.columns, durations = columns.compactMap { $0.summary?.duration }
            guard columns.compactMap(\.image).count == 3, durations == [7 * second / 2, 3 * second, 5 * second / 2]
            else { return report("三版失败 缩略图 \(columns.compactMap(\.image).count) 时长 \(durations) 错误 \(columns.compactMap(\.frameError))") }
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        case (_, 1):
            let count = previewsShown
            guard click("精简节奏", in: pane), editor.comparisons.selected == 1,
                  await wait(15, { previewsShown > count }), click("播放 / 暂停", in: pane),
                  await wait(10, { editor.timeline.canvas.playhead > 0 }), click("播放 / 暂停", in: pane),
                  click("看原版", in: pane), await wait(15, { previewsShown > count + 1 })
            else { return report("三版失败 无法切换第二版与原版预览") }
        default:
            guard click("采用所选版", in: pane) else { return report("三版失败 无法采用") }
            await editor.settled()
            guard await duration() == 3 * second else { return report("三版失败 采用后主线不是第二版") }
        }
        comparisonStage += 1
        report("三版步骤完成 \(comparisonStage)")
    }
}

struct ThreeVersionsSmokeModel: ModelClient {
    func send(_ request: ModelRequest) async throws -> ModelResponse {
        guard let index = Team.intents.firstIndex(where: { request.system.contains($0) }) else {
            throw ModelError.badResponse("没有版本意图")
        }
        if request.messages.count > 1 {
            guard request.messages.last?.content.allSatisfy({ $0["is_error"] == false }) == true else {
                throw ModelError.badResponse("缩短失败")
            }
            return ModelResponse(content: [ContentBlock.text("剪好了")], stopReason: "end_turn")
        }
        let by = Ticks(index + 1) * TimeBase.perSecond / 2
        let tool = ContentBlock.toolUse(id: "trim", name: "trim_clip",
                                        input: ["clip": "c1", "edge": index == 0 ? "out" : "in",
                                                "by": .int(index == 0 ? -by : by), "ripple": false])
        let align = ContentBlock.toolUse(id: "align", name: "move_clip", input: ["clip": "c1", "start": 0])
        return ModelResponse(content: index == 0 ? [tool] : [tool, align], stopReason: "tool_use")
    }
}
