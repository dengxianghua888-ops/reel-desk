// 主菜单：应用、文件、编辑、窗口四组。菜单项的动作在 AppDelegate 上。
import AppKit

/// 主菜单（11 S15 的阶段一子集）。没做的菜单项不放，做了再加。
@MainActor
enum MainMenu {
    static func build(target: AppDelegate) -> NSMenu {
        let main = NSMenu()
        main.addItem(submenu(UIText.appName, [
            item(UIText.menuAbout, #selector(NSApplication.orderFrontStandardAboutPanel(_:)), ""),
            .separator(),
            item("方法库…", #selector(AppDelegate.showMethods(_:)), "", target: target),
            item("设置…", #selector(AppDelegate.showSettings(_:)), ",", target: target),
            .separator(),
            item(UIText.menuHide, #selector(NSApplication.hide(_:)), "h"),
            item(UIText.menuHideOthers, #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item(UIText.menuShowAll, #selector(NSApplication.unhideAllApplications(_:)), ""),
            .separator(),
            item(UIText.menuQuit, #selector(NSApplication.terminate(_:)), "q"),
        ]))
        main.addItem(submenu(UIText.menuFile, [
            item(UIText.newWork, #selector(AppDelegate.newWork(_:)), "n", target: target),
            item("\(UIText.importMedia)…", #selector(AppDelegate.importMedia(_:)), "i", target: target),
            submenu("导出", [item("FCPXML…", #selector(AppDelegate.exportFCPXML(_:)), "", target: target)]),
            .separator(),
            item(UIText.renameWork, #selector(AppDelegate.renameWork(_:)), "", target: target),
            item(UIText.moveToRecentlyDeleted, #selector(AppDelegate.deleteWork(_:)), "\u{8}", target: target),
            .separator(),
            item(UIText.menuCloseWork, #selector(AppDelegate.closeWork(_:)), "w", [.command, .shift], target: target),
        ]))
        main.addItem(submenu(UIText.menuEdit, [
            item(UIText.undo, #selector(EditorViewController.undo(_:)), "z"),
            item(UIText.redo, #selector(EditorViewController.redo(_:)), "z", [.command, .shift]),
            .separator(),
            item("风格卡…", #selector(AppDelegate.showStyleCards(_:)), "", target: target),
            .separator(),
            item(UIText.menuCut, #selector(NSText.cut(_:)), "x"),
            item(UIText.menuCopy, #selector(NSText.copy(_:)), "c"),
            item(UIText.menuPaste, #selector(NSText.paste(_:)), "v"),
            item(UIText.menuSelectAll, #selector(NSText.selectAll(_:)), "a"),
        ]))
        let window = submenu(UIText.menuWindow, [
            item(UIText.menuMinimize, #selector(NSWindow.performMiniaturize(_:)), "m"),
            item(UIText.menuZoom, #selector(NSWindow.performZoom(_:)), ""),
            item(UIText.menuCloseWindow, #selector(NSWindow.performClose(_:)), "w"),
            .separator(),
            item(UIText.menuMainWindow, #selector(AppDelegate.showWindow(_:)), "0", target: target),
        ])
        main.addItem(window)
        NSApp.windowsMenu = window.submenu
        return main
    }

    private static func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let m = NSMenu(title: title)
        for i in items { m.addItem(i) }
        let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        holder.submenu = m
        return holder
    }

    private static func item(_ title: String, _ action: Selector, _ key: String,
                             _ mods: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.keyEquivalentModifierMask = mods
        i.target = target
        return i
    }
}
