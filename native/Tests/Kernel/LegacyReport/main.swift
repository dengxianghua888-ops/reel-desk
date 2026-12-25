// 旧作品导入的损失清单，给人看（K-14a 合入前拿真样本过一遍）：按作品打出计划里的命令数和合并后的损失清单。
// 用同目录的 report.sh 跑：照导入的做法（LegacyCopy）把旧版的库复制到给的临时目录下，只读那份副本，跑完删掉。
import Foundation

let args = CommandLine.arguments
guard args.count == 3 else {
    print("用法：report <旧版数据目录> <放副本的临时目录>")
    exit(2)
}
do {
    let copy = try LegacyCopy.make(from: args[1], library: args[2])
    defer { copy.remove() }
    let store = try copy.open()
    let works = try store.works()
    print("作品 \(works.count) 个（回收站里的不算）")
    for work in works {
        print("\n## \(work.project) / \(work.name)（\(work.id)@\(work.revision)）")
        do {
            let plan = try LegacyImport.plan(work, in: store)
            var counts: [String: Int] = [:]
            for command in plan.commands { counts[type(of: command).name, default: 0] += 1 }
            print("命令：" + counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: "，")
                  + "；素材 \(plan.sources.count) 个")
            for line in plan.lossLines { print("- " + line) }
        } catch {
            print("- 读不了：\(error)")
        }
    }
} catch {
    print("打不开：\(error)")
    exit(1)
}
