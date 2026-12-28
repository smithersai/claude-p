#!/usr/bin/env python3
"""Differential oracle: the Lean models must agree with the production Zig code.

Builds `verify/oracle.zig` against the real `claude_p` module and compares it
line by line with the Lean executable `verify/lean/.lake/build/bin/oracle`
(run `lake build` in `verify/lean` first) across these differential suites:

    flag               args.flags.isRejectedFlag         vs  ClaudePFormal.isRejectedFlag
    env                driver.shouldStripChildEnv        vs  ClaudePFormal.shouldStripChildEnv
    paste              driver.PasteChunker               vs  ClaudePVerify.Paste.emit
    dec                terminal.DecDecoder               vs  ClaudePVerify.Terminal.feed
    strip_csi          driver.stripCsi                   vs  ClaudePVerify.Dialog.stripCsi
    dialog_classify    driver.classifyDialog             vs  ClaudePVerify.Dialog.classifyDialog
    dialog_action      driver.chooseDialogAction         vs  ClaudePVerify.Dialog.chooseDialogAction
    dialog_confirm     driver.dialogConfirmAllowed       vs  ClaudePVerify.Dialog.dialogConfirmAllowed
    hook_nonce         hook.parseLineWithNonce           vs  ClaudePVerify.Hook.parseLineWithNonce
    json_depth         hook.settings.jsonNestingDepth    vs  ClaudePVerify.Hook.jsonNestingDepth
    transcript_path    transcript.validateTranscriptPath vs  ClaudePVerify.Path.validateTranscriptPath
    queue              daemon.queue.PromptQueue          vs  ClaudePVerify.Queue
    stop_length        transcript.parseWithOptions       vs  ClaudePVerify.Transcript.stopLength
    accounting         transcript.parse                 vs  ClaudePVerify.Transcript.ingest
    usage              transcript.Usage.add              vs  ClaudePVerify.Transcript.Usage.add
    stop_match         stop_scan.finalTextMatchesStop    vs  ClaudePVerify.StopScan.finalTextMatchesStop
    stream_type_match  stream.json.isForwardable         vs  ClaudePVerify.StreamJson.consumeStringMatches

Any disagreement, missing line or crash exits non-zero.
"""
import json
import os
import random
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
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
DEC_TOKENS = [b"\x1b[c", b"\x1b[0c", b"\x1b[>c", b"\x1b[>0c", b"\x1b[6n", b"\x1b[>q", b"\x1b[>0q",
              b"\x1b[18t", b"\x1b[1c", b"\x1b[?6n", b"\x1b[0 c", b"\x1b[", b"\x1b", b"\x1b]0;t\x07",
              b"\x1b[" + b"0;" * 20 + b"c", b"plain text "]
CSI_TOKENS = [b"\x1b[31m", b"\x1b[0m", b"\x1b[?25h", b"\x1b[38;5;", b"\x1b]0;title\x07",
              b"\x1b]2;st\x1b\\", b"\x1bPdcs\x1b\\", b"\x1bXsos\x1b\\", b"\x1b^pm\x1b\\",
              b"\x1b_apc\x1b\\", b"\x1b=", b"\x1b", b"hello world ", b"\xe2\x9d\xaf Yes, I trust"]
DIALOG_ARGS_POOL = [
    "--dangerously-skip-permissions", "--dangerously-skip-permissions=1",
    "--dangerously-load-development-channels", "--dangerously-load-development-channels=demo",
    "--permission-mode", "bypassPermissions", "default", "acceptEdits",
    "--permission-mode=bypassPermissions", "--permission-mode=default",
    "--model", "--system-prompt", "--", "--verbose", "positional", "-p=x", "-c",
]
HOOK_EVENTS = [b"SessionStart", b"UserPromptSubmit", b"Stop", b"StopFailure", b"PermissionRequest", b"Custom", b""]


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
    sys.exit("zig 0.17.1 not found (set ZIG_BIN or install zig)")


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


def dec_cases(rng, count):
    cases = [
        f"40:120:{b''.hex()}",
        f"0:0:{b'\x1b[18t'.hex()}",
        f"65535:65535:{b'\x1b[18t\x1b[c\x1b[>0q'.hex()}",
        f"24:80:{(b'\x1b[' + b'0' * 35 + b'c\x1b[6n').hex()}",
    ]
    while len(cases) < count:
        rows = rng.choice([0, 1, 24, 40, 99, 100, 999, 65535, rng.randrange(65536)])
        cols = rng.choice([0, 1, 80, 120, 999, 10000, 65535, rng.randrange(65536)])
        out = bytearray()
        for _ in range(rng.randrange(1, 16)):
            if rng.random() < 0.7:
                tok = rng.choice(DEC_TOKENS)
                out += tok[:rng.randrange(1, len(tok) + 1)]
            else:
                out += rng.randbytes(rng.randrange(1, 24))
        cases.append(f"{rows}:{cols}:{bytes(out).hex()}")
    # The oracle checks both replies and pending bytes. End at every possible
    # carry length, then try each next byte, including ESC at the 32-byte limit.
    prefix = b"\x1b[" + b"0" * 14 + b"!" * 16
    cases.extend(
        f"1:65535:{(prefix[:length] + bytes([byte])).hex()}"
        for length in range(len(prefix) + 1)
        for byte in range(256)
    )
    return cases


def strip_csi_cases(rng, count):
    cases = [b"", b"plain", b"\x1b", b"\x1b[31mhi\x1b[0m", b"\x1b]0;t\x07ok", b"\x1bPfoo\x1b\\bar", b"\x1b[38;5;"]
    while len(cases) < count:
        out = bytearray()
        for _ in range(rng.randrange(1, 14)):
            if rng.random() < 0.7:
                tok = rng.choice(CSI_TOKENS)
                out += tok[:rng.randrange(1, len(tok) + 1)]
            else:
                out += rng.randbytes(rng.randrange(1, 20))
        cases.append(bytes(out))
    return [c.hex() for c in cases]


def dialog_action_cases(rng, count):
    cases = []
    # Exhaustive sweep over all combinations of (kind, sel, digit, below, last).
    for k in range(4):
        for s in range(3):
            for d in [0, 49, 50, 57]:
                for b in range(2):
                    for l in range(6):
                        cases.append(f"{k}:{s}:{d}:{b}:{l}")
    while len(cases) < count:
        k = rng.randrange(4)
        s = rng.randrange(3)
        d = rng.choice([0, *range(49, 58)])
        b = rng.randrange(2)
        l = rng.randrange(6)
        cases.append(f"{k}:{s}:{d}:{b}:{l}")
    return cases


def dialog_confirm_cases(rng, count):
    cases = []
    modes = ["-", b"default".hex(), b"bypassPermissions".hex(), b"acceptEdits".hex(), b"".hex()]
    while len(cases) < count:
        k = rng.randrange(4)
        sk = rng.randrange(2)
        m = rng.choice(modes)
        nargs = rng.randrange(0, 8)
        if nargs == 0:
            args_enc = "-"
        else:
            args_enc = ",".join(rng.choice(DIALOG_ARGS_POOL).encode().hex() for _ in range(nargs))
        cases.append(f"{k}:{sk}:{m}:{args_enc}")
    return cases


def hook_nonce_cases(rng, count):
    cases = []
    good = b"0123456789abcdef"
    bad = b"0123456789abcdee"
    cases.append(f":{b'Stop\t{}'.hex()}")
    cases.append(f"{good.hex()}:{(good + b'\tStop\t{\"a\":1}\r\n').hex()}")
    cases.append(f"{good.hex()}:{(bad + b'\tStop\t{}').hex()}")
    while len(cases) < count:
        pick = rng.random()
        if pick < 0.45:
            nonce = good if rng.random() < 0.7 else rng.randbytes(rng.randrange(1, 18))
            ev = rng.choice(HOOK_EVENTS)
            payload = rng.randbytes(rng.randrange(0, 24))
            eol = rng.choice([b"", b"\n", b"\r", b"\r\n", b"\n\r"])
            line = nonce + b"\t" + ev + b"\t" + payload + eol
            cases.append(f"{nonce.hex()}:{line.hex()}")
        elif pick < 0.75:
            nonce = good
            prefix = rng.choice([bad, good[:-1], b"", b"Stop"])
            line = prefix + b"\t" + rng.choice(HOOK_EVENTS) + b"\t{}" + rng.choice([b"", b"\n", b"\r\n"])
            cases.append(f"{nonce.hex()}:{line.hex()}")
        else:
            nonce = b"" if rng.random() < 0.1 else rng.randbytes(rng.randrange(1, 10))
            line = rng.randbytes(rng.randrange(0, 40))
            cases.append(f"{nonce.hex()}:{line.hex()}")
    return cases


def json_depth_cases(rng, count):
    cases = [b"", b"{}", b"[]", b"123", b'{"s":"[[[{{{]]}}}"}', b'{"s":"\\"[[[\\""}', b'{"a":[{}]}', b'"\\']
    alphabet = b'{}[]"\\abc123,: '
    while len(cases) < count:
        ln = rng.randrange(0, 80)
        cases.append(bytes(rng.choices(alphabet, k=ln)))
    return [c.hex() for c in cases]


def transcript_path_cases(rng, count):
    cases = [b"", b"/", b"/..", b"/tmp/a.jsonl", b"/tmp/../etc/passwd", b"/tmp/..hidden",
             b"/tmp/a..b", b"/tmp/a\x00b", b"relative/a.jsonl", b"//a//..//b"]
    parts = [b"", b"tmp", b"..", b".", b"..x", b"x..", b"a\x00b", b"session.jsonl", b"dir"]
    while len(cases) < count:
        prefix = b"/" if rng.random() < 0.75 else b""
        body = b"/".join(rng.choices(parts, k=rng.randrange(1, 7)))
        if rng.random() < 0.1:
            body += b"\x00"
        cases.append(prefix + body)
    return [c.hex() for c in cases]


def queue_cases(rng, count):
    # Keep sizes small in Zig oracle (allocates buffer of `size` bytes), plus exact cap-boundary traces.
    cases = ["-", "+10,-,-", "+1,+2,+3,-,+4,-,-,-"]
    # Trace hitting 64-prompt cap (66 pushes + pops).
    cases.append(",".join(["+8"] * 66 + ["-"] * 4 + ["+8"] * 5))
    while len(cases) < count:
        nops = rng.randrange(1, 80)
        ops = []
        for _ in range(nops):
            if rng.random() < 0.65:
                ops.append(f"+{rng.choice([1, 8, 64, 512, 4096])}")
            else:
                ops.append("-")
        cases.append(",".join(ops))
    return cases


def accounting_cases(rng):
    # All single records plus arbitrary interleavings. Include cases where
    # the first UUID survives a result and the replay claims another type.
    cases = [bytes([code]).hex() for code in range(256)]
    cases.extend(["0100", "0f1f0300", "01023130", "0f1f3000", "4120327f", "4f8e4120", "210212233d"])
    while len(cases) < 4096:
        cases.append(rng.randbytes(rng.randrange(2, 25)).hex())
    return cases


def stop_jsonl(bits):
    # Preserve each record's ordinal in its usage so the Zig oracle can
    # also check that replay and final metadata end at the same result.
    return "\r\n".join(
        json.dumps({"type": "result", "result": "wanted" if bit == "1" else "other",
                    "usage": {"input_tokens": i}})
        for i, bit in enumerate(bits, 1)
    )


def accounting_jsonl(trace):
    # The Zig executable sees ordinary JSONL, only Lean decodes the compact
    # trace. Zero, a missing key and saturation are separate transitions.
    records = []
    for code in bytes.fromhex(trace):
        uuid, kind, amount = code >> 6, (code >> 4) & 3, code & 15
        usage = {}
        if amount != 13:
            usage["input_tokens"] = (1 << 64) - (16 - amount) if amount >= 14 else amount
        if kind == 3:
            row = {"type": "result", "result": "", "usage": usage}
        else:
            msg = {"usage": usage}
            if kind < 2:
                msg["id"] = str(kind)
            row = {"type": "assistant", "message": msg}
        if uuid:
            row["uuid"] = str(uuid)
        records.append(json.dumps(row, separators=(",", ":")))
    return "\n".join(records)


def usage_cases(rng, count):
    u64_max = (1 << 64) - 1
    edges = [0, 1, 42, (1 << 32), (1 << 63) - 1, (1 << 63), u64_max - 1, u64_max]
    cases = []
    while len(cases) < count:
        a = [rng.choice(edges) if rng.random() < 0.5 else rng.randrange(1 << 64) for _ in range(4)]
        b = [rng.choice(edges) if rng.random() < 0.5 else rng.randrange(1 << 64) for _ in range(4)]
        cases.append(f"{','.join(map(str, a))}:{','.join(map(str, b))}")
    return cases


def dialog_classify_cases(rng, count):
    tokens = [
        b"trust", b"TRUST", b"TrUsT", b"folder", b"FOLDER",
        b"bypass", b"BYPASS", b"permissions", b"PeRmIsSiOnS", b"accept", b"ACCEPT",
        b"loading", b"LOADING", b"development", b"channels", b"CHANNELS",
        b"for shortcuts", b"FOR SHORTCUTS", b"forshortcuts", b"ForShortcuts",
        b"plain output ", b"0123456789abcdef", b"==================", b"\r\n",
    ]
    cases = [
        b"", b"plain output", b"Do you trust this folder?",
        b"Bypass Permissions mode: Yes, I accept",
        b"Loading development channels",
        b"trust folder ... bypass permissions accept",
        b"trust folder ... ? for shortcuts",
        b"BypassPermissionsacceptforshortcuts",
        b"x" * 17 + b"TrUsT" + b"y" * 19 + b"FoLdEr" + b"z" * 15,
    ]
    while len(cases) < count:
        out = bytearray()
        for _ in range(rng.randrange(1, 10)):
            if rng.random() < 0.7:
                out += rng.choice(tokens)
            else:
                out += rng.randbytes(rng.randrange(1, 24))
        cases.append(bytes(out))
    return [c.hex() for c in cases]


def stop_match_cases(rng, count):
    ws = [b"", b" ", b"\t", b"\r\n", b"  \t\n "]
    words = [b"", b"ok", b"done", b"hello world", b"line1\nline2", b"caf\xc3\xa9", b"mismatch"]
    cases = [
        f"{b'ok'.hex()}:-",
        f"{b'ok'.hex()}:{b'  \t\r\n'.hex()}",
        f"{b'  ok\r\n'.hex()}:{b'\tok '.hex()}",
        f"{b'old'.hex()}:{b'new'.hex()}",
    ]
    while len(cases) < count:
        w1 = rng.choice(words)
        w2 = w1 if rng.random() < 0.5 else rng.choice(words)
        lhs = rng.choice(ws) + w1 + rng.choice(ws)
        if rng.random() < 0.15:
            cases.append(f"{lhs.hex()}:-")
        else:
            rhs = rng.choice(ws) + w2 + rng.choice(ws)
            cases.append(f"{lhs.hex()}:{rhs.hex()}")
    return cases


def stream_type_match_cases(rng, count):
    cases = [
        "-",
        b"result".hex(),
        ",".join(b.hex() for b in [b"r", b"e", b"s", b"u", b"l", b"t"]),
        ",".join(b.hex() for b in [b"res", b"", b"ult"]),
        ",".join(b.hex() for b in [b"resul", b"t", b"s"]),
        ",".join(b.hex() for b in [b"resul"]),
        b"assistant".hex(),
    ]
    target = b"result"
    while len(cases) < count:
        if rng.random() < 0.45:
            # Random arbitrary partition of "result" (including empty chunks)
            cuts = sorted(rng.choices(range(len(target) + 1), k=rng.randrange(1, 6)))
            pts = [0, *cuts, len(target)]
            pieces = [target[a:b] for a, b in zip(pts, pts[1:])]
        else:
            n = rng.randrange(1, 5)
            pieces = [bytes(rng.choices(b"resultax01 ", k=rng.randrange(0, 5))) for _ in range(n)]
        cases.append(",".join(p.hex() for p in pieces) if pieces else "-")
    return cases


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
    suites = {
        "flag": flag_cases(rng, 4096),
        "env": env_cases(rng, 4096),
        "paste": paste_cases(rng, 2048),
        "dec": dec_cases(rng, 4096),
        "strip_csi": strip_csi_cases(rng, 4096),
        "dialog_classify": dialog_classify_cases(rng, 4096),
        "dialog_action": dialog_action_cases(rng, 2048),
        "dialog_confirm": dialog_confirm_cases(rng, 2048),
        "hook_nonce": hook_nonce_cases(rng, 4096),
        "json_depth": json_depth_cases(rng, 4096),
        "transcript_path": transcript_path_cases(rng, 4096),
        "queue": queue_cases(rng, 512),
        "usage": usage_cases(rng, 2048),
        "stop_match": stop_match_cases(rng, 4096),
        "stream_type_match": stream_type_match_cases(rng, 2048),
        "accounting": accounting_cases(rng),
        "stop_length": [bin(n)[3:] for n in range(2, 4096)],  # all 1–11 record traces
    }
    with tempfile.TemporaryDirectory() as prefix:
        subprocess.run(
            [*find_zig(), "build", "oracle", "-Doptimize=ReleaseSafe", "-p", prefix],
            cwd=ROOT,
            check=True,
        )
        zig = Path(prefix) / "bin/claude-p-oracle"

        def run_suite(item):
            mode, cases = item
            for start in range(0, len(cases), BATCH):
                batch = cases[start:start + BATCH]
                encode = {"accounting": accounting_jsonl, "stop_length": stop_jsonl}.get(mode)
                inputs = [encode(case) for case in batch] if encode else batch
                for case, got, want in zip(batch, lines(zig, mode, inputs), lines(LEAN, mode, batch)):
                    if got != want:
                        return mode, f"{mode} {case!r}: Zig={got} Lean={want}", len(cases)
            return mode, None, len(cases)

        total = 0
        with ThreadPoolExecutor(max_workers=min(len(suites), 8)) as pool:
            for mode, err, count in pool.map(run_suite, suites.items()):
                if err is not None:
                    sys.exit(err)
                total += count
                print(f"ok {mode}: {count} inputs agree")
    print(f"differential: Zig and Lean agree on {total} inputs across {len(suites)} suites")


if __name__ == "__main__":
    main()
