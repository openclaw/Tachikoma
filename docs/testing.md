# Testing

## Hermetic suite

```sh
TACHIKOMA_TEST_MODE=mock TACHIKOMA_DISABLE_API_TESTS=true swift test --parallel
```

This runs the unit and mocked provider suites without API keys or external services. Provider fixtures use URLProtocol and injected sessions; MCP lifecycle fixtures start local child processes. `TestHelpers` creates isolated provider configurations and mock factory overrides.

CI runs the complete suite on the `xcode-27` macOS runner with Xcode 27's bundled Swift 6.4 toolchain and a macOS 14 deployment target. Linux covers both Swift 6.2.4 and Swift 6.4.0. Its Linux job retains two platform exclusions, `OpenAIAudioProviderTests` and `ProviderEndToEndTests`, because FoundationNetworking's URLProtocol implementation cannot host those fixtures. No credentialed provider tests belong in the default CI run.

On macOS, `scripts/test-compatible-stream-output.sh` additionally runs one exact, discovered compatible-provider fixture in child test processes with the former debug environment switch absent and present. It asserts nonempty functional test results and rejects synthetic request markers in both captured output streams. The fixture checks request encoding, ordered text/tool events and terminal stopping with a session-local URLProtocol; no live provider is contacted, and stdout is not redirected inside the parallel test process.

Compatible tool-stream fixtures exercise the public provider with empty/absent initial argument fragments, interleaved
calls, terminal gating, malformed records and incomplete batches. Platform-independent accumulator tests cover recursive
JSON, index/identity validation and complete indexless calls. An Apple streaming fixture holds transport open after partial
arguments, observes a later text marker, then verifies cancellation stops HTTP without emitting a tool or terminal event.

## Live provider smoke tests

Configure the credentials for the providers you intend to test, then run:

```sh
INTEGRATION_TESTS=1 swift test --no-parallel -Xswiftc -DLIVE_PROVIDER_TESTS --filter ProviderIntegrationTests
```

The compile-time flag includes the integration suite; `INTEGRATION_TESTS=1` enables it. The suite requires at least one eligible provider credential. The manual **Live Providers** workflow runs the same command on the default branch and skips setup and tests with a notice when no eligible credential is configured. A skipped run provides no live-provider proof. Its credential guard supports macOS's system Bash 3.2; run `python3 scripts/test-live-provider-workflow.py` for synthetic guard regression tests.

For GPT-6 Astra, Sol, Luna, and GPT-6.1 Sol, run `INTEGRATION_TESTS=1 swift test --no-parallel -Xswiftc -DLIVE_PROVIDER_TESTS --filter GPT6IntegrationTests` with an `OPENAI_API_KEY` that can access all four models. This checks image input, streaming completion, a full tool-result round trip, and Sol 6/Luna 6 generation with reasoning disabled; a missing key fails the suite.

The Codex OAuth vision smoke also requires `TACHIKOMA_INTEGRATION_PROFILE_DIR` naming a profile with usable OAuth credentials and no higher-priority OpenAI API key. Credentials should be supplied through the environment or configured profile, never committed to fixtures.

## Environment

| Variable | Purpose |
| --- | --- |
| `TACHIKOMA_TEST_MODE=mock` | Selects mock provider/audio behavior in test helpers. |
| `TACHIKOMA_DISABLE_API_TESTS=true` | Disables real provider tests even if credentials are available. |
| `INTEGRATION_TESTS=1` | Enables the compiled live-provider suite. |
| `TACHIKOMA_INTEGRATION_PROFILE_DIR` | Profile for the opt-in OAuth vision smoke. |
| `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `GEMINI_API_KEY` / `GOOGLE_API_KEY`, `MISTRAL_API_KEY`, `GROQ_API_KEY`, `X_AI_API_KEY` / `XAI_API_KEY` | Live provider credentials. |
| `OPENROUTER_REFERER`, `OPENROUTER_TITLE` | Optional OpenRouter request headers. |
| `REPLICATE_PREFERRED_OUTPUT=turbo` | Enables the Replicate `Prefer: wait=false` header. |

## Focused tests and coverage

```sh
TACHIKOMA_TEST_MODE=mock TACHIKOMA_DISABLE_API_TESTS=true swift test --filter StopConditions
TACHIKOMA_TEST_MODE=mock TACHIKOMA_DISABLE_API_TESTS=true swift test --parallel --enable-code-coverage
```

On toolchains that produce the traditional combined macOS test bundle, inspect coverage with:

```sh
xcrun llvm-cov report \
  .build/debug/TachikomaPackageTests.xctest/Contents/MacOS/TachikomaPackageTests \
  -instr-profile=.build/debug/codecov/default.profdata
```

Use the binary/profile paths printed by your toolchain if its SwiftPM output layout differs. `scripts/core-coverage.sh` selects the debug build path and supports both per-file objects in `Tachikoma.build` and the newer `Tachikoma.o` module object.

On macOS, `python3 scripts/check-doc-examples.py` compiles the Swift snippets in the Azure, GPT-OSS, LM Studio, and tool guides plus the Realtime source example against the built module. The check uses the package's declared macOS minimum and fails on compiler errors.

## Regression fixtures

Realtime wire fixtures cover flat outbound payloads, beta session notifications (including unknown voices and unlimited token caps), and snake-case response fields. Their one-shot transports send a recognized fallback event so a dropped notification fails promptly instead of leaving a test waiting indefinitely.

| Area | Location |
| --- | --- |
| Provider requests, responses, and schemas | `Tests/TachikomaTests/Providers/ProviderEndToEndTests.swift` |
| Responses API | `Tests/TachikomaTests/Providers/OpenAIResponsesProviderTests.swift` |
| Base-URL validation and encoded paths | `Tests/TachikomaTests/Providers/InvalidProviderBaseURLTests.swift` |
| Generation, history, stop conditions | `Tests/TachikomaTests/Core/` |
| Schema/value bridges and transport lifecycle | `Tests/TachikomaMCPTests/` |
| Live providers | `Tests/TachikomaTests/Providers/Integration/ProviderIntegrationTests.swift` |

Generation timeouts use seconds; MCP health-check timeouts use milliseconds. Zero is an immediate deadline that races the operation. Negative, non-finite, and overflowing values are rejected before starting the timed operation. Timeout stop conditions supplied in settings start before opening the provider; result helpers start when the selected stream is consumed. They are checked as text arrives, before each tool, and before a provider follow-up. They are not an idle-network timer.

Request-scoped streams propagate cancellation observed during iterator reads to producer tasks and HTTP requests. If processing a delta can throw or be cancelled between reads, retain the `StreamTextResult` and use `defer { result.cancel() }` around consumption; this also covers early exits while the result remains retained. Agent callers can use `agent.streamResult(...)` and the same `defer { result.cancel() }` pattern; `agent.stream(...)` remains a raw-stream convenience. UI stream adapters also close on upstream EOF without requiring a terminal delta. Retry configurations reject invalid attempts and durations before starting work.

Agent generation retains completed tool rounds and reasoning in conversation history, including when a later round refuses or fails. Terminal buffering applies to each provider round; completed tool results are delivered before a later round can fail or refuse. Cancelling a streaming consumer waits for tool execution to settle before allowing another turn to read that history. Explicitly disabling Realtime input transcription sends JSON null; an absent setting remains omitted.

The string-only `generate(tools:)` convenience API throws an explicit error if its five-round budget is exhausted before a final answer; completed tools from earlier rounds may already have changed state; the final unusable tool batch is not executed.

Generated streams defer provider requests and local execution until consumption. Agent streams also acquire the conversation turn and append the user message on first read. Provider connection failures are delivered while iterating the stream. Install `StreamTextResult` stop helpers before consuming; they run inside generation before tool dispatch, including when chained with result `filter` or `tap` helpers. Each derived result retains its own operations; consume one result per generation. Apply generation stop conditions before `map`: mapping returns a generic `AsyncThrowingStream`, whose `stopWhen` helper controls output consumption, not tool dispatch. For example, use `result.stopOnString("END").map { $0 }`, not the reverse order.

Streaming generation executes completed tool calls and opens follow-up provider rounds when `maxSteps` allows it. Regression fixtures cover reasoning replay, cancellation between tools, unknown tool results, LM Studio HTTP errors and incomplete streams, and Responses streams without a terminal event. Malformed LM Studio tool arguments fail the complete response rather than silently executing only part of a batch. Tool dispatch honors supplied namespace and recipient qualifiers and rejects ambiguous matches. Anthropic server-managed tools are never dispatched locally; mixed server/client continuations that require unsupported native replay fail before client tools execute.

Built-in stateful stop conditions are copied for each streamed generation, including nested composites. Use separate instances of mutable custom stop conditions for concurrent generations. Stop conditions span all provider rounds in one streamed response. Reported terminal usage sums the provider counts from each completed round; it remains unavailable when any round omits counts, while the usage tracker records an estimate for that round. Anthropic fixtures validate complete tool batches, block indices, signed-thinking order, and server token counts before a tool follow-up is allowed. Anthropic usage currently reflects uncached `input_tokens` and `output_tokens`; the shared usage schema and cost estimator do not represent cache reads or writes.

`RetryHandler` validates positive attempt counts and nonnegative policy values before invoking an operation. Base delays, backoff multipliers, and jitter must be finite; `maxDelay` may be infinity to mean no cap. Each effective jittered delay and server retry-after value must be finite and representable before callbacks or sleeping. Cancellation errors bypass retry predicates and callbacks, and already-cancelled callers do not start requests. Stream retries apply only to stream creation; consuming a stream never retries partial output.

Embedding batch tests use gated synthetic providers to verify concurrency bounds, input-order results, and cancellation without scheduling queued requests. OpenAI embedding request/response fixtures run on macOS because they use URLProtocol; they check token input, response indices, and malformed vector rejection without contacting a provider.

MCP SSE cancellation fixtures wait for an HTTP request to start, then verify that cancelling the caller stops the request and throws `CancellationError`. Transport errors retain their original code when the caller has not been cancelled.

Provider streams must close after their terminal event. Extra events fail the round before tool dispatch or follow-up requests; explicit generation stop conditions may end consumption early.
