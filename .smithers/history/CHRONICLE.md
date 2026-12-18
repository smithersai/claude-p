# Mythical History of claude-p

```mermaid
flowchart LR
  E1["Epoch I (May 2026)<br/>Genesis & zmux PTY<br/>v0.0.1 - v0.0.4"] --> E2["Epoch II (May-Jun 2026)<br/>NDJSON Daemon & Watchdogs<br/>v0.1.0"]
  E2 --> E3["Epoch III (Nov 2026)<br/>Claude 2.1, SHA-256 & 18 Fuzz Kills<br/>v0.1.3"]
  E3 --> E4["Epoch IV (Nov 2026+)<br/>Smithers Cloud Factory<br/>Lighthouse Audit & MCP"]
```

Reconstructed directly from Jujutsu (`jj`) repository history for `smithersai/claude-p` (82 commits, 7 tagged releases, current version `v0.2.0`).

## Epoch I: Genesis and the In-Process PTY

**Period:** 2026-05-13 · Releases: `v0.0.1`, `v0.0.2`, `v0.0.3`, `v0.0.4`

Specified and implemented the Zig 0.15.2 zmux PTY emulator, DEC/XTerm responder, hook FIFO harness, JSONL transcript parser, real-Claude integration tests, and 4-target cross-compile npm packaging.

### Key Turning Points

- [`8c332aa4`](https://github.com/smithersai/claude-p/commit/8c332aa4) Initial Zig scaffold and SPEC.md
- [`814840c2`](https://github.com/smithersai/claude-p/commit/814840c2) zmux-driven session lifecycle and DEC/XTerm query responder
- [`990002da`](https://github.com/smithersai/claude-p/commit/990002da) v0.0.1 cross-compile release pipeline
- [`f14507b7`](https://github.com/smithersai/claude-p/commit/f14507b7) Workspace-trust dialog dismissal and Enter debounce (v0.0.4)

## Epoch II: Multi-Turn Daemon and Community Hardening

**Period:** 2026-05-18 to 2026-06-17 · Releases: `v0.1.0`

Added live transcript streaming, the long-lived NDJSON daemon mode, ping/pong liveness frames, idle-progress watchdogs, CLAUDE_P_PTY_TRACE gating, and community PRs from @madogao.

### Key Turning Points

- [`b79113c7`](https://github.com/smithersai/claude-p/commit/b79113c7) v0.1.0 release with live streaming and musl atomic fix
- [`26e3e7c1`](https://github.com/smithersai/claude-p/commit/26e3e7c1) Long-lived multi-turn claude-p daemon mode
- [`f86ce5bf`](https://github.com/smithersai/claude-p/commit/f86ce5bf) Idle-progress watchdog replacing fixed wall-clock timeout
- [`bb9ee417`](https://github.com/smithersai/claude-p/commit/bb9ee417) NDJSON ping/pong health probes and PTY byte-rate tracing

## Epoch III: Claude Code 2.1, Supply-Chain Trust, and the Fuzzing Crucible

**Period:** 2026-11-22 to 2026-11-24 · Releases: `v0.1.3`

Hardened claude-p for Claude Code 2.1, macOS 1024B TTYHOG chunked paste, SHA-256 checksums.json install trust root, 8 property suites fixing 14 bugs, 3-round multi-model review, coverage-guided Linux fuzzing, zmux v0.2.1, and Starlight docs.

### Key Turning Points

- [`06eb729f`](https://github.com/smithersai/claude-p/commit/06eb729f) Claude Code 2.1 compatibility, PasteChunker, and SHA-256 release pipeline
- [`545e0b11`](https://github.com/smithersai/claude-p/commit/545e0b11) Initial Smithers factory and incremental CI graph
- [`651d3830`](https://github.com/smithersai/claude-p/commit/651d3830) 8 property and fuzz suites slaying 14 edge-case bugs
- [`b4ff6a89`](https://github.com/smithersai/claude-p/commit/b4ff6a89) 3-round adversarial codebase review (Astra + Fable + Neon)
- [`b336615b`](https://github.com/smithersai/claude-p/commit/b336615b) v0.1.3 release pinned to zmux v0.2.1
- [`65d7ad89`](https://github.com/smithersai/claude-p/commit/65d7ad89) Coverage-guided Linux fuzz campaign across every module

## Epoch IV: Smithers Cloud Switchover and Lighthouse Backpressure

**Period:** 2026-11-26 onward

Completed the public coding factory switchover at smithers.sh/smithersai/claude-p with Uphill Lighthouse audit backpressure, shared object-store trust boundaries, personalized maintainer/contributor/viewer UI, Engineering Wiki, Mythical History, Cloud MCP one-time auth, and merge-triggered docs and releases.

### Key Turning Points

- [`919c68bb`](https://github.com/smithersai/claude-p/commit/919c68bb) Uphill continuous metrics, baseline, rules, and Smithers flow
- [`7b7966c7`](https://github.com/smithersai/claude-p/commit/7b7966c7) Zig 0.15.2 fuzzer empty-slot guard, PTY timeout hardening, and scripts/smthrs

## Recent Commit Ledger

| Commit | Date | Tag | Summary |
| --- | --- | --- | --- |
| [`4d7c2f93`](https://github.com/smithersai/claude-p/commit/4d7c2f93) | `2026-12-17` | v0.2.0 | release(0.2.0): hot-path perf optimizations, 135 Lean / 14 SMT proofs, 12-target fuzz &#38; havoc, allocation-gated benchmarks |
| [`fcf6a735`](https://github.com/smithersai/claude-p/commit/fcf6a735) | `2026-12-17` | - | Share a keyboard-scrollable diagram frame and refine tutorial callouts and exercises |
| [`4b4e011b`](https://github.com/smithersai/claude-p/commit/4b4e011b) | `2026-12-17` | - | Upgrade claude-p to Zig 0.17.1 and zmux 0.5.0 (#14) |
| [`abe1a14a`](https://github.com/smithersai/claude-p/commit/abe1a14a) | `2026-12-06` | - | docs(wiki): sync wiki snapshot after adding claude-p Skill and MCP |
| [`030dc05a`](https://github.com/smithersai/claude-p/commit/030dc05a) | `2026-12-06` | - | feat(skill,mcp): add claude-p Agent Skill, local stdio claude-p-mcp server, tests, and docs |
| [`15ddc502`](https://github.com/smithersai/claude-p/commit/15ddc502) | `2026-12-06` | - | feat(quality): elevate smithersai/claude-p formal verification, testing, fuzzing, safety audit, and benchmarks toward Guillotine bar |
| [`9cbf093c`](https://github.com/smithersai/claude-p/commit/9cbf093c) | `2026-12-05` | - | docs: document Smithers/zmux stack fit and sync formal/bench/fuzz docs |
| [`0080bb4c`](https://github.com/smithersai/claude-p/commit/0080bb4c) | `2026-12-05` | - | chore(quality): add Lean 4 formal proofs, zig build bench/fuzz, and docs |
| [`c42e4bb3`](https://github.com/smithersai/claude-p/commit/c42e4bb3) | `2026-12-05` | - | chore(factory): add Smithers Cloud gardening and deps-rebuild workflows |
| [`91312aa6`](https://github.com/smithersai/claude-p/commit/91312aa6) | `2026-12-05` | - | fix(driver,wiki): unify validateOptions flag rejection, tighten TigerStyle invariants, and sync wiki snapshot |
| [`29320e18`](https://github.com/smithersai/claude-p/commit/29320e18) | `2026-11-30` | - | docs,test(cli): document provider env inheritance and test --model forwarding (#9) |
| [`c747f7b0`](https://github.com/smithersai/claude-p/commit/c747f7b0) | `2026-11-27` | - | fix(fuzz,wiki): upgrade all remaining &#60;4B fuzz corpus seeds for Zig 0.15.2 stability and sync wiki snapshot |
| [`c1b3af15`](https://github.com/smithersai/claude-p/commit/c1b3af15) | `2026-11-27` | - | fix(fuzz): ensure &#62;=4B corpus seeds for Zig 0.15.2 fuzzer and print full crash context in fuzz-linux.sh |
| [`685d94a1`](https://github.com/smithersai/claude-p/commit/685d94a1) | `2026-11-27` | - | fix(fuzz): remove empty corpus seeds and guard empty inputs across new Zig 0.15.2 fuzz targets |
| [`b5f45a9c`](https://github.com/smithersai/claude-p/commit/b5f45a9c) | `2026-11-27` | - | fix(docs): preserve Expressive Code line breaks when rendering Mermaid SVG diagrams |
| [`4b4d20ed`](https://github.com/smithersai/claude-p/commit/4b4d20ed) | `2026-11-27` | - | style(ui,docs,audit): render Mermaid SVG diagrams, prevent commit/hero clipping, and hide empty filtered audit categories |
| [`c141c40f`](https://github.com/smithersai/claude-p/commit/c141c40f) | `2026-11-27` | - | security(ci,auth,policy): SHA-pin all workflow actions, scope cache write token, cap sandbox TTL, and protect modular src subdirs |
| [`1b9fe273`](https://github.com/smithersai/claude-p/commit/1b9fe273) | `2026-11-27` | - | docs(factory): sync wiki, mythical history, 97/100 Lighthouse audit, and locked 90-100 Uphill baseline |
| [`7a6469bf`](https://github.com/smithersai/claude-p/commit/7a6469bf) | `2026-11-27` | - | refactor(footprint): modularize driver/daemon/args/transcript/stdin/hook to hit 90-100 across all Uphill categories |
| [`f10cc6ba`](https://github.com/smithersai/claude-p/commit/f10cc6ba) | `2026-11-27` | - | refactor(driver): decompose driver into 5 DAG submodules, 521/521 tests green, style=96 |
| [`dcd2786e`](https://github.com/smithersai/claude-p/commit/dcd2786e) | `2026-11-27` | - | refactor(args,daemon,hook,main): modularize daemon protocol/turn, embed help text, and enforce TigerStyle limits |
| [`6b2783eb`](https://github.com/smithersai/claude-p/commit/6b2783eb) | `2026-11-27` | - | feat(zig): achieve 100% correctness, pub docs, and unit test targets across all modules |
| [`e5dbe23a`](https://github.com/smithersai/claude-p/commit/e5dbe23a) | `2026-11-26` | - | feat(factory): complete Smithers Cloud switchover, 3-audience UI, Lighthouse audit, wiki, mythical history, and MCP sandbox auth |
| [`7b7966c7`](https://github.com/smithersai/claude-p/commit/7b7966c7) | `2026-11-26` | - | fix(ci,fuzz): guard Zig 0.15.2 fuzzer empty-slot crash, harden PTY test timeouts, add scripts/smthrs |
| [`919c68bb`](https://github.com/smithersai/claude-p/commit/919c68bb) | `2026-11-26` | - | chore(uphill): add Uphill continuous metrics, baseline, rules, CI workflow, and Smithers flow |
