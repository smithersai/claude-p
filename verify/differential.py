#!/usr/bin/env python3
"""Differential oracle: the Lean models must agree with the production Zig code.

Builds `verify/oracle.zig` against the real `claude_p` module and compares it
line by line with the Lean executable `verify/lean/.lake/build/bin/oracle`
(run `lake build` in `verify/lean` first) on seeded random inputs:

    flag   args.flags.isRejectedFlag   vs  ClaudePFormal.isRejectedFlag
    env    driver.shouldStripChildEnv  vs  ClaudePFormal.shouldStripChildEnv
    paste  driver.PasteChunker         vs  ClaudePVerify.Paste.emit

Any disagreement, missing line or crash exits non-zero.
"""
import random
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LEAN = ROOT / "verify/lean/.lake/build/bin/oracle"
SEED = 2004
BATCH = 64

FLAG_HEADS = ["-", "--", "--print", "--settings", "-p", "-cp", "--bare", "--safe-mode", "--max-turns",
              "--model", "--resume", "-r", "-c", "--input-format", "--json-schema", ""]
ENV_HEADS = ["CLAUDECODE", "AI_AGENT", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_SSE_PORT",
             "CLAUDE_CODE_CHILD_SESSION", "CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_SESSION_",
             "CLAUDE_CODE_PARENT_", "CLAUDE_CODE_SUBAGENT_", "CLAUDE_CODE_OAUTH_TOKEN",
             "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_", "CLAUDE_", "TERM", "PATH", ""]
MARKER = bytes([0x1B, 0x5B, 0x32, 0x30, 0x31, 0x7E])


def flag_cases(rng, count):
    cases = ["", "-p", "--print", "--settings=", "--printer", "-cp", "-pc", "-p=x", "--p", "p"]
    while len(cases) < count:
        tail = "".join(rng.choices("abcdepr-=", k=rng.randrange(16)))
        cases.append(rng.choice(FLAG_HEADS) + tail)
    return cases


def env_cases(rng, count):
    cases = list(ENV_HEADS)
    while len(cases) < count:
        head = rng.choice(ENV_HEADS)
        head = head[:rng.randrange(len(head) + 1)] if rng.random() < 0.3 else head
        cases.append(head + "".join(rng.choices("ABCDEIN_SO", k=rng.randrange(12))))
    return cases


def paste_cases(rng, count):
    cases = [b"", MARKER, MARKER * 3, b"\x1b" + MARKER, MARKER[:5] + b"~~~", bytes(range(256)) * 3]
    while len(cases) < count:
        out = bytearray()
        for _ in range(rng.randrange(1, 40)):
            pick = rng.random()
            if pick < 0.35:
                out += MARKER[:rng.randrange(1, 7)]
            elif pick < 0.55:
                out += bytes(rng.choices(MARKER, k=rng.randrange(1, 8)))
            elif pick < 0.75:
                out += "é❯日本".encode()[:rng.randrange(1, 12)]
            else:
                out += rng.randbytes(rng.randrange(1, 64))
        cases.append(bytes(out))
    return [case.hex() for case in cases]


def lines(binary, mode, batch):
    result = subprocess.run([str(binary), mode, *batch], capture_output=True, text=True)
    if result.returncode != 0:
        sys.exit(f"{binary} {mode} exited {result.returncode}: {result.stderr.strip()}")
    out = result.stdout.split("\n")[:-1]
    if len(out) != len(batch):
        sys.exit(f"{binary} {mode}: {len(out)} lines for {len(batch)} inputs")
    return out


def main():
    if not LEAN.exists():
        sys.exit("Lean oracle missing. Run `lake build` in verify/lean first.")
    rng = random.Random(SEED)
    suites = {"flag": flag_cases(rng, 4096), "env": env_cases(rng, 4096), "paste": paste_cases(rng, 2048)}
    with tempfile.TemporaryDirectory() as prefix:
        subprocess.run(["zig", "build", "oracle", "-p", prefix], cwd=ROOT, check=True)
        zig = Path(prefix) / "bin/claude-p-oracle"
        total = 0
        for mode, cases in suites.items():
            for start in range(0, len(cases), BATCH):
                batch = cases[start:start + BATCH]
                for case, got, want in zip(batch, lines(zig, mode, batch), lines(LEAN, mode, batch)):
                    if got != want:
                        sys.exit(f"{mode} {case!r}: Zig={got} Lean={want}")
            total += len(cases)
            print(f"ok {mode}: {len(cases)} inputs agree")
    print(f"differential: Zig and Lean agree on {total} inputs")


if __name__ == "__main__":
    main()
