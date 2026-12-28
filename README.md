# claude-p

<pre align="center">
███████╗███╗   ███╗██╗████████╗██╗  ██╗███████╗██████╗ ███████╗
██╔════╝████╗ ████║██║╚══██╔══╝██║  ██║██╔════╝██╔══██╗██╔════╝
███████╗██╔████╔██║██║   ██║   ███████║█████╗  ██████╔╝███████╗
╚════██║██║╚██╔╝██║██║   ██║   ██╔══██║██╔══╝  ██╔══██╗╚════██║
███████║██║ ╚═╝ ██║██║   ██║   ██║  ██║███████╗██║  ██║███████║
╚══════╝╚═╝     ╚═╝╚═╝   ╚═╝   ╚═╝  ╚═╝╚══════╝╚═╝  ╚═╝╚══════╝
</pre>

<p align="center"><strong>Drive an interactive Claude Code session from a script.</strong></p>

<p align="center">
  <a href="#quick-start">Quick start</a> ·
  <a href="#output-formats">Output formats</a> ·
  <a href="#exit-codes">Exit codes</a> ·
  <a href="#caveats">Caveats</a>
</p>

> **Use at your own risk.** This package and repository exist for
> **educational purposes** and demonstrates why client-side restrictions
> on how a product is used are fundamentally unenforceable.

## Overview

`claude-p` emulates `claude -p` by driving the interactive `claude` UI inside an
in-process [zmux][zmux] PTY session. `text` and `json` output follow
`claude -p`'s result shape. `stream-json` emits Claude Code
session-transcript lines plus a `claude -p`-shaped `result` envelope (see
[Output formats](#output-formats)).

Built publicly on [Smithers Cloud][factory] ([Docs][docs] · [Lighthouse Audit][audit] · [Engineering Wiki][wiki] · [Mythical History][history] · [Smithers][smithers]).

[zmux]: https://github.com/smithersai/zmux
[smithers]: https://github.com/smithersai/smithers
[factory]: https://smithers.sh/smithersai/claude-p
[docs]: https://smithersai.github.io/claude-p/
[audit]: https://smithersai.github.io/claude-p/audit/
[wiki]: https://smithersai.github.io/claude-p/wiki/
[history]: https://smithersai.github.io/claude-p/history/

---

## Quick start

Requires `claude` on `$PATH`, Node `>= 18` (for `npx`), and macOS or Linux (`arm64` or `x64`).

```bash
# Plain text (default)
npx claude-p "Reply with the single word OK."

# Pipe stdin and return a structured JSON result
git diff HEAD~1 | npx claude-p --output-format json "Summarize this diff."

# Stream session-transcript JSONL live, then a result envelope (--verbose required)
npx claude-p --output-format stream-json --verbose "Audit src/" | jq .

# Long-lived multi-turn daemon over stdin/stdout NDJSON
printf '%s\n' \
  '{"type":"user","message":{"role":"user","content":"Summarize this repo."}}' \
  | npx claude-p daemon
```

On install, `scripts/install.js` fetches the prebuilt binary from GitHub Releases and verifies its SHA-256 digest before writing it:

- **npm installs** verify against the `checksums.json` bundled in the npm tarball, written by `scripts/publish.mjs` and covered by npm provenance. It is the only trust root: a missing entry or a mismatch fails the install with exit `1`. `SHA256SUMS` is not consulted.
- **Source checkouts** (no `checksums.json`) verify against the release's `SHA256SUMS`. From `v0.1.3` on, a missing `SHA256SUMS` (HTTP 404) fails the install; it never degrades to an unverified binary. `CLAUDE_P_REQUIRE_CHECKSUM=1` also requires it for older versions.
- **An existing binary** is reused only when `checksums.json` records its `binSha256` and the file matches exactly. A mismatched file is deleted before the download starts, then a verified binary is atomically renamed into place. A `checksums.json` without both digests for the platform fails before any download.

Downloads use `https` only, from `github.com` and `*.githubusercontent.com`, with at most 5 redirects, one overall 30 s deadline, and 32 MiB compressed / 64 MiB decompressed caps. Symlinked package or `prebuilt/` directories are refused, and the binary is written through an exclusively created staging file and renamed into place.

| Install outcome | Exit |
| --- | --- |
| Verified binary installed or reused | `0` |
| Checksum or integrity failure | `1` (always) |
| Local filesystem error (`ENOSPC`, `EACCES`, `EPERM`, `EROFS`) or unsafe path | `1` (always) |
| Connectivity failure (DNS, offline, HTTP error, timeout) | `0` with a warning, or `1` when `CLAUDE_P_STRICT_INSTALL=1` |
| `CLAUDE_P_SKIP_DOWNLOAD=1` | `0`, download skipped |

Behind an HTTP(S) proxy, set `NODE_USE_ENV_PROXY=1` (Node `>= 22.21` or `>= 24`) with `HTTPS_PROXY`, or set `CLAUDE_P_SKIP_DOWNLOAD=1` and supply the binary yourself.

---

## AI Agent Skill & Local MCP Server

Use `claude-p` directly from Claude Code, Codex CLI, Cursor, or Antigravity as an **Agent Skill** (`SKILL.md`) or a zero-dependency **local stdio MCP server** (`claude-p-mcp`).

### Install the Agent Skill

```bash
npx skills add smithersai/claude-p
# Hosted raw skill: https://smithersai.github.io/claude-p/SKILL.md
```

The repo ships identical copies at [`SKILL.md`](./SKILL.md), [`skills/claude-p/SKILL.md`](./skills/claude-p/SKILL.md), and [`docs/public/SKILL.md`](./docs/public/SKILL.md).

### Connect `claude-p-mcp` (Local Stdio MCP)

`claude-p-mcp` exposes 7 tools (`claude_p_run`, `claude_p_daemon_start`, `claude_p_daemon_send`, `claude_p_daemon_interrupt`, `claude_p_daemon_list`, `claude_p_daemon_stop`, `claude_p_help`), 2 resources (`claude-p://skill`, `claude-p://spec`), and 2 prompts (`claude_p_one_shot_review`, `claude_p_daemon_workflow`). Set `CLAUDE_P_BIN` to override the target binary path.

`claude_p_run` passes prompts up to 64 KiB as a positional argument. Larger prompts share a 16 MiB stdin limit with any supplied context. The adapter strips trailing CR and LF from the context and inserts a blank line before the prompt if any context remains. It rejects a large prompt ending in CR or LF because the CLI would trim those bytes. A native exit of `124` and an adapter timeout both set `timedOut: true`.

If `claude_p_daemon_send` times out, the adapter waits for the old turn to finish before sending the next prompt. It discards the late reply. A dropped hook event (`fifo_line_too_large`) leaves the turn pending, so the next caller cannot receive its result.

- **Claude Code:**
  ```bash
  claude mcp add claude-p -- npx -y -p claude-p claude-p-mcp
  ```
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

The installed MCP server launches the native executable directly. One-shot prompts over 64 KiB travel through stdin. The combined input must fit 16 MiB, and the server rejects large prompts ending in CR or LF because the CLI would trim them. Native exit 124 and the MCP watchdog both set `timedOut`.

See the [AI Agents, Skill & MCP Server guide](https://smithersai.github.io/claude-p/guides/ai-agents/) for full details and `npm run test:mcp` to run the MCP test suite.

---

## How `claude-p` fits in the Smithers stack

`claude-p` works both as a standalone CLI/Zig library and as the headless Claude Code runner inside the [Smithers ecosystem](https://smithers.sh):

| Package | Role | Connection to `claude-p` |
| --- | --- | --- |
| **[`zmux`][zmux]** | Zero-dependency Zig PTY multiplexer and terminal state engine | Embedded directly via `build.zig.zon` (`zmux.NativeSession`) to give interactive `claude` a real POSIX PTY without running a separate `zmuxd` daemon. |
| **[Smithers][smithers]** (`smithers.sh`) | Durable TypeScript and [VibeLang](https://vibelang.sh) workflow engine and coding factory | Invokes `claude-p` in one-shot (`text`/`json`/`stream-json`) or multi-turn `claude-p daemon` NDJSON mode for reliable headless Claude Code steps inside durable workflows. |
| **[`dangerouslyusebrowser`](https://github.com/smithersai/dangerouslyusebrowser)** | Native Chromium runtime and `incur` MCP for autonomous browser workflows | Companion agent-runtime primitive in the same Smithers tool layer (terminal/agent execution + native browser automation). |

---

## Architecture

`claude-p` never modifies `~/.claude/`. For each run it spawns `claude` on a real PTY, answers the terminal queries Ink issues at boot, passes inline `--settings` hooks wired to a per-run FIFO, and reads the session transcript JSONL.

```mermaid
flowchart LR
    CLI["CLI / Zig caller"] --> Driver["driver / daemon loop"]
    Driver -->|"typePrompt (paced bracketed paste)"| PTY["zmux NativeSession PTY"]
    PTY <-->|"forkpty"| Claude["claude (Ink TUI)"]
    PTY -->|"pane_output (reader thread)"| DEC["terminal.zig<br/>DA1 · DA2 · DSR · XTVERSION · 18t"]
    DEC -.->|"mutex queue → main loop"| PTY
    Claude -->|"inline --settings hooks"| FIFO["$TMPDIR/.../events.fifo<br/>SessionStart · UserPromptSubmit · Stop<br/>StopFailure · PermissionRequest"]
    FIFO --> Driver
    Claude -->|"appends JSONL"| Transcript["session transcript (.jsonl)"]
    Transcript -->|"pread tailer / offset parser"| Emit["emit.zig → stdout<br/>text · json · stream-json"]
```

1. **Real PTY.** `zmux.NativeSession` forks `claude` onto a real PTY (`openpty`/`forkpty`) with a background reader thread. Ink refuses to start on plain pipes.
2. **Terminal handshake.** `terminal.DecDecoder` scans PTY output, carrying split sequences across reads, and replies to five DEC/XTerm queries (`DA1`, `DA2`, `DSR`, `XTVERSION`, `18t`; the window-size reply reports the configured rows and columns). Without replies, Ink hangs at startup.
3. **Hook relay.** Inline `--settings` registers `hook.sh` for `SessionStart`, `UserPromptSubmit`, `Stop`, `StopFailure`, and `PermissionRequest`. The script embeds the FIFO path and a per-run nonce and writes `<nonce>\t<event>\t<json>` lines; lines with another nonce are dropped. No `CLAUDE_P_FIFO` variable is exported to `claude`. A `PermissionRequest` means a permission prompt no one can answer, so one-shot mode fails at once with `PermissionPromptBlocked` (exit `2`).
4. **Startup dialogs.** Before `SessionStart`, the driver answers the workspace-trust modal, verifying the `❯` cursor sits on the affirmative option before pressing Enter. It answers the bypass-permissions modal only when this run passed `--dangerously-skip-permissions` or `--permission-mode bypassPermissions`, and the development-channels modal only with `--dangerously-load-development-channels`. Any other such modal fails the run with `UnexpectedStartupDialog` (exit `2`) without a key press.
5. **Paced bracketed paste.** After `SessionStart`, one-shot mode pastes the prompt inside `\x1b[200~`…`\x1b[201~` in UTF-8-safe chunks of at most 512 bytes spaced 8 ms apart (staying under macOS's 1024-byte `TTYHOG`), pauses 120 ms for Ink's Enter debounce, and sends `\r`.
6. **Delivery check & completion.** One-shot mode verifies acceptance via `UserPromptSubmit` (including a truncation check for prompts over 64 non-whitespace bytes) or transcript growth. If neither arrives within 4 s, it sends `Ctrl-U` and retries up to 4 injections total. A late acknowledgment cancels the retry before Enter. When `Stop` fires, the wrapper confirms on `stop_hook_summary` (`preventedContinuation: false`) or after a fallback confirmation window (150 ms, or 2000 ms when `--extra-hook Stop=` is set; a blocking Stop hook's continuation or later `Stop` supersedes the first), then parses the transcript (retrying while Claude flushes, falling back to `last_assistant_message`), prints the result, and terminates the child. On resume, an unfamiliar or replaced transcript needs a newly appended matching prompt before its records can be used. If that boundary stays ambiguous, the wrapper can return hook text with zero usage. Records repeated by `uuid` are skipped, and usage counts each `message.id` once. When `StopFailure` fires, or an assistant entry has `isApiErrorMessage: true`, the result has `is_error: true` and `subtype: "error_during_execution"` (exit `1`).

---

## Daemon mode

`claude-p daemon [OPTIONS]` keeps one interactive `claude` session alive across multiple turns. It speaks newline-delimited JSON (NDJSON) on stdin and stdout. The stdin `user` frame matches `claude -p --input-format stream-json`; stdout follows the same transcript-lines-plus-`result` contract as one-shot `stream-json`, not native `claude -p` events.

### Stdin frames

| Frame | Effect |
| --- | --- |
| `{"type":"user","message":{"role":"user","content":"…"}}` | Queues a prompt and submits it when idle. Also accepts an array of `{"type":"text","text":"…"}` blocks or top-level `{"type":"user","content":"…"}`. The queue holds at most 64 prompts and 64 MiB; beyond that the frame gets `queue_full`. |
| `{"type":"ping"}` | Answered immediately by the main event loop in any state with `{"type":"pong","ts":<unix_ms>}`. |
| `{"type":"interrupt"}` | While busy: sends Escape. If `Stop` arrives within 1.5 s the turn ends normally; otherwise a `result` with `"subtype":"interrupted"` (`is_error: false`) is emitted and the session stays open. Ignored when idle. |

Blank and whitespace-only lines are ignored silently. A rejected line gets a `{"type":"error","error":"<reason>"}` protocol frame and the session continues: `invalid_json` (not valid JSON), `unsupported_frame_type` (unknown or missing `type`), `invalid_user_message` (no text), `unsupported_content_block` (a non-text block), `stdin_line_too_large` (over 16 MiB), or `queue_full`. Closing stdin (EOF) drains the active turn and any queued prompts, terminates `claude`, and exits `0`; EOF before `SessionStart` with nothing queued also exits `0`.

### Stdout frames

| Frame | Emitted when |
| --- | --- |
| `{"type":"system","subtype":"init","session_id":"…"}` | Once, when `SessionStart` fires. |
| Raw transcript JSONL lines | Live, as `claude` flushes them (`--resume`/`--continue` skips to existing EOF first). |
| `{"type":"result", ...}` | On each `Stop`, scoped to the transcript byte range of that turn. |
| `{"type":"error","error":"<reason>"}` | Protocol rejection of one stdin or FIFO line (`invalid_json`, `unsupported_frame_type`, `invalid_user_message`, `unsupported_content_block`, `stdin_line_too_large`, `fifo_line_too_large`, `queue_full`). No turn ends. |
| `{"type":"result","subtype":"error"\|"error_during_execution"\|"interrupted","error":"<reason>", ...}` | Turn-ending or session-ending failures only: failed turns (`prompt_not_accepted`, `stop_failure`, `result_unavailable`, `permission_prompt_blocked`), interrupts, startup failures (`claude_not_found`, `spawn_failed`, with a `stage`), and fatal exits (`child_exited`, `unexpected_startup_dialog`, `prompt_truncated`, the three timeouts). Tell them from turn results by the `error` field. |
| `{"type":"pong","ts":<unix_ms>}` | Immediately on each `ping`. |

### Watchdogs and PTY telemetry

Every timeout writes one error frame and exits `124`.

- `--timeout <sec>` (default `300`, `0` disables): deadline for initial `SessionStart` (`session_start_timeout`).
- `--idle-timeout <sec>` (default `180`, `0` disables): kills the session if busy with no PTY output for that long (`idle_timeout`). Resets on idle → busy and never fires while idle.
- `--transcript-idle-timeout <sec>` (default `600`, `0` disables): kills the session if busy and the transcript stops growing for that long (`transcript_stalled`). An animated spinner does not reset it. One-shot mode applies the same flag while awaiting `Stop` (`TranscriptStalled`, exit `124`).
- `PermissionRequest` while busy: the daemon sends Escape, emits a `type:"result"` frame with `"subtype":"error_during_execution"` and `"error":"permission_prompt_blocked"`, and returns to idle.
- `[pty-trace]` stderr diagnostics are off by default. `--debug` turns them on every 60 s; `CLAUDE_P_PTY_TRACE=<seconds>` sets the interval, and `0`, `off`, `false`, or `no` turns them off.

---

## CLI reference

```text
claude-p [OPTIONS] [PROMPT]
claude-p daemon [OPTIONS]
```

If `PROMPT` is omitted in one-shot mode, `claude-p` reads from `--input-file` or piped stdin (up to 16 MiB). Both reads count toward `--timeout`. An empty file path exits `2`, and a timeout before EOF exits `124` without submitting partial input. With both `PROMPT` and piped stdin, it sends `<stdin>\n\n<PROMPT>`, as `claude -p` does; if stdin yields nothing within 3 s it warns and sends `PROMPT` alone. Every option that takes one value also accepts `--option=<value>`.

| Flag | Default | Description |
| --- | --- | --- |
| `--output-format <fmt>` | `text` | `text`, `json`, or `stream-json`. `stream-json` requires `--verbose` in one-shot mode. |
| `--model <name>` | — | Forwarded to `claude --model`. |
| `--allowedTools`, `--allowed-tools <rule>...` | — | Permission allow rules. Repeatable and variadic: every rule is kept and forwarded in order. `--allowedTools=<rule>` takes one. Put `PROMPT` first or after `--`. |
| `--disallowedTools`, `--disallowed-tools <rule>...` | — | Permission deny rules. Same rules as `--allowedTools`. |
| `--permission-mode <mode>` | — | `acceptEdits`, `auto`, `bypassPermissions`, `manual`, `default`, `dontAsk`, `plan`. |
| `--dangerously-skip-permissions` | `false` | Bypass permission prompts. |
| `--system-prompt <text>` | — | Override the default system prompt. |
| `--append-system-prompt <text>` | — | Append to the default system prompt. |
| `--add-dir <dir>...` | — | Additional directories (repeatable, variadic). |
| `--mcp-config <cfg>...` | — | MCP config paths or JSON (repeatable, variadic). |
| `--setting-sources <list>` | — | Comma-separated setting sources (`user,project,local`). |
| `--resume`, `-r <id>` | — | Resume a prior session by ID. |
| `--continue`, `-c` | `false` | Continue the most recent session. |
| `--session-id <uuid>` | — | Force a specific session UUID. |
| `-n`, `--name <name>` | — | Session display name (one value), forwarded to `claude`. |
| `--cwd <path>` | current dir | Working directory for `claude`. |
| `--input-file <path>` | — | Read a prompt from a nonempty path in one-shot mode. The run timeout also covers pipe input. |
| `--verbose` | `false` | Forwarded to `claude`; required with `--output-format stream-json`. |
| `--timeout <sec>` | `300` | One-shot wall-time cap, or daemon `SessionStart` deadline. |
| `--idle-timeout <sec>` | `180` | Daemon busy-turn PTY silence watchdog (`0` disables). |
| `--transcript-idle-timeout <sec>` | `600` | Transcript growth watchdog in both modes (`0` disables): one-shot while awaiting `Stop` (`TranscriptStalled`), daemon while busy (`transcript_stalled`). Exit `124`. |
| `--extra-hook <Event>=<cmd>` | — | Add a hook command to the generated `--settings` (repeatable). |
| `--setting-json <json>` | — | JSON object merged into the generated `--settings` (the `hooks` key is excluded). |
| `--backend <name>` | `claude` | Experimental: `codex` or `gemini` drives that CLI instead. See [Other backends](#other-backends-experimental). |
| `--debug` | `false` | Emit timestamped driver diagnostics to stderr; in daemon mode also enables `[pty-trace]`. |
| `--` | — | End of options. Pass one prompt argument, e.g. `-- "two words"`. |
| `-h`, `--help` | — | Print help and exit `0`. |
| `-v`, `--version` | — | Print `claude-p 0.2.0` and exit `0`. |

**Forwarded and rejected flags:** Unrecognized flags are forwarded verbatim to `claude` (known boolean flags such as `--fork-session` and `--strict-mcp-config` do not consume the following argument). These flags are rejected with exit code `2`, in both the bare and `<flag>=<value>` forms:

- `-p` / `--print`: `claude-p` emulates print mode.
- `--settings`: `claude-p` injects its own inline `--settings` for hooks. Use `--extra-hook` or `--setting-json` instead.
- `--bare` / `--safe-mode`: Claude Code skips `--settings` hooks under them, so the relay hooks would never fire.
- `--no-session-persistence`: stops `claude` writing the transcript that `claude-p` reads.
- `--input-format`, `--json-schema`, `--max-budget-usd`: print-mode-only; the interactive session would silently ignore them.
- `--max-turns`, `--fallback-model`, `--include-partial-messages`, `--forward-subagent-text`, `--replay-user-messages`, `--verbose-thinking`: print-mode-only; `claude-p` neither enforces a turn cap or fallback model nor emits those stream events. Library callers get `RunError.InvalidOptions`.
- `--output-format text` or `json` in daemon mode: the daemon always writes stream-json.

`--setting-json` is also refused (exit `2`, `InvalidExtraSettings`) when it is not a JSON object, nests deeper than 128 levels, or sets `"disableAllHooks": true`.

### Other backends (experimental)

```bash
claude-p --backend codex "Reply with the single word OK."
claude-p --backend gemini --output-format json "Summarize README.md"
```

These need the `codex` or `gemini` CLI on `$PATH`, already signed in. They run one turn with `text` or `json` output. There is no daemon mode, resume, or `stream-json`, and Claude-only options exit `2`.

- The prompt is passed as an argument, so other local users can read it in the process list. The command line is limited to 128 KiB.
- The working directory is trusted for the run. Use a directory whose agent configuration you trust.
- An approval prompt ends the run with exit `2`. `--dangerously-skip-permissions` turns approvals off, and for Codex it also turns the sandbox off.

Details: [SPEC.md](SPEC.md), section 5.6.

---

## Output formats

A finished assistant message can have no text. When Stop also has no text, the result is empty and retains usage, turn count and session ID. A message that still calls a tool needs a later final message or nonblank Stop text. Otherwise one-shot mode reports `TranscriptUnavailable` and the daemon reports `result_unavailable`.

| `--output-format` | Stdout |
| --- | --- |
| `text` (default) | Final assistant text and `\n`. |
| `json` | One `claude -p`-shaped `result` envelope: `type`, `subtype`, `session_id`, `result`, `is_error`, `duration_ms`, `duration_api_ms`, `num_turns`, `total_cost_usd`, `usage`, `permission_denials`. |
| `stream-json` | Every JSON line Claude Code appends to its session transcript during the run (transcript `result` lines excluded), then the `result` envelope. |

`stream-json` is not wire-compatible with `claude -p --output-format stream-json`. Event lines use Claude Code's transcript schema (for example `sessionId`, not `session_id`), there is no `system`/`init` line in one-shot mode, and line types follow the transcript. Read `session_id` from the final `result` line.

---

## Exit codes

The native binary sets every code; `bin/claude-p.js` passes it through.

| Code | Meaning |
| --- | --- |
| `0` | Success (`is_error: false`), or daemon shut down cleanly. |
| `1` | Assistant returned an error (`is_error: true`), including `StopFailure`. |
| `2` | Invalid or rejected arguments, empty prompt, missing binary, or a run error: `PermissionPromptBlocked`, `InvalidOptions`, `PromptNotAccepted`, `PromptTruncated`, `TranscriptUnavailable`, `SpawnFailed`, `InvalidExtraSettings`, `InvalidCwd`, `UnexpectedStartupDialog`, or `Interrupted` without a caught signal. Daemon `claude_not_found`, `spawn_failed`, `child_exited`, `unexpected_startup_dialog`, and `prompt_truncated` also exit `2`. |
| `124` | Timeout: `SessionStartTimeout`, `StopTimeout`, or `TranscriptStalled` (one-shot); `session_start_timeout`, `idle_timeout`, or `transcript_stalled` (daemon). |
| `128 + sig` | `SIGINT`, `SIGTERM`, or `SIGHUP`: the binary cleans up and exits `128 + sig` (`130` for `SIGINT`). A duplicate signal within 2 s is ignored, so a process-group `SIGINT` through `bin/claude-p.js` still cleans up. |

Failure messages on stderr carry the stage, cause, status, timings, and PTY byte count only. The recent-screen excerpt, which can contain prompt or tool text, appears only with `--debug` or `CLAUDE_P_DEBUG_SCREEN=1`.

---

## As a Zig library

Requires Zig **0.17.1** and uses `zmux` v0.5.0.

```bash
zig fetch --save=claude_p git+https://github.com/smithersai/claude-p
```

```zig
const std = @import("std");
const claude_p = @import("claude_p");

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;

    var result = try claude_p.run(alloc, .{
        .prompt = "What is the capital of France?",
        .output_format = .text,
        .skip_permissions = true,
    });
    defer result.deinit(alloc);

    std.debug.print("{s}\n", .{result.summary.final_text});
}
```

The Zig API (`claude_p.Options`) also exposes hook/settings composition via `extra_hooks` (`[]const hook.ExtraHook`, the `--extra-hook` flag) and `extra_settings_json` (`?[]const u8`, the `--setting-json` flag), live streaming via `stream_writer`, and multi-turn driving via `claude_p.daemon.run`. See the [Zig Library API Reference](https://smithersai.github.io/claude-p/reference/zig-api/) for every field and error.

---

## Build and test from source

```bash
git clone https://github.com/smithersai/claude-p
cd claude-p
zig build -Doptimize=ReleaseSafe               # requires Zig 0.17.1
zig build test --summary all                   # unit, property & fuzz-corpus tests (no external claude needed)
zig build fuzz                                 # deterministic 15-target adversarial fuzzer (--seed, --iterations)
zig build bench -Doptimize=ReleaseFast         # 17-workload hot-path & O(n) scaling benchmarks (allocs, MiB/s, p50/p95/p99)
python3 scripts/check-bench.py --smoke         # deterministic CI allocation-budget, parity & O(n) scaling gate
./scripts/fuzz-linux.sh                        # Linux: coverage-guided fuzzing of all 34 targets
lake --dir formal build                        # Lean 4 core formal proofs (0 sorry, 0 custom axioms)
python3 verify/check_lean.py                   # Lean 4.35.0 suite + per-theorem axiom audit
python3 verify/differential.py                 # Zig vs Lean differential oracle
python3 verify/smt/run_smt_suite.py            # 17 Z3 SMT models (56 claims) pinned to 28 Zig source spans
python3 scripts/check-memory-audit.py          # MEMORY.md zero-drift audit (32 files, 22 [FV])
zig build fuzz-havoc                           # 4-phase OOM sweep (20 targets), tailer retry, havoc & SharedState concurrency
CLAUDE_P_E2E=1 zig build test-integration --summary all  # real-claude end-to-end tests
node --test .smithers/tests/install-checksum.test.mjs test/mcp.test.mjs tests/prop/mcp_fuzz.mjs tests/prop/js_supplychain_prop.mjs
```

`--summary all` prints the current test counts.

### Verification pillars

- **Formal verification ([`formal/ClaudePFormal.lean`](./formal/ClaudePFormal.lean), [`verify/lean/`](./verify/lean), [`verify/smt/`](./verify/smt)):** Machine-checked Lean 4 theorems (`-DwarningAsError=true`, `0 sorry`, standard axioms only), 17 Z3 SMT models proving 56 bit-precise bounds/overflow/SIMD/state-machine claims pinned to 28 Zig source spans, and a Zig↔Lean differential oracle over randomized inputs and deterministic boundary cases.
- **Adversarial, havoc & coverage-guided fuzzing (`zig build fuzz`, `zig build fuzz-havoc`, `./scripts/fuzz-linux.sh`, `tests/prop/mcp_fuzz.mjs`):** 15-target deterministic Zig fuzzer (`--seed`, `--iterations`) with grammar-guided nested/wide JSON generation, chunk-split invariance, and SIMD vs scalar differential checks; 4-phase OOM-injection (20 targets including >8 KiB stack-buffer heap-spill paths) + tailer retry + multi-threaded + `SharedState` concurrency havoc; 34 coverage-guided `std.testing.fuzz` targets with corpus preflight; and 9,000+ randomized JS supply-chain & MCP fuzz trials.
- **Allocation-profiled & O(n) scaling benchmarks (`zig build bench`, `scripts/check-bench.py`):** 17 workloads in [`bench/bench.zig`](./bench/bench.zig) covering small hot-path, 4 KiB, and 64 KiB scaling payloads with exact `CountingAllocator` allocation counts/bytes, throughput (`MiB/s`), interleaved cold/warm p50/p95/p99/IQR timings, `--json`, exact parity assertions, and a deterministic CI allocation-budget + 4-pair O(n) scaling gate against [`bench/baseline.json`](./bench/baseline.json).

### Verification, testing, safety audit and benchmarks

The following historical measurements are from `main` (2026-12-18, Apple Silicon macOS, Zig 0.17.1, Lean 4.35.0, Z3 5.4.1; Linux coverage-guided fuzzing also runs continuously in GitHub Actions CI and weekly schedules).

| Gate | Command | Result |
| --- | --- | --- |
| Unit, property and fixture tests | `zig build test --summary all` | 852/853 passed (1 skipped) across 15 build steps |
| Node installer, MCP, fuzz & supply-chain suites | `node --test test/mcp.test.mjs .smithers/tests/*.test.mjs tests/prop/mcp_fuzz.mjs tests/prop/js_supplychain_prop.mjs` | 82/82 passed, 0 skipped |
| Lean proofs | `python3 verify/check_lean.py` | 13 modules, 162 theorems, 0 `sorry`. 12 axiom-free, 150 using only `propext`, `Classical.choice`, `Quot.sound` |
| Zig and Lean differential oracle | `python3 verify/differential.py` | 47,616 inputs agree across 15 suites (0 divergences) |
| SMT models pinned to Zig source | `python3 verify/smt/run_smt_suite.py` | 17 models, 56 claims proved, 28 source pins match |
| Resource audit | `python3 scripts/check-memory-audit.py` | 32 files (22 `[FV]`), 13 descriptor/process/signal sites, 154 resource scopes, 0 drift |
| Allocation-failure sweep | `zig build fuzz-havoc -- --smoke` | 2,058 injected failures over 2,538 runs (24 inputs, 20 targets incl. >8 KiB stack-spill), 0 leaks, 0 swallowed errors |
| Tailer retry after failure | `zig build fuzz-havoc -- --smoke` | 12 retried failures over 20 runs (4 transcripts × 2 caps), 0 lost or duplicated lines |
| Multi-threaded & SharedState havoc | `zig build fuzz-havoc -- --smoke` | 4 threads / 42,000 mutated executions + 3 threads / 602 concurrent `SharedState` ops, 0 crashes, 0 races, 0 leaks |
| Deterministic adversarial fuzzer | `zig build fuzz` | 15 targets, 3,000 base iterations/target, 0 crashes, 0 leaks |
| Benchmark parity, allocation & O(n) gate | `python3 scripts/check-bench.py --smoke` | 17 workloads within allocation budgets + 4 O(n) scaling pairs (`0.99×–1.01×` normalized t/size) |

The proofs and models cover these invariants:

- **Paste containment & SIMD fast-skip** ([`Paste.lean`](./verify/lean/ClaudePVerify/Paste.lean), [`paste_chunk.smt2`](./verify/smt/proofs/paste_chunk.smt2)): no prompt makes `PasteChunker` emit `ESC [ 2 0 1 ~`, and ESC-free `< 0xC0` runs preserve `end_match = 0` without UTF-8 splits (justifying 16-byte SIMD bulk copy).
- **PTY DEC framing & SIMD fast-skip** ([`Terminal.lean`](./verify/lean/ClaudePVerify/Terminal.lean), [`terminal_dec.smt2`](./verify/smt/proofs/terminal_dec.smt2)): `DecDecoder.feed` is chunk-split invariant, never overflows its 32-byte carry buffer, and emits nothing on ESC-free spans when idle. A new ESC starts a fresh query even after an incomplete sequence. The differential oracle checks pending bytes and replies for every next byte at each possible carry length.
- **Startup dialogs, `classifyDialog` & CSI stripping** ([`Dialog.lean`](./verify/lean/ClaudePVerify/Dialog.lean)): unknown cursor selection never acts, negative selection never confirms, default options refuse dangerous modals (`bypass_permissions`, `dev_channels`), `lastIndexOfIgnoreCase` finds the exact rightmost case-insensitive match (justifying SIMD backward scan), and `stripCsi` never grows, emits no ESC, and is identity on ESC-free spans.
- **Streaming zero-DOM JSON classifier** ([`StreamJson.lean`](./verify/lean/ClaudePVerify/StreamJson.lean), [`stream_json.smt2`](./verify/smt/proofs/stream_json.smt2)): chunked string matching agrees iff `pieces.flatten = target`, duplicate keys are rejected in every scope (both linear and >16-key hash-map upgrade), and popping a child object restores the exact parent scope.
- **Post-Stop matching & finalizer retry** ([`StopScan.lean`](./verify/lean/ClaudePVerify/StopScan.lean), [`finalizer_retry.smt2`](./verify/smt/proofs/finalizer_retry.smt2)): `normalizedPromptEqual` is an equivalence relation, `confirm_until <= deadline_ns`, `StopFailure` always forces `is_error = true` and clears `"success"`, and stale summaries are deferred until attempt 19 or deadline.
- **Hook nonce auth, JSON depth & path safety** ([`Hook.lean`](./verify/lean/ClaudePVerify/Hook.lean), [`Path.lean`](./verify/lean/ClaudePVerify/Path.lean)): forged nonces are rejected, `jsonNestingDepth <= input.len`, and `validateTranscriptPath` requires leading `/`, no NUL, and no `..` traversal segment.
- **Prompt queue** ([`Queue.lean`](./verify/lean/ClaudePVerify/Queue.lean), [`queue_admission.smt2`](./verify/smt/proofs/queue_admission.smt2)): the 64-prompt and 64 MiB caps hold after any sequence of pushes and pops, and prompts leave in arrival order.
- **Daemon turns** ([`Daemon.lean`](./verify/lean/ClaudePVerify/Daemon.lean)): no event trace writes more `result` frames than dispatched turns or a second `system/init` frame, and a stale `Stop` changes nothing.
- **Transcript accounting & exit codes** ([`Transcript.lean`](./verify/lean/ClaudePVerify/Transcript.lean), [`usage.smt2`](./verify/smt/proofs/usage.smt2), [`emit_exit_code.smt2`](./verify/smt/proofs/emit_exit_code.smt2)): usage addition saturates, repeated `uuid`s are skipped even after intervening records, resume offsets scope parsing to appended bytes, and exit codes strictly partition timeouts (`124`) vs other errors (`2`).
- **Partial usage snapshots** ([`transcript_accounting.zig`](./tests/prop/transcript_accounting.zig)) checks all four counters in generated JSONL by reading accepted records backwards. Run `zig build test-prop -Dtest-filter=transcript` to replay the corpus and check file-to-stream results. The Lean accounting model covers one counter, two named message IDs and anonymous messages. A positive named update replaces its earlier amount. Zero and missing updates preserve it. An explicit zero in a terminal result overrides the total. The differential runner compares the model with the production parser.
- **Flags and environment** ([`Args.lean`](./verify/lean/ClaudePVerify/Args.lean), [`Env.lean`](./verify/lean/ClaudePVerify/Env.lean)): no wrapper-owned flag is rejected, and provider credentials survive the nested-session filter.
- **Bit-precise arithmetic & watchdogs** ([`verify/smt/proofs/`](./verify/smt/proofs)): queue admission, NDJSON line growth, stream tailer partial caps, post-start ring buffer, failure-screen truncation, signal escalation, prompt watchdog termination, timeout/clock arithmetic, and paste chunk indexing cannot overflow or leave their bounds.

The Lean files are models of the Zig code. The differential oracle and the source pins tie them to it: a changed Zig span fails `run_smt_suite.py` until the model is reviewed, and any changed `src/` file fails the [MEMORY.md](./MEMORY.md) audit until its row is reviewed.

Measured `ReleaseFast` benchmark budgets & reference medians (`ns/op`, cold = empty arena per op, warm = retained capacity, plus exact `CountingAllocator` allocations/op and throughput from [`bench/baseline.json`](./bench/baseline.json)):

| Workload | Cold p50 | Warm p50 | Warm MiB/s | Allocs/op | Alloc B/op |
| --- | --- | --- | --- | --- | --- |
| `cli_flag_parsing` | 24,257.2 | 1,506.2 | 152.0 | 4 | 592 |
| `transcript_jsonl_parse` | 55,341.7 | 12,733.9 | 76.9 | 10 | 3,570 |
| `transcript_small_16` | 80,652.6 | 50,628.1 | 82.7 | 10 | 4,473 |
| `transcript_large_256` | 1,526,107.7 | 849,895.8 | 83.4 | 17 | 74,043 |
| `stream_forwardable_4k` | 32,632.8 | 32,332.8 | 129.0 | 0 | 0 |
| `stream_forwardable_64k` | 538,965.2 | 561,406.2 | 125.8 | 0 | 0 |
| `pty_dec_query_framing` | 9,450.8 | 629.0 | 203.2 | 1 | 138 |
| `pty_dec_4k_stream` | 11,054.3 | 2,186.7 | 1,809.5 | 1 | 137 |
| `pty_dec_64k_stream` | 51,160.4 | 33,980.2 | 1,839.4 | 3 | 1,125 |
| `hook_daemon_event_framing` | 8,960.5 | 1,490.7 | 143.3 | 1 | 9 |
| `daemon_line_buffer_64k` | 27,558.9 | 12,307.8 | 5,085.0 | 2 | 387 |
| `paste_chunk_neutralize` | 7,961.2 | 8,263.9 | 325.0 | 0 | 0 |
| `paste_chunk_4k` | 6,084.0 | 6,100.6 | 641.6 | 0 | 0 |
| `paste_chunk_64k` | 98,820.3 | 98,713.0 | 633.2 | 0 | 0 |
| `dialog_strip_and_classify` | 41,474.0 | 38,359.9 | 200.8 | 0 | 0 |
| `emit_and_settings_json` | 33,997.9 | 12,645.8 | 77.5 | 8 | 5,421 |
| `stop_scan_continuation` | 11,076.0 | 3,181.8 | 74.0 | 1 | 161 |

The real-`claude` integration suite (`CLAUDE_P_E2E=1 zig build test-integration`) needs an authenticated Claude session and runs on demand.

### Releases

Pass the full `release-assets/` directory between the build and publish jobs. `--from-assets` checks the version, revision and `SHA256SUMS` digest recorded in `build.json`. The npm-only step verifies the remote tag and published assets before publishing.

`scripts/publish.mjs` refuses to build or attach assets unless the local tag's peeled commit equals `HEAD` and the remote tag, if it exists, peels to the same commit. On reruns it verifies every existing release asset by digest against `SHA256SUMS` and `checksums.json` before reporting success, and uploads only missing assets. It stages the npm package in a private temporary directory with the generated `checksums.json`, checks the packed tarball holds all four platform digests at the `package.json` version, and publishes from there. It never writes `checksums.json` into the repository root. The staging check supports both npm 12 and older `npm pack --dry-run --json` reports.

---

## Caveats

- **macOS and Linux only.** No Windows support (`forkpty` is POSIX-only).
- **Requires `claude` on `$PATH`.** `claude-p` drives the real installed binary.
- **Per-message streaming, not per-token.** `--output-format stream-json --verbose` tails the session JSONL as `claude` flushes complete lines; token-by-token deltas require native `claude -p --include-partial-messages`.
- **Startup overhead.** Expect ~50–200 ms over native `claude -p` for PTY allocation and Ink boot.
- **Upstream coupling.** `claude` is not designed to be driven through its TUI. New startup dialogs, terminal probes, or hook schema changes in future Claude Code releases can break the wrapper; failures surface explicitly rather than silently.

---

## Documentation

- **Documentation site:** <https://smithersai.github.io/claude-p/> (Starlight source in [`docs/`](./docs); preview locally with `cd docs && npm install && npm run dev`).
- **Technical specification:** [`SPEC.md`](./SPEC.md) — module contracts, wire formats, state machines, and test matrix.
- **Agent guide:** [`CLAUDE.md`](./CLAUDE.md) — invariants and gotchas for contributors and coding agents.

## License

MIT. See [`LICENSE`](./LICENSE).
