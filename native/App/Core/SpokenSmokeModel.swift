import Agent
import Foundation

/// 安装包口播冒烟的脚本模型（只由 TestHooks 接上）：每步看真实工具回执，等用户采用以后才导出，没有网络传输。
/// transcribe 的 wait 到期回 running 是正常中间态：接着等到 done，从第一次调用算起最多 `limit` 秒。
actor SpokenSmokeModel: ModelClient {
    static let limit = 600.0
    private let path: String
    private let methodBody: String?
    private let report: @Sendable (String) -> Void
    /// 过了多少秒（测试换成自己的钟）。
    private let clock: @Sendable () -> Double
    private var started = 0.0
    private var polls = 0

    init(path: String, methodBody: String?, report: @escaping @Sendable (String) -> Void,
         clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.path = path
        self.methodBody = methodBody
        self.report = report
        self.clock = clock
    }

    func send(_ request: ModelRequest) async throws -> ModelResponse {
        if let methodBody {
            guard request.system.hasSuffix(methodBody),
                  Set(request.tools.map(\.name)) == ["transcribe", "read_transcript", "delete_words", "propose"] else {
                throw ModelError.badResponse("冒烟没有收到所选方法的正文和工具")
            }
        }
        func call(_ name: String, _ input: JSONValue = [:]) -> ModelResponse {
            ModelResponse(content: [ContentBlock.toolUse(id: name, name: name, input: input)], stopReason: "tool_use")
        }
        guard let block = request.messages.last?.content.last, let previous = block["tool_use_id"]?.stringValue else {
            (started, polls) = (clock(), 0)
            return call("transcribe", ["wait": 120])
        }
        guard block["is_error"] == false, let text = block["content"]?.arrayValue?.first?["text"]?.stringValue,
              let result = try? JSONValue.parse(Data(text.utf8)) else {
            throw ModelError.badResponse("冒烟工具 \(previous) 没有返回成功的 JSON")
        }
        switch previous {
        case "transcribe":
            let status = result["assets"]?.arrayValue?.first?["status"]?.stringValue ?? "", seconds = clock() - started
            polls += 1
            if polls == 1 { report("转写首次响应 \(seconds) 秒 \(status)") }
            if status == "done" {
                report("转写完成 \(seconds) 秒 共调 \(polls) 次")
                return call("read_transcript")
            }
            let left = Int64(Self.limit - seconds)
            if ["queued", "running"].contains(status), left > 0 { return call("transcribe", ["wait": .int(min(120, left))]) }
        case "read_transcript":
            let words = (result["clips"]?.arrayValue?.first?["sentences"]?.arrayValue ?? [])
                .flatMap { $0["words"]?.arrayValue ?? [] }.compactMap(\.arrayValue)
            guard let filler = words.firstIndex(where: { $0.count == 6 && $0[1].stringValue?.contains("嗯") == true }),
                  let start = words.indices.prefix(filler + 1).last(where: { words[$0].last == true }),
                  let end = words.indices.dropFirst(filler + 1).first(where: { words[$0].last == true }),
                  let basis = result["basis"], words[start..<end].allSatisfy({ $0.first?.stringValue != nil }) else {
                throw ModelError.badResponse("文字稿找不到带「嗯」且两端可下刀的词段")
            }
            return call("delete_words", ["refs": .array(words[start..<end].map { $0[0] }), "basis": basis])
        case "delete_words":
            if let title = result["title"] { return call("propose", ["title": title]) }
        case "propose" where result["status"] == "pending":
            if methodBody != nil {
                return ModelResponse(content: [ContentBlock.text("方法建议已提交")], stopReason: "end_turn")
            }
            return call("await_review", ["max_wait_seconds": 300])
        case "await_review" where result["status"] == "adopted":
            return call("export_video", ["path": .string(path)])
        case "export_video" where result["path"] == .string(path):
            return ModelResponse(content: [ContentBlock.text("口播已导出")], stopReason: "end_turn")
        default: break
        }
        throw ModelError.badResponse("冒烟工具 \(previous) 返回状态不符：\(result.text)")
    }
}
