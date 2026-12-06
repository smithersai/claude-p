import ClaudePVerify.Args
import ClaudePVerify.Env
import ClaudePVerify.Paste
import ClaudePVerify.Queue
import ClaudePVerify.Daemon
import ClaudePVerify.Transcript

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
-/
