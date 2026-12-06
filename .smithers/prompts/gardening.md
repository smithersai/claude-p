# Daily Gardening Prompt - `smithersai/claude-p`

Run a thorough, maintainer-grade daily gardening pass on `smithersai/claude-p`. Act as an owner of the repository: verify every claim against live code and tests, land small high-signal improvements cleanly on `main` via isolated `jj` workspaces (never touch default `@` or invoke `git` directly), and clearly flag blockers that need human judgment.

## 1. Dead Code, Stray Artifacts & Loose Ends
- Audit `src/`, `bin/`, `scripts/`, `tests/`, and `.smithers/` for dead code, duplicated flag lists (keep `args_mod.flags.isRejectedFlag` as the single source of truth), and stray temporary files.
- Keep `zig fmt --check` passing and maintain TigerStyle structural `std.debug.assert` invariants (`>= 15` asserts/kLOC across all Zig modules).
- Verify `node scripts/publish.mjs --check-versions` reports consistent versions across `package.json`, `build.zig.zon`, and `src/root.zig`.

## 2. Unblocked Open Issues & Pull Requests
- Triage open PRs and issues; close resolved items with exact commit SHAs.
- Track open **Issue #9** (`RFC: Generalize claude-p's PTY + hook driver to support other interactive CLI agents`) - pending Will's product decision; do not post duplicate comments.
- Track `zmux` pin in `build.zig.zon` (`zmux v0.2.1` on Zig `0.15.2`, intentionally pinned while `zmux` `main` requires Zig `0.17.1`).

## 3. Strict Docs, Wiki, Mythical History & Factory Parity
- Whenever `README.md`, `SPEC.md`, `CLAUDE.md`, or Zig modules change, regenerate `.smithers/wiki/snapshot.json` (`node .smithers/flows/wiki/sync-wiki.mjs --write`) so `CI / hygiene` and `//.smithers:wiki-check` never go stale on `main`!
- Keep `node .smithers/flows/mythical-history/generate.mjs --check` green.
- Edit `.smithers/FACTORY.ts` and re-project via `scripts/smthrs target //.smithers:factory-write --write` so `//.smithers:factory-check` and `.smithers/tests/factory-projections.test.mjs` stay 100% green.

## 4. Tests, Supply-Chain Property Checks & Uphill
- Run `scripts/smthrs ci //...` (or `zig build test --summary all`, `test-js`, `trust-check`, `wiki-check`, `history-check`, `hygiene`, `factory-check`).
- Verify `tests/prop/js_supplychain_prop.mjs`, `.smithers/tests/install-checksum.test.mjs`, and `.smithers/tests/trust-boundaries.test.mjs` pass.
- Keep Uphill metrics (`uphill check` / `uphill --compact`) at 0 failures across all categories.

## 5. Graduated Deterministic Smithers Cloud Crons
The following recurring checks have already graduated into deterministic Smithers Cloud workflows in `.smithers/workflows/` (registered in `.smithers/FACTORY.ts` and projected into `.smithers/factory.json`):
- **`gardening`** (`35 8 * * *` America/Los_Angeles + manual): Daily gardening verification (prompt check, version hygiene, factory/wiki/history/trust/JS checks, Zig build & tests, and Uphill).
- **`deps-rebuild`** (`20 4 * * *` America/Los_Angeles + manual): Inspects `zmux` pin & Zig version, runs wiki/hygiene/JS checks, Zig tests, and Uphill audit.

## 6. Report & Flag Blockers
End every gardening run with:
1. Exact pushed commit SHAs and full verification summary (`factory-check`, `wiki-check`, Zig tests, Uphill).
2. PRs/issues triaged with evidence.
3. Product RFCs or cross-repo Zig/zmux blockers clearly flagged for Will.
