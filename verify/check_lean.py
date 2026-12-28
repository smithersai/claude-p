#!/usr/bin/env python3
"""Build the Lean suites and audit every theorem's axioms.

1. Reject `sorry`, `admit`, `native_decide`, `axiom` and `unsafe` in the sources.
2. `lake build` in `verify/lean` (which also builds `formal/`), warnings as errors.
3. Collect the axioms of every theorem in the compiled environment, private and
   attributed ones included, and fail on anything outside Lean's three standard
   axioms, in particular `sorryAx` and `Lean.ofReduceBool`.
"""
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PROJECT = ROOT / "verify/lean"
SOURCES = [ROOT / "formal/ClaudePFormal.lean", *sorted((PROJECT / "ClaudePVerify").glob("*.lean"))]
FORBIDDEN = re.compile(r"\b(sorry|admit|native_decide|unsafe|axiom)\b")
THEOREM = re.compile(r"^[ \t]*(?:@\[[^\]]*\]\s*)?(?:(?:private|protected|noncomputable)\s+)*(?:theorem|lemma)\s", re.M)
AUDIT = """import Lean
import ClaudePFormal
import ClaudePVerify
open Lean Elab Command
run_cmd do
  let env ← getEnv
  for (name, info) in env.constants.map₁.toList do
    let some idx := env.getModuleIdxFor? name | continue
    let root := env.header.moduleNames[idx.toNat]!.getRoot
    unless root == `ClaudePFormal || root == `ClaudePVerify do continue
    match info with
    | .axiomInfo _ => throwError "axiom {name}"
    | .thmInfo _ =>
      if (privateToUserName name).isInternalDetail then continue
      let axioms ← liftCoreM (collectAxioms name)
      IO.println s!"theorem {privateToUserName name}: {" ".intercalate (axioms.toList.map toString)}"
    | _ => continue
"""
STANDARD = {"propext", "Classical.choice", "Quot.sound"}


def count_theorems(path):
    """The number of theorems one source declares; a source with a forbidden token fails the audit."""
    text = re.sub(r"/-.*?-/", "", path.read_text(), flags=re.S)
    text = re.sub(r"--[^\n]*", "", text)
    if FORBIDDEN.search(text):
        sys.exit(f"{path.relative_to(ROOT)}: forbidden token {FORBIDDEN.search(text).group(0).strip()!r}")
    return len(THEOREM.findall(text))


def main():
    declared = {path: count_theorems(path) for path in SOURCES}
    subprocess.run(["lake", "build"], cwd=PROJECT, check=True)
    audit = PROJECT / ".lake/AxiomAudit.lean"
    audit.write_text(AUDIT)
    result = subprocess.run(["lake", "env", "lean", str(audit)], cwd=PROJECT, capture_output=True, text=True)
    if result.returncode != 0:
        sys.exit(f"axiom audit failed:\n{result.stdout}{result.stderr}")
    audited = re.findall(r"^theorem (.+?):(.*)$", result.stdout, re.M)
    total = sum(declared.values())
    # Lean adds theorems of its own, such as equation lemmas, so more is fine.
    if len(audited) < total:
        sys.exit(f"audited {len(audited)} theorems, but the sources declare {total}")
    axiom_free = 0
    for name, axioms in audited:
        used = set(axioms.split())
        if used - STANDARD:
            sys.exit(f"{name} depends on non-standard axioms: {sorted(used - STANDARD)}")
        axiom_free += not used
    for path, count in declared.items():
        print(f"ok {path.relative_to(ROOT)}: {count} theorems")
    print(f"lean: {len(SOURCES)} modules, {total} theorems, 0 sorry; {len(audited)} compiled theorems audited, "
          f"{axiom_free} axiom-free, {len(audited) - axiom_free} using only {sorted(STANDARD)}")


if __name__ == "__main__":
    main()
