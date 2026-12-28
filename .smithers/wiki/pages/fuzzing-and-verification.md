# Property Suites, Coverage-Guided Fuzzing, and Lighthouse Backpressure

```mermaid
flowchart TD
  Edit["Code Change"] --> Fast["Fast Check (seconds): hygiene, JS/MCP tests, factory-check, trust-check"]
  Fast --> Medium["Medium Check (minutes): Zig unit + property suites, Lean/SMT/differential, bench gate, Uphill audit"]
  Medium --> Full["Full Check (release gate): 4-target cross-compile, havoc OOM + concurrency, Linux coverage fuzzing, real-Claude E2E"]
  Medium --> LH["Lighthouse Audit Report (docs/public/audit/index.html)"]
```

## Multi-Layer Verification Stack

1. **Zig unit tests (`src/**/*.zig`):** Inline tests checked with `std.testing.allocator` for zero leaks across every module (including `src/stream/json.zig`, `src/platform.zig`, and `src/repeat.zig`).
2. **Property and fuzz-corpus suites (`tests/prop_fuzz.zig`):** Property and corpus-replay tests exercising `args`, `daemon`, `driver`, `emit`, `hook`, `platform`, `repeat`, `stdin`, `stream`, `stream/json`, `terminal`, and `transcript` with 34 `std.testing.fuzz` targets backed by independent oracles (including SIMD vs scalar differential targets for `PasteChunker` and `dialog`).
3. **Cross-platform deterministic adversarial fuzzer (`tests/fuzz.zig`):** `zig build fuzz` fuzzes 15 targets (`--seed=<u64>`, `--iterations=<N>`) across CLI args, bundled short `-p` flags, env sanitization, JSONL transcripts, split-chunk PTY/hook framing, differential `stream.isForwardable` vs `std.json.Value`, daemon `LineBuffer`, `PromptQueue` FIFO/cap oracle, startup dialog pipeline, bounded failure screens, path/settings round-trip, `emit`/`stdin`/`stop_scan`, grammar-guided nested/wide JSON (16-key map upgrade + `\uXXXX` duplicate keys), multi-boundary chunk-split invariance + SIMD vs scalar `PasteChunker`, and SIMD vs scalar `classifyDialog` / `stop_scan` under `DebugAllocator` leak detection.
4. **Linux coverage-guided fuzzing (`scripts/fuzz-linux.sh`):** Preflights all `.corpus` seeds (385+ literals ≥4B), compiles one SanCov-instrumented binary with the Zig 0.17.1 LLVM backend, and runs all 45 fuzz targets in parallel on Linux CI. Every fuzz callback guards against empty inputs (`if (input.len == 0) return;`).
5. **Formal verification (`formal/ClaudePFormal.lean` & `verify/lean/`):** Machine-checked Lean 4 theorems (`0 sorry`, standard axioms only) covering rejected flag completeness/soundness, env stripping, `SessionRunner` hook FSM, `PasteChunker` escape containment, `PromptQueue` FIFO & caps, daemon frame invariants, transcript usage saturation, partial snapshots and UUID replay, `DecDecoder` chunk-split invariance and SIMD fast-skip soundness, startup dialog safety / `classifyDialog` rightmost matching / SIMD CSI strip identity, hook nonce auth & JSON nesting depth, transcript path validation, streaming zero-DOM JSON key-scope isolation & chunk-split string matching (`StreamJson.lean`), and `stop_scan` / `FinalizerState` retry acceptance (`StopScan.lean`).
6. **Allocation-profiled & O(n) scaling benchmarks (`bench/bench.zig` & `scripts/check-bench.py`):** 17 workloads spanning small hot-path, 4 KiB, and 64 KiB scaling inputs (`CountingAllocator` exact `allocs/op` and `alloc_bytes/op`, cold/warm p50/p95/p99/IQR, `MiB/s`, `--json`, `--filter`, parity checks) with a deterministic CI-safe allocation-budget and 4-pair O(n) scaling regression gate against `bench/baseline.json`.
7. **Node supply-chain & MCP fuzz suites (`tests/prop/js_supplychain_prop.mjs`, `tests/prop/mcp_fuzz.mjs`):** 4,000+ randomized supply-chain trials covering `SHA256SUMS`, tamper rejection, symlinks, gzip bombs, deadlines, and signals, plus 5,000+ MCP trials covering rejected-flag parity with `src/args/flags.zig`, `--` smuggling rejection, secret redaction, bounded collectors, and split-chunk stdio JSON-RPC framing.
8. **Real-Claude E2E (`tests/integration.zig`):** Zero mocks, run on demand via `CLAUDE_P_E2E=1` or `scripts/smthrs run //.smithers:test-e2e`.

### Transcript accounting

Run `zig build test-prop -Dtest-filter=transcript` to check the JSONL parser and stream output. The byte fuzzer also generates interleaved usage snapshots, anonymous messages, repeated record UUIDs and terminal results. The reference in `tests/prop/transcript_accounting.zig` scans accepted records backwards to find the last positive value for each message and field. The Lean differential runner checks one counter and the turn count with two named messages and anonymous records.

## Guillotine-Style Verification Gates

On pull requests and pushes to main, `.github/workflows/verify.yml` runs the first five gates. The test matrix in `.github/workflows/ci.yml` runs the benchmark gate on Ubuntu and macOS. `.github/workflows/fuzz.yml` runs the long campaigns weekly.

1. **Lean 4.35.0 suite (`verify/lean/`):** `python3 verify/check_lean.py` builds 12 modules on top of `formal/ClaudePFormal.lean` (13 modules, 197 theorems) and audits the axioms of all 321 compiled theorems, private and generated ones included (`0 sorry`, 118 axiom-free, 203 using only `propext`, `Classical.choice`, `Quot.sound`).
2. **Differential oracle (`verify/differential.py`):** Builds `verify/oracle.zig` against the production `claude_p` module and compares it line by line with the compiled Lean oracle across **15 suites / 47,616 seeded inputs** (`flag`, `env`, `paste`, `dec`, `strip_csi`, `dialog_classify`, `dialog_action`, `dialog_confirm`, `hook_nonce`, `json_depth`, `transcript_path`, `queue`, `usage`, `stop_match`, `stream_type_match`).
3. **Pinned Z3 SMT models (`verify/smt/`):** `python3 verify/smt/run_smt_suite.py` proves **56 bit-precise overflow, bounds, SIMD fast-skip, and state-machine claims across 17 models** pinned to **28 Zig source spans** (`usage`, `range`, `queue_admission`, `line_buffer`, `timeouts`, `elapsed`, `paste_chunk`, `pause`, `terminal_dec`, `stream_tailer`, `stream_json`, `post_start_ring`, `diag_screen`, `signal_escalation`, `prompt_watchdog`, `finalizer_retry`, `emit_exit_code`). `model_pins.json` holds the SHA-256 of each modeled Zig function, so a source change fails the suite until reviewed.
4. **Resource audit (`MEMORY.md`):** One row per `src/` file (32 files, 24 at `[FV]` tier) with its ownership contract, evidence tier, and reviewed digest, plus 15 descriptor/process/signal sites and 159 resource scopes. `python3 scripts/check-memory-audit.py` fails on drift.
5. **Allocation-failure and concurrent havoc fuzzing (`tests/havoc.zig`):** `zig build fuzz-havoc` runs four phases: (1) exhaustive per-site OOM sweep across 20 allocating targets (including on-disk hook harness cleanup, `FinalizerState`, and >8 KiB stack-buffer heap-spill JSON paths), (2) `stream.Tailer` OOM retry resilience across caps, (3) 4-thread mutated havoc with leak checks, and (4) 3-thread `driver.runtime.SharedState` lock/race havoc asserting exact `bytes_seen` and rolling-buffer bounds.
6. **Benchmark parity, allocation & O(n) scaling gate (`scripts/check-bench.py`):** Enforces exact correctness parity, zero allocation-budget regressions across all 17 workloads, and O(n) memory + time scaling across 4 paired 4 KiB → 64 KiB (16×) workloads in CI.

## Uphill Lighthouse-Style Backpressure

`.agents/uphill/uphill.yaml` scores six categories against hard targets:
- **Footprint:** Module line counts, file sizes, and zero runtime npm deps.
- **Style and TigerStyle:** `zig fmt`, 120-column lines, function lengths, and `std.debug.assert` invariant density.
- **Correctness:** Version lockstep, script syntax, factory projection freshness, panic-free production Zig, and no silent `catch {}`.
- **Testing:** JS supply-chain tests, per-module unit test depth, and property/fuzz pairing.
- **Documentation:** `///` doc coverage on public Zig APIs, valid Markdown links, and Starlight frontmatter.
- **Factory and Trust:** Shared object store split, trust-boundary tests, personalized 3-audience home, wiki freshness, mythical history, and MCP sandbox auth.

`.smithers/audit/generate-lighthouse.mjs` renders the live interactive Lighthouse-style HTML and JSON report published at `https://smithersai.github.io/claude-p/audit/`.

## Related Wiki Pages

- [[supply-chain-and-releases]]
- [[smithers-cloud-factory]]
- [[contributing-and-triage]]
