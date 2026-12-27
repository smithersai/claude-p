# Transcript Parsing, Resume Offset Isolation, and Stop Races

```mermaid
flowchart LR
  Session["Claude Session JSONL"] --> Offset["Resume Byte Offset Snapshot"]
  Offset --> Tailer["src/stream.zig pread Tailer (16 MiB cap)"]
  Tailer --> Parser["src/transcript.zig parseWithOptions"]
  Parser --> Dedup["Deduplicate by uuid and message.id"]
  StopHook["Stop / StopFailure Hook"] --> Confirm["Provisional Stop Window (150ms / 2000ms)"]
  Confirm --> FlushRetry["Flush Retry Loop (20x20ms or 30x25ms)"]
  FlushRetry --> Dedup
  Dedup --> Emit["src/emit.zig (text / json / stream-json)"]
```

## Resume Offset Isolation

When `--resume` or `--continue` is active, the session transcript file already contains prior turns. Re-parsing the whole file would duplicate historical assistant output and inflate token usage.

Both modes wait for restored UI quiescence (400 ms, capped at 6000 ms), snapshot the turn offset and parse bytes from the open transcript file. Replacing or truncating the file invalidates that offset. For an unfamiliar resumed file, the reader waits for a matching user record appended after the first observation. Without a verified boundary, only the hook can supply an answer.

## Deduplication and Stream Capping

- `src/transcript/file.zig` opens transcript files with `O_NOFOLLOW` to reject symlinks and path traversal, and `src/transcript.zig` deduplicates transcript records by `uuid` and token usage records by `message.id` so multi-chunk streaming entries never double-count turns or tokens.
- `src/stream.zig` uses `pread`-based line buffering and discards any partial line exceeding 16 MiB to protect memory bounds.

## Provisional Stop and Flush Races

A `Stop` hook can fire before the final assistant record flushes to disk, or a user-registered `--extra-hook Stop=` can block continuation:
1. Both modes confirm immediately on a `stop_hook_summary` record with `preventedContinuation: false`, otherwise wait a fallback window (150 ms default, 2000 ms with `--extra-hook Stop=`).
2. A later `Stop` replaces the pending hook. A summary with `preventedContinuation: true` cancels it. Without a summary, unresolved continuation activity cancels the stop at expiry.
3. After confirmation, the one-shot driver tries up to 20 times at 20 ms intervals within the deadline. The daemon tries up to 30 times at 25 ms intervals. Matching final text or a matching error can end the wait early. An empty final message retains its usage and session ID. A pending tool call, even one accompanied by text, requires a later answer or nonblank `last_assistant_message` from the hook.
4. `StopFailure` parses the transcript first so token usage and turn counts are preserved, forces `is_error: true`, and attaches `"error":"stop_failure"` in daemon mode.

## Related Wiki Pages

- [[hook-relay-and-fifo]]
- [[daemon-protocol]]
- [[fuzzing-and-verification]]
