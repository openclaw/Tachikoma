import TachikomaAgent
import Testing
@testable import Tachikoma

struct AgentToolExecutionFailureTests {
    @Test
    func `nonstreaming retains completed rounds when the follow-up provider cancels`() async throws {
        let call = AgentToolCall(id: "one", name: "first", arguments: [:])
        let provider = StepProvider(
            responses: [
                ProviderResponse(
                    text: "",
                    finishReason: .toolCalls,
                    toolCalls: [call],
                    assistantMessages: [
                        ModelMessage(role: .assistant, content: [.toolCall(call)]),
                    ],
                ),
            ],
            cancelAfterResponses: true,
        )
        let configuration = TachikomaConfiguration(loadFromEnvironment: false)
        configuration.setProviderFactoryOverride { _, _ in provider }
        let tool = AgentTool(name: "first", description: "action", parameters: AgentToolParameters()) { _ in
            AnyAgentToolValue(string: "created")
        }
        let agent = Agent(
            name: "test",
            instructions: "Help",
            model: .openai(.gpt55),
            tools: [tool],
            configuration: configuration,
            context: (),
        )
        await #expect(throws: CancellationError.self) { _ = try await agent.execute("act") }
        #expect(agent.messages.flatMap(\.content).contains { part in
            if case let .toolResult(result) = part {
                return result.result.stringValue == "created"
            }
            return false
        })
    }

    @Test(arguments: [false, true])
    func `nonstreaming conversation retains actions before tool cancellation`(useConversation: Bool) async throws {
        let calls = [
            AgentToolCall(id: "one", name: "first", arguments: [:]),
            AgentToolCall(id: "two", name: "second", arguments: [:]),
        ]
        let provider = FailureProvider(response: ProviderResponse(
            text: "",
            finishReason: .toolCalls,
            toolCalls: calls,
            assistantMessages: [
                ModelMessage(role: .assistant, content: calls.map { .toolCall($0) }),
            ],
        ))
        let configuration = TachikomaConfiguration(loadFromEnvironment: false)
        configuration.setProviderFactoryOverride { _, _ in provider }
        let first = AgentTool(name: "first", description: "action", parameters: AgentToolParameters()) { _ in
            AnyAgentToolValue(string: "created")
        }
        let second = AgentTool(name: "second", description: "cancel", parameters: AgentToolParameters()) { _ in
            throw CancellationError()
        }
        let agent = Agent(
            name: "test",
            instructions: "Help",
            model: .openai(.gpt55),
            tools: [first, second],
            configuration: configuration,
            context: (),
        )
        await #expect(throws: CancellationError.self) {
            if useConversation {
                agent.conversation.addUserMessage("act")
                _ = try await agent.conversation.continueConversation(using: .openai(.gpt55), tools: [first, second])
            } else {
                _ = try await agent.execute("act")
            }
        }
        let results = agent.messages.flatMap(\.content).compactMap { part -> AgentToolResult? in
            if case let .toolResult(result) = part {
                return result
            }
            return nil
        }
        #expect(results.first?.result.stringValue == "created")
        #expect(results.last?.isError == true)
    }

    @Test
    func `GenerateText preserves typed tool failures`() async throws {
        let call = AgentToolCall(id: "call-failure", name: "failing_tool", arguments: [:])
        let providerResponse = ProviderResponse(
            text: "",
            finishReason: .toolCalls,
            toolCalls: [call],
            assistantMessages: [ModelMessage(role: .assistant, content: [.toolCall(call)])],
        )
        let configuration = TachikomaConfiguration(loadFromEnvironment: false)
        configuration.setProviderFactoryOverride { _, _ in FailureProvider(response: providerResponse) }
        let failure = AgentToolExecutionFailure(
            message: "Background action denied",
            content: [AnyAgentToolValue(string: "Background action denied")],
            structuredValue: AnyAgentToolValue(object: ["code": AnyAgentToolValue(string: "denied")]),
            metadata: AnyAgentToolValue(object: ["retrySafe": AnyAgentToolValue(bool: false)]),
        )
        let tool = AgentTool(
            name: "failing_tool",
            description: "Fail with structured context",
            parameters: AgentToolParameters(),
        ) { _ in
            throw failure
        }

        let result = try await generateText(
            model: .openai(.gpt55),
            messages: [.user("run")],
            tools: [tool],
            maxSteps: 1,
            configuration: configuration,
        )

        let toolResult = try #require(result.steps.first?.toolResults.first)
        #expect(toolResult.isError == true)
        #expect(toolResult.failure == failure)
        #expect(toolResult.result == failure.resultValue)
        #expect(result.messages.contains { message in
            message.content.contains { part in
                if case let .toolResult(messageResult) = part {
                    return messageResult == toolResult
                }
                return false
            }
        })
    }

    @Test
    func `GenerateText rethrows tool cancellation before the next step`() async {
        let call = AgentToolCall(id: "call-cancel", name: "slow_tool", arguments: [:])
        let provider = StepProvider(responses: [
            ProviderResponse(
                text: "",
                finishReason: .toolCalls,
                toolCalls: [call],
                assistantMessages: [ModelMessage(role: .assistant, content: [.toolCall(call)])],
            ),
            ProviderResponse(text: "should-not-run", finishReason: .stop),
        ])
        let configuration = TachikomaConfiguration(loadFromEnvironment: false)
        configuration.setProviderFactoryOverride { _, _ in provider }
        let tool = AgentTool(
            name: "slow_tool",
            description: "Stops when the caller cancels",
            parameters: AgentToolParameters(),
        ) { _ in
            throw CancellationError()
        }

        await #expect(throws: CancellationError.self) {
            try await generateText(
                model: .openai(.gpt55),
                messages: [.user("run")],
                tools: [tool],
                maxSteps: 2,
                configuration: configuration,
            )
        }
        #expect(provider.callCount == 1)
    }

    @Test
    func `GenerateText records an error result for an unknown tool`() async throws {
        let call = AgentToolCall(id: "call-missing", name: "missing_tool", arguments: [:])
        let provider = StepProvider(responses: [
            ProviderResponse(
                text: "",
                finishReason: .toolCalls,
                toolCalls: [call],
                assistantMessages: [ModelMessage(role: .assistant, content: [.toolCall(call)])],
            ),
            ProviderResponse(text: "done", finishReason: .stop),
        ])
        let configuration = TachikomaConfiguration(loadFromEnvironment: false)
        configuration.setProviderFactoryOverride { _, _ in provider }
        let tool = AgentTool(
            name: "other_tool",
            description: "Registered tool that is not called",
            parameters: AgentToolParameters(),
        ) { _ in
            AnyAgentToolValue(string: "unused")
        }

        let result = try await generateText(
            model: .openai(.gpt55),
            messages: [.user("run")],
            tools: [tool],
            maxSteps: 2,
            configuration: configuration,
        )

        #expect(result.text == "done")
        #expect(provider.callCount == 2)
        let followUp = try #require(provider.requests.last)
        #expect(followUp.messages.contains { message in
            message.content.contains { part in
                if case let .toolResult(toolResult) = part {
                    return toolResult.toolCallId == "call-missing" && toolResult.isError
                }
                return false
            }
        })
    }
}

private final class StepProvider: ModelProvider, @unchecked Sendable {
    let modelId = "step-provider"
    let baseURL: String? = nil
    let apiKey: String? = nil
    let capabilities = ModelCapabilities()
    private let lock = NSLock()
    private let responses: [ProviderResponse]
    private var recordedRequests: [ProviderRequest] = []
    private let cancelAfterResponses: Bool

    init(responses: [ProviderResponse], cancelAfterResponses: Bool = false) {
        self.responses = responses
        self.cancelAfterResponses = cancelAfterResponses
    }

    func generateText(request: ProviderRequest) async throws -> ProviderResponse {
        try self.record(request)
    }

    private func record(_ request: ProviderRequest) throws -> ProviderResponse {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.recordedRequests.append(request)
        let index = self.recordedRequests.count - 1
        if index < self.responses.count {
            return self.responses[index]
        }
        if self.cancelAfterResponses {
            throw CancellationError()
        }
        return self.responses[self.responses.count - 1]
    }

    func streamText(request _: ProviderRequest) async throws -> AsyncThrowingStream<TextStreamDelta, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }

    var callCount: Int {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.recordedRequests.count
    }

    var requests: [ProviderRequest] {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.recordedRequests
    }
}

private struct FailureProvider: ModelProvider {
    let response: ProviderResponse
    let modelId = "failure-provider"
    let baseURL: String? = nil
    let apiKey: String? = nil
    let capabilities = ModelCapabilities()

    func generateText(request _: ProviderRequest) async throws -> ProviderResponse {
        self.response
    }

    func streamText(request _: ProviderRequest) async throws -> AsyncThrowingStream<TextStreamDelta, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }
}
