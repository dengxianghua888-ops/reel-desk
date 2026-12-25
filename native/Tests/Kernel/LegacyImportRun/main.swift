// 用自己的旧作品试导入（人工测试清单）：把旧版数据目录里的作品导进给的作品库目录，按作品打出结果、补充说明和
// 损失清单。和应用里导入走同一条路：内核 `LegacyImport.run`，探测用媒体线的 `MediaProbe`。用同目录的 import.sh 跑。
import Foundation
import Kernel
import Media

let args = CommandLine.arguments
guard args.count == 3 else {
    print("用法：import <旧版数据目录> <作品库目录>")
    exit(2)
}
var failed = false
do {
    let library = try Library.open(args[2])
    let outcomes = try await LegacyImport.run(from: args[1], into: library) {
        MediaInfo(try await MediaProbe.probe(URL(fileURLWithPath: $0)))
    }
    let names = Dictionary((try library.list()).map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
    library.close()
    print("作品 \(outcomes.count) 个（回收站里的不算）")
    for o in outcomes {
        let head = "\n## \(o.work.project) / \(o.work.name)："
        switch o.result {
        case .imported(let id): print(head + "导成了「\(names[id] ?? id)」")
        case .alreadyImported(let id): print(head + "以前导过（「\(names[id] ?? id)」），这次跳过")
        case .skipped: print(head + "没导，格式认不得")
        case .failed(let why):
            print(head + "出错了，再跑一次会续上：\(why)")
            failed = true
        }
        if let note = o.note { print(note) }
        for line in o.losses { print("- " + line) }
    }
} catch {
    print("没导：\(error)")
    exit(1)
}
exit(failed ? 1 : 0)
