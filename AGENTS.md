# AGENTS.MD

READ ~/Projects/agent-scripts/{AGENTS.MD,TOOLS.MD} BEFORE ANYTHING (skip if files missing).

Tachikoma notes:
- Keep this repo in sync with Peekaboo; bump the submodule there after changes.
- Batch git network ops with Peekaboo: commit related changes first, then push/pull repos together so the submodule pointer never races the source repo.
- Default workflow: `swiftformat --lint .`, `swiftlint lint --config .swiftlint.yml --strict`, then `TACHIKOMA_TEST_MODE=mock TACHIKOMA_DISABLE_API_TESTS=true swift test --parallel` before publishing.
- Write first-party source without explanatory comments. Express intent in names and code. Test important invariants
  such as provider feature parity and tool value conversion.
- Preserve project documentation, legal and third-party notices, shebangs, required compiler, build, lint, type and
  coverage directives, and wording required by a verified external contract. Keep runtime strings and fixture data
  intact. Remove trailing spaces and redundant blank lines left by a deleted comment.
- Provider adapters live under `Sources/Tachikoma/Providers`; keep new providers consistent with existing patterns.
