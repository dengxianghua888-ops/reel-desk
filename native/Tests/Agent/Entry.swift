// 测试程序入口：带 --bridge 时当小桥子进程（跑的就是小桥的 `Bridge.main`），带 --bench 时跑计时，
// 否则交给 Swift Testing 跑全部测试。
import Agent
import Foundation
import Testing

@main struct AgentTestMain {
    static func main() async {
        signal(SIGPIPE, SIG_IGN)  // 往已退出的小桥写 stdin 时只报错，不杀测试进程
        let args = CommandLine.arguments
        if args.count > 1, args[1] == "--bridge" {
            exit(Bridge.main(arguments: ["editing-agent-bridge"] + args.dropFirst(2)))
        }
        if args.count > 1, args[1] == "--bench" {
            exit(await AgentBench.main(Array(args.dropFirst(2))))
        }
        let code: CInt = await Testing.__swiftPMEntryPoint(passing: nil)
        exit(code)
    }
}
