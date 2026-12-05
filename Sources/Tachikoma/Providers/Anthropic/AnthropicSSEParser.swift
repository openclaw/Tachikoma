import Foundation

/// Shared Anthropic SSE decoder for the Apple byte stream and the Linux buffered body.
@available(macOS 13.0, iOS 16.0, watchOS 9.0, tvOS 16.0, *)
struct AnthropicSSEParser {
    private struct OpenToolCall {
        var id: String
        var name: String
        var partialInput: String
    }

    private var currentToolCall: OpenToolCall?
    private var accumulatedText = ""
    private var accumulatedReasoning = ""
    private var currentReasoningSignature: String?
    private var currentReasoningType: String?
    private var reasoningSignatureEmitted = false
    private var finishReason: FinishReason?

    mutating func consume(line: String) -> AnthropicSSEOutcome {
        guard !line.isEmpty, !line.hasPrefix("event: "), line.hasPrefix("data: ") else {
            return AnthropicSSEOutcome()
        }

        let jsonString = String(line.dropFirst(6))
        if jsonString.trimmingCharacters(in: .whitespacesAndNewlines) == "[DONE]" {
            var outcome = AnthropicSSEOutcome(deltas: self.flushPending())
            outcome.deltas.append(.done(finishReason: self.finishReason))
            outcome.stop = true
            return outcome
        }

        guard let data = jsonString.data(using: .utf8) else {
            return AnthropicSSEOutcome()
        }

        let event: AnthropicStreamEvent
        do {
            event = try JSONDecoder().decode(AnthropicStreamEvent.self, from: data)
        } catch {
            let config = TachikomaConfiguration.current
            if config.verbose {
                print("[WARNING] Failed to parse stream event: \(error)")
                print("Raw JSON: \(jsonString)")
            }
            return AnthropicSSEOutcome()
        }

        switch event.type {
        case "message_start":
            return AnthropicSSEOutcome()

        case "error":
            var outcome = AnthropicSSEOutcome(deltas: self.flushPending())
            outcome.failure = event.error?.message ?? "Anthropic stream error"
            return outcome

        case "content_block_start":
            self.startBlock(event.contentBlock)
            let started = self.pendingChunks
            self.pendingChunks = []
            return AnthropicSSEOutcome(deltas: started)

        case "content_block_delta":
            self.applyDelta(event.delta)
            return AnthropicSSEOutcome(deltas: self.takeReadyChunks())

        case "content_block_stop":
            return AnthropicSSEOutcome(deltas: self.finishBlock())

        case "message_delta":
            if let stopReason = event.delta?.stopReason {
                self.finishReason = AnthropicProvider.mapFinishReason(stopReason)
            }
            return AnthropicSSEOutcome()

        case "message_stop":
            var outcome = AnthropicSSEOutcome(deltas: self.flushPending())
            outcome.deltas.append(.done(finishReason: self.finishReason))
            return outcome

        default:
            return AnthropicSSEOutcome()
        }
    }

    private mutating func startBlock(_ block: AnthropicStreamContentBlock?) {
        guard let block else { return }
        if block.type == "tool_use" {
            self.currentToolCall = OpenToolCall(
                id: block.id ?? "",
                name: block.name ?? "",
                partialInput: "",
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

    private mutating func applyDelta(_ delta: AnthropicStreamDelta?) {
        guard let delta else { return }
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
                    "",
                    signature: signature,
                    type: self.currentReasoningType,
                ))
                self.reasoningSignatureEmitted = true
            }
        } else if delta.type == "input_json_delta", let partialJson = delta.partialJson {
            guard var toolCall = self.currentToolCall else { return }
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

    private mutating func finishBlock() -> [TextStreamDelta] {
        var deltas = self.flushPending()
        guard let toolCall = self.currentToolCall else {
            return deltas
        }
        self.currentToolCall = nil
        guard
            let inputData = toolCall.partialInput.data(using: .utf8),
            let inputJson = try? JSONSerialization.jsonObject(with: inputData) as? [String: Any] else
        {
            return deltas
        }

        var arguments: [String: AnyAgentToolValue] = [:]
        for (key, value) in inputJson {
            do {
                arguments[key] = try AnyAgentToolValue.fromJSON(value)
            } catch {
                print("[WARNING] Failed to convert tool argument '\(key)': \(error)")
            }
        }
        deltas.append(.tool(AgentToolCall(
            id: toolCall.id,
            name: toolCall.name,
            arguments: arguments,
        )))
        return deltas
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
                signature: self.reasoningSignatureEmitted ? nil : self.currentReasoningSignature,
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
