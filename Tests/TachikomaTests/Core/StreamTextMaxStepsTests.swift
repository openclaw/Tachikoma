import Foundation
import Testing
@testable import Tachikoma

struct StreamTextMaxStepsTests {
    @Test
    func `maxSteps runs a second provider round after a tool call`() async throws {
        let fixture = Self.makeFixture()
        let result = try await streamText(
            model: .custom(provider: fixture.provider),
            provider: fixture.provider,
            messages: [.user("weather")],
            tools: [fixture.tool],
            maxSteps: 2,
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )

        let deltas = try await Self.collect(result)
        #expect(deltas.map(\.type) == [.textDelta, .toolCall, .toolResult, .textDelta, .done])
        #expect(deltas.compactMap(\.content) == ["Checking", "Sunny"])
        #expect(deltas.compactMap(\.toolCall).map(\.id) == ["call-1"])
        #expect(deltas.compactMap(\.toolResult).map(\.toolCallId) == ["call-1"])
        #expect(deltas.compactMap(\.toolResult).map(\.result.stringValue) == ["weather"])
        #expect(deltas.last?.finishReason == .stop)
        #expect(fixture.counter.current == 1)

        let requests = fixture.provider.recordedRequests()
        #expect(requests.count == 2)
        #expect(requests[0].messages.count == 1)
        #expect(Self.toolResultStrings(in: requests[1].messages) == ["weather"])
    }

    @Test
    func `maxSteps one does not open another provider round`() async throws {
        let fixture = Self.makeFixture()
        let result = try await streamText(
            model: .custom(provider: fixture.provider),
            provider: fixture.provider,
            messages: [.user("weather")],
            tools: [fixture.tool],
            maxSteps: 1,
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )

        let deltas = try await Self.collect(result)
        #expect(deltas.map(\.type) == [.textDelta, .toolCall, .done])
        #expect(deltas.compactMap(\.content) == ["Checking"])
        #expect(deltas.last?.finishReason == .toolCalls)
        #expect(fixture.counter.current == 0)
        #expect(fixture.provider.recordedRequests().count == 1)
    }

    private static func makeFixture() -> StreamStepFixture {
        let counter = ToolExecutionCounter()
        let call = AgentToolCall(
            id: "call-1",
            name: "lookup",
            arguments: ["city": AnyAgentToolValue(string: "Paris")],
        )
        let provider = ScriptedStreamProvider(scripts: [
            [
                .text("Checking"),
                .tool(call),
                .done(finishReason: .toolCalls),
            ],
            [
                .text("Sunny"),
                .done(finishReason: .stop),
            ],
        ])
        let tool = AgentTool(
            name: "lookup",
            description: "Look up the weather",
            parameters: AgentToolParameters(properties: [:], required: []),
        ) { _ in
            counter.increment()
            return AnyAgentToolValue(string: "weather")
        }
        return StreamStepFixture(provider: provider, tool: tool, counter: counter)
    }

    private static func collect(_ result: StreamTextResult) async throws -> [TextStreamDelta] {
        var deltas: [TextStreamDelta] = []
        for try await delta in result.stream {
            deltas.append(delta)
        }
        return deltas
    }

    private static func toolResultStrings(in messages: [ModelMessage]) -> [String] {
        messages.flatMap(\.content).compactMap { part in
            if case let .toolResult(result) = part {
                return result.result.stringValue
            }
            return nil
        }
    }
}

@available(macOS 13.0, iOS 16.0, watchOS 9.0, tvOS 16.0, *)
private final class ScriptedStreamProvider: ModelProvider, @unchecked Sendable {
    let modelId = "scripted-stream"
    let baseURL: String? = nil
    let apiKey: String? = nil
    let capabilities = ModelCapabilities(supportsTools: true, supportsStreaming: true)

    private let lock = NSLock()
    private var scripts: [[TextStreamDelta]]
    private var requests: [ProviderRequest] = []

    init(scripts: [[TextStreamDelta]]) {
        self.scripts = scripts
    }

    func generateText(request _: ProviderRequest) async throws -> ProviderResponse {
        ProviderResponse(text: "", finishReason: .stop)
    }

    func streamText(request: ProviderRequest) async throws -> AsyncThrowingStream<TextStreamDelta, Error> {
        let deltas = self.lock.withLock { () -> [TextStreamDelta] in
            self.requests.append(request)
            guard !self.scripts.isEmpty else { return [] }
            return self.scripts.removeFirst()
        }
        return AsyncThrowingStream { continuation in
            for delta in deltas {
                continuation.yield(delta)
            }
            continuation.finish()
        }
    }

    func recordedRequests() -> [ProviderRequest] {
        self.lock.withLock { self.requests }
    }
}

private struct StreamStepFixture {
    let provider: ScriptedStreamProvider
    let tool: AgentTool
    let counter: ToolExecutionCounter
}

private final class ToolExecutionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() {
        self.lock.withLock { self.value += 1 }
    }

    var current: Int {
        self.lock.withLock { self.value }
    }
}
