// 界面文字表和格式化。组件里不写死文字（11 组件规范 1.4），用语按 10 交互规范第 10 节：
// 作品不叫工程，素材不叫资产，「已保存」不说落盘；中文和数字、英文之间加空格。
import Foundation

enum UIText {
    static let appName = "剪辑Agent"
    static let untitledWork = "未命名作品"

    // 首页
    static let newWork = "新建作品"
    static let noWorks = "还没有作品"
    static let loadingLibrary = "正在读取作品库…"
    static let retry = "重试"
    static let openWork = "打开"
    static let renameWork = "改名…"
    static let moveToRecentlyDeleted = "移到最近删除"
    static func movedToRecentlyDeleted(_ name: String) -> String {
        "已把「\(name)」移到最近删除。作品文件没有删，点撤销就能放回来。"
    }

    // 改名对话框
    static let renameTitle = "给作品改名"
    static let rename = "改名"

    // 新建作品对话框
    static let newWorkTitle = "新建作品"
    static let newWorkMessage = "给作品起个名字，之后也能改。"
    static let create = "新建"
    static let cancel = "取消"

    // 编辑器
    static let back = "返回作品列表"
    static let saved = "已保存"
    static let saving = "正在保存…"
    static let saveFailed = "保存失败"
    static let notSavedMark = "这一步没存进去" // 保存失败的横幅都带这句，别的话不带：SaveStatus.explains 靠它认
    static let diskFull = "磁盘满了，\(notSavedMark)。之前的都在。清出空间后再做一次。"
    static let notSavedReopen = "\(notSavedMark)。之前存好的没有受影响。请重新打开作品，再做一次。"
    static func notSaved(_ reason: String) -> String { "\(notSavedMark)：\(reason)。之前存好的没有受影响。检查磁盘后再做一次。" }
    static let undo = "撤销"
    static let redo = "重做"
    static let record = "记录"
    static let export = "导出"
    static let nextTicket = "下一单做"
    static let media = "素材"
    static let importMedia = "导入素材"
    static let noMedia = "还没有素材"
    static let previewPlaceholder = "预览"
    static let timelinePlaceholder = "时间线"
    static let placeholderNote = "（下一单做）"
    static let mediaMissing = "找不到原文件"
    static let mediaChanged = "原文件改过了"
    static let mediaMoved = "原文件换了位置"
    static let mediaChecking = "正在核对…"
    static let importUnavailable = "导入素材（下一单做：接上媒体探测）"
    static func importSkipped(_ n: Int) -> String { "\(n) 个文件已经导入过，没有重复导入。" }

    // 素材种类
    static let kindVideo = "视频"
    static let kindAudio = "音频"
    static let kindImage = "图片"
    static let kindOther = "文件"

    // 等待访问磁盘（系统授权提示没人答复时）
    static let waitingDiskLibrary = "正在等待读取作品库所在的磁盘。你的作品没有受影响。如果系统弹出了访问提示，点「允许」就会继续。"
    static let waitingDiskMedia = "正在等待读取素材所在的磁盘。你的作品没有受影响。如果系统弹出了访问提示，点「允许」就会继续；也可以先剪别的。"
    static let openPrivacySettings = "打开隐私设置"
    static let close = "关闭"

    // 出错：发生了什么、内容有没有受影响、下一步
    static func libraryFailed(_ reason: String) -> String {
        "作品库读不出来：\(reason)。你的作品文件没有被改动。检查磁盘后点重试。"
    }
    static func createFailed(_ reason: String) -> String {
        "新建作品失败：\(reason)。其他作品没有受影响。检查磁盘空间后再试一次。"
    }
    static func importFailed(_ failures: [MediaImport.Failure]) -> String {
        let list = failures.prefix(3).map { "「\($0.name)」：\($0.reason)" }.joined(separator: "；")
        let more = failures.count > 3 ? "等 \(failures.count) 个" : ""
        return "有文件没导入：\(list)\(more)。其余的已导入，原文件没有被改动。"
    }
    static func openFailed(_ reason: String) -> String {
        "作品打不开：\(reason)。作品文件没有被改动。检查磁盘后再试一次。"
    }
    static func renameFailed(_ reason: String) -> String { "改名失败：\(reason)。作品没有受影响。" }
    static func deleteFailed(_ reason: String) -> String { "没能移到最近删除：\(reason)。作品没有受影响。" }

    // Agent 接入
    static let agentNoWork = "先在剪辑 Agent 里打开一个作品，再让 Agent 剪。"
    static let exportFolder = "剪辑Agent"

    // 导出（S5）
    static let exportActivity = "导出"
    static let exportCancel = "取消导出"
    static let exportBusy = "正在导出另一份，等它导完再导"
    static let exportCancelled = "导出已取消，没有留下导了一半的文件。"
    static let revealInFinder = "在访达中显示"
    static func exportRunning(_ fraction: Double) -> String { "导出中 \(Int((min(max(fraction, 0), 1) * 100).rounded(.down)))%" }
    static func exportDone(_ name: String) -> String { "导出好了：\(name)" }
    static func exportFailed(_ reason: String) -> String { "没导出：\(reason)。作品没有受影响。" }
    /// 成片默认的文件名：作品名加时间（斜杠、冒号换成横线），`.mp4`。界面和 Agent 的默认位置都用它。
    static func exportFileName(_ work: String, at now: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let safe = work.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return "\(safe)-\(f.string(from: now)).mp4"
    }
    static func agentUnavailable(_ reason: String) -> String {
        "外接 Agent 暂时连不上：\(reason)。剪辑不受影响；重开应用再试。"
    }

    // 时间线（10 第 4.6 节；按钮悬停显示名称和快捷键）
    static let toolSelect = "选择（A）"
    static let toolRazor = "剃刀（B）"
    static let split = "在播放头处分割（S）"
    static let delete = "删除（⌫）"
    static let rippleDelete = "波纹删除（⇧⌫）"
    static let addText = "在播放头处加文字"
    static let appendToTimeline = "加到时间线末尾（双击）"
    static let overlayAtPlayhead = "叠在画面上（播放头处）"
    static let rippleToggle = "波纹：裁切时后面的片段跟着移"
    static let snapToggle = "吸附：拖动时贴到剪点和播放头（按住 ⌘ 临时关闭）"
    static let zoom = "缩放"
    static let fitWindow = "适合窗口（⇧Z）"
    static let newTitleText = "标题"
    static let trackVideo = "视频"
    static let trackText = "文字"
    /// 撤销、重做按钮的提示：「撤销：分割片段 ⌘Z」；动作名取内核命令清单里的（Engine.undoTop）。
    static func undoHint(_ action: String?) -> String { action.map { "撤销：\($0) ⌘Z" } ?? "撤销 ⌘Z" }
    static func redoHint(_ action: String?) -> String { action.map { "重做：\($0) ⌘⇧Z" } ?? "重做 ⌘⇧Z" }
    static func editFailed(_ reason: String) -> String { "这一步没做成：\(reason)。作品没有受影响。" }
    static func editDropped(_ reason: String) -> String { "这一步没做：\(reason)。作品没有受影响。" }
    static let clipGone = "要改的片段已经不在了（前面的一步或 Agent 改过时间线）"
    static let trackGone = "要放到的轨道已经不在了"
    static let splitOutside = "分割点已经不在片段里了"
    static let assetGone = "这个素材已经不在作品里了"
    static let workClosed = "作品已经关了"
    static func undoFailed(_ reason: String) -> String { "撤销没做成：\(reason)。作品没有受影响。" }

    // 审阅条（11 A7）：时间线工具条下面，有待审的建议时出现
    static let reviewUntitled = "Agent 的建议"
    static func reviewFrom(_ author: String, steps: Int) -> String { "来自 \(author) · \(steps) 步" }
    static func reviewQueued(_ n: Int) -> String { "还有 \(n) 份排着" }
    static let reviewChanges = "改了什么"
    static let reviewAdopt = "采用"
    static let reviewDiscard = "丢掉"
    static let reviewAdoptTip = "整份并进作品，算一步，可以撤销"
    static let reviewDiscardTip = "不要这份建议，作品不变"
    static func reviewStale(_ n: Int) -> String { "有 \(n) 处已被你改过，采用不了，只能丢掉" }
    static func reviewAdopted(_ title: String) -> String { "已采用「\(title)」，⌘Z 撤销" }
    static func reviewFailed(_ reason: String) -> String { "建议没处理成：\(reason)。作品没有受影响。" }
    // 组队出的几版：采用一版，同一轮其余的一并丢掉
    static func reviewVersion(_ index: Int, of total: Int) -> String { "第 \(index) 版，共 \(total) 版" }
    static let reviewAdoptVersion = "采用这一版"
    static let reviewAdoptVersionTip = "整份并进作品，算一步，可以撤销；同一轮其余的版本一并丢掉（撤销采用不会找回它们）"
    static func reviewAdoptedVersion(_ title: String) -> String { "已采用「\(title)」，同一轮其余的版本已丢掉。⌘Z 撤销采用" }
    static func reviewVersionsLeft(_ n: Int) -> String { "已采用这一版，但同一轮还有 \(n) 版没丢掉，可以在审阅条上丢掉" }
    static let reviewNoPlace = "—"
    static let reviewListing = "正在整理改了什么…"

    // MARK: 导入旧作品
    static let legacyRunning = "旧版剪辑Agent还开着。先退出旧版，再导入旧作品。"
    static let legacyImport = "导入旧作品…"
    static let legacyImportTip = "把旧版里的作品导成新作品；旧版的东西一个不动"
    static let legacyTitle = "导入旧作品"
    static let legacyImporting = "正在导入旧作品…"
    static let legacyCopying = "正在复制旧版的库…"
    static func legacyProgress(_ i: Int, of n: Int, _ title: String) -> String { "正在导入第 \(i) 个，共 \(n) 个：\(title)" }
    static let legacyStop = "停下"
    static let legacyDone = "完成"
    static let legacyStopped = "已停下。导完的留着，没导的下次接着导。"
    static func legacyFailed(_ reason: String) -> String { "旧作品没导成：\(reason)。旧版的东西没动。" }
    static func legacyImported(_ name: String?) -> String { name.map { "导成了「\($0)」" } ?? "导成了一个新作品" }
    static func legacyAlready(_ name: String?) -> String { name.map { "以前导过，在「\($0)」" } ?? "以前导过" }
    static let legacySkipped = "没导：格式认不得"
    static func legacyWorkFailed(_ reason: String) -> String { "没导成，下次接着导：\(reason)" }
    static let legacyCounts = ["导成", "以前导过", "没导", "没导成"]
    static let legacyNothing = "旧版里没有作品"
    static let legacyUnavailable = "现在导不了：媒体探测没接上，或者已经在导"

    // 属性栏（10 第 4.7 节：选中什么显示什么）
    static let properties = "属性"
    static let propWork = "作品"
    static let propDuration = "时长"
    static let propClips = "片段"
    static let propMedia = "素材"
    static let propIn = "入点"
    static let propOut = "出点"
    static let propStart = "位置"
    static let propText = "文字"
    static let propNothing = "点选时间线上的片段，这里显示它的入点、出点和时长。"
    static func clipCount(_ n: Int) -> String { "\(n) 个" }
    static let effectPicture = "画面"
    static let effectSound = "声音"
    static let propX = "X"
    static let propY = "Y"
    static let propScale = "缩放"
    static let propRotation = "旋转"
    static let propOpacity = "不透明度"
    static let propVolume = "音量"
    static let tipX = "画面中心离左边多远，按画宽的百分比；50% 是正中，可以出画"
    static let tipY = "画面中心离上边多远，按画高的百分比；50% 是正中，可以出画"
    static let tipScale = "100% 是素材等比放进画面；文字是字号的倍数"
    static let tipRotation = "绕画面中心转，顺时针为正"
    static let tipOpacity = "0% 全透明，100% 不透明"
    static let tipVolume = "100% 是原来的音量，最大 400%"
    static let keyedHere = "这一项有关键帧：改的是播放头这一刻的关键帧"
    static let keyedOutside = "这一项有关键帧：把播放头移到片段上再改"
    static let noChange = "值和现在一样"
    static let keyframes = "关键帧"
    static let keyGone = "这个关键帧已经不在了"
    static let keyAdd = "在播放头这一帧打关键帧"
    static let keyRemove = "删掉这一帧的关键帧（右键选过渡方式）"
    static let keyOutside = "把播放头移到片段上才能打关键帧"
    static let keyPrev = "上一个关键帧"
    static let keyNext = "下一个关键帧"
    static let curveLinear = "匀速"
    static let curveHold = "停住，到下一个再跳"
    static let curveEase = "缓入缓出"
    static let effectMask = "蒙版"
    static let effectBlur = "模糊"
    static let shapeNone = "无"
    static let shapeKind = "形状"
    static let shapeWhole = "整个画面"
    static let shapeRect = "矩形"
    static let shapeEllipse = "椭圆"
    static let shapePosition = "位置"
    static let shapeSize = "大小"
    static let shapeFeather = "羽化"
    static let blurAmount = "强度"
    static let blurRegion = "范围"
    static let maskInverted = "反转（留下形状外面）"
    static let blurInverted = "反转（模糊形状外面）"
    static let tipMask = "只留下形状里面的画面；位置、大小按片段画面的百分比，跟着画面一起动"
    static let tipBlur = "0 是不模糊，越大越糊；范围选一块就只模糊那一块（打码）"
    static let blurGone = "模糊已经去掉了"

    // 预览
    static let previewEmpty = "时间线上还没有片段"
    static func previewFailed(_ reason: String) -> String { "预览出不来：\(reason)。工程没有受影响。" }

    // 菜单
    static let menuAbout = "关于剪辑Agent"
    static let menuHide = "隐藏剪辑Agent"
    static let menuHideOthers = "隐藏其他"
    static let menuShowAll = "全部显示"
    static let menuQuit = "退出剪辑Agent"
    static let menuFile = "文件"
    static let menuCloseWork = "关闭作品"
    static let menuEdit = "编辑"
    static let menuCut = "剪切"
    static let menuCopy = "拷贝"
    static let menuPaste = "粘贴"
    static let menuSelectAll = "全选"
    static let menuWindow = "窗口"
    static let menuMinimize = "最小化"
    static let menuZoom = "缩放"
    static let menuCloseWindow = "关闭窗口"
    static let menuMainWindow = "作品窗口"
}

enum UIFormat {
    /// 文件名中间省略，保留开头和扩展名（11 E14）：「第12期-补拍…最终版.mov」。`limit` 按字符数。
    static func middleTruncate(_ name: String, limit: Int) -> String {
        guard name.count > limit, limit >= 5 else { return name }
        let ext = (name as NSString).pathExtension
        let tailKeep = ext.isEmpty ? (limit - 1) / 2 : min(ext.count + 1 + (limit - 1) / 4, limit / 2)
        let headKeep = limit - 1 - tailKeep
        return String(name.prefix(headKeep)) + "…" + String(name.suffix(tailKeep))
    }

    /// 修改时间：今天「今天 14:32」，昨天「昨天 09:05」，今年「12月3日」，更早「2025年12月3日」。
    static func modified(_ t: Double, now: Date = Date(), calendar: Calendar = .current) -> String {
        let d = Date(timeIntervalSince1970: t)
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: d)
        let hm = String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
        if calendar.isDate(d, inSameDayAs: now) { return "今天 \(hm)" }
        if let y = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(d, inSameDayAs: y) {
            return "昨天 \(hm)"
        }
        let md = "\(c.month ?? 0)月\(c.day ?? 0)日"
        return c.year == calendar.component(.year, from: now) ? md : "\(c.year ?? 0)年\(md)"
    }

    /// 文件大小：「820 KB」「1.8 GB」。按 1000 进位，和访达一致。
    static func bytes(_ n: Int64) -> String {
        let units = ["字节", "KB", "MB", "GB", "TB"]
        var v = Double(n)
        var i = 0
        while v >= 1000, i < units.count - 1 { v /= 1000; i += 1 }
        if i == 0 { return "\(n) 字节" }
        return v >= 100 ? String(format: "%.0f %@", v, units[i]) : String(format: "%.1f %@", v, units[i])
    }

    /// 时长：「0:08」「12:05」「1:02:03」，不足一秒的部分舍去。
    static func duration(_ seconds: Double) -> String {
        let t = max(0, Int(seconds))
        let (h, m, s) = (t / 3600, t / 60 % 60, t % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// 作品行的第二行：「最近打开：今天 14:32」。
    static func workSubtitle(_ w: WorkRow, now: Date = Date()) -> String {
        "最近打开：\(modified(Double(w.openedAt) / 1000, now: now))"
    }
}
