import Foundation
import TachikomaAgent
import Testing
@_spi(AgentRuntime)
@testable import Tachikoma

struct StreamTextMaxStepsTests {
    @Test(arguments: [false, true])
    func `provider events after a terminal event fail before tool dispatch`(toolRound: Bool) async throws {
        let counter = ToolExecutionCounter()
        let call = AgentToolCall(id: "first", name: "lookup", arguments: [:])
        let late = AgentToolCall(id: "late", name: "lookup", arguments: [:])
        let provider = ScriptedStreamProvider(scripts: [
            [
                toolRound ? .tool(call) : .text("visible"),
                .done(finishReason: toolRound ? .toolCalls : .stop),
                .tool(late),
            ],
            [.text("follow-up"), .done(finishReason: .stop)],
        ])
        let tool = AgentTool(name: "lookup", description: "action", parameters: AgentToolParameters()) { _ in
            counter.increment()
            return AnyAgentToolValue(string: "unexpected")
        }
        let result = try await streamText(
            model: .custom(provider: provider), provider: provider, messages: [.user("act")], tools: [tool],
            maxSteps: 2, configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        var receivedTerminal = false
        do {
            for try await delta in result.stream {
                if delta.type == .done {
                    receivedTerminal = true
                }
            }
            Issue.record("Expected post-terminal rejection")
        } catch {
            #expect(error.localizedDescription.contains("after its terminal event"))
        }
        #expect(!receivedTerminal)
        #expect(counter.current == 0)
        #expect(provider.recordedRequests().count == 1)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["direct", "any", "all"])
    func `shared settings do not share a streaming token counter`(wrapper: String) async throws {
        let tokenLimit = TokenCountStopCondition(maxTokens: 3)
        let condition: any StopCondition = switch wrapper {
        case "any": AnyStopCondition(NeverStopCondition(), tokenLimit)
        case "all": AllStopCondition(PredicateStopCondition { _, _ in true }, tokenLimit)
        default: tokenLimit
        }
        let settings = GenerationSettings(stopConditions: condition)
        let fixture = Self.makeFixture()
        let provider = ScriptedStreamProvider(scripts: [
            [
                .text("a"),
                .text("b"),
                .text("c"),
                .tool(AgentToolCall(id: "one", name: "lookup", arguments: [:])),
                .done(finishReason: .toolCalls),
            ],
            [.text("done"), .done(finishReason: .stop)],
        ])
        let gate = ContinuationGate()
        let first = try await streamText(
            model: .custom(provider: provider),
            provider: provider,
            messages: [.user("act")],
            tools: [fixture.tool],
            settings: settings,
            maxSteps: 2,
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        .tap { delta in
            if delta.content == "b" {
                let _: String = await withCheckedContinuation { continuation in
                    gate.store { continuation.resume(returning: $0) }
                }
            }
        }
        let consumer = Task { try await Self.collect(first) }
        await gate.waitUntilStored()
        let secondProvider = ScriptedStreamProvider(scripts: [[.text("x"), .done(finishReason: .stop)]])
        let second = try await streamText(
            model: .custom(provider: secondProvider),
            provider: secondProvider,
            messages: [.user("other")],
            settings: settings,
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        _ = try await Self.collect(second)
        gate.resume("continue")
        _ = try await consumer.value
        #expect(fixture.counter.current == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func `explicit cancellation stops retained streams between reads`() async throws {
        let fixture = Self.makeFixture()
        let gate = ContinuationGate()
        let result = try await streamText(
            model: .custom(provider: fixture.provider),
            provider: fixture.provider,
            messages: [.user("act")],
            tools: [fixture.tool],
            maxSteps: 2,
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        .tap { delta in
            if delta.type == .toolCall {
                let _: String = await withCheckedContinuation { continuation in
                    gate.store { continuation.resume(returning: $0) }
                }
            }
        }
        var iterator = result.stream.makeAsyncIterator()
        let first = try await iterator.next()
        #expect(first?.type == .textDelta)
        await gate.waitUntilStored()
        result.cancel()
        gate.resume("continue")
        await result.waitForCompletion()
        #expect(fixture.counter.current == 0)
        #expect(fixture.provider.recordedRequests().count == 1)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["filter", "tap", "stop"])
    func `discarding unread late transforms preserves active generation`(operation: String) async throws {
        let fixture = Self.makeFixture()
        let gate = ContinuationGate()
        let result = try await streamText(
            model: .custom(provider: fixture.provider), provider: fixture.provider, messages: [.user("act")],
            tools: [fixture.tool], maxSteps: 2, configuration: TachikomaConfiguration(loadFromEnvironment: false),
        ).tap { delta in
            if delta.type == .toolCall {
                let _: String = await withCheckedContinuation { continuation in
                    gate.store { continuation.resume(returning: $0) }
                }
            }
        }
        var iterator = result.stream.makeAsyncIterator()
        #expect(try await iterator.next()?.content == "Checking")
        await gate.waitUntilStored()
        var unused: StreamTextResult? = switch operation {
        case "tap": result.tap { _ in }
        case "stop": result.stopOnString("never")
        default: result.filter { _ in true }
        }
        #expect(unused != nil)
        try await Task.sleep(for: .milliseconds(50))
        unused = nil
        gate.resume("continue")
        var text = ""
        while let delta = try await iterator.next() {
            text += delta.content ?? ""
        }
        #expect(text == "Sunny")
        #expect(fixture.counter.current == 1)
    }

    @Test
    func `late stop helper limits remaining output`() async throws {
        let provider = ScriptedStreamProvider(scripts: [
            [.text("first"), .text("END"), .text("after"), .done(finishReason: .stop)],
        ])
        let result = try await streamText(
            model: .custom(provider: provider), provider: provider, messages: [.user("act")],
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        var iterator = result.stream.makeAsyncIterator()
        #expect(try await iterator.next()?.content == "first")
        let deltas = try await Self.collect(result.stopOnString("END"))
        #expect(deltas.compactMap(\.content) == ["END"])
    }

    @Test
    func `late filter and tap transform remaining output`() async throws {
        let provider = ScriptedStreamProvider(scripts: [
            [
                .text("first"),
                .text("discard"),
                .text("keep"),
                .done(finishReason: .stop),
            ],
        ])
        let result = try await streamText(
            model: .custom(provider: provider), provider: provider, messages: [.user("act")],
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        var iterator = result.stream.makeAsyncIterator()
        #expect(try await iterator.next()?.content == "first")
        let tapped = ToolExecutionCounter()
        let remainder = result.filter { $0.content != "discard" }.tap { _ in tapped.increment() }
        let deltas = try await Self.collect(remainder)
        #expect(deltas.compactMap(\.content) == ["keep"])
        #expect(tapped.current == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func `explicit cancellation lets started streams drain action results`() async throws {
        let gate = ContinuationGate()
        let provider = ScriptedStreamProvider(scripts: [
            [
                .text("first"),
                .tool(AgentToolCall(id: "one", name: "action", arguments: [:])),
                .done(finishReason: .toolCalls),
            ],
        ])
        let tool = AgentTool(name: "action", description: "action", parameters: AgentToolParameters()) { _ in
            let value: String = await withCheckedContinuation { continuation in
                gate.store { continuation.resume(returning: $0) }
            }
            return AnyAgentToolValue(string: value)
        }
        let result = try await streamText(
            model: .custom(provider: provider), provider: provider, messages: [.user("act")], tools: [tool],
            maxSteps: 2,
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        var iterator = result.stream.makeAsyncIterator()
        #expect(try await iterator.next()?.content == "first")
        await gate.waitUntilStored()
        result.cancel()
        gate.resume("completed")
        await result.waitForCompletion()
        var results: [AgentToolResult] = []
        do {
            while let delta = try await iterator.next() {
                if let action = delta.toolResult {
                    results.append(action)
                }
            }
        } catch is CancellationError {}
        #expect(results.first?.result.stringValue == "completed")
        #expect(provider.recordedRequests().count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func `tool results arrive before later tools complete`() async throws {
        let gate = ContinuationGate()
        let observed = ToolExecutionCounter()
        let provider = ScriptedStreamProvider(scripts: [
            [
                .tool(AgentToolCall(id: "one", name: "first", arguments: [:])),
                .tool(AgentToolCall(id: "two", name: "approval", arguments: [:])),
                .done(finishReason: .toolCalls),
            ],
            [.done(finishReason: .stop)],
        ])
        let first = AgentTool(name: "first", description: "first", parameters: AgentToolParameters()) { _ in
            AnyAgentToolValue(string: "created")
        }
        let second = AgentTool(name: "approval", description: "approval", parameters: AgentToolParameters()) { _ in
            let value: String = await withCheckedContinuation { continuation in
                gate.store { continuation.resume(returning: $0) }
            }
            return AnyAgentToolValue(string: value)
        }
        let result = try await streamText(
            model: .custom(provider: provider), provider: provider, messages: [.user("act")],
            tools: [first, second], maxSteps: 2, configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        let consumer = Task {
            for try await delta in result.stream where delta.toolResult?.toolCallId == "one" {
                observed.increment()
            }
        }
        await gate.waitUntilStored()
        try await Task.sleep(for: .milliseconds(100))
        #expect(observed.current == 1)
        gate.resume("approved")
        try await consumer.value
        #expect(observed.current == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func `buffered agent delivers tool calls while execution is waiting`() async throws {
        let gate = ContinuationGate()
        let observed = ToolExecutionCounter()
        let provider = ScriptedStreamProvider(scripts: [
            [.tool(AgentToolCall(id: "one", name: "approval", arguments: [:])), .done(finishReason: .toolCalls)],
            [.text("approved"), .done(finishReason: .stop)],
        ])
        let tool = AgentTool(name: "approval", description: "approval", parameters: AgentToolParameters()) { _ in
            let value: String = await withCheckedContinuation { continuation in
                gate.store { continuation.resume(returning: $0) }
            }
            return AnyAgentToolValue(string: value)
        }
        let configuration = TachikomaConfiguration(loadFromEnvironment: false)
        configuration.setProviderFactoryOverride { _, _ in provider }
        let agent = Agent(
            name: "test", instructions: "Help", model: .custom(provider: provider), tools: [tool],
            settings: GenerationSettings(streamBuffering: .untilTerminal), configuration: configuration, context: (),
        )
        let consumer = Task {
            for try await delta in try await agent.stream("act") where delta.type == .toolCall {
                observed.increment()
            }
        }
        await gate.waitUntilStored()
        try await Task.sleep(for: .milliseconds(100))
        #expect(observed.current == 1)
        gate.resume("approved")
        try await consumer.value
    }

    @Test(.timeLimit(.minutes(1)))
    func `agent cancellation handle stops retained streams between reads`() async throws {
        let gate = ContinuationGate()
        let counter = ToolExecutionCounter()
        let provider = ScriptedStreamProvider(scripts: [
            [
                .text("Checking"),
                .tool(AgentToolCall(id: "one", name: "first", arguments: [:])),
                .tool(AgentToolCall(id: "two", name: "second", arguments: [:])),
                .done(finishReason: .toolCalls),
            ],
            [.done(finishReason: .stop)],
        ])
        let first = AgentTool(name: "first", description: "slow", parameters: AgentToolParameters()) { _ in
            let value: String = await withCheckedContinuation { continuation in
                gate.store { continuation.resume(returning: $0) }
            }
            return AnyAgentToolValue(string: value)
        }
        let second = AgentTool(name: "second", description: "action", parameters: AgentToolParameters()) { _ in
            counter.increment()
            return AnyAgentToolValue(string: "unexpected")
        }
        let configuration = TachikomaConfiguration(loadFromEnvironment: false)
        configuration.setProviderFactoryOverride { _, _ in provider }
        let agent = Agent(
            name: "test", instructions: "Help", model: .custom(provider: provider),
            tools: [first, second], configuration: configuration, context: (),
        )
        let result = try await agent.streamResult("act")
        var iterator = result.stream.makeAsyncIterator()
        #expect(try await iterator.next()?.type == .textDelta)
        await gate.waitUntilStored()
        result.cancel()
        gate.resume("completed late")
        var delivered: [AgentToolResult] = []
        do {
            while let delta = try await iterator.next() {
                if let result = delta.toolResult {
                    delivered.append(result)
                }
            }
        } catch is CancellationError {}
        #expect(delivered.first?.result.stringValue == "completed late")
        #expect(counter.current == 0)
        #expect(provider.recordedRequests().count == 1)
        for try await _ in try await agent.stream("next turn") {}
        #expect(Self.toolResultStrings(in: agent.messages).contains("completed late"))
    }

    @Test(.timeLimit(.minutes(1)))
    func `an unread agent stream does not reserve the conversation`() async throws {
        let fixture = Self.makeFixture()
        let configuration = TachikomaConfiguration(loadFromEnvironment: false)
        configuration.setProviderFactoryOverride { _, _ in fixture.provider }
        let agent = Agent(
            name: "test",
            instructions: "Help",
            model: .custom(provider: fixture.provider),
            tools: [fixture.tool],
            configuration: configuration,
            context: (),
        )
        var unread: AsyncThrowingStream<TextStreamDelta, Error>? = try await agent.stream("unread turn")
        #expect(unread != nil)
        let created = ToolExecutionCounter()
        let next = Task {
            let stream = try await agent.stream("next turn")
            created.increment()
            return stream
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(created.current == 1)
        unread = nil
        let stream = try await next.value
        for try await _ in stream {}
        #expect(!agent.messages.contains { $0.content.contains(.text("unread turn")) })
    }

    @Test
    func `unread generated streams do not open the provider`() async throws {
        let fixture = Self.makeFixture()
        let result = try await streamText(
            model: .custom(provider: fixture.provider),
            provider: fixture.provider,
            messages: [.user("act")],
            tools: [fixture.tool],
            maxSteps: 2,
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        #expect(fixture.provider.recordedRequests().isEmpty)
        _ = try await Self.collect(result)
        #expect(fixture.provider.recordedRequests().count == 2)
    }

    @Test
    func `holding an unread stream does not age a request that has not started`() async throws {
        let clock = ManualTestClock()
        let provider = ScriptedStreamProvider(scripts: [[.text("a"), .text("b"), .done(finishReason: .stop)]])
        let result = try await streamText(
            model: .custom(provider: provider),
            provider: provider,
            messages: [.user("act")],
            settings: GenerationSettings(
                stopConditions: TimeoutStopCondition(timeout: 1) { clock.now },
                streamBuffering: .untilTerminal,
            ),
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        clock.advance(by: 10)
        #expect(try await result.fullText() == "ab")
    }

    @Test(arguments: [false, true], [false, true])
    func `all conditions count deltas even before another child matches`(buffered: Bool, nested: Bool) async throws {
        let fixture = Self.makeFixture()
        let provider = ScriptedStreamProvider(scripts: [
            [
                .text("abcdefgh"),
                .text("END"),
                .tool(AgentToolCall(id: "one", name: "lookup", arguments: [:])),
                .done(finishReason: .toolCalls),
            ],
            [.text("done"), .done(finishReason: .stop)],
        ])
        let tokenLimit = TokenCountStopCondition(maxTokens: 2)
        let condition: any StopCondition = nested
            ? AllStopCondition(
                AnyStopCondition(PredicateStopCondition { _, delta in delta == "abcdefgh" }, tokenLimit),
                StringStopCondition("END"),
            )
            : AllStopCondition(StringStopCondition("END"), tokenLimit)
        let result = try await streamText(
            model: .custom(provider: provider),
            provider: provider,
            messages: [.user("act")],
            tools: [fixture.tool],
            settings: GenerationSettings(
                streamBuffering: buffered ? .untilTerminal :
                    .incremental,
            ),
            maxSteps: 2,
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        .stopWhen(condition)
        _ = try await Self.collect(result)
        #expect(fixture.counter.current == 0)
    }

    @Test(arguments: [false, true])
    func `settings timeout includes initial provider opening`(filtered: Bool) async throws {
        let clock = ManualTestClock()
        let fixture = Self.makeFixture()
        fixture.provider.setOnOpen { clock.advance(by: 2) }
        let result = try await streamText(
            model: .custom(provider: fixture.provider),
            provider: fixture.provider,
            messages: [.user("act")],
            tools: [fixture.tool],
            settings: GenerationSettings(stopConditions: TimeoutStopCondition(timeout: 1) {
                clock.now
            }),
            maxSteps: 2,
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        _ = try await Self.collect(filtered ? result.filter { _ in true } : result)
        #expect(fixture.counter.current == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func `discarding an unread agent stream releases its conversation`() async throws {
        let fixture = Self.makeFixture()
        let configuration = TachikomaConfiguration(loadFromEnvironment: false)
        configuration.setProviderFactoryOverride { _, _ in fixture.provider }
        let agent = Agent(
            name: "test",
            instructions: "Help",
            model: .custom(provider: fixture.provider),
            tools: [fixture.tool],
            configuration: configuration,
            context: (),
        )
        var unread: AsyncThrowingStream<TextStreamDelta, Error>? = try await agent.stream("act")
        #expect(unread != nil)
        unread = nil
        try await agent.conversation.acquireContinuationLock()
        await agent.conversation.releaseContinuationLock()
        #expect(fixture.counter.current == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func `agent defers tools until the returned stream is consumed`() async throws {
        let fixture = Self.makeFixture()
        let configuration = TachikomaConfiguration(loadFromEnvironment: false)
        configuration.setProviderFactoryOverride { _, _ in fixture.provider }
        let agent = Agent(
            name: "test",
            instructions: "Help",
            model: .custom(provider: fixture.provider),
            tools: [fixture.tool],
            configuration: configuration,
            context: (),
        )
        let stream = try await agent.stream("act")
        try await Task.sleep(for: .milliseconds(50))
        #expect(fixture.counter.current == 0)
        for try await _ in stream {}
        #expect(fixture.counter.current == 1)
    }

    @Test(arguments: ["direct", "any", "all"])
    func `buffered timeout retains text that arrived before the deadline`(wrapper: String) async throws {
        let clock = ManualTestClock()
        let provider = ScriptedStreamProvider(scripts: [[.text("a"), .text("b"), .done(finishReason: .stop)]]) {
            if $0 == 2 {
                clock.advance(by: 2)
            }
        }
        let timeout = TimeoutStopCondition(timeout: 1) { clock.now }
        let condition: any StopCondition = switch wrapper {
        case "any": AnyStopCondition(timeout)
        case "all": AllStopCondition(timeout, PredicateStopCondition { _, _ in true })
        default: timeout
        }
        let result = try await streamText(
            model: .custom(provider: provider),
            provider: provider,
            messages: [.user("act")],
            settings: GenerationSettings(streamBuffering: .untilTerminal),
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        .stopWhen(condition)
        #expect(try await result.fullText() == "ab")
    }

    @Test(.timeLimit(.minutes(1)))
    func `cancellation during a dispatch predicate skips the tool`() async {
        let fixture = Self.makeFixture()
        let checks = ToolExecutionCounter()
        let gate = ContinuationGate()
        let task = Task {
            let result = try await streamText(
                model: .custom(provider: fixture.provider),
                provider: fixture.provider,
                messages: [.user("act")],
                tools: [fixture.tool],
                maxSteps: 2,
                configuration: TachikomaConfiguration(loadFromEnvironment: false),
            )
            .stopWhen(PredicateStopCondition { _, delta in
                guard delta == nil else { return false }
                checks.increment()
                if checks.current == 2 {
                    return await withCheckedContinuation { continuation in
                        gate.store { _ in continuation.resume(returning: false) }
                    }
                }
                return false
            })
            _ = try? await Self.collect(result)
            await result.waitForCompletion()
        }
        await gate.waitUntilStored()
        task.cancel()
        gate.resume("continue")
        _ = try? await task.value
        #expect(fixture.counter.current == 0)
    }

    @Test
    func `generation stop conditions remain effective before mapping`() async throws {
        let fixture = Self.makeFixture()
        let result = try await streamText(
            model: .custom(provider: fixture.provider),
            provider: fixture.provider,
            messages: [.user("act")],
            tools: [fixture.tool],
            maxSteps: 2,
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        .stopOnString("Checking").map(\.self)
        for try await _ in result {}
        #expect(fixture.counter.current == 0)
    }

    @Test
    func `token budget spans tool round boundaries`() async throws {
        let fixture = Self.makeFixture()
        let provider = ScriptedStreamProvider(scripts: [
            [
                .text("a"),
                .text("b"),
                .tool(AgentToolCall(id: "one", name: "lookup", arguments: [:])),
                .done(finishReason: .toolCalls),
            ],
            [.text("c"), .text("d"), .done(finishReason: .stop)],
        ])
        let original = try await streamText(
            model: .custom(provider: provider),
            provider: provider,
            messages: [.user("act")],
            tools: [fixture.tool],
            maxSteps: 2,
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        let result = original.stopAfterTokens(3)
        let deltas = try await Self.collect(result)
        #expect(deltas.compactMap { $0.type == .textDelta ? $0.content : nil }.joined() == "abc")
        #expect(deltas.last?.finishReason == .stop)
    }

    @Test(arguments: [1, 2])
    func `deadline after a completed action stops pending work`(callCount: Int) async throws {
        let clock = ManualTestClock()
        let counter = ToolExecutionCounter()
        let tool = AgentTool(name: "lookup", description: "Lookup", parameters: AgentToolParameters()) { _ in
            counter.increment()
            clock.advance(by: 2)
            return AnyAgentToolValue(string: "completed")
        }
        let calls = (0..<callCount).map { AgentToolCall(id: "call-\($0)", name: "lookup", arguments: [:]) }
        let provider = ScriptedStreamProvider(scripts: [
            calls.map { .tool($0) } + [.done(finishReason: .toolCalls)],
            [.text("continued"), .done(finishReason: .stop)],
        ])
        let original = try await streamText(
            model: .custom(provider: provider),
            provider: provider,
            messages: [.user("act")],
            tools: [tool],
            maxSteps: 2,
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        let result = original.stopWhen(TimeoutStopCondition(timeout: 1) { clock.now })
        let deltas = try await Self.collect(result)
        #expect(counter.current == 1)
        #expect(provider.recordedRequests().count == 1)
        #expect(deltas.compactMap(\.toolResult).count == callCount)
        #expect(deltas.compactMap(\.toolResult).first?.isError == false)
        #expect(deltas.last?.finishReason == .stop)
    }

    @Test(arguments: [0, 1, 2])
    func `unused derived streams do not modify the original`(modifier: Int) async throws {
        let fixture = Self.makeFixture()
        let callbacks = ToolExecutionCounter()
        let original = try await streamText(
            model: .custom(provider: fixture.provider),
            provider: fixture.provider,
            messages: [.user("act")],
            tools: [fixture.tool],
            maxSteps: 2,
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        let derived: StreamTextResult = switch modifier {
        case 0: original.filter { _ in false }
        case 1: original.tap { _ in callbacks.increment() }
        default: original.stopOnString("Checking")
        }
        let deltas = try await Self.collect(original)
        withExtendedLifetime(derived) {}
        #expect(deltas.contains { $0.content == "Checking" })
        #expect(fixture.counter.current == 1)
        #expect(callbacks.current == 0)
    }

    @Test(arguments: [false, true])
    func `timeout includes waiting for the first provider delta`(buffered: Bool) async throws {
        let clock = ManualTestClock()
        let fixture = Self.makeFixture()
        let provider = ScriptedStreamProvider(scripts: [
            [
                .reasoning("thought"),
                .tool(AgentToolCall(id: "one", name: "lookup", arguments: [:])),
                .done(finishReason: .toolCalls),
            ],
            [.text("done"), .done(finishReason: .stop)],
        ], onRead: nil) { clock.advance(by: 10) }
        let original = try await streamText(
            model: .custom(provider: provider),
            provider: provider,
            messages: [.user("act")],
            tools: [fixture.tool],
            settings: GenerationSettings(
                streamBuffering: buffered ? .untilTerminal :
                    .incremental,
            ),
            maxSteps: 2,
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        let result = original.stopWhen(TimeoutStopCondition(timeout: 1) { clock.now })
        _ = try await Self.collect(result)
        #expect(fixture.counter.current == 0)
    }

    @Test
    func `dispatch predicates preserve natural truncation`() async throws {
        let provider = ScriptedStreamProvider(scripts: [[.text("partial"), .done(finishReason: .length)]])
        let original = try await streamText(
            model: .custom(provider: provider),
            provider: provider,
            messages: [.user("act")],
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        let result = original.stopWhen(PredicateStopCondition { _, delta in delta == nil })
        let deltas = try await Self.collect(result)
        #expect(deltas.last?.finishReason == .length)
    }

    @Test(arguments: [false, true])
    func `stop predicates guard tool-only rounds`(buffered: Bool) async throws {
        let fixture = Self.makeFixture()
        let provider = ScriptedStreamProvider(scripts: [
            [
                .reasoning("thought"), .tool(AgentToolCall(id: "one", name: "lookup", arguments: [:])),
                .done(finishReason: .toolCalls),
            ],
            [.text("done"), .done(finishReason: .stop)],
        ])
        let original = try await streamText(
            model: .custom(provider: provider),
            provider: provider,
            messages: [.user("act")],
            tools: [fixture.tool],
            settings: GenerationSettings(streamBuffering: buffered ? .untilTerminal : .incremental),
            maxSteps: 2,
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        let result = original.stopWhen(PredicateStopCondition { _, _ in true })
        _ = try await Self.collect(result)
        #expect(fixture.counter.current == 0)
    }

    @Test(arguments: [false, true])
    func `chained stop predicates see filtered text`(buffered: Bool) async throws {
        let fixture = Self.makeFixture()
        let provider = ScriptedStreamProvider(scripts: [
            [
                .text("EN", channel: .final), .text("hidden", channel: .analysis), .text("D", channel: .final),
                .tool(AgentToolCall(id: "one", name: "lookup", arguments: [:])), .done(finishReason: .toolCalls),
            ],
            [.text("done"), .done(finishReason: .stop)],
        ])
        let original = try await streamText(
            model: .custom(provider: provider),
            provider: provider,
            messages: [.user("act")],
            tools: [fixture.tool],
            settings: GenerationSettings(streamBuffering: buffered ? .untilTerminal : .incremental),
            maxSteps: 2,
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        let result = original.filter { $0.channel != .analysis }.stopOnString("END")
        let deltas = try await Self.collect(result)
        #expect(fixture.counter.current == 0)
        #expect(!deltas.contains { $0.content == "hidden" })
        #expect(deltas.last?.finishReason == .stop)
    }

    @Test
    func `buffered refusal does not reach tap callbacks`() async throws {
        let calls = ToolExecutionCounter()
        let provider = ScriptedStreamProvider(scripts: [[.text("unsafe"), .done(finishReason: .contentFilter)]])
        let original = try await streamText(
            model: .custom(provider: provider),
            provider: provider,
            messages: [.user("act")],
            settings: GenerationSettings(streamBuffering: .untilTerminal),
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        let result = original.tap {
            if $0.type == .textDelta {
                calls.increment()
            }
        }
        _ = try await Self.collect(result)
        #expect(calls.current == 0)
    }

    @Test(arguments: [0, 1, 2, 3], [false, true])
    func `public stop helpers prevent tool side effects`(modifier: Int, buffered: Bool) async throws {
        let fixture = Self.makeFixture()
        let original = try await streamText(
            model: .custom(provider: fixture.provider),
            provider: fixture.provider,
            messages: [.user("act")],
            tools: [fixture.tool],
            settings: GenerationSettings(
                streamBuffering: buffered ? .untilTerminal :
                    .incremental,
            ),
            maxSteps: 2,
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        let result: StreamTextResult = switch modifier {
        case 0: original.stopWhen(DelayedStopCondition())
        case 1: original.stopOnString("Checking")
        case 2: original.filter { _ in true }.stopOnString("Checking")
        default: original.tap { _ in }.stopWhen(DelayedStopCondition())
        }
        try await Task.sleep(for: .milliseconds(20))
        #expect(fixture.counter.current == 0)
        let deltas = try await Self.collect(result)
        #expect(fixture.counter.current == 0)
        #expect(fixture.provider.recordedRequests().count == 1)
        #expect(deltas.last?.finishReason == .stop)
    }

    @Test(.timeLimit(.minutes(1)))
    func `cancelled first-round text is not saved as a complete response`() async throws {
        let provider = PartialStreamProvider()
        defer { provider.finish() }
        let configuration = TachikomaConfiguration(loadFromEnvironment: false)
        configuration.setProviderFactoryOverride { _, _ in provider }
        let agent = Agent(
            name: "test",
            instructions: "Help",
            model: .custom(provider: provider),
            configuration: configuration,
            context: (),
        )
        let received = ContinuationGate()
        let consumer = Task {
            for try await delta in try await agent.stream("request") {
                if delta.content == "partial" {
                    received.store { _ in }
                }
            }
        }
        await received.waitUntilStored()
        consumer.cancel()
        _ = try? await consumer.value
        try await agent.conversation.acquireContinuationLock()
        #expect(!agent.messages.contains { $0.content.contains(.text("partial")) })
        await agent.conversation.releaseContinuationLock()
    }

    @Test(arguments: ["full", "namespace", "recipient", "ambiguous", "unknown"])
    func `qualified tool calls select only an unambiguous matching tool`(mode: String) async throws {
        let counts = ToolCallCounter()
        let first = AgentTool(
            name: "lookup",
            description: "First",
            parameters: AgentToolParameters(),
            namespace: "first",
            recipient: "alpha",
        ) { _ in
            counts.increment("first")
            return AnyAgentToolValue(string: "first")
        }
        let second = AgentTool(
            name: "lookup",
            description: "Second",
            parameters: AgentToolParameters(),
            namespace: "second",
            recipient: "beta",
        ) { _ in
            counts.increment("second")
            return AnyAgentToolValue(string: "second")
        }
        let namespace: String? = switch mode {
        case "full", "namespace": "second"
        case "unknown": "missing"
        default: nil
        }
        let recipient: String? = mode == "full" || mode == "recipient" ? "beta" : nil
        let call = AgentToolCall(id: "one", name: "lookup", arguments: [:], namespace: namespace, recipient: recipient)
        let provider = ScriptedStreamProvider(scripts: [
            [.tool(call), .done(finishReason: .toolCalls)], [.text("done"), .done(finishReason: .stop)],
        ])
        let result = try await streamText(
            model: .custom(provider: provider),
            provider: provider,
            messages: [.user("act")],
            tools: [first, second],
            maxSteps: 2,
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        let deltas = try await Self.collect(result)
        let expectedError = mode == "ambiguous" || mode == "unknown"
        #expect(counts.count("first") == 0)
        #expect(counts.count("second") == (expectedError ? 0 : 1))
        #expect(deltas.compactMap(\.toolResult).first?.isError == expectedError)
    }

    @Test(arguments: [false, true])
    func `trailing reasoning stays before the next user turn`(hasVisibleText: Bool) async throws {
        let fixture = Self.makeFixture()
        var firstRound: [TextStreamDelta] = [
            .reasoning("thought", signature: "sig", type: "thinking"),
            .tool(AgentToolCall(id: "one", name: "lookup", arguments: [:])),
            .done(finishReason: .toolCalls),
        ]
        if hasVisibleText {
            firstRound.insert(.text("visible"), at: 0)
        }
        let provider = ScriptedStreamProvider(scripts: [firstRound])
        let configuration = TachikomaConfiguration(loadFromEnvironment: false)
        configuration.setAPIKey("local-anthropic", for: .anthropic)
        let result = try await streamText(
            model: .anthropic(.opus45),
            provider: provider,
            messages: [.user("act")],
            tools: [fixture.tool],
            maxSteps: 1,
            configuration: configuration,
        )
        _ = try await Self.collect(result)
        let messages = try #require(result.completedMessages)
        let metadata = try #require(messages.first { $0.channel == .thinking }?.metadata?.customData)
        let endpoint = try #require(metadata["tachikoma.reasoning.base_url"])
        let target = try AnthropicReasoningReplayTarget(
            provider: #require(metadata["tachikoma.reasoning.provider"]),
            modelId: #require(metadata["tachikoma.reasoning.model"]),
            endpointIdentity: endpoint,
            allowsLegacyUnknown: false,
        )
        let (_, converted) = try AnthropicMessageConversion.convertMessagesToAnthropic(
            messages + [.user("next")], thinkingEnabled: true, reasoningTarget: target,
        )
        #expect(converted.last?.role == "user")
        #expect(messages.last?.metadata?.customData?["tachikoma.internal.boundary"] == "reasoning_only")
    }

    @Test(arguments: [false, true], [false, true])
    func `buffered callers see completed actions before a failed follow-up`(
        throughAgent: Bool,
        refused: Bool,
    ) async throws {
        let fixture = Self.makeFixture()
        let provider = ScriptedStreamProvider(scripts: [
            [
                .text("Checking"),
                .tool(AgentToolCall(id: "one", name: "lookup", arguments: [:])),
                .done(finishReason: .toolCalls),
            ],
            refused ? [.text("unsafe"), .done(finishReason: .contentFilter)] : [.text("incomplete")],
        ])
        let configuration = TachikomaConfiguration(loadFromEnvironment: false)
        configuration.setProviderFactoryOverride { _, _ in provider }
        let settings = GenerationSettings(streamBuffering: .untilTerminal)
        let stream: AsyncThrowingStream<TextStreamDelta, Error>
        if throughAgent {
            let agent = Agent(
                name: "test",
                instructions: "Help",
                model: .openai(.gpt55),
                tools: [fixture.tool],
                settings: settings,
                configuration: configuration,
                context: (),
            )
            stream = try await agent.stream("act")
        } else {
            let result = try await streamText(
                model: .openai(.gpt55),
                provider: provider,
                messages: [.user("act")],
                tools: [fixture.tool],
                settings: settings,
                maxSteps: 2,
                configuration: configuration,
            )
            stream = result.stream
        }
        var deltas: [TextStreamDelta] = []
        do { for try await delta in stream {
            deltas.append(delta)
        } } catch { #expect(!refused) }
        #expect(deltas.contains { $0.type == .toolResult && $0.toolResult?.result.stringValue == "weather" })
        #expect(deltas.contains { $0.content == "Checking" })
        #expect(!deltas.contains { $0.content == "unsafe" || $0.content == "incomplete" })
    }

    @Test
    func `streamed text retains its channels in tool replay`() async throws {
        let fixture = Self.makeFixture()
        let provider = ScriptedStreamProvider(scripts: [
            [
                .text("thinking", channel: .thinking),
                .text("answer", channel: .final),
                .tool(AgentToolCall(id: "one", name: "lookup", arguments: [:])),
                .done(finishReason: .toolCalls),
            ],
            [.text("done"), .done(finishReason: .stop)],
        ])
        let configuration = TachikomaConfiguration(loadFromEnvironment: false)
        configuration.setProviderFactoryOverride { _, _ in provider }
        let agent = Agent(
            name: "test",
            instructions: "Help",
            model: .custom(provider: provider),
            tools: [fixture.tool],
            configuration: configuration,
            context: (),
        )
        for try await _ in try await agent.stream("act") {}
        #expect(agent.messages.contains { $0.channel == .thinking && Self.thinkingText($0) == "thinking" })
        let request = try #require(provider.recordedRequests().last)
        #expect(!request.messages.contains { Self.thinkingText($0).contains("thinking") })
        #expect(request.messages.contains { $0.channel == .final && Self.thinkingText($0) == "answer" })
    }

    @Test(.timeLimit(.minutes(1)))
    func `consumer cancellation waits for tool history before the next turn`() async throws {
        let gate = ContinuationGate()
        let provider = ScriptedStreamProvider(scripts: [
            [
                .tool(AgentToolCall(id: "one", name: "first", arguments: [:])),
                .tool(AgentToolCall(id: "two", name: "second", arguments: [:])),
                .done(finishReason: .toolCalls),
            ],
        ])
        let first = AgentTool(name: "first", description: "action", parameters: AgentToolParameters()) { _ in
            AnyAgentToolValue(string: "created")
        }
        let second = AgentTool(name: "second", description: "slow", parameters: AgentToolParameters()) { _ in
            let value: String = await withCheckedContinuation { continuation in
                gate.store { continuation.resume(returning: $0) }
            }
            return AnyAgentToolValue(string: value)
        }
        let configuration = TachikomaConfiguration(loadFromEnvironment: false)
        configuration.setProviderFactoryOverride { _, _ in provider }
        let agent = Agent(
            name: "test",
            instructions: "Help",
            model: .openai(.gpt55),
            tools: [first, second],
            configuration: configuration,
            context: (),
        )
        let consumer = Task {
            for try await _ in try await agent.stream("act") {}
        }
        await gate.waitUntilStored()
        consumer.cancel()
        _ = try? await consumer.value
        gate.resume("completed late")
        for try await _ in try await agent.stream("next") {}
        #expect(Self.toolResultStrings(in: agent.messages).contains("created"))
    }

    @Test
    func `agent retains a successful action when a later tool cancels`() async throws {
        let provider = ScriptedStreamProvider(scripts: [
            [
                .tool(AgentToolCall(id: "one", name: "first", arguments: [:])),
                .tool(AgentToolCall(id: "two", name: "second", arguments: [:])),
                .done(finishReason: .toolCalls),
            ],
        ])
        let first = AgentTool(name: "first", description: "action", parameters: AgentToolParameters()) { _ in
            AnyAgentToolValue(string: "created")
        }
        let second = AgentTool(name: "second", description: "cancel", parameters: AgentToolParameters()) { _ in
            throw CancellationError()
        }
        let configuration = TachikomaConfiguration(loadFromEnvironment: false)
        configuration.setProviderFactoryOverride { _, _ in provider }
        let agent = Agent(
            name: "test",
            instructions: "Help",
            model: .openai(.gpt55),
            tools: [first, second],
            settings: GenerationSettings(streamBuffering: .untilTerminal),
            configuration: configuration,
            context: (),
        )
        var delivered: [AgentToolResult] = []
        do {
            for try await delta in try await agent.stream("act") {
                if let result = delta.toolResult {
                    delivered.append(result)
                }
            }
            Issue.record("Expected cancellation")
        } catch is CancellationError {}
        #expect(delivered.first?.result.stringValue == "created")
        #expect(delivered.last?.isError == true)
        let results = agent.messages.flatMap(\.content).compactMap { part -> AgentToolResult? in
            if case let .toolResult(result) = part {
                return result
            }
            return nil
        }
        #expect(results.count == 2)
        #expect(results.first?.result.stringValue == "created")
        #expect(results.last?.isError == true)
    }

    @Test(arguments: [false, true])
    func `agent retains completed tool rounds when follow-up refuses or truncates`(refused: Bool) async throws {
        let fixture = Self.makeFixture()
        let provider = ScriptedStreamProvider(scripts: [
            [
                .reasoning("thought", signature: "sig"),
                .tool(AgentToolCall(id: "call-1", name: "lookup", arguments: [:])),
                .done(finishReason: .toolCalls),
            ],
            refused ? [.text("unsafe"), .done(finishReason: .contentFilter)] : [.text("partial")],
        ])
        let configuration = TachikomaConfiguration(loadFromEnvironment: false)
        configuration.setProviderFactoryOverride { _, _ in provider }
        let agent = Agent(
            name: "test",
            instructions: "Help",
            model: .openai(.gpt55),
            tools: [fixture.tool],
            configuration: configuration,
            context: (),
        )
        do {
            for try await _ in try await agent.stream("weather") {}
            #expect(refused)
        } catch { #expect(!refused) }
        #expect(Self.toolResultStrings(in: agent.messages) == ["weather"])
        #expect(agent.messages.contains { $0.channel == .thinking })
        #expect(!agent.messages.contains { $0.content.contains(.text("unsafe")) })
        #expect(!agent.messages.contains { $0.content.contains(.text("partial")) })
    }

    @Test
    func `agent preserves completed streaming tool history for its next turn`() async throws {
        let fixture = Self.makeFixture()
        let configuration = TachikomaConfiguration(loadFromEnvironment: false)
        configuration.setProviderFactoryOverride { _, _ in fixture.provider }
        let agent = Agent(
            name: "test",
            instructions: "Help",
            model: .openai(.gpt55),
            tools: [fixture.tool],
            configuration: configuration,
            context: (),
        )
        for try await _ in try await agent.stream("weather") {}
        #expect(Self.toolResultStrings(in: agent.messages) == ["weather"])
        for try await _ in try await agent.stream("details") {}
        let request = try #require(fixture.provider.recordedRequests().last)
        #expect(Self.toolResultStrings(in: request.messages) == ["weather"])
        #expect(request.messages.flatMap(\.content).contains { part in
            if case let .toolCall(call) = part {
                return call.id == "call-1"
            }
            return false
        })
    }

    @Test
    func `consecutive empty signed thinking blocks retain both signatures`() async throws {
        let fixture = Self.makeFixture()
        let provider = ScriptedStreamProvider(scripts: [
            [
                .reasoning("", signature: "sig-1", type: "thinking"),
                .reasoning("", signature: "sig-2", type: "thinking"),
                .tool(AgentToolCall(id: "call-1", name: "lookup", arguments: [:])),
                .done(finishReason: .toolCalls),
            ],
            [.text("done"), .done(finishReason: .stop)],
        ])
        let configuration = TachikomaConfiguration(loadFromEnvironment: false)
        configuration.setAPIKey("local-anthropic", for: .anthropic)
        let result = try await streamText(
            model: .anthropic(.opus45),
            provider: provider,
            messages: [.user("weather")],
            tools: [fixture.tool],
            maxSteps: 2,
            configuration: configuration,
        )
        _ = try await Self.collect(result)
        let followUp = try #require(provider.recordedRequests().dropFirst().first)
        let signatures = followUp.messages.filter { $0.channel == .thinking }.compactMap {
            $0.metadata?.customData?["anthropic.thinking.signature"]
        }
        #expect(signatures == ["sig-1", "sig-2"])
    }

    @Test
    func `stop conditions span provider rounds`() async throws {
        let fixture = Self.makeFixture()
        let call = AgentToolCall(id: "call-1", name: "lookup", arguments: [:])
        let provider = ScriptedStreamProvider(scripts: [
            [.text("ab"), .tool(call), .done(finishReason: .toolCalls)],
            [.text("c"), .text("tail"), .done(finishReason: .stop)],
        ])
        let result = try await streamText(
            model: .custom(provider: provider),
            provider: provider,
            messages: [.user("weather")],
            tools: [fixture.tool],
            settings: GenerationSettings(stopConditions: StringStopCondition("abc")),
            maxSteps: 2,
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        let deltas = try await Self.collect(result)
        #expect(deltas.compactMap(\.content).joined() == "abc")
        #expect(deltas.last?.finishReason == .stop)
    }

    @Test(arguments: [false, true])
    func `completed round usage survives a successful or truncated follow-up`(truncated: Bool) async throws {
        let fixture = Self.makeFixture()
        let call = AgentToolCall(id: "call-1", name: "lookup", arguments: [:])
        var followUp: [TextStreamDelta] = [.text("Sunny")]
        if !truncated {
            followUp.append(.done(usage: Usage(inputTokens: 17, outputTokens: 3), finishReason: .stop))
        }
        let provider = ScriptedStreamProvider(scripts: [
            [.tool(call), .done(usage: Usage(inputTokens: 11, outputTokens: 5), finishReason: .toolCalls)],
            followUp,
        ])
        let sessionID = UsageTracker.shared.startSession()
        defer { UsageTracker.shared.endSession(sessionID) }
        let result = try await streamText(
            model: .custom(provider: provider),
            provider: provider,
            messages: [.user("weather")],
            tools: [fixture.tool],
            maxSteps: 2,
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
            sessionId: sessionID,
        )
        do {
            let deltas = try await Self.collect(result)
            #expect(!truncated)
            #expect(deltas.last?.usage == Usage(inputTokens: 28, outputTokens: 8))
        } catch {
            #expect(truncated)
        }
        let session = try #require(UsageTracker.shared.getSession(sessionID))
        #expect(session.operations.count == (truncated ? 1 : 2))
        #expect(session.operations.first?.usage.inputTokens == 11)
        #expect(session.operations.first?.usage.outputTokens == 5)
    }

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
        let followUp = try #require(requests.dropFirst().first)
        #expect(Self.toolResultStrings(in: followUp.messages) == ["weather"])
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
        #expect(deltas.last?.usage == nil)
        #expect(fixture.counter.current == 0)
        #expect(fixture.provider.recordedRequests().count == 1)
    }

    @Test(arguments: [false, true])
    func `round limits remove orphaned reasoning but retain completed rounds`(hasText: Bool) async throws {
        let kept = ModelMessage.ContentPart.ReasoningContent(id: "keep", encryptedContent: "sealed-keep")
        let skipped = ModelMessage.ContentPart.ReasoningContent(id: "skip", encryptedContent: "sealed-skip")
        let firstCall = AgentToolCall(id: "one", name: "lookup", arguments: [:])
        let lastCall = AgentToolCall(id: "two", name: "lookup", arguments: [:])
        var lastRound: [TextStreamDelta] = [.reasoning(skipped)]
        if hasText {
            lastRound.append(.text("partial answer"))
        }
        lastRound += [.tool(lastCall), .done(finishReason: .toolCalls)]
        let provider = ScriptedStreamProvider(scripts: [
            [.reasoning(kept), .tool(firstCall), .done(finishReason: .toolCalls)], lastRound,
        ])
        let fixture = Self.makeFixture()
        let result = try await streamText(
            model: .custom(provider: provider),
            provider: provider,
            messages: [.user("act")],
            tools: [fixture.tool],
            maxSteps: 2,
            configuration: TachikomaConfiguration(loadFromEnvironment: false),
        )
        _ = try await Self.collect(result)
        let messages = try #require(result.completedMessages)
        let ids = messages.flatMap(\.content).compactMap { part -> String? in
            if case let .reasoning(reasoning) = part {
                return reasoning.id
            }
            return nil
        }
        #expect(ids.contains("keep"))
        #expect(ids.contains("skip") == hasText)
        #expect(messages.flatMap(\.content).contains { part in
            if case let .toolResult(result) = part {
                return result.toolCallId == "one"
            }
            return false
        })
        #expect(fixture.counter.current == 1)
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

    @Test(.timeLimit(.minutes(1)))
    func `cancellation during the first tool does not run the second`() async {
        let calls = ToolCallCounter()
        let started = ContinuationGate()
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
            started.store { _ in }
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
        await started.waitUntilStored()
        task.cancel()
        _ = try? await task.value
        #expect(calls.count("first") == 1)
        #expect(calls.count("second") == 0)
        #expect(provider.recordedRequests().count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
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
    private let onFirstRead: (@Sendable () -> Void)?
    private let onRead: (@Sendable (Int) -> Void)?
    private var onOpen: (@Sendable () -> Void)?

    func setOnOpen(_ action: @escaping @Sendable () -> Void) {
        self.lock.withLock { self.onOpen = action }
    }

    init(
        scripts: [[TextStreamDelta]],
        onRead: (@Sendable (Int) -> Void)? = nil,
        onFirstRead: (@Sendable () -> Void)? = nil,
    ) {
        self.scripts = scripts
        self.onFirstRead = onFirstRead
        self.onRead = onRead
    }

    func generateText(request _: ProviderRequest) async throws -> ProviderResponse {
        ProviderResponse(text: "", finishReason: .stop)
    }

    func streamText(request: ProviderRequest) async throws -> AsyncThrowingStream<TextStreamDelta, Error> {
        self.lock.withLock { self.onOpen }?()
        let deltas = self.lock.withLock { () -> [TextStreamDelta] in
            self.requests.append(request)
            guard !self.scripts.isEmpty else { return [] }
            return self.scripts.removeFirst()
        }
        let sequence = ScriptedDeltaSequence(deltas, onFirstRead: self.onFirstRead, onRead: self.onRead)
        return AsyncThrowingStream { await sequence.next() }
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

private final class PartialStreamProvider: ModelProvider, @unchecked Sendable {
    let modelId = "partial-stream"
    let baseURL: String? = nil
    let apiKey: String? = nil
    let capabilities = ModelCapabilities(supportsStreaming: true)
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<TextStreamDelta, Error>.Continuation?

    func generateText(request _: ProviderRequest) async throws -> ProviderResponse {
        ProviderResponse(text: "")
    }

    func streamText(request _: ProviderRequest) async throws -> AsyncThrowingStream<TextStreamDelta, Error> {
        let pair = AsyncThrowingStream<TextStreamDelta, Error>.makeStream()
        self.lock.withLock { self.continuation = pair.continuation }
        pair.continuation.yield(.text("partial"))
        return pair.stream
    }

    func finish() {
        self.lock.withLock { self.continuation }?.finish()
    }
}

private struct DelayedStopCondition: StopCondition {
    func reset() async {}
    func shouldStop(text: String, delta _: String?) async -> Bool {
        try? await Task.sleep(for: .milliseconds(20))
        return text.contains("Checking")
    }
}

private actor ScriptedDeltaSequence {
    private var deltas: [TextStreamDelta]
    private var onFirstRead: (@Sendable () -> Void)?
    private let onRead: (@Sendable (Int) -> Void)?
    private var readIndex = 0

    init(_ deltas: [TextStreamDelta], onFirstRead: (@Sendable () -> Void)?, onRead: (@Sendable (Int) -> Void)?) {
        self.deltas = deltas
        self.onFirstRead = onFirstRead
        self.onRead = onRead
    }

    func next() -> TextStreamDelta? {
        self.onFirstRead?()
        self.onFirstRead = nil
        self.onRead?(self.readIndex)
        self.readIndex += 1
        return self.deltas.isEmpty ? nil : self.deltas.removeFirst()
    }
}
