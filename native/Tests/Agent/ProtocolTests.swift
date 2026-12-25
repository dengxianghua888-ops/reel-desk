// 协议往返：现行版（server/discover、每个请求带 _meta）和旧版（initialize 握手）都认；
// 错误码；执行者取自客户端自报的身份。直接对会话收发一行，不经套接字（套接字见 TransportTests）。
import Agent
import Foundation
import Kernel
import Testing

@Suite struct ProtocolTests {
    func exchange(_ session: MCPSession, _ message: JSONValue) async throws -> JSONValue? {
        try await exchangeRaw(session, message.text)
    }

    func exchangeRaw(_ session: MCPSession, _ line: String) async throws -> JSONValue? {
        let reply = await session.handle(Array(line.utf8))
        return try reply.bytes.map { try JSONValue.parse($0) }
    }

    func errorCode(_ reply: JSONValue?) -> Int64? { reply?["error"]?["code"]?.intValue }

    @Test func modernDiscoverThenList() async throws {
        let rig = try await Rig(start: false)
        let session = MCPSession(tools: rig.tools)
        let discover = try #require(try await exchange(session, modern(1, "server/discover")))
        #expect(discover["id"] == 1)
        let d = try result(discover)
        #expect(d["supportedVersions"]?.arrayValue == MCPProtocol.allVersions.map { .string($0) })
        #expect(d["resultType"] == "complete")
        #expect(d["ttlMs"]?.intValue ?? 0 > 0 && d["cacheScope"] == "private")
        #expect(d["_meta"]?[MCPProtocol.serverInfoKey]?["name"] == "editing-agent")
        #expect(d["capabilities"]?["tools"] != nil)

        let list = try result(try #require(try await exchange(session, modern(2, "tools/list"))))
        #expect(list["resultType"] == "complete")
        #expect(list["tools"]?.arrayValue?.count == CommandRegistry.standard.infos.count + 17)
        #expect(await session.protocolVersion == modernVersion)
        #expect(await session.actorName == "agent:probe 1.0")
    }

    @Test func legacyInitializeHandshake() async throws {
        let rig = try await Rig(start: false)
        let session = MCPSession(tools: rig.tools)
        let initParams: [String: JSONValue] = ["protocolVersion": "2025-06-18", "capabilities": [:],
                                               "clientInfo": ["name": "codex-mcp-client", "version": "0.174.0"]]
        let i = try result(try #require(try await exchange(session, legacy(1, "initialize", initParams))))
        #expect(i["protocolVersion"] == "2025-06-18")
        #expect(i["serverInfo"]?["name"] == "editing-agent")
        #expect(i["capabilities"]?["tools"] != nil)
        #expect(i["resultType"] == nil && i["_meta"] == nil)  // 旧版不带现行版的字段
        #expect(try await exchange(session, legacy(nil, "notifications/initialized")) == nil)

        let list = try result(try #require(try await exchange(session, legacy(2, "tools/list"))))
        #expect(list["resultType"] == nil)
        #expect(list["tools"]?.arrayValue?.count == CommandRegistry.standard.infos.count + 17)
        #expect(try result(try #require(try await exchange(session, legacy(3, "ping")))).isEmpty)
        #expect(await session.actorName == "agent:codex-mcp-client 0.174.0")

        // 不认识的版本：回我们支持的最新旧版，由客户端决定用不用。
        let other = MCPSession(tools: rig.tools)
        let o = try result(try #require(try await exchange(other, legacy(1, "initialize", ["protocolVersion": "2099-01-01"]))))
        #expect(o["protocolVersion"] == .string(MCPProtocol.legacyVersions[0]))
        #expect(await other.actorName == MCPProtocol.anonymousActor)
    }

    @Test func unsupportedModernVersionListsSupported() async throws {
        let rig = try await Rig(start: false)
        let session = MCPSession(tools: rig.tools)
        let reply = try await exchange(session, modern(7, "tools/list", version: "2099-01-01"))
        #expect(errorCode(reply) == -32022)
        #expect(reply?["id"] == 7)
        #expect(reply?["error"]?["data"]?["requested"] == "2099-01-01")
        #expect(reply?["error"]?["data"]?["supported"]?.arrayValue?.contains(.string(modernVersion)) == true)
    }

    @Test func malformedMessagesGetJSONRPCErrors() async throws {
        let rig = try await Rig(start: false)
        let session = MCPSession(tools: rig.tools)
        let parse = try await exchangeRaw(session, "{\"jsonrpc\":")
        #expect(errorCode(parse) == -32700 && parse?["id"] == .null)
        #expect(errorCode(try await exchangeRaw(session, "[1,2]")) == -32600)
        let badVersion = try await exchangeRaw(session, #"{"jsonrpc":"1.0","id":5,"method":"ping"}"#)
        #expect(errorCode(badVersion) == -32600 && badVersion?["id"] == 5)
        #expect(errorCode(try await exchange(session, modern(1, "resources/list"))) == -32601)
        #expect(errorCode(try await exchange(session, call(2, "no_such_tool"))) == -32602)
        #expect(errorCode(try await exchange(session, modern(3, "tools/call", ["arguments": [:]]))) == -32602)
        let notObject = modern(4, "tools/call", ["name": "read_project", "arguments": [1, 2]])
        #expect(errorCode(try await exchange(session, notObject)) == -32602)
        // 客户端发来的回复（我们不发请求）不回。
        #expect(try await exchangeRaw(session, #"{"jsonrpc":"2.0","id":9,"result":{}}"#) == nil)
        // 字符串 id 原样带回。
        let s = try await exchangeRaw(session, #"{"jsonrpc":"2.0","id":"abc","method":"ping"}"#)
        #expect(s?["id"] == "abc")
    }

    @Test func journalActorComesFromClientInfo() async throws {
        let rig = try await Rig(start: false)
        let modernSession = MCPSession(tools: rig.tools)
        _ = try structured(try #require(try await exchange(modernSession, call(1, "insert_clip", insertArgs("c1"), client: "codex"))))

        let legacySession = MCPSession(tools: rig.tools)
        _ = try await exchange(legacySession, legacy(1, "initialize", ["protocolVersion": "2025-11-25",
                                                                        "clientInfo": ["name": "claude-code", "version": "2.1"]]))
        let legacyCall = legacy(2, "tools/call", ["name": "insert_clip", "arguments": .object(insertArgs("c2", start: second))])
        _ = try structured(try #require(try await exchange(legacySession, legacyCall)))

        let anonymous = MCPSession(tools: rig.tools)
        let bare = legacy(1, "tools/call", ["name": "insert_clip", "arguments": .object(insertArgs("c3", start: 2 * second))])
        _ = try structured(try #require(try await exchange(anonymous, bare)))

        // 每个执行者一份草稿，按开的先后。
        let actors = await rig.endpoint.liveDrafts().map(\.actor)
        #expect(actors == ["agent:codex 1.0", "agent:claude-code 2.1", MCPProtocol.anonymousActor])
    }
}
