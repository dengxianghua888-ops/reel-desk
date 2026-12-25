import Agent
import CryptoKit
import Foundation
import Testing

@Suite struct CreativePackageCodecTests {
    // 测试侧拼四字段的已知规范字节，独立签名，不借产品编码器生成期望值。
    private let body = #"{"note":"格一\r\n格二 \" } [ \\","slots":[{"id":"pane"}]}"#

    private func item(_ kind: String, _ id: String) -> (json: String, hash: String) {
        signed(#""body":\#(body),"definitionVersion":1,"id":"\#(id)","kind":"\#(kind)""#)
    }

    private func signed(_ fields: String) -> (json: String, hash: String) {
        let hash = SHA256.hash(data: Data("{\(fields)}".utf8)).map { String(format: "%02x", $0) }.joined()
        return (#"{\#(fields),"contentSHA256":"\#(hash)"}"#, hash)
    }

    private func package(_ entries: [String]) -> String {
        #"{"\u0069tems":[\#(entries.joined(separator: ","))],"version":1,"format":"editing-agent/creative"}"#
    }

    private func rejects(_ bytes: Data, _ field: String, at location: SourceLocation = #_sourceLocation) {
        do {
            _ = try CreativePackageCodec.inspect(bytes)
            Issue.record("整包应拒绝 \(field)", sourceLocation: location)
        } catch {
            #expect((error as? MethodError)?.field == field, "\(error)", sourceLocation: location)
        }
    }

    @Test func manifestAndBodiesKeepWireOrderAcrossKinds() throws {
        let kinds = ["template", "assistant", "method", "style"]
        let ids = ["tile", "reader", "tile", "ink"]
        let entries = zip(kinds, ids).map(item)
        var input = Data(package(entries.map(\.json)).utf8)
        let inspection = try CreativePackageCodec.inspect(input)
        input = Data(package([]).utf8)
        #expect(try CreativePackageCodec.inspect(input).manifest.isEmpty)
        #expect(inspection.manifest.map(\.kind.rawValue) == kinds)
        #expect(inspection.manifest.map(\.id) == ids)
        #expect(inspection.manifest.map(\.definitionVersion) == [1, 1, 1, 1])
        #expect(inspection.manifest.map(\.contentSHA256) == entries.map(\.hash))
        let expectedBody: JSONValue = ["note": "格一\r\n格二 \" } [ \\", "slots": [["id": "pane"]]]
        #expect(inspection.items.map(\.body) == Array(repeating: expectedBody, count: 4))
        #expect(inspection.items.map(\.id) == ids)
    }

    @Test func aBadLastEnvelopeRejectsTheWholeBatch() {
        let first = item("template", "tile").json
        let last = item("style", "ink").json
        for (entry, field) in [
            (first, "id"), (item("other", "ink").json, "kind"),
            (last.replacingOccurrences(of: "格二", with: "格三"), "contentSHA256"),
            (last.replacingOccurrences(of: #""definitionVersion":1"#, with: #""definitionVersion":2"#), "definitionVersion"),
            ("{\"extra\":0," + last.dropFirst(), "extra"),
            (last.replacingOccurrences(of: #""slots":"#, with: #""slots":[],"slots":"#), "slots")
        ] {
            rejects(Data(package([first, entry]).utf8), field)
        }
    }

    @Test func strictRootAndText() {
        let empty = package([])
        for (from, to, field) in [
            ("creative", "method", "format"), ("1", "2", "version"), ("1", "true", "version"),
            ("[]", "{}", "items"), ("[]", "[[] ,]", "JSON"),
            ("[]", String(repeating: "[", count: 33) + String(repeating: "]", count: 33), "JSON"),
            ("{", "{\"extra\":1,", "extra"), ("{", "{\"items\":[],", "items")
        ] {
            rejects(Data(empty.replacingOccurrences(of: from, with: to).utf8), field)
        }
        rejects(Data(empty.dropLast().utf8), "JSON")
        rejects(Data(empty.utf8) + Data([0]), "UTF-8")
        rejects(Data([0xff]), "UTF-8")
    }

    @Test func countAndOriginalByteLimitsAreInclusive() throws {
        let entries = (0..<65).map { item("method", "id-\($0)").json }
        #expect(try CreativePackageCodec.inspect(Data(package(Array(entries.prefix(64))).utf8)).items.count == 64)
        rejects(Data(package(entries).utf8), "items")

        let one = entries[0]
        let spaces = String(repeating: " ", count: 262144 - one.utf8.count)
        let padded = "{" + spaces + one.dropFirst()
        #expect(try CreativePackageCodec.inspect(Data(package([padded]).utf8)).manifest.count == 1)
        rejects(Data(package([entries[1], "{ " + padded.dropFirst()]).utf8), "item.size")

        var total = Data(package([]).utf8)
        total.append(Data(repeating: 32, count: 4194304 - total.count))
        #expect(try CreativePackageCodec.inspect(total).items.isEmpty)
        total.append(32)
        rejects(total, "size")
    }

    @Test func canonicalItemMustAlsoFit() {
        let string = "\"" + String(repeating: #"\u0008"#, count: 128) + "\""
        let array = Array(repeating: string, count: 350).joined(separator: ",")
        let fields = #""body":{"notes":[\#(array)]},"definitionVersion":1,"id":"ink","kind":"style""#
        let canonical = signed(fields).json
        let wire = canonical.replacingOccurrences(of: #"\u0008"#, with: #"\b"#)
        #expect(wire.utf8.count < 262144 && canonical.utf8.count > 262144)
        rejects(Data(package([wire]).utf8), "item.size")
    }
}
