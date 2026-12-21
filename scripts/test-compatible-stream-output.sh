#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != Darwin ]]; then
  echo "This fixture requires macOS URLProtocol support." >&2
  exit 1
fi

cd "$(dirname "$0")/.."
umask 077
proof_dir="$(mktemp -d "${TMPDIR:-/tmp}/tachikoma-stream-output.XXXXXX")"
export TACHIKOMA_TEST_MODE=mock TACHIKOMA_DISABLE_API_TESTS=true
# The backticks belong to the exact Swift Testing identifier.
fixture="TachikomaTests.OpenAICompatibleHelperTests/\`Compatible streaming keeps payloads off process output\`(modelID:)"
filter="^TachikomaTests[.]OpenAICompatibleHelperTests/\`Compatible streaming keeps payloads off process output\`[(]modelID:[)](/|$)"
swift test list --only-use-versions-from-resolved-file > "$proof_dir/discovery.log" 2>&1
test "$(grep -Fxc "$fixture" "$proof_dir/discovery.log")" = 1

for mode in default legacy-debug; do
  if [[ "$mode" == default ]]; then
    command_env=(env -u DEBUG_OPENAI -u DEBUG_GROK)
  else
    command_env=(env DEBUG_OPENAI=1 DEBUG_GROK=1)
  fi
  "${command_env[@]}" swift test --only-use-versions-from-resolved-file \
    --disable-xctest --enable-swift-testing --no-parallel --filter "$filter" \
    > "$proof_dir/$mode.stdout" 2> "$proof_dir/$mode.stderr"
  combined="$proof_dir/$mode.log"
  cat "$proof_dir/$mode.stdout" "$proof_dir/$mode.stderr" > "$combined"
  grep -Eq 'Compatible streaming keeps payloads off process output.*passed after ' "$combined"
  grep -Fq 'Suite OpenAICompatibleHelperTests passed after ' "$combined"
  grep -Eq 'Test run with 1 test( in 1 suite)? passed after ' "$combined"
  if grep -Eq 'TACHIKOMA_PRIVATE_REQUEST_FIXTURE|mock[.]compatible|quiet_tool|fixture-key|synthetic-value|DEBUG Grok chunk|Raw JSON|DEBUG OpenAI Request|Request JSON \(first' "$combined"; then
    echo "Unexpected streaming request output ($mode); synthetic proof retained at $proof_dir" >&2
    exit 1
  fi
done

# SwiftPM forwards verbose mode to Swift Testing. Cover regular requests and streaming tool arguments.
verbose_log="$proof_dir/verbose.log"
verbose_fixtures=(
  'OpenAICompatibleHelperTests/.*generateText encodes stop sequences, headers, and tool definitions'
  'OpenAIResponsesProviderTests/.*Responses provider marks completed tool streams as tool calls'
  'ProviderEndToEndTests/.*Anthropic provider preserves complete source tool schemas'
  'AnthropicStreamEventTests/.*Anthropic stream delivers a completed tool call'
)
filters=()
for pattern in "${verbose_fixtures[@]}"; do
  filters+=(--filter "$pattern")
done
DEBUG_OPENAI=1 DEBUG_ANTHROPIC=1 swift test --only-use-versions-from-resolved-file --skip-build --verbose \
  --disable-xctest --enable-swift-testing --no-parallel "${filters[@]}" > "$verbose_log" 2>&1
for pattern in "${verbose_fixtures[@]}"; do
  name=${pattern#*/.\*}
  grep -Eq "Test \"$name\".*passed after " "$verbose_log"
done
grep -Eq 'Test run with 4 tests( in 4 suites)? passed after ' "$verbose_log"
if grep -Eq 'DEBUG OpenAI|DEBUG AnthropicProvider|Anthropic Request JSON|raw arguments|Converting tool|Lookup a value|Query string|Run task|mock[.]compatible' "$verbose_log"; then
  echo "Unexpected verbose provider output; synthetic proof retained at $proof_dir" >&2
  exit 1
fi

echo "Compatible streaming and verbose provider output checks passed; proof: $proof_dir"
