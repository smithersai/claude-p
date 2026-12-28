# Resource ownership in claude-p

This audit covers every Zig file under `src/`: who owns each allocation, file descriptor, temporary path, child process and signal handler, and what evidence backs that claim. `python3 scripts/check-memory-audit.py` fails CI when any audited file changes, when cited evidence disappears, or when the resource-operation index drifts. After reviewing a change against its row, run the script with `--update`.

## Evidence tiers

Each row lists the strongest evidence first.

| Tier | Meaning |
| --- | --- |
| `[FV]` | A Lean theorem or a pinned SMT model proves a stated invariant of code in this file. The proof covers that invariant, not the whole file. `verify/differential.py` and `verify/smt/model_pins.json` tie the models to the source. |
| `[FUZZ]` | A property test, coverage-guided fuzz target, allocation-failure sweep or havoc run exercises the ownership paths under a leak-checking allocator. |
| `[TEST]` | A targeted unit or fixture test covers the path. |
| `[ARG]` | Source-level argument only. No row currently rests on argument alone. |

The digests check review freshness. They do not prove leak freedom, and the audit does not extend into the external zmux library.

## File inventory

| Source | Tiers | Resource contract | Evidence | Reviewed SHA-256 |
| --- | --- | --- | --- | --- |
| `src/args.zig` | [FUZZ] [TEST] | Options.deinit releases the parser lists. Argument slices passed into parse must stay alive through the run. | `tests/havoc.zig`, `tests/prop/args_prop.zig`, `tests/args_cli_tests.zig` | `8e4696361e8844e7f0166c29fcaa3bbfe267b5958314dc6c3257b59f4f96f1d4` |
| `src/args/flags.zig` | [FV] [FUZZ] | FlagMatch and ExtraHook borrow names and values from argv. Their slices share its lifetime. | `formal/ClaudePFormal.lean`, `verify/lean/ClaudePVerify/Args.lean`, `verify/differential.py`, `tests/prop/args_flags_prop.zig` | `a4875dd56c0f2d16870ef937828b8b3cb008ff2dbf75fb99c2e8f68ed0eb87df` |
| `src/daemon.zig` | [TEST] | runWithIo encloses the hook harness, child session and loop. Session teardown must finish before freeing callback state. | `tests/daemon_fixtures.zig` | `c300a95f15c4bb3b964469a65e10ea6e16ff28817c1c06b392d4d1c5c44e1bdc` |
| `src/daemon/paste.zig` | [FUZZ] | PendingPaste retains the prompt across ticks. The active turn must retain its bytes through the last write. | `tests/prop/daemon_protocol_turn_prop.zig` | `4b3e7de98b8004a8a6495e9b8a0ac04b065c721c1f803a3a568d256be60f2c03` |
| `src/daemon/protocol.zig` | [FV] [FUZZ] | Frame parsing copies message content before dropping the JSON parse tree. The receiver owns the returned message. | `verify/smt/proofs/line_buffer.smt2`, `verify/smt/proofs/elapsed.smt2`, `tests/havoc.zig`, `tests/prop/daemon_protocol_turn_prop.zig` | `7a78c4b045771c37bd213a1f5b2ce241cb10f833faddd344f87d3a8d73093422` |
| `src/daemon/queue.zig` | [FV] [FUZZ] | PromptQueue.push consumes its input even when full or append fails. pop transfers one buffer and deinit frees the remaining suffix. | `verify/lean/ClaudePVerify/Queue.lean`, `verify/smt/proofs/queue_admission.smt2`, `verify/differential.py`, `tests/havoc.zig`, `tests/prop/daemon_queue_prop.zig` | `31c5d88e95169fc9b0487e4489b3cca1aadfeb3051cbe345926a907efc7fda9f` |
| `src/daemon/runtime.zig` | [FV] [FUZZ] | DaemonLoop.deinit releases active turn, pending Stop and queued messages. A queued prompt transfers ownership when selected. | `verify/lean/ClaudePVerify/Daemon.lean`, `tests/prop/daemon_runtime_fuzz.zig` | `0d345be3320c8e72037acfdefa2acbffcc3e0b74e8f226d0d7c69190a8affe89` |
| `src/daemon/turn.zig` | [FV] [FUZZ] | TurnTranscript owns its path and optional tailer. Reset closes the old tailer before reusing offsets. readFileRange frees its buffer on short-read resize failure. | `verify/smt/proofs/range.smt2`, `verify/lean/ClaudePVerify/Transcript.lean`, `tests/prop/daemon_protocol_turn_prop.zig` | `80de7a494e980319ca33f058b886d112f13bec680f75bcda575c77a720d1b027` |
| `src/driver.zig` | [FUZZ] [TEST] | The session callback borrows shared state during execution. Shutdown must release the child and stop callback delivery before freeing the buffers. | `tests/prop/runtime_concurrency_fuzz.zig`, `tests/driver_fixtures.zig` | `7f1e6f8efece816d34f6c1a159da726a2539a5df964044693f0d17bdf1d36956` |
| `src/driver/backend.zig` | [TEST] | Launch owns an arena for argv, environment entries and settings text. deinit deletes the Gemini settings file, which lives under `~/.gemini`. | `tests/backend_fixtures.zig`, `src/driver/backend.zig` | `15e67247b749d4b69b1e18915c48ab2e5226bf3fdf029c82fb373ee1f39b31a4` |
| `src/driver/backend_session.zig` | [TEST] | BackendRunner borrows the FIFO descriptor, PTY session and shared state. It owns its FIFO buffer and the strings copied from relay events, and frees a replaced string before storing the next one. | `tests/backend_fixtures.zig`, `src/driver/backend_session.zig` | `fcee1040e7935dba4457c0cc927af84b99e1cb600f6c95ce3ac50088318ac97d` |
| `src/driver/backend_turn.zig` | [TEST] | TurnEnd owns its text until intoSummary takes it. JSON trees live in a per-call arena, and each poll frees its file slice. | `tests/backend_fixtures.zig`, `src/driver/backend_turn.zig` | `2194380be54f46488f32eab67b85d24fce1c4a9fc0f8ea914cfde436a18bbc84` |
| `src/driver/diag.zig` | [FV] [FUZZ] | Failure-screen rendering uses the supplied bounded output array. Returned slices borrow its storage. | `verify/smt/proofs/diag_screen.smt2`, `tests/fuzz.zig`, `tests/prop/driver_diag_prop.zig` | `f6925f1dc5d7f7d52f3a00131fac7d207063a1974eaf4a16f1eb1dec4935d0f5` |
| `src/driver/dialog.zig` | [FV] [FUZZ] | stripCsiInto borrows the caller buffer and SIMD-copies non-ESC runs; classifyDialog uses SIMD backward scan. The allocating stripCsi form returns owned output. | `verify/lean/ClaudePVerify/Dialog.lean`, `verify/differential.py`, `tests/havoc.zig`, `tests/fuzz.zig`, `tests/prop/driver_dialog_watchdog_prop.zig` | `e00d0871b55f075a5f0d5248b5f3fe0f8207df03d04de232ddea242da0f185ba` |
| `src/driver/env.zig` | [FUZZ] | Argv.deinit and Result.deinit are distinct ownership boundaries for launch arguments and completed run output. | `tests/havoc.zig`, `tests/prop/driver_paste_env_prop.zig`, `tests/fuzz.zig` | `de0eef91e74bd4cf4fa87ea44a86ba44ea0f276e41153d3d2262a72c8598e3a5` |
| `src/driver/finalizer.zig` | [FV] [FUZZ] | FinalizerState owns the transcript path, tailer, session ID and Stop fields. It frees superseded candidates and transfers only the selected summary. The Stop grace period is clamped to the deadline and retries are bounded. | `verify/smt/proofs/finalizer_retry.smt2`, `verify/lean/ClaudePVerify/StopScan.lean`, `tests/havoc.zig`, `tests/prop/driver_finalizer_prop.zig` | `20c0f9b6bb0f03eb22446201333f17957a3cf94735915d3dfd532d9be09da736` |
| `src/driver/paste.zig` | [FV] [FUZZ] | PasteChunker SIMD-copies ESC-free ASCII runs into a fixed chunk array and retains only input position and partial delimiter state. The sink consumes each slice before buffer reuse. | `verify/lean/ClaudePVerify/Paste.lean`, `verify/smt/proofs/paste_chunk.smt2`, `verify/smt/proofs/pause.smt2`, `verify/differential.py`, `tests/havoc.zig`, `tests/fuzz.zig`, `tests/prop/driver_paste_env_prop.zig` | `d5803b999ec4c53cf7073364991f6f005c6aedcb6a6ab448958dfba42ba80b1a` |
| `src/driver/runtime.zig` | [FV] [FUZZ] [TEST] | The reader callback locks the DEC queue before appending. The PTY writer removes bytes under that mutex and writes after unlocking. Teardown follows callback shutdown. | `verify/smt/proofs/post_start_ring.smt2`, `tests/havoc.zig`, `tests/prop/runtime_concurrency_fuzz.zig`, `tests/driver_fixtures.zig` | `3b96329f5a913d020fb7858627a968c21d9299cbfcc544244fedbb64afb020da` |
| `src/driver/session.zig` | [FV] [FUZZ] | SessionRunner borrows the FIFO descriptor and PTY session. It releases its FIFO buffer and finalizer on deinit. The finalizer owns the session ID copied from SessionStart. | `formal/ClaudePFormal.lean`, `tests/prop/driver_session_prop.zig` | `b5ba121bef4b8839aaa50ff22cc3b2bae2d4f16334b4d96c4bc94ddc108867ad` |
| `src/driver/spawn.zig` | [FV] [FUZZ] | Each owned child-environment entry is released by freeChildEnv, including on a partial environment build. | `formal/ClaudePFormal.lean`, `verify/lean/ClaudePVerify/Env.lean`, `verify/differential.py`, `tests/havoc.zig`, `tests/prop/driver_spawn_prop.zig` | `dd85abf892f8ee63bd2b1b0cb0f94c7ad45f031b6b8ae983c18d6d28a67bcf22` |
| `src/driver/stop_scan.zig` | [FV] [FUZZ] | Stop scans borrow the prompt, parse JSON in an 8 KiB stack-backed arena, and bound reads to a transcript range. Owned summaries and extracted paths cross the caller boundary. | `verify/lean/ClaudePVerify/StopScan.lean`, `verify/differential.py`, `tests/havoc.zig`, `tests/fuzz.zig`, `tests/prop/driver_stop_scan_prop.zig` | `7f7f7866921678ebbe6bf976804207b45d214e0e9599052105577e79796846ea` |
| `src/driver/watchdog.zig` | [FV] [FUZZ] | InterruptScope controls interrupt state across runs. Deadline checks access the monotonic clock independently of prompt storage. | `verify/smt/proofs/prompt_watchdog.smt2`, `tests/prop/driver_dialog_watchdog_prop.zig` | `3607a650832a5898a583f9e2360000ff56120fa22fb2b68a95421445730a2142` |
| `src/emit.zig` | [FV] [FUZZ] | ResultEnvelope borrows summary data while serializing; exit codes and error-envelope is_error semantics are proved in Z3. Writers stay owned by callers across write failures. | `verify/smt/proofs/emit_exit_code.smt2`, `tests/havoc.zig`, `tests/fuzz.zig`, `tests/prop/daemon_emit_prop.zig` | `c30c9b5d405a7dc8b966c786c0c4d9090e39e63723c2e9f95a612ae97873b032` |
| `src/hook.zig` | [FV] [FUZZ] | HookHarness owns the per-run FIFO and temporary paths. Setup failure and deinit clean up acquired resources. failureDescription returns an owned copy of the first nonblank message. | `verify/lean/ClaudePVerify/Hook.lean`, `verify/differential.py`, `tests/havoc.zig`, `tests/prop/hook_prop.zig` | `a6f61017f42486da66c5513dc455213b651a456f43a140fb79c401f5949b1e02` |
| `src/hook/settings.zig` | [FV] [FUZZ] | JSON parse trees are scratch data. The generated settings and quoted shell command are owned byte slices. | `verify/lean/ClaudePVerify/Hook.lean`, `verify/differential.py`, `tests/havoc.zig`, `tests/prop/hook_settings_prop.zig` | `19cec390888bb14123b95c74ac1d1c3cb4523a07ff34131e886ef95785afd3cc` |
| `src/main.zig` | [FV] [TEST] | The first signal records the interruption atomically for cleanup in normal control flow. Later escalation restores the default handler before raising the signal. | `verify/smt/proofs/timeouts.smt2`, `verify/smt/proofs/signal_escalation.smt2`, `tests/main_launcher_test.zig` | `6524e5f682bb2fb6fc7c77e087a9daab58d4e6c22536d7c7c186a33082c99446` |
| `src/platform.zig` | [TEST] | POSIX descriptors are either passed through or transferred after successful creation. Locking delegates allocation and release to the original allocator. | `tests/main_launcher_test.zig` | `ec51d0a781f91fc494f4bc125c953a7c98a386eb198958b2d9b84ed9c8fca559` |
| `src/repeat.zig` | [TEST] | The repeated byte sequence is produced at compile time and has static storage. | `src/driver/session.zig` | `8e5f1dcf8c3e49623dc0fbf450f414bdc35004ad5b3af98f80594bc62b09cd2a` |
| `src/root.zig` | [TEST] | The exported run API transfers a Result to the caller for deinit with the same allocator. | `tests/module_fixtures.zig` | `6bab10da522d09f25bc9abe9f3942316b0e48f84b0b50dd5db7527d10c99b886` |
| `src/stdin.zig` | [FV] [FUZZ] | readBounded borrows the descriptor and returns owned prompt bytes. Its maximum size and polling deadlines bound input accumulation. | `verify/smt/proofs/timeouts.smt2`, `tests/havoc.zig`, `tests/prop/stdin_prop.zig` | `a9c2c7a7149fab0ef574ab3fb5468ffe2050271fae07f80aa4cad1e0504740f8` |
| `src/stream.zig` | [FV] [FUZZ] | Tailer owns its opened file and incomplete line buffer between polls, releasing both on deinit. | `verify/smt/proofs/stream_tailer.smt2`, `tests/havoc.zig`, `tests/prop/stream_transcript_deep_fuzz.zig` | `9688045f340acd232241b510204b6d32261ae59279191eb29ccd9400778cf864` |
| `src/stream/json.zig` | [FV] [FUZZ] | isForwardable scans JSON in a stack-backed arena (2 KiB fallback, zero heap allocs on typical lines) and releases all scratch allocations before returning. | `verify/lean/ClaudePVerify/StreamJson.lean`, `verify/smt/proofs/stream_json.smt2`, `verify/differential.py`, `tests/fuzz.zig`, `tests/havoc.zig`, `tests/prop/stream_json_prop.zig` | `cd51bcc298dd621fc5509b9b5e29eb0b41aec987f0bbfd723103865977e37fb6` |
| `src/terminal.zig` | [FV] [FUZZ] | DecDecoder owns fixed carry storage and SIMD-skips ESC-free spans. The output list belongs to the caller and grows with its allocator. | `verify/lean/ClaudePVerify/Terminal.lean`, `verify/smt/proofs/terminal_dec.smt2`, `verify/differential.py`, `tests/havoc.zig`, `tests/prop/terminal_prop.zig` | `3b81baf0924eb4b8d339c157f7cd8281f5c46bd4121a12a022a43fb6eff80068` |
| `src/transcript.zig` | [FV] [FUZZ] | RecordAcc reuses a per-line scratch arena (retaining capacity and propagating OOM on reset). Summary bytes survive arena teardown and are freed by Summary.deinit. | `verify/lean/ClaudePVerify/Transcript.lean`, `tests/havoc.zig`, `tests/prop/transcript_stream_prop.zig` | `62c5467faf8feff637f741ed792bde5be7816443057d61a31b626eb821b61c22` |
| `src/transcript/file.zig` | [FV] [FUZZ] | openTranscriptRegularFile transfers the open file. readOpenedSlice borrows that file and returns caller-owned bytes. Summary.deinit frees final text, identifiers, replay and optional fields. | `verify/smt/proofs/usage.smt2`, `verify/lean/ClaudePVerify/Transcript.lean`, `verify/lean/ClaudePVerify/Path.lean`, `verify/differential.py`, `tests/prop/transcript_file_prop.zig` | `36177f2b4864ec51191e509a7eabf2fedd19200deca4433b18e5a9855e063136` |

## Descriptors, temporary files, child process and signals

| Site | Kind | Lifetime and cleanup |
| --- | --- | --- |
| `src/hook.zig::createWithOptions` | tmpfs | Creates `$TMPDIR/claude-p-<pid>-<rand>/`, `events.fifo` (mode 0600) and `hook.sh` (exclusive, mode 0700). Each step registers an `errdefer`, so a failure at any allocation removes what was created. `tests/havoc.zig` fails every allocation in turn and checks the temporary root is empty afterwards. |
| `src/hook.zig::HookHarness.deinit` | tmpfs | Unlinks the FIFO, the script and the directory, then frees the four owned paths. Nothing is ever written under `~/.claude/`. |
| `src/driver.zig::runSession` | fd | Owns the hook harness for the run (`defer harness.deinit()`), so the temporary directory outlives the child that writes to its FIFO. |
| `src/driver.zig::spawnAndExecute` | fd | Opens the FIFO read end `O_RDONLY | O_NONBLOCK | O_CLOEXEC` before the child exists and closes it with `defer` after the session is destroyed. |
| `src/driver.zig::spawnAndExecute` | process | `zmux.NativeSession.create` forks `claude` under a PTY. `defer pty.destroy()` runs before `shared.deinitBuffers()`, so the reader thread stops delivering `onZmuxEvent` callbacks before their buffers are freed. |
| `src/daemon.zig::runWithIo` | fd | Same FIFO order as one-shot mode: open non-blocking read end, then create the session, then `defer std.posix.close`. |
| `src/daemon.zig::runWithIo` | process | `defer session.destroy()` reaps the child and closes the PTY master on every return path, including startup failures after the spawn. |
| `src/driver/backend.zig::prepare` | fd | Creates the Gemini settings file with mode `0600` under `~/.gemini`, closes it with `defer`, and records its path so `Launch.deinit` deletes it. |
| `src/driver/finalizer.zig::refresh` | fd | Closes the descriptor on return unless ownership transferred to the tailer. Reset and deinit close the tailer. |
| `src/stream.zig::Tailer.open` | fd | Takes the validated transcript descriptor. `Tailer.deinit` closes it and frees the partial-line buffer. `reopenAt` opens the replacement before closing the old descriptor, so a failed reopen keeps the tailer usable. |
| `src/transcript/file.zig::openTranscriptRegularFile` | fd | Opens with `O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_NOCTTY`. `errdefer file.close()` covers the non-regular-file rejection. |
| `src/stdin.zig::readBounded` | fd | Borrows the descriptor and never closes it. The byte cap, the poll slice and the deadline bound how long and how much it reads. |
| `src/main.zig::readInputFile` | fd | Opens the input file in nonblocking mode and lends the descriptor to readPromptBytes. The file closes on return. A fatal read error exits the process. |
| `src/main.zig::installSignalHandlers` | signal | Installs `onSignal` for the handled signals. The handler only touches atomics, the monotonic clock and `raise`, all async-signal-safe. |
| `src/main.zig::onSignal` | signal | The first signal records itself and requests an interrupt, so cleanup runs in normal control flow (`defer`s remove the harness and destroy the child). A repeat after the 2 s window restores the default action and re-raises. |
| `src/driver/watchdog.zig::requestInterrupt` | signal | Lock-free: one `fetchAdd` and one `store`. `InterruptScope` makes a nested run observe an interrupt even if an outer run cleared the flag. |

## Resource operations by scope

Each scope inherits the contract of its file row. Counts are call sites, independent of how often a path executes. The index omits inline test blocks. `scripts/memory-sites.py` generates it.

<!-- scopes:begin -->
| Source scope | Calls |
| --- | --- |
| `src/args.zig::applyValue` | append×1 |
| `src/args.zig::consumeVariadicInto` | append×2 |
| `src/args.zig::deinit` | deinit×4 |
| `src/args.zig::parseKnownFlag` | append×3 |
| `src/args.zig::parsePassthroughOrPositional` | append×5 |
| `src/args.zig::parseWithDiag` | deinit×1 |
| `src/daemon/protocol.zig::extractContent` | alloc×1, dupe×1 |
| `src/daemon/protocol.zig::isFrameOfType` | allocator×2, deinit×1, parseFromSliceLeaky×1 |
| `src/daemon/protocol.zig::next` | appendSliceAssumeCapacity×1, clearRetainingCapacity×2, ensureTotalCapacityPrecise×1 |
| `src/daemon/protocol.zig::parseInputFrame` | allocator×2, deinit×1, free×1, parseFromSliceLeaky×1 |
| `src/daemon/protocol.zig::parseUserMessageContent` | allocator×2, deinit×1, parseFromSliceLeaky×1 |
| `src/daemon/queue.zig::deinit` | deinit×1, free×1 |
| `src/daemon/queue.zig::pop` | clearRetainingCapacity×1, shrinkRetainingCapacity×1 |
| `src/daemon/queue.zig::push` | append×1, free×2 |
| `src/daemon/queue.zig::settleBeforePrompt` | isInterrupted×2 |
| `src/daemon/runtime.zig::checkInterruptAndWatchdog` | isInterrupted×1 |
| `src/daemon/runtime.zig::deinit` | deinit×4, free×2 |
| `src/daemon/runtime.zig::dispatchNextPrompt` | free×1, isInterrupted×1 |
| `src/daemon/runtime.zig::drainStdin` | handleInterruptFrame×1 |
| `src/daemon/runtime.zig::handleHookEvent` | free×2 |
| `src/daemon/runtime.zig::handlePermissionRequest` | free×1 |
| `src/daemon/runtime.zig::handleStopHook` | dupe×1 |
| `src/daemon/runtime.zig::runLoop` | checkExitAndTimeouts×1, checkInterruptAndWatchdog×1, clearInterrupt×1, drainFifo×1, isInterrupted×1 |
| `src/daemon/turn.zig::begin` | deinit×2, open×1 |
| `src/daemon/turn.zig::clearStop` | free×1 |
| `src/daemon/turn.zig::deinit` | free×1 |
| `src/daemon/turn.zig::emitFallbackStopLast` | free×1 |
| `src/daemon/turn.zig::emitTurnResult` | deinit×1, dupe×1, free×3 |
| `src/daemon/turn.zig::observePath` | free×2 |
| `src/daemon/turn.zig::pollTurnSummary` | deinit×3, free×1 |
| `src/daemon/turn.zig::readFileRange` | alloc×1, free×1, realloc×1 |
| `src/daemon/turn.zig::refresh` | close×1, deinit×2, open×1, openTranscriptRegularFile×1 |
| `src/daemon/turn.zig::reset` | deinit×1 |
| `src/daemon/turn.zig::status` | close×1, free×1, openTranscriptRegularFile×1 |
| `src/daemon.zig::openHarnessFifo` | dupeSentinel×1, free×1, openatZ×1 |
| `src/daemon.zig::run` | writeFailureExit×1 |
| `src/daemon.zig::runSessionLoop` | create×1, deinit×1, deinitBuffers×1, destroy×1 |
| `src/daemon.zig::runWithIo` | allocator×1, buildChildEnv×1, clearInterrupt×1, close×1, createWithOptions×1, deinit×1, exit×1, free×1, freeChildEnv×1, isInterrupted×1 |
| `src/driver/backend.zig::codexArgv` | append×2, appendSlice×6, toOwnedSlice×1 |
| `src/driver/backend.zig::codexHookHash` | allocPrint×2 |
| `src/driver/backend.zig::codexHooksOverride` | deinit×1, dupe×1 |
| `src/driver/backend.zig::codexTrustOverride` | allocPrint×1 |
| `src/driver/backend.zig::deinit` | deinit×1, deleteFile×1 |
| `src/driver/backend.zig::geminiArgv` | allocPrint×1, append×3, appendSlice×2, toOwnedSlice×1 |
| `src/driver/backend.zig::geminiDefaultsInUse` | statFile×1 |
| `src/driver/backend.zig::geminiDefaultsJson` | deinit×1, dupe×1 |
| `src/driver/backend.zig::geminiDefaultsPath` | allocPrint×2, createDir×1 |
| `src/driver/backend.zig::overrideEnv` | allocPrint×1, append×1, free×2 |
| `src/driver/backend.zig::prepare` | allocator×1, close×1, createFile×1, deinit×1, dupe×1 |
| `src/driver/backend.zig::snakeCase` | append×2, toOwnedSlice×1 |
| `src/driver/backend_session.zig::codexTurn` | dupe×1 |
| `src/driver/backend_session.zig::deinit` | deinit×1, free×1 |
| `src/driver/backend_session.zig::drainFifo` | appendSlice×1, shrinkRetainingCapacity×1 |
| `src/driver/backend_session.zig::execute` | drainFifo×1, isInterrupted×1 |
| `src/driver/backend_session.zig::geminiTurn` | dupe×1, free×1 |
| `src/driver/backend_session.zig::handleEvent` | dupe×1 |
| `src/driver/backend_session.zig::onPermission` | free×2 |
| `src/driver/backend_session.zig::replace` | free×1 |
| `src/driver/backend_turn.zig::feed` | allocator×1, deinit×1, dupe×1 |
| `src/driver/backend_turn.zig::geminiTurnEnd` | allocator×1, deinit×1, dupe×1, getOrPut×1 |
| `src/driver/backend_turn.zig::intoSummary` | dupe×2, free×2 |
| `src/driver/backend_turn.zig::parseObject` | parseFromSliceLeaky×1 |
| `src/driver/backend_turn.zig::poll` | free×1 |
| `src/driver/backend_turn.zig::turnEndsUnderAllocationFailure` | deinit×1, free×1 |
| `src/driver/dialog.zig::stripCsi` | alloc×1, free×1, realloc×1 |
| `src/driver/env.zig::appendOptPair` | append×2 |
| `src/driver/env.zig::buildArgv` | allocPrint×1, append×4, appendSlice×4, deinit×1, free×1, toOwnedSlice×1 |
| `src/driver/env.zig::deinit` | deinit×1, free×2 |
| `src/driver/finalizer.zig::acceptParsedSummary` | free×2 |
| `src/driver/finalizer.zig::candidate` | free×1, readOpenedSlice×1 |
| `src/driver/finalizer.zig::checkProvisionalStop` | free×1 |
| `src/driver/finalizer.zig::deinit` | deinit×1, free×4 |
| `src/driver/finalizer.zig::fallbackStopSummary` | dupe×2, free×2 |
| `src/driver/finalizer.zig::hookSessionId` | dupe×1, free×1 |
| `src/driver/finalizer.zig::recordStop` | dupe×1, free×2 |
| `src/driver/finalizer.zig::refresh` | close×1, openTranscriptRegularFile×1 |
| `src/driver/finalizer.zig::resetTranscript` | deinit×1 |
| `src/driver/finalizer.zig::resolveFinalSummary` | deinit×4, dupe×1, isInterrupted×1 |
| `src/driver/paste.zig::checkDeadline` | isInterrupted×1 |
| `src/driver/runtime.zig::decRepliesInto` | allocator×2, initCapacity×1 |
| `src/driver/runtime.zig::deinitBuffers` | deinit×2 |
| `src/driver/runtime.zig::flushPendingToPty` | replaceRangeAssumeCapacity×1 |
| `src/driver/runtime.zig::recordPreStart` | appendSlice×1, shrinkRetainingCapacity×1 |
| `src/driver/runtime.zig::sleepPumpingDec` | isInterrupted×1 |
| `src/driver/runtime.zig::waitForOutputQuiet` | isInterrupted×1 |
| `src/driver/session.zig::deinit` | deinit×2 |
| `src/driver/session.zig::drainFifo` | appendSlice×1, shrinkRetainingCapacity×1 |
| `src/driver/session.zig::execute` | checkDeadlinesAndExit×1, deinit×1, drainFifo×1, isInterrupted×1 |
| `src/driver/session.zig::onPermissionRequest` | free×1 |
| `src/driver/session.zig::onPromptSubmit` | free×1 |
| `src/driver/session.zig::onSessionStart` | free×1, isInterrupted×1 |
| `src/driver/session.zig::retryNeeded` | drainFifo×1 |
| `src/driver/session.zig::updateTranscriptFromEvent` | free×2 |
| `src/driver/spawn.zig::absolutePath` | realPathAlloc×1 |
| `src/driver/spawn.zig::appendEnv` | allocPrint×1, append×1, free×1 |
| `src/driver/spawn.zig::buildChildEnv` | deinit×1 |
| `src/driver/spawn.zig::buildShellCommandInDir` | free×3 |
| `src/driver/spawn.zig::freeChildEnv` | deinit×1, free×1 |
| `src/driver/spawn.zig::isExecutableFile` | statFile×1 |
| `src/driver/spawn.zig::resolveClaudeBinary` | free×1, getEnvVarOwned×1 |
| `src/driver/spawn.zig::resolveClaudeBinaryIn` | free×1, join×1 |
| `src/driver/spawn.zig::resolveCwd` | free×1, realPathAlloc×1, statFile×1 |
| `src/driver/spawn.zig::shellQuoteArgv` | append×1, deinit×1, toOwnedSlice×1 |
| `src/driver/spawn.zig::shellQuoteOne` | append×3, appendSlice×1 |
| `src/driver/spawn.zig::validateCwd` | free×1 |
| `src/driver/stop_scan.zig::classifyAssistantContinuation` | appendSlice×1, deinit×1 |
| `src/driver/stop_scan.zig::extractSafeTranscriptPath` | free×1 |
| `src/driver/stop_scan.zig::findPromptTurnOffset` | close×1, openTranscriptRegularFile×1 |
| `src/driver/stop_scan.zig::matchesPrompt` | allocator×2, deinit×1, parseFromSliceLeaky×1 |
| `src/driver/stop_scan.zig::preferStopText` | dupe×1, free×3 |
| `src/driver/stop_scan.zig::promptOffsetFrom` | clearRetainingCapacity×1, deinit×1 |
| `src/driver/stop_scan.zig::read` | clearRetainingCapacity×1, deinit×1 |
| `src/driver/stop_scan.zig::stopRecordStatus` | allocator×2, deinit×1, parseFromSliceLeaky×1 |
| `src/driver/stop_scan.zig::synthesizeStopFailureSummary` | dupe×3, free×2 |
| `src/driver/stop_scan.zig::transcriptSize` | close×1, openTranscriptRegularFile×1 |
| `src/driver/stop_scan.zig::userPromptMatches` | appendSlice×1, deinit×1 |
| `src/driver.zig::run` | exit×1 |
| `src/driver.zig::runOtherBackend` | deinit×1, free×1 |
| `src/driver.zig::runSession` | allocator×1, createWithOptions×1, deinit×2, free×3 |
| `src/driver.zig::spawnAndExecute` | close×1, create×1, deinit×2, deinitBuffers×1, destroy×1, dupeSentinel×1, free×1, openatZ×1 |
| `src/emit.zig::parseAndEmit` | deinit×2, dupe×1 |
| `src/hook/settings.zig::buildSettingsJson` | allocator×2, append×2, deinit×2, getOrPut×1, put×1, toOwnedSlice×1 |
| `src/hook/settings.zig::formatRelayCommand` | allocPrint×2, free×1 |
| `src/hook/settings.zig::parseExtraSettings` | parseFromSliceLeaky×1 |
| `src/hook/settings.zig::shellSingleQuote` | allocPrint×1, free×1, replaceOwned×1 |
| `src/hook/settings.zig::validateExtraSettings` | allocator×2, deinit×1 |
| `src/hook.zig::buildScript` | allocPrint×1, free×2 |
| `src/hook.zig::createWithOptions` | allocPrint×2, close×1, createFile×1, deleteDir×1, deleteFile×2, dupeSentinel×1, free×7 |
| `src/hook.zig::deinit` | deleteDir×1, deleteFile×2, free×4 |
| `src/hook.zig::extractPermissionTool` | free×1 |
| `src/hook.zig::extractStringField` | allocator×2, deinit×1, dupe×1, parseFromSliceLeaky×1 |
| `src/hook.zig::makeExclusiveTmpDir` | allocPrint×1, createDir×1, free×2 |
| `src/hook.zig::parseStopHookActive` | allocator×2, deinit×1, parseFromSliceLeaky×1 |
| `src/hook.zig::resolveTmpRoot` | dupe×2, realPathAlloc×1 |
| `src/hook.zig::selectMessage` | allocator×2, deinit×1, dupe×1, parseFromSliceLeaky×1 |
| `src/main.zig::exitIfSignaled` | exit×1 |
| `src/main.zig::installSignalHandlers` | sigaction×1 |
| `src/main.zig::main` | allocator×1, deinit×1, exit×1, free×1 |
| `src/main.zig::onSignal` | raise×1, requestInterrupt×2 |
| `src/main.zig::outputFailureExit` | exit×1 |
| `src/main.zig::readInputFile` | close×1, openat×1 |
| `src/main.zig::readPromptBytes` | exit×2 |
| `src/main.zig::resetSignal` | sigaction×1 |
| `src/main.zig::resolvePrompt` | free×1 |
| `src/main.zig::runDaemon` | exit×2 |
| `src/main.zig::runOneShot` | deinit×1, exit×2, exitCode×1 |
| `src/main.zig::usageExit` | exit×1 |
| `src/platform.zig::alloc` | rawAlloc×1 |
| `src/platform.zig::close` | close×1 |
| `src/platform.zig::free` | rawFree×1 |
| `src/platform.zig::getEnvMap` | createMap×1 |
| `src/platform.zig::getEnvVarOwned` | dupe×1 |
| `src/platform.zig::pipe` | pipe×1 |
| `src/platform.zig::pipe2` | pipe2×1 |
| `src/platform.zig::readFileAlloc` | allocRemaining×1 |
| `src/platform.zig::realPathAlloc` | dupe×1, realPathFile×1 |
| `src/platform.zig::resize` | rawResize×1 |
| `src/stdin.zig::composePrompt` | dupe×1 |
| `src/stdin.zig::readBounded` | appendSlice×1, deinit×1, toOwnedSlice×1 |
| `src/stream/json.zig::isForwardable` | allocator×2, deinit×1 |
| `src/stream/json.zig::recordObjectKey` | append×1, ensureTotalCapacity×1, getOrPut×1, putAssumeCapacityNoClobber×2 |
| `src/stream/json.zig::scanForwardable` | append×1 |
| `src/stream/json.zig::stepArrayFrame` | append×2 |
| `src/stream/json.zig::stepObjectFrame` | append×2, nextAllocMax×1, shrinkRetainingCapacity×1 |
| `src/stream.zig::deinit` | close×1, deinit×1 |
| `src/stream.zig::flushPartial` | append×1 |
| `src/stream.zig::forwardComplete` | shrinkRetainingCapacity×1 |
| `src/stream.zig::open` | openTranscriptFile×1 |
| `src/stream.zig::pump` | appendSlice×2, clearRetainingCapacity×2 |
| `src/stream.zig::reopenAt` | deinit×1 |
| `src/terminal.zig::reply` | appendSlice×5 |
| `src/transcript/file.zig::appendText` | appendSlice×2 |
| `src/transcript/file.zig::deinit` | free×5 |
| `src/transcript/file.zig::openTranscriptRegularFile` | close×1, openat×1 |
| `src/transcript/file.zig::readOpenedSlice` | allocRemaining×1, free×1 |
| `src/transcript/file.zig::readSliceFromOffset` | close×1 |
| `src/transcript.zig::applyAssistant` | allocator×1, clearRetainingCapacity×1, dupe×1, getOrPut×1 |
| `src/transcript.zig::applyResult` | valueAlloc×1 |
| `src/transcript.zig::applyResultText` | append×1, appendSlice×2, clearRetainingCapacity×2 |
| `src/transcript.zig::deinitOwned` | deinit×6, free×2 |
| `src/transcript.zig::finish` | deinit×3, free×2, toOwnedSlice×3 |
| `src/transcript.zig::parseFileFromOffsetWithOptions` | free×1 |
| `src/transcript.zig::parseRecords` | allocator×1, append×1, appendSlice×1, deinitOwned×1 |
| `src/transcript.zig::parseWithOptions` | deinit×1 |
| `src/transcript.zig::processLine` | allocator×3, appendSlice×1, dupe×2, free×1, getOrPut×1, parseFromSliceLeaky×1 |
| `src/transcript.zig::resetTerminalOverrides` | free×1 |
<!-- scopes:end -->
