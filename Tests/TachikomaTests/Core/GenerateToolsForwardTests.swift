import Testing
@testable import Tachikoma

@Suite("generate tools overload")
struct GenerateToolsForwardTests {
    @Test
    func `repeated tool rounds report exhaustion instead of an empty success`() async throws {
        let provider = RecordingProvider(requestsTool: true, repeatsTool: true)
        let counter = ConvenienceToolCounter()
        let tool = AgentTool(name: "lookup", description: "Lookup", parameters: AgentToolParameters()) { _ in
            await counter.increment()
            return AnyAgentToolValue(string: "tool-result")
        }
        do {
            _ = try await generate("Hi", using: .custom(provider: provider), tools: [tool])
            Issue.record("Expected an explicit tool round limit error")
        } catch let error as TachikomaError {
            guard case let .toolCallFailed(message) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            #expect(message.contains("5"))
        }
        #expect(provider.requestCount == 5)
        #expect(await counter.value == 4)
    }

    @Test
    func `a tools call returns the answer after executing a tool`() async throws {
        let provider = RecordingProvider(requestsTool: true)
        let tool = AgentTool(name: "lookup", description: "Lookup", parameters: AgentToolParameters()) { _ in
            AnyAgentToolValue(string: "tool-result")
        }
        let text = try await generate("Hi", using: .custom(provider: provider), tools: [tool])
        #expect(text == "from-recording-provider")
        #expect(provider.receivedToolResult)
    }

    @Test
    func `a tools call uses the provider passed to generate`() async throws {
        let provider = RecordingProvider()
        let tool = AgentTool(
            name: "lookup",
            description: "Look up a value",
            parameters: AgentToolParameters(),
        ) { _ in
            AnyAgentToolValue(string: "ok")
        }
        let text = try await generate(
            "Hi",
            using: .custom(provider: provider),
            system: "Be brief",
            tools: [tool],
        )
        #expect(text == "from-recording-provider")
        #expect(provider.saw(text: "Be brief"))
        #expect(provider.saw(text: "Hi"))
        #expect(provider.sawTool(named: "lookup"))
    }
}

@available(macOS 13.0, iOS 16.0, watchOS 9.0, tvOS 16.0, *)
private final class RecordingProvider: ModelProvider, @unchecked Sendable {
    let modelId = "recording-fixture"
    let baseURL: String? = nil
    let apiKey: String? = nil
    let capabilities = ModelCapabilities(supportsTools: true, supportsStreaming: false)

    private nonisolated(unsafe) var transcript = ""
    private nonisolated(unsafe) var toolNames: [String] = []
    private let requestsTool: Bool
    private(set) nonisolated(unsafe) var requestCount = 0
    private let repeatsTool: Bool
    private(set) nonisolated(unsafe) var receivedToolResult = false

    init(requestsTool: Bool = false, repeatsTool: Bool = false) {
        self.requestsTool = requestsTool
        self.repeatsTool = repeatsTool
    }

    func saw(text: String) -> Bool {
        self.transcript.contains(text)
    }

    func sawTool(named name: String) -> Bool {
        self.toolNames.contains(name)
    }

    func generateText(request: ProviderRequest) async throws -> ProviderResponse {
        self.requestCount += 1
        if self.requestsTool, self.requestCount == 1 || self.repeatsTool {
            return ProviderResponse(
                text: "",
                finishReason: .toolCalls,
                toolCalls: [AgentToolCall(id: "lookup-1", name: "lookup", arguments: [:])],
            )
        }
        self.receivedToolResult = request.messages.flatMap(\.content).contains {
            if case let .toolResult(result) = $0 {
                return result.result.stringValue == "tool-result"
            }
            return false
        }
        let text = request.messages.compactMap { message in
            message.content.compactMap { part -> String? in
                if case let .text(value) = part {
                    return value
                }
                return nil
            }.joined()
        }.joined(separator: " ")
        self.transcript = text
        self.toolNames = request.tools?.map(\.name) ?? []
        return ProviderResponse(
            text: "from-recording-provider",
            usage: Usage(inputTokens: 1, outputTokens: 1),
            finishReason: .stop,
        )
    }

    func streamText(request _: ProviderRequest) async throws -> AsyncThrowingStream<TextStreamDelta, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }
}

private actor ConvenienceToolCounter {
    private(set) var value = 0
    func increment() {
        self.value += 1
    }
}
