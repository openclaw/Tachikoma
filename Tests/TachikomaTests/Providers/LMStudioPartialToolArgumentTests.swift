import Foundation
import Testing
@testable import Tachikoma

#if os(Linux)
@Suite(.disabled("URLProtocol mocking unavailable on Linux"))
struct LMStudioPartialToolArgumentTests {}
#else

@Suite(.serialized)
struct LMStudioPartialToolArgumentTests {
    @Test
    func `LM Studio keeps parsed tool calls when one arguments string is bad`() async throws {
        let payload = try Self.completionPayload()
        PartialToolURLProtocol.setPayload(payload)
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [PartialToolURLProtocol.self]
        let provider = LMStudioProvider(
            baseURL: "http://lm-partial-tool.test/v1",
            modelId: "local",
            sessionConfiguration: sessionConfiguration,
        )
        let response = try await provider.generateText(
            request: ProviderRequest(messages: [.user("Look up Paris")]),
        )

        #expect(response.text == "Use the lookup result")
        #expect(response.finishReason == .toolCalls)
        #expect(response.usage == Usage(inputTokens: 3, outputTokens: 5))
        let calls = try #require(response.toolCalls)
        #expect(calls.map(\.id) == ["call_good", "call_next"])
        #expect(calls.map(\.name) == ["lookup", "ping"])
        #expect(calls[0].arguments["city"]?.stringValue == "Paris")
        #expect(calls[1].arguments["ok"]?.boolValue == true)
    }

    private static func completionPayload() throws -> Data {
        let calls = [
            self.toolCall(id: "call_good", name: "lookup", arguments: #"{"city":"Paris"}"#),
            self.toolCall(id: "call_bad", name: "broken", arguments: "{"),
            self.toolCall(id: "call_next", name: "ping", arguments: #"{"ok":true}"#),
        ]
        let body: [String: Any] = [
            "id": "chatcmpl-1",
            "object": "chat.completion",
            "created": 0,
            "model": "local",
            "choices": [
                [
                    "index": 0,
                    "finish_reason": "tool_calls",
                    "message": [
                        "role": "assistant",
                        "content": "Use the lookup result",
                        "tool_calls": calls,
                    ],
                ],
            ],
            "usage": [
                "prompt_tokens": 3,
                "completion_tokens": 5,
                "total_tokens": 8,
            ],
        ]
        return try JSONSerialization.data(withJSONObject: body)
    }

    private static func toolCall(id: String, name: String, arguments: String) -> [String: Any] {
        [
            "id": id,
            "type": "function",
            "function": [
                "name": name,
                "arguments": arguments,
            ],
        ]
    }
}

private final class PartialToolURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var payload = Data()

    static func setPayload(_ data: Data) {
        self.lock.withLock { self.payload = data }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "lm-partial-tool.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let body = Self.lock.withLock { Self.payload }
        let url = self.request.url ?? URL(string: "http://lm-partial-tool.test/v1/chat/completions")!
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"],
        )!
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocol(self, didLoad: body)
        self.client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif
