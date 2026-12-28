#!/usr/bin/env python3
"""Benchmark allocation-budget, O(n) scaling, and performance regression gate.

Runs `zig build bench -Doptimize=ReleaseFast -- --json` (or `--smoke --json`)
and compares every workload against `bench/baseline.json`.

- Allocation counts (`allocs_per_op`) and allocated bytes (`alloc_bytes_per_op`)
  are checked deterministically (zero flake on shared CI runners).
- Paired small/large workloads (4 KiB vs 64 KiB, 16 lines vs 256 lines) are
  checked for O(n) memory scaling deterministically and O(n) time scaling
  (catching accidental quadratic regressions while tolerating CI runner jitter).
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

# (pair_label, small_workload, large_workload, max_alloc_bytes_ratio, max_superlinear_factor)
# For a 16x input growth, O(n) gives norm ~1.0 while O(n^2) gives norm ~16.0.
SCALING_PAIRS = [
    ("transcript_parse", "transcript_small_16", "transcript_large_256", 24.0, 6.0),
    ("stream_forwardable", "stream_forwardable_4k", "stream_forwardable_64k", 2.0, 6.0),
    ("pty_dec_stream", "pty_dec_4k_stream", "pty_dec_64k_stream", 24.0, 6.0),
    ("paste_chunk", "paste_chunk_4k", "paste_chunk_64k", 2.0, 6.0),
]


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


def check_scaling(workloads, check_time_scaling):
    failures = []
    rows = []
    for label, small_name, large_name, max_alloc_ratio, max_norm in SCALING_PAIRS:
        if small_name not in workloads or large_name not in workloads:
            failures.append(f"scaling pair {label}: missing {small_name} or {large_name}")
            continue
        sm = workloads[small_name]
        lg = workloads[large_name]
        size_ratio = lg["bytes_per_op"] / max(sm["bytes_per_op"], 1)
        sm_alloc = sm["alloc_bytes_per_op"]
        lg_alloc = lg["alloc_bytes_per_op"]
        if sm_alloc == 0 and lg_alloc == 0:
            alloc_ratio = 0.0
        elif sm_alloc == 0:
            alloc_ratio = float(lg_alloc)
        else:
            alloc_ratio = lg_alloc / sm_alloc
        sm_ns = max(sm["warm"]["p50_ns"], 1.0)
        lg_ns = lg["warm"]["p50_ns"]
        time_ratio = lg_ns / sm_ns
        norm = time_ratio / max(size_ratio, 1e-9)
        rows.append((label, size_ratio, time_ratio, norm, alloc_ratio, max_alloc_ratio))
        if alloc_ratio > max_alloc_ratio:
            failures.append(
                f"scaling {label}: alloc_bytes ratio {alloc_ratio:.2f}x > {max_alloc_ratio:.1f}x "
                f"({sm_alloc} B -> {lg_alloc} B)"
            )
        if check_time_scaling and norm > max_norm:
            failures.append(
                f"scaling {label}: time/byte super-linear factor {norm:.2f}x > {max_norm:.1f}x "
                f"(size {size_ratio:.1f}x, time {time_ratio:.1f}x)"
            )
    if rows:
        print()
        print(f"{'scaling pair':<24} {'size':>8} {'time':>9} {'t/size':>9} {'alloc B':>11} {'budget':>8}")
        print("-" * 74)
        for label, size_r, time_r, norm, alloc_r, max_ar in rows:
            print(
                f"{label:<24} {size_r:>7.1f}x {time_r:>8.2f}x {norm:>8.2f}x "
                f"{alloc_r:>10.2f}x {max_ar:>7.1f}x"
            )
    return failures


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--smoke", action="store_true", help="run fast CI smoke mode")
    parser.add_argument("--update-baseline", action="store_true", help="overwrite bench/baseline.json")
    parser.add_argument("--check-timing", action="store_true", help="also fail on warm p50 latency regressions")
    parser.add_argument("--no-time-scaling", action="store_true", help="skip O(n) time-ratio check (alloc ratio still runs)")
    parser.add_argument("--max-regression", type=float, default=0.35, help="allowed warm p50 slowdown ratio")
    args = parser.parse_args()

    data = run_bench(args.smoke)
    expected_mode = "smoke" if args.smoke else "full"
    if data.get("mode") != expected_mode:
        sys.exit(f"FAIL: expected {expected_mode} benchmark, got {data.get('mode')!r}")
    workloads = {}
    for workload in data["workloads"]:
        name = workload["name"]
        if name in workloads:
            sys.exit(f"FAIL: duplicate workload: {name}")
        workloads[name] = workload
    if not workloads:
        sys.exit("FAIL: benchmark emitted no workloads")

    if args.update_baseline:
        out = {
            "schema_version": 2,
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

    extra = sorted(set(workloads) - set(base))
    if extra:
        sys.exit(f"FAIL: unbudgeted workloads: {extra}")
    for name in sorted(set(workloads) & set(base)):
        measured = workloads[name]["bytes_per_op"]
        expected = base[name]["bytes_per_op"]
        if measured != expected:
            sys.exit(f"FAIL: {name}: bytes_per_op changed from {expected} to {measured}")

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

    failures.extend(check_scaling(workloads, not args.no_time_scaling))

    if failures:
        for f in failures:
            print(f"FAIL: {f}", file=sys.stderr)
        sys.exit(1)
    print(f"\nbench gate: PASS ({len(base)} workloads within allocation budgets + {len(SCALING_PAIRS)} O(n) scaling checks)")


if __name__ == "__main__":
    main()
