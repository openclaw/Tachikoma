import Foundation

/// Shared Anthropic SSE decoder for the Apple byte stream and the Linux buffered body.
@available(macOS 13.0, iOS 16.0, watchOS 9.0, tvOS 16.0, *)
struct AnthropicSSEParser {
    private struct OpenToolCall {
        var index: Int
        var id: String
        var name: String
        var partialInput: String
        var initialInput: [String: AnyAgentToolValue]?
    }

    private var currentToolCall: OpenToolCall?
    private var accumulatedText = ""
    private var accumulatedReasoning = ""
    private var currentReasoningSignature: String?
    private var currentReasoningType: String?
    private var reasoningSignatureEmitted = false
    private var finishReason: FinishReason?
    private var pendingToolCalls: [AgentToolCall] = []
    private var toolFailure: String?
    private var toolBlockIndices: Set<Int> = []
    private var blockTypes: [Int: String] = [:]
    private var sawServerTool = false
    private var heldDeltas: [TextStreamDelta] = []
    private var holdsToolBatch = false
    private var inputTokens: Int?
    private var outputTokens: Int?
    private(set) var isComplete = false

    mutating func consume(line: String) -> AnthropicSSEOutcome {
        var outcome = self.consumeEvent(line: line)
        if outcome.failure != nil {
            outcome.deltas = self.heldDeltas.filter { $0.type != .toolCall } + outcome.deltas
            self.heldDeltas.removeAll()
        } else if self.holdsToolBatch, !outcome.stop {
            self.heldDeltas += outcome.deltas
            outcome.deltas.removeAll()
        }
        return outcome
    }

    private mutating func consumeEvent(line: String) -> AnthropicSSEOutcome {
        guard !self.isComplete, !line.isEmpty, !line.hasPrefix("event: "), line.hasPrefix("data: ") else {
            return AnthropicSSEOutcome()
        }

        let jsonString = String(line.dropFirst(6))
        if jsonString.trimmingCharacters(in: .whitespacesAndNewlines) == "[DONE]" {
            return AnthropicSSEOutcome(failure: "Anthropic stream ended before message_stop")
        }

        guard let data = jsonString.data(using: .utf8) else {
            return AnthropicSSEOutcome()
        }

        let event: AnthropicStreamEvent
        do {
            event = try JSONDecoder().decode(AnthropicStreamEvent.self, from: data)
        } catch {
            self.toolFailure = "Anthropic stream contains malformed events"
            let config = TachikomaConfiguration.current
            if config.verbose {
                print("[WARNING] Failed to decode Anthropic stream event")
            }
            return AnthropicSSEOutcome()
        }

        switch event.type {
        case "message_start":
            if let usage = event.message?.usage {
                self.inputTokens = usage.inputTokens
            }
            return AnthropicSSEOutcome()

        case "error":
            var outcome = AnthropicSSEOutcome(deltas: self.flushPending())
            outcome.failure = event.error?.message ?? "Anthropic stream error"
            return outcome

        case "content_block_start":
            self.startBlock(event.contentBlock, index: event.index)
            let started = self.pendingChunks
            self.pendingChunks = []
            return AnthropicSSEOutcome(deltas: started)

        case "content_block_delta":
            self.applyDelta(event.delta, index: event.index)
            return AnthropicSSEOutcome(deltas: self.takeReadyChunks())

        case "content_block_stop":
            return AnthropicSSEOutcome(deltas: self.finishBlock(index: event.index))

        case "message_delta":
            if let usage = event.usage {
                self.inputTokens = usage.inputTokens ?? self.inputTokens
                self.outputTokens = usage.outputTokens ?? self.outputTokens
            }
            if let stopReason = event.delta?.stopReason {
                self.finishReason = AnthropicProvider.mapFinishReason(stopReason)
            }
            return AnthropicSSEOutcome()

        case "message_stop":
            return self.complete()

        default:
            return AnthropicSSEOutcome()
        }
    }

    private mutating func startBlock(_ block: AnthropicStreamContentBlock?, index: Int?) {
        guard let block else {
            self.toolFailure = "Anthropic stream contains a block start without a payload"
            return
        }
        if let index {
            self.blockTypes[index] = block.type
        }
        if block.type == "server_tool_use" || block.type == "mcp_tool_use" {
            self.sawServerTool = true
        }
        if self.currentToolCall != nil {
            self.toolFailure = "Anthropic stream contains an unfinished tool call"
        }
        if block.type == "tool_use" {
            self.holdsToolBatch = true
            guard let index, index >= 0, self.toolBlockIndices.insert(index).inserted else {
                self.toolFailure = "Anthropic stream contains an invalid tool block index"
                return
            }
            self.currentToolCall = OpenToolCall(
                index: index,
                id: block.id ?? "",
                name: block.name ?? "",
                partialInput: "",
                initialInput: block.input,
            )
            return
        }
        guard block.type == "thinking" || block.type == "redacted_thinking" else {
            return
        }
        self.currentReasoningSignature = nil
        self.currentReasoningType = block.type
        self.reasoningSignatureEmitted = false
        if block.type == "redacted_thinking", let data = block.data {
            self.pendingChunks.append(.reasoning(data, type: "redacted_thinking"))
        }
    }

    private var pendingChunks: [TextStreamDelta] = []

    private mutating func applyDelta(_ delta: AnthropicStreamDelta?, index: Int?) {
        guard let delta else {
            if self.currentToolCall != nil {
                self.toolFailure = "Anthropic stream contains a tool event without a delta object"
            }
            return
        }
        if delta.type == "input_json_delta", delta.partialJson == nil {
            self.toolFailure = "Anthropic stream contains a tool argument delta without a string payload"
            return
        }
        if
            delta.type == "input_json_delta", let index,
            let type = self.blockTypes[index], type == "server_tool_use" || type == "mcp_tool_use"
        {
            return
        }
        if self.currentToolCall != nil, delta.type != "input_json_delta" {
            self.toolFailure = "Anthropic stream contains a nonargument delta inside a tool block"
            return
        }
        if let toolCall = self.currentToolCall, index != toolCall.index {
            self.toolFailure = "Anthropic stream contains a mismatched tool block index"
            return
        }
        if delta.type == "text_delta", let text = delta.text {
            self.accumulatedText += text
        } else if delta.type == "thinking_delta", let thinking = delta.thinking {
            self.accumulatedReasoning += thinking
        } else if
            delta.type == "signature_delta", let signature = delta.signature,
            !signature.isEmpty
        {
            self.currentReasoningSignature = signature
            if !self.reasoningSignatureEmitted {
                self.pendingChunks.append(.reasoning(
                    self.accumulatedReasoning,
                    signature: signature,
                    type: self.currentReasoningType,
                ))
                self.accumulatedReasoning = ""
                self.reasoningSignatureEmitted = true
            }
        } else if delta.type == "input_json_delta", let partialJson = delta.partialJson {
            guard var toolCall = self.currentToolCall else {
                self.toolFailure = "Anthropic stream contains tool arguments without a tool block"
                return
            }
            toolCall.partialInput += partialJson
            self.currentToolCall = toolCall
        }
    }

    private mutating func takeReadyChunks() -> [TextStreamDelta] {
        var deltas = self.pendingChunks
        self.pendingChunks = []
        if self.accumulatedText.count >= 20 {
            deltas.append(.text(self.accumulatedText))
            self.accumulatedText = ""
        }
        if self.accumulatedReasoning.count >= 20 {
            let signatureToSend = self.reasoningSignatureEmitted ? nil : self.currentReasoningSignature
            deltas.append(.reasoning(
                self.accumulatedReasoning,
                signature: signatureToSend,
                type: self.currentReasoningType,
            ))
            self.accumulatedReasoning = ""
            if signatureToSend != nil {
                self.reasoningSignatureEmitted = true
            }
        }
        return deltas
    }

    private mutating func finishBlock(index: Int?) -> [TextStreamDelta] {
        if let index {
            self.blockTypes.removeValue(forKey: index)
        }
        var deltas = self.flushPending()
        guard let toolCall = self.currentToolCall else {
            return deltas
        }
        guard index == toolCall.index else {
            self.toolFailure = "Anthropic stream contains a mismatched tool block index"
            return deltas
        }
        self.currentToolCall = nil
        do {
            guard
                !toolCall.id.isEmpty, !toolCall.name.isEmpty,
                !self.pendingToolCalls.contains(where: { $0.id == toolCall.id }) else
            {
                self.toolFailure = "Anthropic stream contains an invalid tool call"
                return deltas
            }
            let arguments: [String: AnyAgentToolValue]
            if toolCall.partialInput.isEmpty {
                guard let initialInput = toolCall.initialInput else {
                    self.toolFailure = "Anthropic stream contains missing tool arguments"
                    return deltas
                }
                arguments = initialInput
            } else {
                arguments = try JSONDecoder().decode(
                    [String: AnyAgentToolValue].self,
                    from: Data(toolCall.partialInput.utf8),
                )
            }
            let call = AgentToolCall(id: toolCall.id, name: toolCall.name, arguments: arguments)
            self.pendingToolCalls.append(call)
            deltas.append(.tool(call))
        } catch {
            self.toolFailure = "Anthropic stream contains malformed tool arguments"
        }
        return deltas
    }

    private mutating func complete() -> AnthropicSSEOutcome {
        self.isComplete = true
        var outcome = AnthropicSSEOutcome(deltas: self.flushPending())
        if self.currentToolCall != nil {
            self.toolFailure = "Anthropic stream contains an unfinished tool call"
        }
        if self.sawServerTool, self.finishReason == .toolCalls {
            self.toolFailure = "Anthropic mixed server/client tool continuation requires unsupported native replay"
        }
        if let toolFailure, self.finishReason != .length {
            outcome.failure = toolFailure
            return outcome
        }
        outcome.deltas = self.heldDeltas + outcome.deltas
        self.heldDeltas.removeAll()
        if self.finishReason != .toolCalls {
            outcome.deltas.removeAll { $0.type == .toolCall }
        }
        let usage: Usage? = if let inputTokens, let outputTokens {
            Usage(inputTokens: inputTokens, outputTokens: outputTokens)
        } else {
            nil
        }
        outcome.deltas.append(.done(usage: usage, finishReason: self.finishReason))
        outcome.stop = true
        return outcome
    }

    private mutating func flushPending() -> [TextStreamDelta] {
        var deltas = self.pendingChunks
        self.pendingChunks = []
        if !self.accumulatedText.isEmpty {
            deltas.append(.text(self.accumulatedText))
            self.accumulatedText = ""
        }
        if !self.accumulatedReasoning.isEmpty {
            deltas.append(.reasoning(
                self.accumulatedReasoning,
                signature: self.currentReasoningSignature,
                type: self.currentReasoningType,
            ))
            self.accumulatedReasoning = ""
            self.currentReasoningSignature = nil
            self.currentReasoningType = nil
            self.reasoningSignatureEmitted = false
        }
        return deltas
    }
}

@available(macOS 13.0, iOS 16.0, watchOS 9.0, tvOS 16.0, *)
struct AnthropicSSEOutcome {
    var deltas: [TextStreamDelta] = []
    var stop = false
    var failure: String?
}

@available(macOS 13.0, iOS 16.0, watchOS 9.0, tvOS 16.0, *)
enum AnthropicSSEEmit {
    case next
    case stop
    case halt
}
