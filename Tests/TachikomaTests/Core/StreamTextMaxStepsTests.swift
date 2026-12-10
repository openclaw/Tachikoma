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

    @Test
    func `follow-up keeps encrypted reasoning before the tool call`() async throws {
        let reasoning = ModelMessage.ContentPart.ReasoningContent(
            id: "rs_123",
            encryptedContent: "sealed-reasoning",
            summary: [.init(type: "summary_text", text: "Checking the weather")],
        )
        let call = AgentToolCall(
            id: "call-1",
            name: "lookup",
            arguments: ["city": AnyAgentToolValue(string: "Paris")],
        )
        let provider = ScriptedStreamProvider(scripts: [
            [
                .reasoning(reasoning),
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
            AnyAgentToolValue(string: "weather")
        }
        let result = try await streamText(
            model: .custom(provider: provider),
            provider: provider,
            messages: [.user("weather")],
            tools: [tool],
            maxSteps: 2,
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        _ = try await Self.collect(result)
        let followUp = try #require(provider.recordedRequests().dropFirst().first)
        let assistant = try #require(followUp.messages.first { message in
            message.content.contains { part in
                if case .reasoning = part {
                    return true
                }
                return false
            }
        })
        guard case let .reasoning(item) = assistant.content.first else {
            Issue.record("Expected encrypted reasoning")
            return
        }
        #expect(item.id == "rs_123")
        #expect(item.encryptedContent == "sealed-reasoning")
        guard case let .toolCall(toolCall) = assistant.content.last else {
            Issue.record("Expected the tool call after reasoning")
            return
        }
        #expect(toolCall.id == "call-1")
    }

    @Test
    func `follow-up keeps signed thinking blocks separate`() async throws {
        let call = AgentToolCall(
            id: "call-1",
            name: "lookup",
            arguments: [:],
        )
        let provider = ScriptedStreamProvider(scripts: [
            [
                .reasoning("thinking-1", signature: "sig-1", type: "thinking"),
                .text("between"),
                .reasoning("thinking-2", signature: "sig-2", type: "thinking"),
                .reasoning("secret-1", type: "redacted_thinking"),
                .reasoning("secret-2", type: "redacted_thinking"),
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
            AnyAgentToolValue(string: "weather")
        }
        let configuration = TachikomaConfiguration(loadFromEnvironment: false)
        configuration.setAPIKey("local-anthropic", for: .anthropic)
        let result = try await streamText(
            model: .anthropic(.opus45),
            provider: provider,
            messages: [.user("weather")],
            tools: [tool],
            maxSteps: 2,
            configuration: configuration,
        )
        _ = try await Self.collect(result)
        let followUp = try #require(provider.recordedRequests().dropFirst().first)
        let thinking = followUp.messages.filter { $0.channel == .thinking }
        #expect(thinking.count == 4)
        #expect(Self.thinkingText(thinking[0]) == "thinking-1")
        #expect(thinking[0].metadata?.customData?["anthropic.thinking.signature"] == "sig-1")
        #expect(Self.thinkingText(thinking[1]) == "thinking-2")
        #expect(thinking[1].metadata?.customData?["anthropic.thinking.signature"] == "sig-2")
        #expect(Self.thinkingText(thinking[2]) == "secret-1")
        #expect(thinking[2].metadata?.customData?["anthropic.thinking.type"] == "redacted_thinking")
        #expect(Self.thinkingText(thinking[3]) == "secret-2")
        let betweenIndex = try #require(followUp.messages.firstIndex { message in
            message.channel != .thinking && message.content.contains { part in
                if case let .text(text) = part {
                    return text == "between"
                }
                return false
            }
        })
        let firstThinking = try #require(followUp.messages.firstIndex { $0.channel == .thinking })
        let secondThinking = try #require(followUp.messages.lastIndex { message in
            message.channel == .thinking && Self.thinkingText(message) == "thinking-2"
        })
        #expect(firstThinking < betweenIndex)
        #expect(betweenIndex < secondThinking)
    }

    @Test
    func `follow-up keeps thinking text that arrives after its signature`() async throws {
        let call = AgentToolCall(id: "call-1", name: "lookup", arguments: [:])
        let provider = ScriptedStreamProvider(scripts: [
            [
                .reasoning("", signature: "sig-1", type: "thinking"),
                .reasoning("short thought", signature: "sig-1", type: "thinking"),
                .reasoning("abcdefghijklmnopqrst", type: "thinking"),
                .reasoning("", signature: "sig-2", type: "thinking"),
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
            AnyAgentToolValue(string: "weather")
        }
        let configuration = TachikomaConfiguration(loadFromEnvironment: false)
        configuration.setAPIKey("local-anthropic", for: .anthropic)
        let result = try await streamText(
            model: .anthropic(.opus45),
            provider: provider,
            messages: [.user("weather")],
            tools: [tool],
            maxSteps: 2,
            configuration: configuration,
        )
        _ = try await Self.collect(result)
        let followUp = try #require(provider.recordedRequests().dropFirst().first)
        let thinking = followUp.messages.filter { $0.channel == .thinking }
        #expect(thinking.count == 2)
        #expect(Self.thinkingText(thinking[0]) == "short thought")
        #expect(thinking[0].metadata?.customData?["anthropic.thinking.signature"] == "sig-1")
        #expect(Self.thinkingText(thinking[1]) == "abcdefghijklmnopqrst")
        #expect(thinking[1].metadata?.customData?["anthropic.thinking.signature"] == "sig-2")
    }

    @Test
    func `cancellation during the first tool does not run the second`() async throws {
        let calls = ToolCallCounter()
        let provider = ScriptedStreamProvider(scripts: [
            [
                .tool(AgentToolCall(id: "one", name: "first", arguments: [:])),
                .tool(AgentToolCall(id: "two", name: "second", arguments: [:])),
                .done(finishReason: .toolCalls),
            ],
        ])
        let first = AgentTool(
            name: "first",
            description: "First",
            parameters: AgentToolParameters(properties: [:], required: []),
        ) { _ in
            calls.increment("first")
            try await Task.sleep(for: .seconds(30))
            return AnyAgentToolValue(string: "ok")
        }
        let second = AgentTool(
            name: "second",
            description: "Second",
            parameters: AgentToolParameters(properties: [:], required: []),
        ) { _ in
            calls.increment("second")
            return AnyAgentToolValue(string: "ok")
        }
        let task = Task {
            let result = try await streamText(
                model: .custom(provider: provider),
                provider: provider,
                messages: [.user("weather")],
                tools: [first, second],
                maxSteps: 2,
                configuration: TachikomaConfiguration(loadFromEnvironment: false),
            )
            for try await _ in result.stream {}
        }
        let started = Date()
        while calls.count("first") == 0, Date().timeIntervalSince(started) < 2 {
            try await Task.sleep(for: .milliseconds(20))
        }
        task.cancel()
        _ = try? await task.value
        #expect(calls.count("first") == 1)
        #expect(calls.count("second") == 0)
        #expect(provider.recordedRequests().count == 1)
    }

    @Test
    func `a cancelled tool that returns normally does not open a follow-up`() async {
        let gate = ContinuationGate()
        let provider = ScriptedStreamProvider(scripts: [
            [
                .tool(AgentToolCall(id: "call-1", name: "lookup", arguments: [:])),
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
            let value: String = await withCheckedContinuation { continuation in
                gate.store { continuation.resume(returning: $0) }
            }
            return AnyAgentToolValue(string: value)
        }
        let task = Task {
            let result = try await streamText(
                model: .custom(provider: provider),
                provider: provider,
                messages: [.user("weather")],
                tools: [tool],
                maxSteps: 2,
                configuration: TachikomaConfiguration(loadFromEnvironment: false),
            )
            for try await _ in result.stream {}
        }
        await gate.waitUntilStored()
        task.cancel()
        gate.resume("weather")
        _ = try? await task.value
        #expect(provider.recordedRequests().count == 1)
    }

    private static func thinkingText(_ message: ModelMessage) -> String {
        message.content.compactMap { part in
            if case let .text(text) = part {
                return text
            }
            return nil
        }.joined()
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
private final class ContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ((String) -> Void)?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func store(_ resume: @escaping (String) -> Void) {
        self.lock.lock()
        self.stored = resume
        let pending = self.waiters
        self.waiters.removeAll()
        self.lock.unlock()
        for waiter in pending {
            waiter.resume()
        }
    }

    func waitUntilStored() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.lock.lock()
            if self.stored != nil {
                self.lock.unlock()
                continuation.resume()
                return
            }
            self.waiters.append(continuation)
            self.lock.unlock()
        }
    }

    func resume(_ value: String) {
        self.lock.lock()
        let stored = stored
        self.lock.unlock()
        stored?(value)
    }
}

private final class ToolCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    func increment(_ name: String) {
        self.lock.lock()
        self.counts[name, default: 0] += 1
        self.lock.unlock()
    }

    func count(_ name: String) -> Int {
        self.lock.lock()
        defer { lock.unlock() }
        return self.counts[name, default: 0]
    }
}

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
