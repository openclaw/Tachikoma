import Testing
@testable import Tachikoma

@Suite("generate tools overload")
struct GenerateToolsForwardTests {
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

    func saw(text: String) -> Bool {
        self.transcript.contains(text)
    }

    func sawTool(named name: String) -> Bool {
        self.toolNames.contains(name)
    }

    func generateText(request: ProviderRequest) async throws -> ProviderResponse {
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
