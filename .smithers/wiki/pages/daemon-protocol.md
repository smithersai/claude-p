# Multi-Turn NDJSON Daemon Protocol

```mermaid
sequenceDiagram
  participant Client as Controller Process
  participant Daemon as src/daemon.zig
  participant Claude as Interactive claude PTY

  Daemon->>Client: {"type":"system","subtype":"init","session_id":"..."}
  Client->>Daemon: {"type":"user","content":"Analyze build.zig"}
  Daemon->>Claude: Incremental PasteChunker chunks
  Client->>Daemon: {"type":"ping"}
  Daemon->>Client: {"type":"pong","ts":...}
  Claude-->>Daemon: Live transcript JSONL lines
  Daemon-->>Client: Forwarded transcript JSONL lines
  Claude->>Daemon: Stop hook
  Daemon->>Client: {"type":"result","subtype":"success",...}
```

## Stdin and Stdout Framing

`claude-p daemon --output-format stream-json --verbose` keeps one interactive Claude Code PTY alive across multiple turns. Daemon mode rejects `--output-format text` and `--output-format json`.

- **Inbound frames (stdin NDJSON):** `user`, `ping`, `interrupt`. Blank lines are ignored silently. Queue capacity is bounded at 64 prompts and 64 MiB.
- **Outbound protocol rejections:** Non-turn errors (`invalid_json`, `unsupported_frame_type`, `invalid_user_message`, `unsupported_content_block`, `stdin_line_too_large`, `fifo_line_too_large`, `queue_full`) emit `{"type":"error","error":"<reason>"}`.
- **Outbound turn and session results:** `type:"result"` is reserved strictly for turn-ending and session-ending frames (including `claude_not_found`, `spawn_failed`, `permission_prompt_blocked`, `stop_failure`, and watchdog timeouts).

After an interrupt, the daemon waits for `UserPromptSubmit` or a matching new user record before accepting a Stop for the next prompt. The transcript slice begins at that user record. A completed turn may return an empty string. If a tool is still pending and Stop supplies no answer, the daemon emits `result_unavailable`.

## Responsiveness and Dual Watchdogs

1. **Incremental paste:** `PendingPaste` in `src/daemon/paste.zig` (re-exported by `src/daemon/turn.zig`) writes one `PasteChunker` chunk per loop tick instead of blocking, so `ping` replies within milliseconds and `interrupt` can abort mid-paste.
2. **Dual watchdogs:** Independent idle-PTY (`--idle-timeout`) and transcript-stall (`--transcript-idle-timeout`) watchdogs in `src/daemon/runtime.zig` monitor `.busy` turns only (never tripping while `.idle`) and exit `124` on stall.
3. **PTY trace gating:** `[pty-trace]` stderr diagnostics remain silent unless `--debug` or `CLAUDE_P_PTY_TRACE` is set.
4. **Shared startup logic:** `src/daemon.zig` delegates dialog handling, paste chunking, and env filtering to `src/driver.zig` (backed by `src/driver/{dialog,paste,env,spawn,runtime}.zig`).

## Related Wiki Pages

- [[index]]
- [[startup-dialogs-and-paste]]
- [[transcript-and-streaming]]

## Cancelling a one-shot MCP request

For `claude_p_run`, send `notifications/cancelled` with the original JSON-RPC ID in `params.requestId`. The server signals only the matching process and suppresses its response. A process that ignores SIGTERM gets SIGKILL after 1.5 seconds. Closing stdin lets pending calls finish. SIGINT, SIGTERM and SIGHUP stop active one-shot processes and shut down daemons. Use `claude_p_daemon_interrupt` to interrupt a turn in a persistent session.

## Timeout handling in the MCP adapter

When `claude_p_daemon_send` times out, the caller gets a timeout error immediately. The session remains busy. The adapter repeats the interrupt every 250 ms until the pending turn ends and discards its result. A subsequent send waits for that cleanup before starting its own timer. If the daemon never finishes the old turn, the adapter stops it after 10 seconds plus 1 ms per 200 bytes of the original frame. Start a fresh session in that case.

A `fifo_line_too_large` error does not end a turn or this cleanup, because the daemon is still running that turn. An error that rejects the prompt itself, such as `queue_full`, ends the turn at once because no `result` follows.
