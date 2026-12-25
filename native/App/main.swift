// 剪辑Agent 原生版入口。作品列表在作品库的门上读，和窗口初始化并行，窗口不等它。
import AppKit
import Kernel
import Media

LaunchProbe.shared.mark("main")
let model = AppModel(directory: AppModel.libraryDirectory(), inlineWorks: LaunchProbe.shared.inlineWorks)
model.loadList()
// 导入时的媒体探测（媒体线）：时长、宽高、编码……，.cube 解析成 LUT；原片身份由内核在素材的门上读（见 MediaImport）
let probe: MediaImport.Probe = { try await MediaProbe.info($0) }
model.probe = probe
// 打开过的素材（文件头）缓存：预览、取画面、导出共用，换作品时清掉
let catalog = SourceCatalog()
let agent = AgentService(mediaGate: model.mediaGate, catalog: catalog, probe: probe, library: model.directory)
let app = NSApplication.shared
let delegate = AppDelegate(model: model, agent: agent, catalog: catalog)
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
