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
| `src/args.zig` | [FUZZ] [TEST] | Options.deinit releases the parser lists. Argument slices passed into parse must stay alive through the run. | `tests/havoc.zig`, `tests/prop/args_prop.zig`, `tests/args_cli_tests.zig` | `be2fb9b25598468c95cce438541ffb1140dded56e1678409625e4c84874921af` |
| `src/args/flags.zig` | [FV] [FUZZ] | FlagMatch and ExtraHook borrow names and values from argv. Their slices share its lifetime. | `formal/ClaudePFormal.lean`, `verify/lean/ClaudePVerify/Args.lean`, `verify/differential.py`, `tests/prop/args_flags_prop.zig` | `240c2984feab4743747ad59e45b175bcc1ab0027b461bc6c039c2e6d1eb8efc6` |
| `src/daemon.zig` | [TEST] | runWithIo encloses the hook harness, child session and loop. Session teardown must finish before freeing callback state. | `tests/daemon_fixtures.zig` | `b686a5433ccea217262d575efde1a334255a35d28e89cec34e7799e1a44721aa` |
| `src/daemon/paste.zig` | [FUZZ] | PendingPaste retains the prompt across ticks. The active turn must retain its bytes through the last write. | `tests/prop/daemon_protocol_turn_prop.zig` | `e941fb33a60d1e0b84e0223d0579dc587bc7f0d8dd4e13f144a81e057efb0352` |
| `src/daemon/protocol.zig` | [FV] [FUZZ] | Frame parsing copies message content before dropping the JSON parse tree. The receiver owns the returned message. | `verify/smt/proofs/line_buffer.smt2`, `verify/smt/proofs/elapsed.smt2`, `tests/havoc.zig`, `tests/prop/daemon_protocol_turn_prop.zig` | `3f44eed1679b73cb934fd31192df3fb938e75de35963c549d03d390cf98bfbeb` |
| `src/daemon/queue.zig` | [FV] [FUZZ] | PromptQueue.push consumes its input even when full or append fails. pop transfers one buffer and deinit frees the remaining suffix. | `verify/lean/ClaudePVerify/Queue.lean`, `verify/smt/proofs/queue_admission.smt2`, `tests/prop/daemon_queue_prop.zig` | `7e5069c6601de54c978c6be099e91e7520273b76b39344132fcf96f522b8f4b7` |
| `src/daemon/runtime.zig` | [FV] [FUZZ] | DaemonLoop.deinit releases active turn, pending Stop and queued messages. A queued prompt transfers ownership when selected. | `verify/lean/ClaudePVerify/Daemon.lean`, `tests/prop/daemon_runtime_fuzz.zig` | `e6d5aee5781a0fb4f0db9b4b453c447d88ff1a84517ccfe955e138b3c2df1d72` |
| `src/daemon/turn.zig` | [FV] [FUZZ] | TurnTranscript owns its path and optional tailer. Reset closes the old tailer before reusing offsets. readFileRange frees its buffer on short-read resize failure. | `verify/smt/proofs/range.smt2`, `verify/lean/ClaudePVerify/Transcript.lean`, `tests/prop/daemon_protocol_turn_prop.zig` | `b12a0c95ae6d91f26feec3b118389f63ed9a97d7f5f127f3570fdefaa875160f` |
| `src/driver.zig` | [FUZZ] [TEST] | The session callback borrows shared state during execution. Shutdown must release the child and stop callback delivery before freeing the buffers. | `tests/prop/runtime_concurrency_fuzz.zig`, `tests/driver_fixtures.zig` | `e99ec1d56eec83448d9f84f9966153fe61bd1b2c281379e887a66a14db8d3811` |
| `src/driver/diag.zig` | [FUZZ] | Failure-screen rendering uses the supplied bounded output array. Returned slices borrow its storage. | `tests/prop/driver_diag_prop.zig` | `cf74cf4c48d2768ac45529cd8fc9d0b95b2e2114cbd8d7456f920ab4d844b397` |
| `src/driver/dialog.zig` | [FUZZ] | stripCsiInto borrows the caller buffer. The allocating stripCsi form returns owned output. | `tests/havoc.zig`, `tests/prop/driver_dialog_watchdog_prop.zig` | `c119e9937827fe5bc5067e180837cf766c78ec28f1bf3836bf58f062dbb488bf` |
| `src/driver/env.zig` | [FUZZ] | Argv.deinit and Result.deinit are distinct ownership boundaries for launch arguments and completed run output. | `tests/prop/driver_paste_env_prop.zig`, `tests/fuzz.zig` | `169b2b68e6377c193513f6ca90fc0170a5530c031a88fb2eb6a2adaa54f0d2c2` |
| `src/driver/finalizer.zig` | [FUZZ] | FinalizerState owns pending transcript and stop information until finalization or deinit. | `tests/prop/driver_finalizer_prop.zig` | `3bd854977382218d04a8025637fab813a1331fcf0b794efe1ba885af17f595ba` |
| `src/driver/paste.zig` | [FV] [FUZZ] | PasteChunker writes into a fixed chunk array and retains only input position and partial delimiter state. The sink consumes each slice before buffer reuse. | `verify/lean/ClaudePVerify/Paste.lean`, `verify/smt/proofs/paste_chunk.smt2`, `verify/smt/proofs/pause.smt2`, `verify/differential.py`, `tests/havoc.zig`, `tests/prop/driver_paste_env_prop.zig` | `adecb829e8f050df02f1f9f784fcbbffec22207cc52786a907e3da5c147c3b43` |
| `src/driver/runtime.zig` | [FUZZ] [TEST] | The reader callback locks the DEC queue before appending. The PTY writer removes bytes under that mutex and writes after unlocking. Teardown follows callback shutdown. | `tests/prop/runtime_concurrency_fuzz.zig`, `tests/driver_fixtures.zig` | `b996b2a416956b767fcff01410d017f4a61570b85a4e8c866a219d09718fc17f` |
| `src/driver/session.zig` | [FV] [FUZZ] | SessionRunner borrows the FIFO descriptor and PTY session. Its FIFO buffer and embedded finalizer have runner lifetime. | `formal/ClaudePFormal.lean`, `tests/prop/driver_session_prop.zig` | `c13cefbf3436cc5eb9a06afd0236ee01509ec06f958e139d24a031b1c64c010e` |
| `src/driver/spawn.zig` | [FV] [FUZZ] | Each owned child-environment entry is released by freeChildEnv, including on a partial environment build. | `formal/ClaudePFormal.lean`, `verify/lean/ClaudePVerify/Env.lean`, `verify/differential.py`, `tests/havoc.zig`, `tests/prop/driver_spawn_prop.zig` | `45fb4a464050614a11d024fe66199f0801e34d770312a8c29085b106fcf0dea8` |
| `src/driver/stop_scan.zig` | [FUZZ] | Stop scans borrow the prompt and bound their reads to a transcript range. Owned summaries and extracted paths cross the caller boundary. | `tests/prop/driver_stop_scan_prop.zig` | `d43cf3ee17e77f95dbe79b0591606f9f60735882639855442a688d1a6dbb79df` |
| `src/driver/watchdog.zig` | [FUZZ] | InterruptScope controls interrupt state across runs. Deadline checks access the monotonic clock independently of prompt storage. | `tests/prop/driver_dialog_watchdog_prop.zig` | `d5890947a2cfcdf963ace6878d8907600eba4b3cc7332c7bcbd7f77b0adb70ea` |
| `src/emit.zig` | [FUZZ] | ResultEnvelope borrows summary data while serializing. Writers stay owned by callers across write failures. | `tests/prop/daemon_emit_prop.zig` | `aa50c3a2608cab832145e2e5c2937bd0eb20a091b23fe01c8e4b4d751f041d0a` |
| `src/hook.zig` | [FUZZ] | HookHarness owns the per-run FIFO and temporary paths. Setup failure and deinit must clean up resources acquired before the failure. | `tests/havoc.zig`, `tests/prop/hook_prop.zig` | `0284e18cfc4b9c0dcda95ec1a632d55ae7a9386c2453ef4616ffa1750cf64cdf` |
| `src/hook/settings.zig` | [FUZZ] | JSON parse trees are scratch data. The generated settings and quoted shell command are owned byte slices. | `tests/havoc.zig`, `tests/prop/hook_settings_prop.zig` | `e96cd91e384d7b3dccfa8ab2b10dd40d1317f1dfb3e4962bb7fca3428d42c7ab` |
| `src/main.zig` | [FV] [TEST] | The first signal records the interruption atomically for cleanup in normal control flow. Later escalation restores the default handler before raising the signal. | `verify/smt/proofs/timeouts.smt2`, `tests/main_launcher_test.zig` | `249732378fdcc1b58bc1c5ffd8d6910600a4dad1f70a91c3bb5e722661fa2f57` |
| `src/root.zig` | [TEST] | The exported run API transfers a Result to the caller for deinit with the same allocator. | `tests/module_fixtures.zig` | `1286ae5de11679c4776e3d69b005064ff6767451fa9d6a19a8536f55a0c6ad67` |
| `src/stdin.zig` | [FV] [FUZZ] | readBounded borrows the descriptor and returns owned prompt bytes. Its maximum size and polling deadlines bound input accumulation. | `verify/smt/proofs/timeouts.smt2`, `tests/prop/stdin_prop.zig` | `75e0704a86ec424c3eaa13440375596b946637045c7294bdf0823ad4feca53a4` |
| `src/stream.zig` | [FUZZ] | Tailer owns its opened file and incomplete line buffer between polls. deinit releases both when a transcript is replaced. | `tests/havoc.zig`, `tests/prop/stream_transcript_deep_fuzz.zig` | `221ce6df6710f87dcafca7ba6a7c2c408090fe5afde95b41abf4fcef8891bf30` |
| `src/terminal.zig` | [FUZZ] | DecDecoder owns fixed carry storage. The output list belongs to the caller and grows with its allocator. | `tests/havoc.zig`, `tests/prop/terminal_prop.zig` | `be5a1f8a4c7096582424dc5f5b8a6de3774d32871395d2d390bd0a0fa702327b` |
| `src/transcript.zig` | [FV] [FUZZ] | Record parsing owns temporary JSON trees. Summary bytes must survive their teardown and must be released using Summary.deinit. | `verify/lean/ClaudePVerify/Transcript.lean`, `tests/havoc.zig`, `tests/prop/transcript_stream_prop.zig` | `f2757cb6e827b180b59da31be4603b1b2b4eb1954c28f72a4c59055eb5a6777c` |
| `src/transcript/file.zig` | [FV] [FUZZ] | openTranscriptRegularFile transfers the validated open file. Summary.deinit frees final text, identifiers, replay and optional fields. | `verify/smt/proofs/usage.smt2`, `verify/lean/ClaudePVerify/Transcript.lean`, `tests/prop/transcript_file_prop.zig` | `28cbf2dd81c407122bd3cf4f803c066180c2573640300d5aeaf0cfee696f73fb` |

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
| `src/stream.zig::Tailer.open` | fd | Takes the validated transcript descriptor. `Tailer.deinit` closes it and frees the partial-line buffer. `reopenAt` opens the replacement before closing the old descriptor, so a failed reopen keeps the tailer usable. |
| `src/transcript/file.zig::openTranscriptRegularFile` | fd | Opens with `O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_NOCTTY`. `errdefer file.close()` covers the non-regular-file rejection. |
| `src/stdin.zig::readBounded` | fd | Borrows the descriptor and never closes it. The byte cap, the poll slice and the deadline bound how long and how much it reads. |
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
| `src/daemon/protocol.zig::extractContent` | appendSlice×1, deinit×1, dupe×1, toOwnedSlice×1 |
| `src/daemon/protocol.zig::isFrameOfType` | deinit×1, parseFromSlice×1 |
| `src/daemon/protocol.zig::next` | appendSliceAssumeCapacity×1, clearRetainingCapacity×2, ensureTotalCapacityPrecise×1 |
| `src/daemon/protocol.zig::parseInputFrame` | deinit×1, free×1, parseFromSlice×1 |
| `src/daemon/protocol.zig::parseUserMessageContent` | deinit×1, parseFromSlice×1 |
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
| `src/daemon/turn.zig::emitTurnResult` | deinit×1, dupe×1, extractErrorMessageAlloc×1, free×4 |
| `src/daemon/turn.zig::observePath` | free×2 |
| `src/daemon/turn.zig::pollTurnSummary` | deinit×3, free×1 |
| `src/daemon/turn.zig::readFileRange` | alloc×1, free×1, realloc×1 |
| `src/daemon/turn.zig::refresh` | close×1, deinit×2, open×1, openTranscriptRegularFile×1 |
| `src/daemon/turn.zig::reset` | deinit×1 |
| `src/daemon/turn.zig::status` | close×1, free×1, openTranscriptRegularFile×1 |
| `src/daemon.zig::run` | writeFailureExit×1 |
| `src/daemon.zig::runSessionLoop` | create×1, deinit×1, deinitBuffers×1, destroy×1 |
| `src/daemon.zig::runWithIo` | allocator×1, buildChildEnv×1, clearInterrupt×1, close×1, createWithOptions×1, deinit×1, dupeZ×1, exit×1, free×2, freeChildEnv×1, isInterrupted×1, openZ×1 |
| `src/driver/dialog.zig::stripCsi` | alloc×1, free×1, realloc×1 |
| `src/driver/env.zig::appendOptPair` | append×2 |
| `src/driver/env.zig::buildArgv` | allocPrint×1, append×4, appendSlice×4, deinit×1, free×1, toOwnedSlice×1 |
| `src/driver/env.zig::deinit` | deinit×1, free×2 |
| `src/driver/finalizer.zig::acceptParsedSummary` | extractErrorMessageAlloc×1, free×3 |
| `src/driver/finalizer.zig::checkProvisionalStop` | close×1, free×1, openTranscriptRegularFile×1 |
| `src/driver/finalizer.zig::deinit` | deinit×1, free×3 |
| `src/driver/finalizer.zig::fallbackStopSummary` | dupe×3, free×2 |
| `src/driver/finalizer.zig::recordStop` | dupe×1, free×2 |
| `src/driver/finalizer.zig::resolveFinalSummary` | deinit×1, isInterrupted×1, open×1, parseFileFromOffsetWithOptions×1 |
| `src/driver/paste.zig::checkDeadline` | isInterrupted×1 |
| `src/driver/runtime.zig::decRepliesInto` | allocator×2, initCapacity×1 |
| `src/driver/runtime.zig::deinitBuffers` | deinit×2 |
| `src/driver/runtime.zig::flushPendingToPty` | replaceRangeAssumeCapacity×1 |
| `src/driver/runtime.zig::recordPreStart` | appendSlice×1, shrinkRetainingCapacity×1 |
| `src/driver/runtime.zig::sleepPumpingDec` | isInterrupted×1 |
| `src/driver/runtime.zig::waitForOutputQuiet` | isInterrupted×1 |
| `src/driver/session.zig::checkPromptWatchdog` | isInterrupted×1 |
| `src/driver/session.zig::checkWatchdogAndStream` | open×1 |
| `src/driver/session.zig::deinit` | deinit×2 |
| `src/driver/session.zig::drainFifo` | appendSlice×1, shrinkRetainingCapacity×1 |
| `src/driver/session.zig::execute` | checkDeadlinesAndExit×1, deinit×1, drainFifo×1, isInterrupted×1 |
| `src/driver/session.zig::onPermissionRequest` | free×1 |
| `src/driver/session.zig::onPromptSubmit` | free×1 |
| `src/driver/session.zig::onSessionStart` | isInterrupted×1 |
| `src/driver/session.zig::updateTranscriptFromEvent` | deinit×1, free×2 |
| `src/driver/spawn.zig::absolutePath` | realpathAlloc×1 |
| `src/driver/spawn.zig::appendEnv` | allocPrint×1, append×1, free×1 |
| `src/driver/spawn.zig::buildChildEnv` | deinit×1 |
| `src/driver/spawn.zig::buildShellCommandInDir` | free×3 |
| `src/driver/spawn.zig::freeChildEnv` | deinit×1, free×1 |
| `src/driver/spawn.zig::isExecutableFile` | statFile×1 |
| `src/driver/spawn.zig::resolveClaudeBinary` | free×1, getEnvVarOwned×1 |
| `src/driver/spawn.zig::resolveClaudeBinaryIn` | free×1, join×1 |
| `src/driver/spawn.zig::resolveCwd` | free×1, realpathAlloc×1, statFile×1 |
| `src/driver/spawn.zig::shellQuoteArgv` | append×1, deinit×1, toOwnedSlice×1 |
| `src/driver/spawn.zig::shellQuoteOne` | append×3, appendSlice×1 |
| `src/driver/spawn.zig::validateCwd` | free×1 |
| `src/driver/stop_scan.zig::classifyAssistantContinuation` | appendSlice×1, deinit×1 |
| `src/driver/stop_scan.zig::extractSafeTranscriptPath` | free×1 |
| `src/driver/stop_scan.zig::matchesPrompt` | deinit×1, parseFromSlice×1 |
| `src/driver/stop_scan.zig::preferStopText` | dupe×1, free×3 |
| `src/driver/stop_scan.zig::scanForPrompt` | clearRetainingCapacity×1, close×1, deinit×1, openTranscriptRegularFile×1 |
| `src/driver/stop_scan.zig::scanStopRecords` | clearRetainingCapacity×1, deinit×1 |
| `src/driver/stop_scan.zig::stopRecordStatus` | deinit×1, parseFromSlice×1 |
| `src/driver/stop_scan.zig::synthesizeStopFailureSummary` | dupe×3, extractErrorMessageAlloc×1, free×3 |
| `src/driver/stop_scan.zig::transcriptSize` | close×1, openTranscriptRegularFile×1 |
| `src/driver/stop_scan.zig::userPromptMatches` | appendSlice×1, deinit×1 |
| `src/driver.zig::run` | exit×1 |
| `src/driver.zig::runSession` | allocator×1, createWithOptions×1, deinit×2, free×3 |
| `src/driver.zig::spawnAndExecute` | close×1, create×1, deinit×1, deinitBuffers×1, destroy×1, dupeZ×1, free×1, openZ×1 |
| `src/emit.zig::parseAndEmit` | deinit×2, dupe×1 |
| `src/hook/settings.zig::buildSettingsJson` | allocator×1, append×2, deinit×2, getOrPut×1, put×1, toOwnedSlice×1 |
| `src/hook/settings.zig::formatRelayCommand` | allocPrint×2, free×1 |
| `src/hook/settings.zig::parseExtraSettings` | parseFromSliceLeaky×1 |
| `src/hook/settings.zig::shellSingleQuote` | allocPrint×1, free×1, replaceOwned×1 |
| `src/hook/settings.zig::validateExtraSettings` | allocator×1, deinit×1 |
| `src/hook.zig::buildScript` | allocPrint×1, free×2 |
| `src/hook.zig::createWithOptions` | allocPrint×2, close×1, createFile×1, deleteDir×1, deleteFile×2, dupeZ×1, free×7 |
| `src/hook.zig::deinit` | deleteDir×1, deleteFile×2, free×4 |
| `src/hook.zig::extractFirstMessage` | deinit×1, dupe×2, parseFromSlice×1 |
| `src/hook.zig::extractPermissionTool` | free×1 |
| `src/hook.zig::extractStringField` | deinit×1, dupe×1, parseFromSlice×1 |
| `src/hook.zig::makeExclusiveTmpDir` | allocPrint×1, free×2, mkdir×1 |
| `src/hook.zig::parseStopHookActive` | deinit×1, parseFromSlice×1 |
| `src/hook.zig::resolveTmpRoot` | dupe×2, realpathAlloc×1 |
| `src/main.zig::exitIfSignaled` | exit×1 |
| `src/main.zig::installSignalHandlers` | sigaction×1 |
| `src/main.zig::main` | GeneralPurposeAllocator×1, allocator×1, argsAlloc×1, argsFree×1, deinit×2, exit×1, free×1 |
| `src/main.zig::onSignal` | raise×1, requestInterrupt×2 |
| `src/main.zig::outputFailureExit` | exit×1 |
| `src/main.zig::readInputFile` | close×1, openFile×1, readToEndAlloc×1 |
| `src/main.zig::readStdin` | exit×2 |
| `src/main.zig::resetSignal` | sigaction×1 |
| `src/main.zig::resolvePrompt` | free×1 |
| `src/main.zig::runDaemon` | exit×2 |
| `src/main.zig::runOneShot` | deinit×1, exit×2, exitCode×1 |
| `src/main.zig::usageExit` | exit×1 |
| `src/stdin.zig::composePrompt` | dupe×1 |
| `src/stdin.zig::readBounded` | appendSlice×1, deinit×1, toOwnedSlice×1 |
| `src/stream.zig::deinit` | close×1, deinit×1 |
| `src/stream.zig::flushPartial` | append×1 |
| `src/stream.zig::forwardComplete` | shrinkRetainingCapacity×1 |
| `src/stream.zig::isForwardable` | deinit×1, parseFromSlice×1 |
| `src/stream.zig::open` | openTranscriptFile×1 |
| `src/stream.zig::pump` | appendSlice×2, clearRetainingCapacity×2 |
| `src/stream.zig::reopenAt` | deinit×1 |
| `src/terminal.zig::reply` | appendSlice×5 |
| `src/transcript/file.zig::appendText` | appendSlice×1 |
| `src/transcript/file.zig::deinit` | free×5 |
| `src/transcript/file.zig::openTranscriptRegularFile` | close×1, open×1 |
| `src/transcript/file.zig::readSliceFromOffset` | close×1, free×1, readToEndAlloc×1 |
| `src/transcript.zig::applyAssistant` | allocator×1, clearRetainingCapacity×1, dupe×1, getOrPut×1 |
| `src/transcript.zig::applyResult` | valueAlloc×1 |
| `src/transcript.zig::applyResultText` | append×1, appendSlice×2, clearRetainingCapacity×2 |
| `src/transcript.zig::deinitOwned` | deinit×5, free×2 |
| `src/transcript.zig::finish` | deinit×2, free×2, toOwnedSlice×3 |
| `src/transcript.zig::parseFileFromOffsetWithOptions` | free×1 |
| `src/transcript.zig::parseRecords` | append×1, appendSlice×1, deinitOwned×1 |
| `src/transcript.zig::parseWithOptions` | deinit×1 |
| `src/transcript.zig::processLine` | allocator×2, appendSlice×1, deinit×1, dupe×2, free×1, getOrPut×1, parseFromSlice×1 |
| `src/transcript.zig::resetTerminalOverrides` | free×1 |
<!-- scopes:end -->
