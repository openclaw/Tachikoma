import Foundation
import Testing
@testable import Tachikoma
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct AnthropicStreamEventTests {
    @Test(arguments: [false, true])
    func `inline tool arguments are preserved unless streamed arguments arrive`(hasDeltas: Bool) throws {
        var events: [[String: Any]] = [
            [
                "type": "content_block_start", "index": 0,
                "content_block": ["type": "tool_use", "id": "inline", "name": "lookup", "input": ["city": "Paris"]],
            ],
        ]
        if hasDeltas {
            events.append([
                "type": "content_block_delta",
                "index": 0,
                "delta": ["type": "input_json_delta", "partial_json": "{\"city\":\"London\"}"],
            ])
        }
        events += [
            ["type": "content_block_stop", "index": 0],
            ["type": "message_delta", "delta": ["stop_reason": "tool_use"]],
            ["type": "message_stop"],
        ]
        let result = try Self.decodeEvents(events)
        #expect(!result.failed)
        let call = try #require(result.deltas.compactMap(\.toolCall).first)
        #expect(call.arguments["city"]?.stringValue == (hasDeltas ? "London" : "Paris"))
    }

    @Test(arguments: ["missing", "null", "array"])
    func `invalid inline arguments fail the entire tool batch`(mode: String) throws {
        var block: [String: Any] = ["type": "tool_use", "id": "invalid", "name": "lookup"]
        if mode == "null" {
            block["input"] = NSNull()
        }
        if mode == "array" {
            block["input"] = ["invalid"]
        }
        let result = try Self.decodeEvents([
            Self.toolStart(index: 0), ["type": "content_block_stop", "index": 0],
            ["type": "content_block_start", "index": 1, "content_block": block],
            ["type": "content_block_stop", "index": 1],
            ["type": "message_delta", "delta": ["stop_reason": "tool_use"]], ["type": "message_stop"],
        ])
        #expect(result.failed)
        #expect(result.deltas.compactMap(\.toolCall).isEmpty)
    }

    @Test(arguments: [false, true])
    func `missing block payload invalidates a sibling tool batch`(isNull: Bool) throws {
        var malformed: [String: Any] = ["type": "content_block_start", "index": 1]
        if isNull {
            malformed["content_block"] = NSNull()
        }
        let result = try Self.decodeEvents([
            Self.toolStart(index: 0), ["type": "content_block_stop", "index": 0],
            malformed, ["type": "content_block_stop", "index": 1],
            ["type": "message_delta", "delta": ["stop_reason": "tool_use"]], ["type": "message_stop"],
        ])
        #expect(result.failed)
        #expect(result.deltas.compactMap(\.toolCall).isEmpty)
    }

    @Test
    func `nonargument deltas cannot complete a client tool call`() throws {
        let result = try Self.decodeEvents([
            Self.toolStart(index: 0),
            ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "unexpected"]],
            ["type": "content_block_stop", "index": 0],
            ["type": "message_delta", "delta": ["stop_reason": "tool_use"]],
            ["type": "message_stop"],
        ])
        #expect(result.failed)
        #expect(result.deltas.compactMap(\.toolCall).isEmpty)
    }

    @Test(arguments: [false, true])
    func `missing or null delta objects fail an active tool batch`(isNull: Bool) throws {
        var event: [String: Any] = ["type": "content_block_delta", "index": 0]
        if isNull {
            event["delta"] = NSNull()
        }
        let result = try Self.decodeEvents([
            Self.toolStart(index: 0), event,
            ["type": "content_block_stop", "index": 0],
            ["type": "message_delta", "delta": ["stop_reason": "tool_use"]],
            ["type": "message_stop"],
        ])
        #expect(result.failed)
        #expect(result.deltas.compactMap(\.toolCall).isEmpty)
    }

    @Test(arguments: [false, true])
    func `missing or null tool argument deltas fail the batch`(isNull: Bool) throws {
        var delta: [String: Any] = ["type": "input_json_delta"]
        if isNull {
            delta["partial_json"] = NSNull()
        }
        let result = try Self.decodeEvents([
            Self.toolStart(index: 0),
            ["type": "content_block_delta", "index": 0, "delta": delta],
            ["type": "content_block_stop", "index": 0],
            ["type": "message_delta", "delta": ["stop_reason": "tool_use"]],
            ["type": "message_stop"],
        ])
        #expect(result.failed)
        #expect(result.deltas.compactMap(\.toolCall).isEmpty)
    }

    @Test(arguments: ["server_tool_use", "mcp_tool_use"], [false, true])
    func `server tool argument deltas are not client tool calls`(blockType: String, hasClientTool: Bool) throws {
        var events: [[String: Any]] = [
            [
                "type": "content_block_start",
                "index": 0,
                "content_block": ["type": blockType, "id": "srv-1", "name": "web_search"],
            ],
            [
                "type": "content_block_delta",
                "index": 0,
                "delta": ["type": "input_json_delta", "partial_json": "{\"query\":\"weather\"}"],
            ],
            ["type": "content_block_stop", "index": 0],
            ["type": "content_block_start", "index": 1, "content_block": ["type": "text"]],
            ["type": "content_block_delta", "index": 1, "delta": ["type": "text_delta", "text": "answer"]],
            ["type": "content_block_stop", "index": 1],
        ]
        if hasClientTool {
            events += [
                Self.toolStart(index: 2),
                [
                    "type": "content_block_delta",
                    "index": 2,
                    "delta": ["type": "input_json_delta", "partial_json": "{}"],
                ],
                ["type": "content_block_stop", "index": 2],
            ]
        }
        events += [
            ["type": "message_delta", "delta": ["stop_reason": hasClientTool ? "tool_use" : "end_turn"]],
            ["type": "message_stop"],
        ]
        let result = try Self.decodeEvents(events)
        #expect(result.failed == hasClientTool)
        #expect(result.deltas.compactMap(\.toolCall).isEmpty)
        if !hasClientTool {
            #expect(result.deltas.last?.finishReason == .stop)
        }
        #expect(result.deltas.contains { $0.content == "answer" })
    }

    @Test(arguments: ["max_tokens", "tool_use"], [false, true])
    func `truncated tool arguments retain an explicit length status`(reason: String, closesBlock: Bool) throws {
        var events: [[String: Any]] = [
            Self.toolStart(index: 0),
            [
                "type": "content_block_delta",
                "index": 0,
                "delta": ["type": "input_json_delta", "partial_json": "{\"city\":"],
            ],
        ]
        if closesBlock {
            events.append(["type": "content_block_stop", "index": 0])
        }
        events.append([
            "type": "message_delta",
            "delta": ["stop_reason": reason],
            "usage": ["input_tokens": 1, "output_tokens": 2],
        ])
        events.append(["type": "message_stop"])
        let result = try Self.decodeEvents(events)
        #expect(result.failed == (reason == "tool_use"))
        #expect(result.deltas.compactMap(\.toolCall).isEmpty)
        if reason == "max_tokens" {
            #expect(result.deltas.last?.finishReason == .length)
            #expect(result.deltas.last?.usage == Usage(inputTokens: 1, outputTokens: 2))
        }
    }

    @Test(arguments: ["", "short", String(repeating: "a", count: 21)])
    func `thinking emits one signature per block`(thinking: String) throws {
        let result = try Self.decodeEvents([
            ["type": "content_block_start", "index": 0, "content_block": ["type": "thinking"]],
            ["type": "content_block_delta", "index": 0, "delta": ["type": "thinking_delta", "thinking": thinking]],
            ["type": "content_block_delta", "index": 0, "delta": ["type": "signature_delta", "signature": "sig"]],
            ["type": "content_block_stop", "index": 0],
            ["type": "message_delta", "delta": ["stop_reason": "end_turn"]],
            ["type": "message_stop"],
        ])
        #expect(!result.failed)
        #expect(result.deltas.compactMap(\.reasoningSignature) == ["sig"])
        #expect(result.deltas.filter { $0.type == .reasoning }.compactMap(\.content).joined() == thinking)
    }

    @Test
    func `output-only usage leaves input unknown`() throws {
        let result = try Self.decodeEvents([
            ["type": "message_delta", "delta": ["stop_reason": "end_turn"], "usage": ["output_tokens": 5]],
            ["type": "message_stop"],
        ])
        #expect(!result.failed)
        #expect(result.deltas.last?.usage == nil)
    }

    @Test(arguments: [-1, 0, 23])
    func `validated tool batches preserve thinking order and server usage`(updatedInput: Int) throws {
        var finalUsage = ["output_tokens": 5]
        if updatedInput >= 0 {
            finalUsage["input_tokens"] = updatedInput
        }
        let result = try Self.decodeEvents([
            [
                "type": "message_start",
                "message": ["id": "m", "type": "message", "usage": ["input_tokens": 11, "output_tokens": 0]],
            ],
            ["type": "content_block_start", "index": 0, "content_block": ["type": "thinking"]],
            ["type": "content_block_delta", "index": 0, "delta": ["type": "signature_delta", "signature": "sig-1"]],
            ["type": "content_block_stop", "index": 0],
            Self.toolStart(index: 1),
            ["type": "content_block_delta", "index": 1, "delta": ["type": "input_json_delta", "partial_json": "{}"]],
            ["type": "content_block_stop", "index": 1],
            ["type": "content_block_start", "index": 2, "content_block": ["type": "thinking"]],
            ["type": "content_block_delta", "index": 2, "delta": ["type": "signature_delta", "signature": "sig-2"]],
            ["type": "content_block_stop", "index": 2],
            Self.toolStart(index: 3),
            ["type": "content_block_delta", "index": 3, "delta": ["type": "input_json_delta", "partial_json": "{}"]],
            ["type": "content_block_stop", "index": 3],
            ["type": "message_delta", "delta": ["stop_reason": "tool_use"], "usage": finalUsage],
            ["type": "message_stop"],
        ])
        #expect(!result.failed)
        #expect(result.deltas.map(\.type) == [.reasoning, .toolCall, .reasoning, .toolCall, .done])
        #expect(result.deltas.compactMap(\.reasoningSignature) == ["sig-1", "sig-2"])
        #expect(result.deltas.last?.usage == Usage(inputTokens: updatedInput >= 0 ? updatedInput : 11, outputTokens: 5))
    }

    @Test(arguments: [false, true])
    func `mismatched tool block indices fail the batch`(wrongStop: Bool) throws {
        let result = try Self.decodeEvents([
            Self.toolStart(index: 0),
            [
                "type": "content_block_delta",
                "index": wrongStop ? 0 : 1,
                "delta": ["type": "input_json_delta", "partial_json": "{}"],
            ],
            ["type": "content_block_stop", "index": wrongStop ? 1 : 0],
            ["type": "message_delta", "delta": ["stop_reason": "tool_use"]],
            ["type": "message_stop"],
        ])
        #expect(result.failed)
        #expect(result.deltas.compactMap(\.toolCall).isEmpty)
    }

    private static func toolStart(index: Int) -> [String: Any] {
        [
            "type": "content_block_start",
            "index": index,
            "content_block": ["type": "tool_use", "id": "call-\(index)", "name": "lookup", "input": [:]],
        ]
    }

    private static func decodeEvents(_ events: [[String: Any]]) throws -> (deltas: [TextStreamDelta], failed: Bool) {
        var parser = AnthropicSSEParser()
        var deltas: [TextStreamDelta] = []
        var failed = false
        for event in events {
            let data = try JSONSerialization.data(withJSONObject: event)
            let json = try #require(String(bytes: data, encoding: .utf8))
            let result = parser.consume(line: "data: " + json)
            deltas += result.deltas
            failed = failed || result.failure != nil
        }
        return (deltas, failed)
    }

    @Test
    func `Anthropic truncated stream fails`() async throws {
        let result = try await Self.collect(fixture: "short")
        #expect(result.error != nil)
    }

    @Test(arguments: [false, true])
    func `Anthropic rejects a partial tool batch`(unfinished: Bool) throws {
        func event(_ value: [String: Any]) throws -> String {
            let data = try JSONSerialization.data(withJSONObject: value)
            return try "data: " + #require(String(bytes: data, encoding: .utf8))
        }
        func start(_ id: String) throws -> String {
            try event([
                "type": "content_block_start",
                "index": id == "valid" ? 0 : 1,
                "content_block": ["type": "tool_use", "id": id, "name": "lookup", "input": [:]],
            ])
        }
        func arguments(_ json: String) throws -> String {
            try event([
                "type": "content_block_delta",
                "index": json == "{}" ? 0 : 1,
                "delta": ["type": "input_json_delta", "partial_json": json],
            ])
        }
        var lines = try [
            start("valid"), arguments("{}"), event(["type": "content_block_stop", "index": 0]),
            start("invalid"), arguments("{"),
        ]
        if !unfinished {
            try lines.append(event(["type": "content_block_stop", "index": 1]))
        }
        try lines.append(event(["type": "message_delta", "delta": ["stop_reason": "tool_use"]]))
        try lines.append(event(["type": "message_stop"]))
        var parser = AnthropicSSEParser()
        var calls: [AgentToolCall] = []
        var failed = false
        for line in lines {
            let outcome = parser.consume(line: line)
            calls += outcome.deltas.compactMap(\.toolCall)
            failed = failed || outcome.failure != nil
        }
        #expect(calls.isEmpty)
        #expect(failed)
    }

    @Test
    func `Anthropic stream error flushes short text and fails`() async throws {
        let result = try await Self.collect(fixture: "error")
        #expect(result.texts.joined() == "Hi")
        let message = try #require(result.error)
        #expect(message.contains("Overloaded"))
    }

    @Test
    func `Anthropic stream delivers a completed tool call`() async throws {
        let result = try await Self.collect(fixture: "tool")
        #expect(result.error == nil)
        #expect(result.tools.map(\.name) == ["weather"])
        #expect(result.tools.map(\.city) == ["Paris"])
        #expect(result.finish == .toolCalls)
    }

    private struct CollectedTool {
        var name: String
        var city: String?
    }

    private struct CollectedStream {
        var texts: [String] = []
        var tools: [CollectedTool] = []
        var finish: FinishReason?
        var error: String?
    }

    private static func collect(fixture: String) async throws -> CollectedStream {
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [AnthropicStreamFixtureURLProtocol.self]
        sessionConfig.timeoutIntervalForRequest = 5
        let provider = try AnthropicProvider(
            model: .haiku45,
            configuration: TachikomaConfiguration(apiKeys: ["anthropic": "test-key"]),
            additionalHeaders: ["X-Tachikoma-Fixture": fixture],
            urlSession: URLSession(configuration: sessionConfig),
        )
        let stream = try await provider.streamText(
            request: ProviderRequest(messages: [.user("hi")]),
        )

        var collected = CollectedStream()
        do {
            for try await delta in stream {
                switch delta.type {
                case .textDelta:
                    collected.texts.append(delta.content ?? "")
                case .toolCall:
                    collected.tools.append(CollectedTool(
                        name: delta.toolCall?.name ?? "",
                        city: delta.toolCall?.arguments["city"]?.stringValue,
                    ))
                case .done:
                    collected.finish = delta.finishReason
                default:
                    break
                }
            }
            return collected
        } catch {
            collected.error = error.localizedDescription
            return collected
        }
    }
}

private final class AnthropicStreamFixtureURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: "X-Tachikoma-Fixture") != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let fixture = self.request.value(forHTTPHeaderField: "X-Tachikoma-Fixture")
        guard
            let url = self.request.url,
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "text/event-stream"],
            ) else
        {
            self.client?.urlProtocol(
                self,
                didFailWithError: TachikomaError.invalidInput("Missing mock response"),
            )
            return
        }

        let body = Self.body(for: fixture).data(using: .utf8) ?? Data()
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocol(self, didLoad: body)
        self.client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func body(for fixture: String?) -> String {
        switch fixture {
        case "short":
            "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Hi\"}}\n\n"
        case "error":
            """
            event: content_block_delta
            data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hi"}}

            event: error
            data: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}

            """
        case "tool":
            """
            event: content_block_start
            data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_1","name":"weather","input":{}}}

            event: content_block_delta
            data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\\"city\\":\\"Paris\\"}"}}

            event: content_block_stop
            data: {"type":"content_block_stop","index":0}

            event: message_delta
            data: {"type":"message_delta","delta":{"stop_reason":"tool_use","stop_sequence":null},"usage":{"output_tokens":5}}

            event: message_stop
            data: {"type":"message_stop"}

            """
        default:
            "data: {\"type\":\"message_stop\"}\n\n"
        }
    }
}
