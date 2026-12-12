import Foundation
import Testing
@testable import Tachikoma

#if os(Linux)
@Suite(.disabled("URLProtocol mocking unavailable on Linux"))
struct OllamaUsageTokenCountTests {}
#else

@Suite(.serialized)
struct OllamaUsageTokenCountTests {
    @Test
    func `decoded Ollama token counts replace the character estimate`() async throws {
        // "abcdefgh" is 8 characters, so the fallback input estimate is 2.
        // "wxyz" plus thinking "12345678" is 12 characters, so the fallback output estimate is 3.
        let request = ProviderRequest(messages: [.user("abcdefgh")])
        let countedPayload = try Self.chatBody(
            content: "wxyz",
            thinking: "12345678",
            promptEvalCount: 17,
            evalCount: 41,
        )
        let estimatedPayload = try Self.chatBody(content: "wxyz", thinking: "12345678")

        let counted = try await self.generate(countedPayload, request: request)
        #expect(counted.text == "wxyz")
        #expect(counted.reasoning.first?.text == "12345678")
        #expect(counted.usage == Usage(inputTokens: 17, outputTokens: 41))

        let estimated = try await self.generate(estimatedPayload, request: request)
        #expect(estimated.text == "wxyz")
        #expect(estimated.reasoning.first?.text == "12345678")
        #expect(estimated.usage == Usage(inputTokens: 2, outputTokens: 3))

        let countedStream = try Self.streamBody([
            Self.chatBody(content: "ab", thinking: "1234", done: false, doneReason: nil),
            Self.chatBody(content: "cd", thinking: "", promptEvalCount: 17, evalCount: 41),
        ])
        let countedDeltas = try await self.collectStream(countedStream, request: request)
        #expect(countedDeltas.text == "abcd")
        #expect(countedDeltas.thinking == "1234")
        #expect(countedDeltas.finishReason == .stop)
        #expect(countedDeltas.usage == Usage(inputTokens: 17, outputTokens: 41))

        let estimatedStream = try Self.streamBody([
            Self.chatBody(content: "wxyz", thinking: "12345678"),
        ])
        let estimatedDeltas = try await self.collectStream(estimatedStream, request: request)
        #expect(estimatedDeltas.text == "wxyz")
        #expect(estimatedDeltas.thinking == "12345678")
        #expect(estimatedDeltas.usage == Usage(inputTokens: 2, outputTokens: 3))
    }

    private func generate(_ payload: Data, request: ProviderRequest) async throws -> ProviderResponse {
        OllamaUsageURLProtocol.setPayload(payload)
        return try await self.makeProvider().generateText(request: request)
    }

    private struct StreamObservation {
        var text = ""
        var thinking = ""
        var usage: Usage?
        var finishReason: FinishReason?
    }

    private func collectStream(_ payload: Data, request: ProviderRequest) async throws -> StreamObservation {
        OllamaUsageURLProtocol.setPayload(payload)
        let stream = try await self.makeProvider().streamText(request: request)
        var observed = StreamObservation()
        for try await delta in stream {
            switch delta.type {
            case .textDelta:
                observed.text.append(delta.content ?? "")
            case .reasoning:
                observed.thinking.append(delta.content ?? "")
            case .done:
                observed.usage = delta.usage
                observed.finishReason = delta.finishReason
            case .toolCall, .toolResult:
                break
            }
        }
        return observed
    }

    private static func chatBody(
        content: String,
        thinking: String,
        done: Bool = true,
        doneReason: String? = "stop",
        promptEvalCount: Int? = nil,
        evalCount: Int? = nil,
    ) throws
        -> Data
    {
        var message: [String: Any] = [
            "role": "assistant",
            "content": content,
        ]
        if !thinking.isEmpty {
            message["thinking"] = thinking
        }
        var object: [String: Any] = [
            "model": "llama3.3",
            "message": message,
            "done": done,
        ]
        if let doneReason {
            object["done_reason"] = doneReason
        }
        if let promptEvalCount {
            object["prompt_eval_count"] = promptEvalCount
        }
        if let evalCount {
            object["eval_count"] = evalCount
        }
        return try JSONSerialization.data(withJSONObject: object)
    }

    private static func streamBody(_ chunks: [Data]) -> Data {
        var body = Data()
        for chunk in chunks {
            body.append(chunk)
            body.append(0x0A)
        }
        return body
    }

    private func makeProvider() throws -> OllamaProvider {
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [OllamaUsageURLProtocol.self]
        let config = TachikomaConfiguration(loadFromEnvironment: false)
        config.setBaseURL("http://ollama-usage.test", for: .ollama)
        return try OllamaProvider(
            model: .llama33,
            configuration: config,
            urlSession: URLSession(configuration: sessionConfiguration),
        )
    }
}

private final class OllamaUsageURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var payload = Data()

    static func setPayload(_ data: Data) {
        self.lock.withLock { self.payload = data }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "ollama-usage.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let body = Self.lock.withLock { Self.payload }
        let response = HTTPURLResponse(
            url: self.request.url ?? URL(string: "http://ollama-usage.test/api/chat")!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/x-ndjson"],
        )!
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocol(self, didLoad: body)
        self.client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif
