"""List resource operations by owning Zig function. Includes inline test helpers."""
import re
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# Mask trivia before interpreting braces. Keep line breaks for source locations.
TRIVIA = re.compile(r"""//[^\n]*|\\\\[^\n]*|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'""")
FUNCTION = re.compile(r"\bfn\s+(\w+)\s*\(")
CALL = re.compile(r"\.(\w+)\s*\(")
RESOURCE = re.compile(
    r"alloc|free|deinit|destroy|dupe|owned|append|capacity|arena|parseFrom|"
    r"create|open|close|file|mkdir|makeDir|delete|pipe|fifo|spawn|child|"
    r"signal|sigaction|raise|interrupt|kill|join|exit|reap|cleanup|"
    r"resize|shrink|toArrayList|getOrPut|^put$|^wait$|^readToEnd", re.I)


def closing(source, start, left, right):
    depth = 0
    for pos in range(start, len(source)):
        if source[pos] == left:
            depth += 1
        elif source[pos] == right:
            depth -= 1
            if depth == 0:
                return pos
    raise ValueError(f"Unclosed {left} at offset {start}")


def inventory(path):
    source = TRIVIA.sub(lambda m: " " * len(m[0]), path.read_text())
    # Blank test declarations, including nested helper functions in test structs.
    for test in reversed(list(re.finditer(r"\btest\s*\{", source))):
        end = closing(source, test.end() - 1, "{", "}") + 1
        source = source[:test.start()] + " " * (end - test.start()) + source[end:]
    counts = Counter()
    for fn in FUNCTION.finditer(source):
        params_end = closing(source, fn.end() - 1, "(", ")")
        start = source.find("{", params_end + 1)
        # Error sets and inline struct return types precede the function body.
        while re.search(r"\b(?:error|struct|union|enum)\s*$", source[params_end:start]):
            start = source.find("{", closing(source, start, "{", "}") + 1)
        if start < 0 or ";" in source[params_end:start]:
            continue
        end = closing(source, start, "{", "}")
        for call in CALL.finditer(source, start, end):
            if RESOURCE.search(call[1]):
                counts[fn[1], call[1]] += 1
    return counts


def rows():
    for path in sorted((ROOT / "src").rglob("*.zig")):
        groups = {}
        for (scope, op), count in sorted(inventory(path).items()):
            groups.setdefault(scope, []).append(f"{op}×{count}")
        for scope, ops in groups.items():
            yield f"| `{path.relative_to(ROOT)}::{scope}` | {', '.join(ops)} |"


if __name__ == "__main__":
    print("\n".join(rows()))
