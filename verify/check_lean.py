#!/usr/bin/env python3
"""Build the Lean suites and audit every theorem's axioms.

1. Reject `sorry`, `admit`, `native_decide`, `axiom` and `unsafe` in the sources.
2. `lake build` in `verify/lean` (which also builds `formal/`), warnings as errors.
3. Run `#print axioms` on every theorem and fail on anything outside Lean's
   three standard axioms, in particular `sorryAx` and `Lean.ofReduceBool`.
"""
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PROJECT = ROOT / "verify/lean"
SOURCES = [ROOT / "formal/ClaudePFormal.lean", *sorted((PROJECT / "ClaudePVerify").glob("*.lean"))]
FORBIDDEN = re.compile(r"\b(sorry|admit|native_decide|unsafe)\b|^\s*axiom\b", re.M)
STANDARD = {"propext", "Classical.choice", "Quot.sound"}


def theorems(path):
    text = re.sub(r"/-.*?-/", "", path.read_text(), flags=re.S)
    text = re.sub(r"--[^\n]*", "", text)
    if FORBIDDEN.search(text):
        sys.exit(f"{path.relative_to(ROOT)}: forbidden token {FORBIDDEN.search(text).group(0).strip()!r}")
    namespace = re.search(r"^namespace (\S+)", text, re.M).group(1)
    return [f"{namespace}.{name}" for name in re.findall(r"^theorem (\S+)", text, re.M)]


def main():
    names = {path: theorems(path) for path in SOURCES}
    subprocess.run(["lake", "build"], cwd=PROJECT, check=True)
    audit = PROJECT / ".lake/AxiomAudit.lean"
    lines = ["import ClaudePFormal", "import ClaudePVerify"]
    lines += [f"#print axioms {name}" for group in names.values() for name in group]
    audit.write_text("\n".join(lines) + "\n")
    result = subprocess.run(["lake", "env", "lean", str(audit)], cwd=PROJECT, capture_output=True, text=True)
    if result.returncode != 0:
        sys.exit(f"axiom audit failed:\n{result.stdout}{result.stderr}")
    report = re.sub(r"\s+", " ", result.stdout)
    total = sum(len(group) for group in names.values())
    audited = re.findall(r"'([^']+)' (does not depend on any axioms|depends on axioms: \[([^\]]*)\])", report)
    if len(audited) != total:
        sys.exit(f"audited {len(audited)} of {total} theorems:\n{result.stdout}")
    axiom_free = 0
    for name, verdict, axioms in audited:
        used = {axiom.strip() for axiom in axioms.split(",") if axiom.strip()}
        if used - STANDARD:
            sys.exit(f"{name} depends on non-standard axioms: {sorted(used - STANDARD)}")
        axiom_free += not used
    for path, group in names.items():
        print(f"ok {path.relative_to(ROOT)}: {len(group)} theorems")
    print(f"lean: {len(SOURCES)} modules, {total} theorems, 0 sorry, {axiom_free} axiom-free, "
          f"{total - axiom_free} using only {sorted(STANDARD)}")


if __name__ == "__main__":
    main()
