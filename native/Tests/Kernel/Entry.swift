// 测试程序入口：带 --crash-child 时当强杀循环的子进程，带 --bench-append 时量前台追加的耗时分布，
// 否则交给 Swift Testing 跑全部测试。
import Foundation
import Testing

@main struct KernelTestMain {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst(2))
        switch CommandLine.arguments.dropFirst().first {
        case CrashHarness.childFlag: await CrashHarness.childMain(args)
        case ReviewRoundTests.childFlag: exit(await ReviewRoundTests.selectInChild(args))
        case PortableProjectTests.childFlag: exit(await PortableProjectTests.importInChild(args))
        case CreativeStoreTests.childFlag: exit(CreativeStoreTests.addInChild(args))
        case AppendBench.flag: exit(await AppendBench.main(args))
        default: exit(await Testing.__swiftPMEntryPoint(passing: nil))
        }
    }
}
