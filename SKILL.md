---
name: claude-p
description: Run headless one-shot Claude Code prompts and persistent multi-turn NDJSON daemon sessions via claude-p or its local stdio MCP server claude-p-mcp. Use when automating Claude Code inside a real zmux PTY without mutating ~/.claude/.
---

# claude-p

`claude-p` emulates `claude -p` by driving the interactive `claude` TUI inside an in-process `zmux` POSIX PTY, answering DEC/XTerm startup queries, wiring ephemeral inline `--settings` hooks over a nonce-tagged FIFO, and parsing the session transcript JSONL. It never modifies `~/.claude/`.

## Install & Entrypoints

- **CLI (one-shot & daemon):** `npx claude-p ...` or `npm install -g claude-p && claude-p ...`
- **Local stdio MCP server:** `claude-p-mcp` (installed globally) or `npx -y -p claude-p claude-p-mcp`
- **Agent Skill:** `npx skills add smithersai/claude-p` (hosted copy: `https://smithersai.github.io/claude-p/SKILL.md`)
- **Requirements:** `claude` on `$PATH`, Node `>= 18`, macOS or Linux (`arm64` / `x64`; Windows unsupported).

## One-Shot CLI (`claude-p [OPTIONS] [PROMPT]`)

Prompt sources: positional `PROMPT`, `--input-file <path>` (mutually exclusive with positional `PROMPT`), or piped stdin (up to 16 MiB). With both stdin and positional `PROMPT`, `claude-p` sends `<stdin>\n\n<PROMPT>` (with a 3 s first-byte grace window on a silent pipe).

```bash
# Plain text (default)
claude-p "Reply with OK."

# Structured JSON envelope (session_id, result, usage, total_cost_usd, is_error)
git diff HEAD~1 | claude-p --output-format json "Summarize this diff."

# Live session-transcript JSONL + final result envelope (--verbose required)
claude-p --output-format stream-json --verbose "Audit src/"

# Variadic flags (--allowedTools, --disallowedTools, --add-dir, --mcp-config)
# Put PROMPT before variadic flags or terminate options with `--`:
claude-p --allowedTools Read Grep -- "List all exported functions."
```

### Key Options

Every single-value option also accepts `--option=<value>`.

| Flag | Default | Purpose |
| --- | --- | --- |
| `--output-format <fmt>` | `text` | `text`, `json`, or `stream-json` (`stream-json` requires `--verbose`). |
| `--model <name>` | — | Forwarded to `claude --model`. |
| `--allowedTools`, `--allowed-tools <rule>...` | — | Repeatable, variadic allow rules. |
| `--disallowedTools`, `--disallowed-tools <rule>...` | — | Repeatable, variadic deny rules. |
| `--permission-mode <mode>` | — | `acceptEdits`, `auto`, `bypassPermissions`, `manual`, `default`, `dontAsk`, `plan`. |
| `--dangerously-skip-permissions` | `false` | Opt in to bypassing permission prompts and startup modal. |
| `--system-prompt <text>` | — | Override default system prompt. |
| `--append-system-prompt <text>` | — | Append to default system prompt. |
| `--add-dir <dir>...` | — | Repeatable, variadic additional allowed directories. |
| `--mcp-config <cfg>...` | — | Repeatable, variadic MCP server config files or JSON. |
| `--setting-sources <list>` | — | Comma-separated: `user,project,local`. |
| `--resume`, `-r <id>` | — | Resume a prior session by ID (transcript parsed from prior EOF offset). |
| `--continue`, `-c` | `false` | Continue the most recent session in `--cwd`. |
| `--session-id <uuid>` | — | Force a specific session UUID. |
| `--name`, `-n <name>` | — | Session display name. |
| `--cwd <path>` | current dir | Working directory for `claude`. |
| `--input-file <path>` | — | Read prompt from file (one-shot only). |
| `--verbose` | `false` | Forwarded to `claude`; required for one-shot `--output-format stream-json`. |
| `--timeout <sec>` | `300` | One-shot wall-clock cap or daemon `SessionStart` deadline (`0` disables). |
| `--idle-timeout <sec>` | `180` | Daemon busy-turn PTY silence watchdog (`0` disables). |
| `--transcript-idle-timeout <sec>` | `600` | Busy-turn transcript growth watchdog in both modes (`0` disables). |
| `--extra-hook <Event>=<cmd>` | — | Repeatable; appends hook command to generated inline `--settings`. |
| `--setting-json <json>` | — | Merge JSON object into generated inline `--settings` (`hooks` key excluded). |
| `--debug` | `false` | Emit timestamped diagnostics and daemon `[pty-trace]` to stderr. |

### Rejected Flags (Exit `2`)

Refused in both bare and `<flag>=<value>` forms (plus bundled short `-p` like `-pc`):

`-p`, `--print`, `--settings` (use `--extra-hook` or `--setting-json`), `--bare`, `--safe-mode`, `--no-session-persistence`, `--input-format`, `--json-schema`, `--max-budget-usd`, `--max-turns`, `--fallback-model`, `--include-partial-messages`, `--forward-subagent-text`, `--replay-user-messages`, `--verbose-thinking`.

## Multi-Turn NDJSON Daemon (`claude-p daemon [OPTIONS]`)

Keeps one interactive `claude` PTY alive across multiple turns. Always emits `stream-json` NDJSON on stdout; rejects positional `PROMPT`, `--input-file`, and `--output-format text`/`json`.

### Stdin Frames (Client → Daemon, max 16 MiB/line, queue cap 64 prompts / 64 MiB)

- `{"type":"user","message":{"role":"user","content":"..."}}` — Queue and submit prompt when idle (also accepts `{"type":"text","text":"..."}` array blocks or top-level `{"type":"user","content":"..."}`).
- `{"type":"ping"}` — Immediate `{"type":"pong","ts":<unix_ms>}` in any state.
- `{"type":"interrupt"}` — Send Escape while busy; if `Stop` does not arrive within 1.5 s, emits a `result` with `"subtype":"interrupted"` (`is_error: false`) and returns to idle.
- `EOF` — Drain active turn and queued prompts, terminate `claude`, exit `0`.

### Stdout Frames (Daemon → Client)

- `{"type":"system","subtype":"init","session_id":"..."}` — Once on `SessionStart`.
- Raw session transcript JSONL lines streamed live as `claude` flushes them.
- `{"type":"result",...}` — Per-turn summary envelope scoped to that turn's transcript byte range.
- `{"type":"pong","ts":<unix_ms>}` — Reply to `ping`.
- `{"type":"error","error":"<reason>"}` — Protocol rejection of one line (`invalid_json`, `unsupported_frame_type`, `invalid_user_message`, `unsupported_content_block`, `stdin_line_too_large`, `fifo_line_too_large`, `queue_full`); session remains open.
- `{"type":"result","subtype":"error|error_during_execution|interrupted","error":"<reason>",...}` — Turn-ending or fatal errors (`permission_prompt_blocked`, `prompt_not_accepted`, `stop_failure`, `session_start_timeout`, `idle_timeout`, `transcript_stalled`, etc.).

## Exit Codes

| Code | Meaning |
| --- | --- |
| `0` | Success (`is_error: false`) or clean daemon shutdown on EOF. |
| `1` | Assistant error (`is_error: true`, `StopFailure`, or `isApiErrorMessage: true`). |
| `2` | CLI/flag error, missing binary, `PermissionPromptBlocked`, `InvalidCwd`, `PromptNotAccepted`, `PromptTruncated`, `TranscriptUnavailable`, `UnexpectedStartupDialog`, or daemon fatal startup/session error. |
| `124` | Any timeout (`SessionStartTimeout`, `StopTimeout`, `TranscriptStalled`, `session_start_timeout`, `idle_timeout`, `transcript_stalled`). |
| `128+sig` | Signal termination (`SIGINT` = `130`, `SIGTERM` = `143`, `SIGHUP` = `129`) after cleanup. |

## Local Stdio MCP Server (`claude-p-mcp`)

Zero-dependency Node `>= 18` JSON-RPC 2.0 MCP stdio server (supports both newline-delimited JSON and `Content-Length` framing). Set `CLAUDE_P_BIN` to point at a custom `claude-p` binary if desired.

### Tools

- `claude_p_run` — One-shot prompt via `claude-p --output-format json` (`prompt`, `stdin`, `cwd`, `model`, `timeoutSec`, `resume`, `continueSession`, `dangerouslySkipPermissions`, `extraArgs`). Strips dangerous permission-bypass flags from `extraArgs` unless `dangerouslySkipPermissions: true` and redacts secrets from stderr. An MCP cancel (`notifications/cancelled`) stops the run and sends no response; `SIGINT`, `SIGTERM`, or `SIGHUP` to the server also stops it. Closing stdin lets it finish.
- `claude_p_daemon_start` — Start a named `claude-p daemon` session (`sessionName`, `cwd`, `model`, `timeoutSec`, `idleTimeoutSec`, `transcriptIdleTimeoutSec`, `resume`, `continueSession`, `dangerouslySkipPermissions`) and wait for `system/init`.
- `claude_p_daemon_send` — Send a user turn to an active daemon (`sessionName`, `prompt`, `timeoutSec`, `includeEvents`) and return the per-turn `result` envelope. On timeout it interrupts the turn and discards its late result; the next send waits for that turn to end. If it does not end within 10 s (longer for multi-megabyte prompts), the daemon is stopped and must be started again.
- `claude_p_daemon_interrupt` — Send `{"type":"interrupt"}` to a busy daemon session.
- `claude_p_daemon_list` — List all managed daemon sessions with status, `sessionId`, PID, and `turnsCompleted`.
- `claude_p_daemon_stop` — Close stdin cleanly (or `force: true` for immediate `SIGTERM`) and tear down a daemon session.
- `claude_p_help` — Return verified CLI, daemon protocol, exit-code, or MCP documentation (`topic`: `all` | `cli` | `daemon` | `exit-codes` | `mcp`).

`claude_p_run` passes prompts up to 64 KiB as a positional argument. Larger prompts share a 16 MiB stdin limit with any supplied context. The adapter strips trailing CR and LF from the context and inserts a blank line before the prompt if any context remains. It rejects a large prompt ending in CR or LF because the CLI would trim those bytes. A native exit of `124` and an adapter timeout both set `timedOut: true`.

### Resources & Prompts

- **Resources:** `claude-p://skill` (`SKILL.md`), `claude-p://spec` (`SPEC.md`).
- **Prompts:** `claude_p_one_shot_review`, `claude_p_daemon_workflow`.

[`test/mcp.test.mjs`](https://github.com/smithersai/claude-p/blob/main/test/mcp.test.mjs) fails if this page omits a tool, resource or prompt that the server lists.

### Client Setup

- **Claude Code:** `claude mcp add claude-p -- npx -y -p claude-p claude-p-mcp`
- **Codex CLI (`~/.codex/config.toml`):**
  ```toml
  [mcp_servers.claude-p]
  command = "npx"
  args = ["-y", "-p", "claude-p", "claude-p-mcp"]
  ```
- **Cursor (`.cursor/mcp.json`) / Antigravity (`mcp_config.json`):**
  ```json
  {
    "mcpServers": {
      "claude-p": {
        "command": "npx",
        "args": ["-y", "-p", "claude-p", "claude-p-mcp"]
      }
    }
  }
  ```

## Security & Troubleshooting

- **Install trust root:** npm installs verify downloaded release binaries exclusively against bundled `checksums.json` (SHA-256 of archive and binary); source checkouts verify against release `SHA256SUMS`.
- **Diagnostics:** pass `--debug` for timestamped stderr traces and `[pty-trace]` output, or set `CLAUDE_P_PTY_TRACE=<seconds>`.
- **Permission prompts:** headless one-shot mode fails fast (`PermissionPromptBlocked`, exit `2`) when Claude Code asks for interactive approval. Pass explicit `--allowedTools` rules, `--permission-mode`, or (only in trusted sandboxes) `--dangerously-skip-permissions`.
