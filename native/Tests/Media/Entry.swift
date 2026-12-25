// 测试程序入口：带 --bench 时跑长片计时（Support/bench.sh 调用），否则交给 Swift Testing 跑全部测试。
import Foundation
import Testing

/// 所有媒体测试挂在这一个套件下、一个接一个跑：读片、解码、编码同时跑会互相抢硬件解码器，
/// 预览首帧 1 秒这类计时就不作数了。
@Suite(.serialized) enum MediaTests {}

@main struct MediaTestMain {
    static func main() async {
        let args = CommandLine.arguments
        if args.count > 1, args[1] == "--bench" {
            exit(await MediaBench.run(Array(args.dropFirst(2))))
        }
        if args.count == 3, args[1] == "--transcode-cut-fixture" {
            do {
                try await MediaTests.ExportTests().exportCutFixture(in: URL(fileURLWithPath: args[2]))
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("\(error)\n".utf8))
                exit(1)
            }
        }
        let code: CInt = await Testing.__swiftPMEntryPoint(passing: nil)
        exit(code)
    }
}
