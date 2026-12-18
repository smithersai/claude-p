# Property Suites, Coverage-Guided Fuzzing, and Lighthouse Backpressure

```mermaid
flowchart TD
  Edit["Code Change"] --> Fast["Fast Check (seconds): hygiene, JS/MCP tests, factory-check, trust-check"]
  Fast --> Medium["Medium Check (minutes): Zig unit + property suites, Lean/SMT/differential, bench gate, Uphill audit"]
  Medium --> Full["Full Check (release gate): 4-target cross-compile, havoc OOM + concurrency, Linux coverage fuzzing, real-Claude E2E"]
  Medium --> LH["Lighthouse Audit Report (docs/public/audit/index.html)"]
```

## Multi-Layer Verification Stack

1. **Zig unit tests (`src/**/*.zig`):** Inline tests checked with `std.testing.allocator` for zero leaks across every module (including `src/stream/json.zig`).
2. **Property and fuzz-corpus suites (`tests/prop_fuzz.zig`):** 155 property and corpus-replay tests exercising `args`, `daemon`, `driver`, `emit`, `hook`, `stdin`, `stream`, `stream/json`, `terminal`, and `transcript` with 32 `std.testing.fuzz` targets backed by independent oracles.
3. **Cross-platform deterministic adversarial fuzzer (`tests/fuzz.zig`):** `zig build fuzz` fuzzes 12 targets (`--seed=<u64>`, `--iterations=<N>`) across CLI args, bundled short `-p` flags, env sanitization, JSONL transcripts, split-chunk PTY/hook framing, differential `stream.isForwardable` vs `std.json.Value`, daemon `LineBuffer`, `PromptQueue` FIFO/cap oracle, startup dialog pipeline, bounded failure screens, path/settings round-trip, and `emit`/`stdin`/`stop_scan` under `DebugAllocator` leak detection.
4. **Linux coverage-guided fuzzing (`scripts/fuzz-linux.sh`):** Preflights all `.corpus` seeds, compiles one SanCov-instrumented binary with the Zig 0.17.1 LLVM backend, and runs all 32 fuzz targets in parallel on Linux CI. Every fuzz callback guards against empty inputs (`if (input.len == 0) return;`).
5. **Formal verification (`formal/ClaudePFormal.lean` & `verify/lean/`):** 135 machine-checked Lean 4 theorems across 11 modules (`0 sorry`, standard axioms only) covering rejected flag completeness/soundness, env stripping, `SessionRunner` hook FSM, `PasteChunker` escape containment, `PromptQueue` FIFO & caps, daemon frame invariants, transcript usage saturation, `DecDecoder` chunk-split invariance and SIMD fast-skip soundness, startup dialog safety & SIMD CSI strip identity, hook nonce auth & JSON nesting depth, and transcript path validation.
6. **Allocation-profiled microbenchmarks (`bench/bench.zig` & `scripts/check-bench.py`):** 12 workloads spanning small hot-path and 64 KiB streaming inputs (`CountingAllocator` exact `allocs/op` and `alloc_bytes/op`, cold/warm p50/p95/p99/IQR, `MiB/s`, `--json`, `--filter`, parity checks) with a deterministic CI-safe allocation-budget regression gate against `bench/baseline.json`.
7. **Node supply-chain & MCP fuzz suites (`tests/prop/js_supplychain_prop.mjs`, `tests/prop/mcp_fuzz.mjs`):** 4,000+ randomized supply-chain trials covering `SHA256SUMS`, tamper rejection, symlinks, gzip bombs, deadlines, and signals, plus 5,000+ MCP trials covering rejected-flag parity with `src/args/flags.zig`, `--` smuggling rejection, secret redaction, bounded collectors, and split-chunk stdio JSON-RPC framing.
8. **Real-Claude E2E (`tests/integration.zig`):** Zero mocks, run on demand via `CLAUDE_P_E2E=1` or `scripts/smthrs run //.smithers:test-e2e`.

## Guillotine-Style Verification Gates

`.github/workflows/verify.yml` runs these on every push and pull request. `.github/workflows/fuzz.yml` runs the long campaigns weekly.

1. **Lean 4.35.0 suite (`verify/lean/`):** `python3 verify/check_lean.py` builds 10 modules on top of `formal/ClaudePFormal.lean` (11 modules, 135 theorems) and audits every theorem's axioms (`0 sorry`, 8 axiom-free, 127 using only `propext`, `Classical.choice`, `Quot.sound`).
2. **Differential oracle (`verify/differential.py`):** Builds `verify/oracle.zig` against the production `claude_p` module and compares it line by line with the compiled Lean oracle across **12 suites / 37,376 seeded inputs** (`flag`, `env`, `paste`, `dec`, `strip_csi`, `dialog_action`, `dialog_confirm`, `hook_nonce`, `json_depth`, `transcript_path`, `queue`, `usage`).
3. **Pinned Z3 SMT models (`verify/smt/`):** `python3 verify/smt/run_smt_suite.py` proves **44 bit-precise overflow, bounds, and state-machine claims across 14 models** pinned to **22 Zig source spans** (`usage`, `range`, `queue_admission`, `line_buffer`, `timeouts`, `elapsed`, `paste_chunk`, `pause`, `terminal_dec`, `stream_tailer`, `post_start_ring`, `diag_screen`, `signal_escalation`, `prompt_watchdog`). `model_pins.json` holds the SHA-256 of each modeled Zig function, so a source change fails the suite until reviewed.
4. **Resource audit (`MEMORY.md`):** One row per `src/` file (32 files, 18 at `[FV]` tier) with its ownership contract, evidence tier, and reviewed digest, plus 13 descriptor/process/signal sites and 153 resource scopes. `python3 scripts/check-memory-audit.py` fails on drift.
5. **Allocation-failure and concurrent havoc fuzzing (`tests/havoc.zig`):** `zig build fuzz-havoc` runs four phases: (1) exhaustive per-site OOM sweep across 16 allocating targets (including on-disk hook harness cleanup), (2) `stream.Tailer` OOM retry resilience across caps, (3) 4-thread mutated havoc with leak checks, and (4) 3-thread `driver.runtime.SharedState` lock/race havoc asserting exact `bytes_seen` and rolling-buffer bounds.
6. **Benchmark parity & allocation gate (`scripts/check-bench.py`):** Enforces exact correctness parity and zero allocation-budget regressions across all 12 workloads in CI.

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
