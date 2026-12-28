# claude-p and Smithers interop test

Runs the real `claude-p` binary against an offline stand-in for `claude`, then
reads its stdout with three published Smithers packages. No test here starts a
real `claude`, calls a model or needs credentials.

| Reader | Package | What it reads |
| --- | --- | --- |
| `ClaudeCodeAgent` | `@smthrs/agents` 0.35.0 | The final `result` line, through Smithers 0.x's CLI-agent layer |
| `AgentSession` | `@smthrs/build-cli` 1.0.0-rc.29 | The `json` envelope, through Smithers 1.0's CLI session layer |
| `ExternalTranscript.decodeClaude` | `@smthrs/harness` 1.0.0-rc.29 | The transcript lines before it |

`claude-p-agent.mjs` is the glue: a `ClaudePAgent` subclass and a
`decodeStream` function. It is an example, not a published API.

## Run it

```bash
zig build -Doptimize=ReleaseSafe
cd test/smithers-interop
npm ci --ignore-scripts   # the only step that uses the network
npm test
```

`CLAUDE_P_BIN=/path/to/claude-p` tests another binary. `INTEROP_RUNS=20` changes
the number of repeated runs (default 5). The suite fails, and does not skip,
when the binary is missing. It is not wired into CI.

## What does not line up

| Observed | Smallest correction |
| --- | --- |
| `ClaudeCodeAgent` always passes `--print`; `claude-p` rejects it with exit `2` | Drop that one flag |
| A prompt that starts with `-` is read as a flag | Put `--` before the prompt |
| A failed turn's text is in `result`, but the interpreter reads `error` and reports `Claude run failed` | Copy `result` to `error` |
| The interpreter reports success when the `result` line is missing or drifted | Check the envelope and fail closed |
| `decodeClaude` refuses the `result` line as `unsupported_record` | Split the last line off first |
| `AgentSession` passes `-p`, `--safe-mode` and `--no-session-persistence`; `claude-p` rejects all three | None recommended. The test drops them to read the envelope, which also drops the isolation they give |
| One-shot mode writes no `system`/`init` line, so Smithers emits no `started` event | None; the session id is on the `completed` event |
| `generate` usage has no cache-write count | None here; read `usage` on the `completed` event |

The first five corrections are in `claude-p-agent.mjs`.

## Which layer catches drift

- **A new Claude Code release or record type:** only `decodeStream` catches it.
  `claude-p` forwards transcript lines as they are, and `ClaudeCodeAgent` never
  reads `version`.
- **A drifted `result` line:** both `ClaudePAgent` and `decodeStream` catch it.
- **Different transcript and result text:** use the final envelope's `result`.
  The Stop hook can override stale transcript text. A finished assistant message
  can also have no text. `decodeStream` preserves the entries in either case.
- **Another `claude-p` or Smithers version:** the first test compares each version
  with its pin.

`ClaudePAgent` applies to the Smithers 0.x line; 1.0 has no `ClaudeCodeAgent`.
