import AppKit
import Kernel

extension TestHooks {
    func driveFCPXML(_ editor: EditorViewController, window: NSWindow, media: URL) async {
        if lossShown(in: window), let close = controls(NSButton.self, window.attachedSheet?.contentView)
            .first(where: { $0.title == UIText.close }) {
            close.performClick(nil)
            guard await wait(10, { window.attachedSheet == nil }) else { return report("FCPXML 冒烟失败 清单未关闭") }
            return report("FCPXML 清单已关闭")
        }
        let engine = editor.engine, second = TimeBase.perSecond
        editor.importSelected([media])
        guard await wait(30, { editor.writes == 0 }), let asset = await engine.document().assets.values.first else {
            return report("FCPXML 冒烟失败 导入素材")
        }
        do {
            for (index, start) in [0, 2 * second].enumerated() {
                let clip = Clip(id: "smoke-\(index)", asset: asset.id, sourceIn: 0, sourceOut: second, start: start)
                _ = try await engine.perform(InsertClip(track: "video", clip: clip), actor: "user")
            }
            _ = try await engine.perform(AddText(track: "titles", id: "title", start: 0, end: second,
                                                  title: Title(text: "冒烟标题", size: 60)), actor: "user")
        } catch { return report("FCPXML 冒烟失败 \(error)") }
        guard let menu = NSApp.mainMenu?.item(withTitle: UIText.menuFile)?.submenu?.item(withTitle: "导出")?.submenu,
              let entry = menu.item(withTitle: "FCPXML…") else { return report("FCPXML 冒烟失败 缺菜单") }
        menu.performActionForItem(at: menu.index(of: entry))
        guard await wait(20, { lossShown(in: window) }), let content = window.contentView else {
            return report("FCPXML 冒烟失败 损失清单缺标题")
        }
        // WindowServer 把清单叠在主窗口里。等它出画，再截宿主窗口。
        afterNextPresent(content) { self.report("FCPXML 标题损失已显示 窗口 \(window.windowNumber)") }
    }

    private func lossShown(in window: NSWindow) -> Bool {
        controls(NSTextView.self, window.attachedSheet?.contentView)
            .contains { $0.string.contains("不转换标题文字、字号与排版") }
    }
}
