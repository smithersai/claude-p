import ClaudePVerify.Args
import ClaudePVerify.Env
import ClaudePVerify.Paste
import ClaudePVerify.Queue
import ClaudePVerify.Daemon
import ClaudePVerify.Transcript
import ClaudePVerify.Terminal
import ClaudePVerify.Dialog
import ClaudePVerify.Hook
import ClaudePVerify.Path

/-!
# Verification suite for `smithersai/claude-p`

Each module models one production boundary and proves its safety invariants.
`verify/differential.py` replays the executable models against the Zig code.

| Module | Production source |
| --- | --- |
| `Args` | `src/args/flags.zig` flag tables and rejection |
| `Env` | `src/driver/spawn.zig` child environment filter |
| `Paste` | `src/driver/paste.zig` `PasteChunker.next` |
| `Queue` | `src/daemon/queue.zig` `PromptQueue` |
| `Daemon` | `src/daemon/runtime.zig` turn state machine |
| `Transcript` | `src/transcript.zig` usage, dedup and offset scoping |
| `Terminal` | `src/terminal.zig` `DecDecoder` streaming carry, chunk-split invariance & fast-skip |
| `Dialog` | `src/driver/dialog.zig` cursor-verified confirmation, intent gating & CSI stripping |
| `Hook` | `src/hook.zig` & `src/hook/settings.zig` nonce auth & JSON nesting depth |
| `Path` | `src/transcript/file.zig` `validateTranscriptPath` absolute/NUL/traversal safety |
-/
