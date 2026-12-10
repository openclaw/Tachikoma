import Foundation
import Testing
@testable import Tachikoma
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

#if os(Linux)
@Suite(.disabled("LM Studio streaming is unavailable on Linux"))
struct LMStudioStreamToolCallTests {}
#else

@Suite(.serialized)
struct LMStudioStreamToolCallTests {
    @Test
    func `completed tool call keeps id name and arguments`() async throws {
        let nameFragment: [String: Any] = [
            "index": 0,
            "id": "call_weather",
            "type": "function",
            "function": [
                "name": "get_weather",
                "arguments": "",
            ],
        ]
        let cityFragment: [String: Any] = [
            "index": 0,
            "function": ["arguments": "{\"city\":"],
        ]
        let parisFragment: [String: Any] = [
            "index": 0,
            "function": ["arguments": "\"Paris\"}"],
        ]
        let chunks = try [
            Self.sseChunk(["content": "Hello"]),
            Self.sseChunk(["tool_calls": [nameFragment]]),
            Self.sseChunk(["tool_calls": [cityFragment]]),
            Self.sseChunk(["tool_calls": [parisFragment]]),
            Self.sseChunk([:], finishReason: "tool_calls"),
            "data: [DONE]",
        ]
        LMStudioStreamURLProtocol.setPayload((chunks + [""]).joined(separator: "\n\n").utf8Data())
        URLProtocol.registerClass(LMStudioStreamURLProtocol.self)
        defer { URLProtocol.unregisterClass(LMStudioStreamURLProtocol.self) }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LMStudioStreamURLProtocol.self]
        let provider = LMStudioProvider(
            baseURL: "http://lm-stream-fixture.test/v1",
            modelId: "local-model",
            sessionConfiguration: configuration,
        )
        let stream = try await provider.streamText(request: ProviderRequest(messages: [.user("Weather in Paris")]))

        var deltas: [TextStreamDelta] = []
        for try await delta in stream {
            deltas.append(delta)
        }

        #expect(deltas.contains { $0.type == .textDelta && $0.content == "Hello" })
        #expect(deltas.allSatisfy { ($0.content ?? "").contains("[Calling tool:") == false })
        let calls = deltas.compactMap(\.toolCall)
        #expect(calls.count == 1)
        let call = try #require(calls.first)
        #expect(call.id == "call_weather")
        #expect(call.name == "get_weather")
        #expect(call.arguments["city"]?.stringValue == "Paris")
    }

    @Test
    func `bare EOF does not publish a pending tool call`() async throws {
        let fragment: [String: Any] = [
            "index": 0,
            "id": "call_weather",
            "type": "function",
            "function": [
                "name": "get_weather",
                "arguments": "",
            ],
        ]
        let chunks = try [
            Self.sseChunk(["tool_calls": [fragment]]),
        ]
        try await Self.expectStreamError(
            chunks: chunks,
            message: "LM Studio stream ended before completing tool calls",
        )
    }

    @Test
    func `malformed tool event is not published`() async throws {
        let fragment: [String: Any] = [
            "index": 0,
            "id": "call_weather",
            "type": "function",
            "function": [
                "name": "get_weather",
                "arguments": "",
            ],
        ]
        let chunks = try [
            Self.sseChunk(["content": "Hello"]),
            Self.sseChunk(["tool_calls": [fragment]]),
            Self.sseChunk(["tool_calls": [["index": "bad"]]]),
            Self.sseChunk([:], finishReason: "tool_calls"),
        ]
        try await Self.expectStreamError(
            chunks: chunks,
            message: "LM Studio stream contains malformed tool-call events",
        )
    }

    private static func expectStreamError(chunks: [String], message: String) async throws {
        LMStudioStreamURLProtocol.setPayload((chunks + [""]).joined(separator: "\n\n").utf8Data())
        URLProtocol.registerClass(LMStudioStreamURLProtocol.self)
        defer { URLProtocol.unregisterClass(LMStudioStreamURLProtocol.self) }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LMStudioStreamURLProtocol.self]
        let provider = LMStudioProvider(
            baseURL: "http://lm-stream-fixture.test/v1",
            modelId: "local-model",
            sessionConfiguration: configuration,
        )
        let stream = try await provider.streamText(
            request: ProviderRequest(messages: [.user("Weather in Paris")]),
        )
        var sawTool = false
        do {
            for try await delta in stream {
                if delta.toolCall != nil {
                    sawTool = true
                }
            }
            Issue.record("stream finished without an error")
        } catch {
            #expect(String(describing: error).contains(message))
            #expect(sawTool == false)
        }
    }

    private static func sseChunk(_ delta: [String: Any], finishReason: String? = nil) throws -> String {
        var choice: [String: Any] = [
            "index": 0,
            "delta": delta,
        ]
        if let finishReason {
            choice["finish_reason"] = finishReason
        }
        let payload: [String: Any] = [
            "id": "chatcmpl-1",
            "object": "chat.completion.chunk",
            "created": 1,
            "model": "local-model",
            "choices": [choice],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let json = try #require(String(bytes: data, encoding: .utf8))
        return "data: \(json)"
    }
}

private final class LMStudioStreamURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var payload = Data()

    static func setPayload(_ data: Data) {
        self.lock.withLock { self.payload = data }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "lm-stream-fixture.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let body = Self.lock.withLock { Self.payload }
        let response = HTTPURLResponse(
            url: self.request.url ?? URL(string: "http://lm-stream-fixture.test/v1/chat/completions")!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "text/event-stream"],
        )!
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocol(self, didLoad: body)
        self.client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif
