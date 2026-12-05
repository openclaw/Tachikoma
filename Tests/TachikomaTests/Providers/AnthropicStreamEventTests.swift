import Foundation
import Testing
@testable import Tachikoma
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct AnthropicStreamEventTests {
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
