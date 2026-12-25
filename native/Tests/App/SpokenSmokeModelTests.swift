// 冒烟脚本模型：wait 到期回 running 就接着等，直到 done 或满 600 秒；首次响应和转完的秒数各报一行。
@testable import Agent
import Foundation
import Synchronization
import Testing

@Suite struct SpokenSmokeModelTests {
    @Test func runningIsPolledUntilDoneOrTheTotalLimit() async throws {
        let now = Mutex(100.0), lines = Mutex<[String]>([])
        let model = SpokenSmokeModel(path: "/片.mp4", methodBody: nil, report: { line in lines.withLock { $0.append(line) } },
                                     clock: { now.withLock { $0 } })
        /// 过了 `seconds` 秒，transcribe 回了 `status`；模型接着调什么。nil 是第一句话。
        func next(_ status: String?, at seconds: Double = 0) async throws -> JSONValue? {
            now.withLock { $0 = 100 + seconds }
            let result: JSONValue = ["assets": [["asset": "a", "status": .string(status ?? "")]]]
            let block = status == nil ? ContentBlock.text("剪口误")
                : ContentBlock.toolResult(id: "transcribe", content: [ContentBlock.text(result.text)], isError: false)
            let request = ModelRequest(system: "", messages: [ModelMessage(role: .user, content: [block])], tools: [])
            return try await model.send(request).content.first
        }
        let again = ContentBlock.toolUse(id: "transcribe", name: "transcribe", input: ["wait": 120])
        #expect(try await next(nil) == again)
        #expect(try await next("running", at: 120) == again)
        #expect(try await next("running", at: 590)?["input"] == ["wait": 10])
        #expect(try await next("done", at: 595)?["name"] == "read_transcript")
        #expect(lines.withLock { $0 } == ["转写首次响应 120.0 秒 running", "转写完成 595.0 秒 共调 3 次"])
        _ = try await next(nil)
        await #expect(throws: ModelError.self) { _ = try await next("running", at: 600) }
        await #expect(throws: ModelError.self) { _ = try await next("failed", at: 1) }
    }
}
