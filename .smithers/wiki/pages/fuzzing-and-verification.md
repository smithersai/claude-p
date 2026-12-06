# Property Suites, Coverage-Guided Fuzzing, and Lighthouse Backpressure

```mermaid
flowchart TD
  Edit["Code Change"] --> Fast["Fast Check (seconds): hygiene, JS tests, factory-check, trust-check"]
  Fast --> Medium["Medium Check (minutes): Zig unit + property suites, Uphill Lighthouse audit"]
  Medium --> Full["Full Check (release gate): 4-target cross-compile, Linux coverage fuzzing, real-Claude E2E"]
  Medium --> LH["Lighthouse Audit Report (docs/public/audit/index.html)"]
```

## Multi-Layer Verification Stack

1. **Zig unit tests (`src/*.zig`):** Inline tests checked with `std.testing.allocator` for zero leaks across every module.
2. **Property and fuzz-corpus suites (`tests/prop_fuzz.zig`):** 133 property and corpus-replay tests exercising `args`, `daemon`, `driver`, `emit`, `hook`, `stream`, `terminal`, and `transcript` with 31 `std.testing.fuzz` targets.
3. **Cross-platform deterministic adversarial fuzzer (`tests/fuzz.zig`):** `zig build fuzz` fuzzes CLI flag parsing, bundled short `-p` flags, child env sanitization, JSONL transcripts, and split-chunk PTY/hook framing under `GeneralPurposeAllocator` leak detection.
4. **Linux coverage-guided fuzzing (`scripts/fuzz-linux.sh`):** Compiles one SanCov-instrumented binary with Zig 0.15.2 LLVM backend and runs all 31 fuzz targets in parallel on Linux CI and bare-metal runners. Every fuzz callback guards against empty inputs to prevent Zig 0.15.2's upstream `lib/fuzzer.zig` empty-slot corpus bug while deterministic tests cover 0-byte and 1-byte inputs.
5. **Formal verification (`formal/ClaudePFormal.lean`):** 32 machine-checked Lean 4.32.0 theorems (`lake --dir formal build`, `-DwarningAsError=true`, zero `sorry`, zero custom axioms) covering rejected flag completeness/soundness, `buildChildEnv` nested-session env stripping, and `SessionRunner` hook state-machine safety.
6. **Microbenchmarks (`bench/bench.zig`):** `zig build bench -Doptimize=ReleaseFast` (or `-- --smoke`) measures p50/p95/p99 latency and throughput across CLI parsing, transcript JSONL parsing, PTY DEC framing, and hook/daemon event framing.
7. **Node supply-chain property suite (`tests/prop/js_supplychain_prop.mjs`):** 4,000+ randomized trials covering `SHA256SUMS` parsing, bit-flip tamper rejection, symlink staging attacks, gzip bombs, deadline enforcement, and signal forwarding.
8. **Real-Claude E2E (`tests/integration.zig`):** Zero mocks, run on demand via `CLAUDE_P_E2E=1` or `scripts/smthrs run //.smithers:test-e2e`.

## Guillotine-Style Verification Gates

`.github/workflows/verify.yml` runs these on every push and pull request. `.github/workflows/fuzz.yml` runs the long campaigns weekly.

1. **Lean 4.35.0 suite (`verify/lean/`):** `python3 verify/check_lean.py` builds six modules on top of `formal/ClaudePFormal.lean` and audits every theorem's axioms. The suite proves that `PasteChunker` can never emit the end-of-paste marker, that `PromptQueue` keeps both caps and FIFO order, that the daemon writes one `result` frame per turn and one `system/init` frame, that usage counters saturate and never decrease, and that the env filter keeps provider credentials.
2. **Differential oracle (`verify/differential.py`):** Builds `verify/oracle.zig` against the production module and compares it with the Lean executable on seeded inputs for flag rejection, env stripping and paste chunking.
3. **Pinned SMT models (`verify/smt/`):** `python3 verify/smt/run_smt_suite.py` proves overflow and bounds claims for queue admission, NDJSON line buffering, timeout and clock arithmetic, paste chunking, usage saturation and transcript byte ranges. `model_pins.json` holds the SHA-256 of each modeled Zig span, so a source change fails the suite until the model is reviewed.
4. **Resource audit (`MEMORY.md`):** One row per `src/` file with its ownership contract, evidence tier and reviewed digest, plus descriptor, child-process and signal sites. `python3 scripts/check-memory-audit.py` fails on drift.
5. **Allocation-failure and havoc fuzzing (`tests/havoc.zig`):** `zig build fuzz-havoc` fails each allocation site in turn, checks the hook harness leaves nothing on disk, retries the transcript tailer after failures, and runs multi-threaded havoc mutation.
6. **Benchmark parity gate (`bench/bench.zig`):** Every benchmark operation checks its exact result, so a run that reports timings has also passed correctness.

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
