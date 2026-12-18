#!/usr/bin/env python3
"""Benchmark allocation-budget and performance regression gate for claude-p.

Runs `zig build bench -Doptimize=ReleaseFast -- --json` (or `--smoke --json`)
and compares every workload against `bench/baseline.json`.

- Allocation counts (`allocs_per_op`) and allocated bytes (`alloc_bytes_per_op`)
  are checked deterministically (zero flake on shared CI runners).
- With `--check-timing`, also fails if warm p50 latency regresses beyond
  `--max-regression` (default 0.35 = 35%).
- With `--update-baseline`, records fresh baseline budgets and reference timings.
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BASELINE = ROOT / "bench/baseline.json"


def find_zig():
    env_zig = os.environ.get("ZIG_BIN")
    if env_zig:
        return [env_zig]
    run_zig = ROOT / ".smithers/run-zig.sh"
    if run_zig.exists():
        return ["sh", str(run_zig)]
    zig = shutil.which("zig")
    if zig:
        return [zig]
    sys.exit("FAIL: zig 0.17.1 not found (set ZIG_BIN or install zig)")


def run_bench(smoke):
    cmd = [*find_zig(), "build", "bench", "-Doptimize=ReleaseFast", "--", "--json"]
    if smoke:
        cmd.append("--smoke")
    proc = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    if proc.returncode != 0:
        sys.stderr.write(proc.stderr)
        sys.exit(f"FAIL: benchmark execution failed (exit {proc.returncode})")
    return json.loads(proc.stdout)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--smoke", action="store_true", help="run fast CI smoke mode")
    parser.add_argument("--update-baseline", action="store_true", help="overwrite bench/baseline.json")
    parser.add_argument("--check-timing", action="store_true", help="also fail on warm p50 latency regressions")
    parser.add_argument("--max-regression", type=float, default=0.35, help="allowed warm p50 slowdown ratio")
    args = parser.parse_args()

    data = run_bench(args.smoke)
    workloads = {w["name"]: w for w in data["workloads"]}

    if args.update_baseline:
        out = {
            "schema_version": 1,
            "workloads": {
                name: {
                    "bytes_per_op": w["bytes_per_op"],
                    "max_allocs_per_op": w["allocs_per_op"],
                    "max_alloc_bytes_per_op": w["alloc_bytes_per_op"],
                    "ref_warm_p50_ns": round(w["warm"]["p50_ns"], 1),
                    "ref_cold_p50_ns": round(w["cold"]["p50_ns"], 1),
                    "ref_warm_mib_per_sec": round(w["warm"]["mib_per_sec"], 1),
                }
                for name, w in workloads.items()
            },
        }
        BASELINE.write_text(json.dumps(out, indent=2, sort_keys=False) + "\n")
        print(f"updated {BASELINE.relative_to(ROOT)} with {len(workloads)} workloads")
        return

    if not BASELINE.exists():
        sys.exit("FAIL: bench/baseline.json missing; run with --update-baseline first")
    base = json.loads(BASELINE.read_text())["workloads"]

    failures = []
    missing = sorted(set(base) - set(workloads))
    if missing:
        failures.append(f"missing baseline workloads: {missing}")

    print(f"{'workload':<28} {'allocs':>10} {'alloc B':>14} {'warm p50 ns':>14} {'delta':>9} {'MiB/s':>9}")
    print("-" * 89)
    for name, ref in base.items():
        if name not in workloads:
            continue
        w = workloads[name]
        allocs = w["allocs_per_op"]
        alloc_b = w["alloc_bytes_per_op"]
        p50 = w["warm"]["p50_ns"]
        ref_p50 = ref["ref_warm_p50_ns"]
        delta = (p50 - ref_p50) / ref_p50 if ref_p50 > 0 else 0.0
        mib = w["warm"]["mib_per_sec"]
        print(
            f"{name:<28} {allocs:>4}/{ref['max_allocs_per_op']:<5} "
            f"{alloc_b:>6}/{ref['max_alloc_bytes_per_op']:<7} "
            f"{p50:>14.1f} {delta * 100:>+8.1f}% {mib:>9.1f}"
        )
        if allocs > ref["max_allocs_per_op"]:
            failures.append(f"{name}: allocs/op {allocs} > budget {ref['max_allocs_per_op']}")
        if alloc_b > ref["max_alloc_bytes_per_op"]:
            failures.append(f"{name}: alloc_bytes/op {alloc_b} > budget {ref['max_alloc_bytes_per_op']}")
        if args.check_timing and delta > args.max_regression:
            failures.append(
                f"{name}: warm p50 {p50:.1f} ns regressed {delta * 100:+.1f}% vs {ref_p50:.1f} ns"
            )

    if failures:
        for f in failures:
            print(f"FAIL: {f}", file=sys.stderr)
        sys.exit(1)
    print(f"bench gate: PASS ({len(base)} workloads within allocation budgets)")


if __name__ == "__main__":
    main()
