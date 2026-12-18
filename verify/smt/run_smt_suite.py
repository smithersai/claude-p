#!/usr/bin/env python3
"""Fail-closed Z3 suite for claude-p's bit-precise arithmetic models.

Each file in `proofs/` asserts a function's preconditions, then runs one
witness query followed by its claims. The witness must answer `sat`, which
shows the preconditions are satisfiable. Every claim asserts the negation of
a property and must answer `unsat`, which shows no counterexample exists over
the full bit-vector input space.

`model_pins.json` stores the SHA-256 of the exact Zig source span each model
was written against. A changed span fails the suite until someone reviews
the model against the new code and runs `--update-pins`.

    python3 verify/smt/run_smt_suite.py              # pins, then Z3
    python3 verify/smt/run_smt_suite.py --check      # pins only
    python3 verify/smt/run_smt_suite.py --update-pins
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
PROOFS = HERE / "proofs"
PINS = HERE / "model_pins.json"

METHOD = "    }"
FUNCTION = "}"
# Explicit Z3 tactic so QF_BV bit-vector arithmetic solves deterministically in
# milliseconds on both Z3 4.8.x (Ubuntu CI) and Z3 5.4.x (macOS Homebrew), while
# keeping every `.smt2` proof file pure portable SMT-LIB2.
Z3_CHECK_SAT = "(check-sat-using (then simplify solve-eqs smt))"

# model -> (claim count, [(source file, signature prefix, closing line)])
MODELS = {
    "usage": (3, [("src/transcript/file.zig", "pub fn add(", METHOD)]),
    "range": (2, [("src/daemon/turn.zig", "pub fn readFileRange(", FUNCTION)]),
    "queue_admission": (3, [("src/daemon/queue.zig", "pub fn push(", METHOD)]),
    "line_buffer": (3, [("src/daemon/protocol.zig", "pub fn next(", METHOD)]),
    "timeouts": (4, [
        ("src/stdin.zig", "pub fn timeoutMs(", FUNCTION),
        ("src/stdin.zig", "pub fn remainingTimeoutMs(", FUNCTION),
        ("src/stdin.zig", "pub fn msUntil(", FUNCTION),
        ("src/main.zig", "pub fn main(", FUNCTION),
    ]),
    "elapsed": (2, [
        ("src/daemon/protocol.zig", "pub fn elapsedMs(", FUNCTION),
        ("src/daemon/protocol.zig", "fn progressTimedOut(", FUNCTION),
    ]),
    "paste_chunk": (4, [("src/driver/paste.zig", "pub fn next(", METHOD)]),
    "pause": (3, [("src/driver/paste.zig", "pub fn pauseUntil(", FUNCTION)]),
    "terminal_dec": (3, [
        ("src/terminal.zig", "pub fn feed(", METHOD),
        ("src/terminal.zig", "fn reply(", METHOD),
    ]),
    "stream_tailer": (4, [
        ("src/stream.zig", "pub fn pump(", METHOD),
        ("src/stream.zig", "fn forwardComplete(", METHOD),
    ]),
    "stream_json": (4, [
        ("src/stream/json.zig", "fn recordObjectKey(", FUNCTION),
        ("src/stream/json.zig", "fn stepObjectFrame(", FUNCTION),
    ]),
    "post_start_ring": (3, [
        ("src/driver/runtime.zig", "fn recordPostStart(", FUNCTION),
        ("src/driver/runtime.zig", "fn recordPreStart(", FUNCTION),
    ]),
    "diag_screen": (3, [("src/driver/diag.zig", "pub fn formatFailureScreen(", FUNCTION)]),
    "signal_escalation": (4, [
        ("src/main.zig", "fn laterSignalAction(", FUNCTION),
        ("src/main.zig", "fn exitIfSignaled(", FUNCTION),
    ]),
    "prompt_watchdog": (4, [("src/driver/watchdog.zig", "pub fn promptWatchdogAction(", FUNCTION)]),
    "finalizer_retry": (4, [
        ("src/driver/finalizer.zig", "pub fn recordStop(", METHOD),
        ("src/driver/finalizer.zig", "pub fn acceptParsedSummary(", METHOD),
    ]),
    "emit_exit_code": (3, [
        ("src/emit.zig", "pub fn exitCodeForRunError(", FUNCTION),
        ("src/emit.zig", "pub fn emitErrorResultDetail(", FUNCTION),
    ]),
}


def fail(message):
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def span_digest(path, signature, closing):
    lines = (ROOT / path).read_bytes().splitlines(keepends=True)
    starts = [i for i, line in enumerate(lines) if line.lstrip().startswith(signature.encode())]
    if len(starts) != 1:
        fail(f"{path}: expected one `{signature}`, found {len(starts)}")
    start = starts[0]
    ends = [i for i in range(start + 1, len(lines)) if lines[i].rstrip() == closing.encode()]
    if not ends:
        fail(f"{path}: `{signature}` has no closing line")
    return hashlib.sha256(b"".join(lines[start:ends[0] + 1])).hexdigest()


def current_pins():
    pins = {}
    for name, (_, spans) in MODELS.items():
        for path, signature, closing in spans:
            function = signature.split("fn ")[1].rstrip("(")
            pins[f"{name}:{path}::{function}"] = span_digest(path, signature, closing)
    return pins


def check_pins():
    if not PINS.exists():
        fail("model_pins.json is missing. Review the models, then run --update-pins.")
    recorded = json.loads(PINS.read_text())
    actual = current_pins()
    drift = sorted(key for key in recorded.keys() | actual.keys() if recorded.get(key) != actual.get(key))
    for key in drift:
        print(f"pin drift: {key}", file=sys.stderr)
    if drift:
        fail(f"{len(drift)} source pin(s) differ. Review each model against the Zig code.")
    on_disk = {p.stem for p in PROOFS.glob("*.smt2")}
    if on_disk != set(MODELS):
        fail(f"proof inventory differs from MODELS: {sorted(on_disk ^ set(MODELS))}")
    return len(actual)


def solve(name, claims):
    proof = PROOFS / f"{name}.smt2"
    text = proof.read_text()
    if text.count("(check-sat)") != claims + 1:
        return (name, claims, 0.0, f"{name}: expected one witness and {claims} claims")
    script = text.replace("(check-sat)", Z3_CHECK_SAT)
    t0 = time.monotonic()
    try:
        result = subprocess.run(
            ["z3", "-in", "-T:60"],
            input=script,
            capture_output=True,
            text=True,
            timeout=90,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        return (name, claims, 0.0, f"{name}: z3 did not finish ({error})")
    elapsed_ms = (time.monotonic() - t0) * 1000.0
    answers = result.stdout.split()
    if result.returncode != 0 or result.stderr.strip() or answers != ["sat"] + ["unsat"] * claims:
        return (name, claims, elapsed_ms, f"{name}: expected sat then {claims} unsat, got {answers} {result.stderr.strip()}")
    return (name, claims, elapsed_ms, None)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true", help="check source pins and inventory only")
    mode.add_argument("--update-pins", action="store_true", help="record the current source spans as reviewed")
    args = parser.parse_args()
    if args.update_pins:
        PINS.write_text(json.dumps(current_pins(), indent=2, sort_keys=True) + "\n")
        print(f"recorded {len(current_pins())} source pins")
        return
    pins = check_pins()
    if args.check:
        print(f"{pins} source pins match")
        return
    items = list(MODELS.items())
    t_suite = time.monotonic()
    with ThreadPoolExecutor(max_workers=min(8, len(items))) as pool:
        results = list(pool.map(lambda item: solve(item[0], item[1][0]), items))
    for name, claims, elapsed_ms, err in results:
        if err is not None:
            fail(err)
        print(f"ok {name}: witness sat, {claims} claims unsat ({elapsed_ms:.0f}ms)")
    total = sum(claims for claims, _ in MODELS.values())
    wall_ms = (time.monotonic() - t_suite) * 1000.0
    print(f"SMT suite: {len(MODELS)} models, {total} claims proved, {pins} source pins match ({wall_ms:.0f}ms)")


if __name__ == "__main__":
    main()
