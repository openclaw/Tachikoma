import Foundation
import Testing
@testable import Tachikoma

// Linux streamText finishes before any HTTP body. The status check is the Apple bytes path.
#if !canImport(FoundationNetworking)
@Suite("LM Studio stream status", .serialized)
struct LMStudioStreamTests {
    @Test
    func `An HTTP error is not an empty success`() async throws {
        LMStreamProtocol.mode = "http"
        let stream = try await Self.stream()
        await #expect(throws: TachikomaError.self) {
            for try await _ in stream {}
        }
    }

    @Test
    func `A short body without a completion status fails`() async throws {
        LMStreamProtocol.mode = "short"
        let stream = try await Self.stream()
        await #expect(throws: TachikomaError.self) {
            for try await _ in stream {}
        }
    }

    @Test(arguments: ["malformed_done", "error_done", "malformed_stop"])
    func `Malformed events cannot become a successful completion`(mode: String) async throws {
        LMStreamProtocol.mode = mode
        let stream = try await Self.stream()
        await #expect(throws: TachikomaError.self) {
            for try await _ in stream {}
        }
    }

    @Test
    func `A completed chunk yields text and a terminal delta`() async throws {
        LMStreamProtocol.mode = "ok"
        let stream = try await Self.stream()
        var text = ""
        var finish: FinishReason?
        for try await delta in stream {
            if delta.type == .textDelta {
                text += delta.content ?? ""
            }
            if delta.type == .done {
                finish = delta.finishReason
            }
        }
        #expect(text == "Hi")
        #expect(finish == .stop)
    }

    private static func stream() async throws -> AsyncThrowingStream<TextStreamDelta, Error> {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LMStreamProtocol.self]
        let provider = LMStudioProvider(
            baseURL: "https://lm-stream-fixture.test/v1",
            modelId: "fixture",
            sessionConfiguration: configuration,
        )
        return try await provider.streamText(request: ProviderRequest(messages: [.user("Hi")]))
    }
}

private final class LMStreamProtocol: URLProtocol {
    nonisolated(unsafe) static var mode = "ok"

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "lm-stream-fixture.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let status: Int
        let body: String
        switch Self.mode {
        case "http":
            status = 500
            body = "overloaded"
        case "short":
            status = 200
            body = "nope"
        case "malformed_done", "error_done", "malformed_stop":
            status = 200
            let bad = Self.mode == "error_done" ? #"{"error":{"message":"failed"}}"# : "{"
            let terminal = Self.mode == "malformed_stop"
                ? #"{"id":"1","object":"c","created":0,"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}"#
                : "[DONE]"
            body = "data: \(bad)\n\ndata: \(terminal)\n\n"
        default:
            status = 200
            let content = #"{"id":"1","object":"c","created":0,"choices":[{"index":0,"delta":{"content":"Hi"}}]}"#
            let done = #"{"id":"1","object":"c","created":0,"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}"#
            body = "data: \(content)\n\ndata: \(done)\n\ndata: [DONE]\n"
        }
        guard
            let url = self.request.url,
            let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: nil,
                headerFields: ["Content-Type": "text/event-stream"],
            ) else { return }
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocol(self, didLoad: Data(body.utf8))
        self.client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif
