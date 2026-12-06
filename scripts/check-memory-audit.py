#!/usr/bin/env python3
"""Zero-drift linter for MEMORY.md, the resource ownership audit.

Fails when:
  * a Zig file under src/ has no row, two rows, or a stale SHA-256;
  * a row names an evidence file that does not exist, or claims a tier
    ([FV], [FUZZ], [TEST]) without evidence of that kind;
  * a descriptor, process or signal row names a function that is gone;
  * the generated resource-operation index differs from the source.

After reviewing a source change against its row, run with `--update` to
record the new digests and regenerate the operation index.
"""
import argparse
import re
import runpy
import sys
from hashlib import sha256
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
AUDIT = ROOT / "MEMORY.md"
BEGIN, END = "<!-- scopes:begin -->", "<!-- scopes:end -->"
FILE_ROW = re.compile(
    r"\| `(src/[^`]+\.zig)` \| ((?:\[(?:FV|FUZZ|TEST|ARG)\] ?)+)\| (.+) \| ((?:`[^`]+`(?:, )?)*) ?\| `([0-9a-f]{64})` \|")
SITE_ROW = re.compile(r"\| `(src/[^`]+\.zig)::([\w.]+)` \| (fd|process|signal|tmpfs) \| (.+) \|")
EVIDENCE = {
    "FV": ("verify/", "formal/"),
    "FUZZ": ("tests/prop/", "tests/fuzz.zig", "tests/havoc.zig"),
    "TEST": ("tests/", "src/"),
}


def scope_rows():
    return list(runpy.run_path(str(ROOT / "scripts/memory-sites.py"))["rows"]())


def digest(path):
    return sha256((ROOT / path).read_bytes()).hexdigest()


def check(lines):
    problems, seen, sites = [], {}, 0
    for line in lines:
        if not line.startswith("| `src/"):
            continue
        file_row, site_row = FILE_ROW.fullmatch(line), SITE_ROW.fullmatch(line)
        if file_row:
            path, tiers, _, evidence, recorded = file_row.groups()
            if path in seen:
                problems.append(f"{path}: duplicate row")
            seen[path] = recorded
            cited = re.findall(r"`([^`]+)`", evidence)
            problems += [f"{path}: evidence {item} does not exist" for item in cited if not (ROOT / item).exists()]
            for tier in re.findall(r"\[(\w+)\]", tiers):
                if tier in EVIDENCE and not any(item.startswith(EVIDENCE[tier]) for item in cited):
                    problems.append(f"{path}: [{tier}] has no evidence under {' or '.join(EVIDENCE[tier])}")
        elif site_row:
            path, name = site_row.group(1), site_row.group(2).split(".")[-1]
            source = (ROOT / path).read_text() if (ROOT / path).exists() else ""
            if not re.search(rf"\bfn {re.escape(name)}\(", source):
                problems.append(f"{path}::{name}: function not found")
            sites += 1
        elif "×" not in line:
            problems.append(f"malformed audit row: {line}")
    actual = {p.relative_to(ROOT).as_posix(): digest(p) for p in (ROOT / "src").rglob("*.zig")}
    for path in sorted(actual.keys() | seen.keys()):
        if path not in actual:
            problems.append(f"{path}: row for a removed file")
        elif path not in seen:
            problems.append(f"{path}: no audit row")
        elif actual[path] != seen[path]:
            problems.append(f"{path}: source changed since review (now {actual[path]})")
    text = "\n".join(lines)
    if BEGIN not in text or END not in text:
        problems.append("scope index markers are missing")
    else:
        recorded = [row for row in text.split(BEGIN)[1].split(END)[0].splitlines() if row.startswith("| `src/")]
        if recorded != scope_rows():
            problems.append("resource-operation index differs from src/. Review the changed scopes.")
    return problems, len(actual), sites


def update(text):
    def fresh(match):
        line = match.group(0)
        return line[:match.start(5) - match.start(0)] + digest(match.group(1)) + line[match.end(5) - match.start(0):]
    text = FILE_ROW.sub(fresh, text)
    head, rest = text.split(BEGIN)
    tail = rest.split(END)[1]
    table = ["| Source scope | Calls |", "| --- | --- |", *scope_rows()]
    return head + BEGIN + "\n" + "\n".join(table) + "\n" + END + tail


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--update", action="store_true", help="record reviewed digests and regenerate the index")
    args = parser.parse_args()
    if args.update:
        AUDIT.write_text(update(AUDIT.read_text()))
    problems, files, sites = check(AUDIT.read_text().splitlines())
    for problem in problems:
        print(f"drift: {problem}", file=sys.stderr)
    if problems:
        sys.exit(f"MEMORY.md audit failed with {len(problems)} problem(s)")
    scopes = len(scope_rows())
    print(f"memory audit: {files} files, {sites} descriptor/process/signal sites, "
          f"{scopes} resource scopes, {files + sites + scopes} entries, 0 drift")


if __name__ == "__main__":
    main()
