"""Exercise budget coverage without spawning a benchmark or updating its baseline."""
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

script = Path(__file__).resolve().parents[1] / "scripts/check-bench.py"
spec = importlib.util.spec_from_file_location("bench_gate", script)
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)


class BenchGate(unittest.TestCase):
    def setUp(self):
        baseline = json.loads(gate.BASELINE.read_text())["workloads"]
        self.rows = [
            dict(name=name, bytes_per_op=row["bytes_per_op"], allocs_per_op=row["max_allocs_per_op"],
                 alloc_bytes_per_op=row["max_alloc_bytes_per_op"],
                 warm={"p50_ns": row["ref_warm_p50_ns"], "mib_per_sec": row["ref_warm_mib_per_sec"]})
            for name, row in baseline.items()
        ]

    def check(self, mode="smoke"):
        data = {"mode": mode, "workloads": self.rows}
        with patch.object(gate, "run_bench", return_value=data), patch.object(sys, "argv", [str(script), "--smoke"]):
            with contextlib.redirect_stdout(io.StringIO()):
                gate.main()

    def test_matching(self):
        self.check()

    def test_duplicate_cannot_hide_over_budget_row(self):
        self.rows.insert(0, {**self.rows[0], "allocs_per_op": 1_000_000})
        with self.assertRaisesRegex(SystemExit, "duplicate workload"):
            self.check()

    def test_extra_workload_needs_a_budget(self):
        self.rows.append({**self.rows[0], "name": "new-case"})
        with self.assertRaisesRegex(SystemExit, "unbudgeted.*new-case"):
            self.check()

    def test_changed_workload_size(self):
        self.rows[0]["bytes_per_op"] += 1
        with self.assertRaisesRegex(SystemExit, "bytes_per_op"):
            self.check()

    def test_no_workloads(self):
        self.rows.clear()
        with self.assertRaisesRegex(SystemExit, "no workloads"):
            self.check()

    def test_wrong_mode(self):
        with self.assertRaisesRegex(SystemExit, "expected smoke"):
            self.check("full")


if __name__ == "__main__":
    unittest.main()
