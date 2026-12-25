// Property-based & adversarial fuzz suite for `bin/claude-p-mcp.mjs`.
//
// Verifies:
//   1. Exact flag-rejection parity between `bin/claude-p-mcp.mjs` and Zig `src/args/flags.zig`
//   2. `sanitizeExtraArgs` permission-bypass stripping, NUL rejection, reserved flags & `--` blocking
//   3. `redactSecrets` zero-leak guarantee across synthetic API tokens and secret env vars
//   4. `attachLineReader`, `createBoundedCollector`, and `parseLastJsonObject` boundedness & resilience
//   5. Live stdio JSON-RPC 2.0 fuzzing over split-chunk NDJSON and Content-Length / Content-Type framing
import "./mcp_framing_prop.mjs";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { EventEmitter } from "node:events";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import {
  DANGEROUS_BARE_FLAGS,
  REJECTED_CLAUDE_P_FLAGS,
  RESERVED_WRAPPER_FLAGS,
  attachLineReader,
  createBoundedCollector,
  isRejectedFlag,
  parseLastJsonObject,
  redactSecrets,
  sanitizeExtraArgs,
  validatePromptText,
  validateSessionName,
  validateTimeoutSec,
  validateTokenString,
} from "../../bin/claude-p-mcp.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, "../..");
const MCP_BIN = path.join(ROOT, "bin/claude-p-mcp.mjs");

function mulberry32(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function pick(rng, arr) {
  return arr[Math.floor(rng() * arr.length)];
}

function randString(rng, alphabet, minLen, maxLen) {
  const n = minLen + Math.floor(rng() * (maxLen - minLen + 1));
  let out = "";
  for (let i = 0; i < n; i += 1) {
    out += alphabet[Math.floor(rng() * alphabet.length)];
  }
  return out;
}

test("MCP rejected flags match src/args/flags.zig rejected_flags exactly", () => {
  const flagsZig = fs.readFileSync(path.join(ROOT, "src/args/flags.zig"), "utf8");
  const m = flagsZig.match(/pub const rejected_flags = \[_\]\[\]const u8\{([\s\S]*?)\};/);
  assert.ok(m, "could not locate rejected_flags in src/args/flags.zig");
  const zigFlags = new Set([...m[1].matchAll(/"([^"]+)"/g)].map((x) => x[1]));
  assert.deepEqual(REJECTED_CLAUDE_P_FLAGS, zigFlags);
});

test("prop: isRejectedFlag and sanitizeExtraArgs across 3,000 adversarial inputs", () => {
  const rng = mulberry32(0x4d435001);
  const alpha = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_";
  const allRejected = [...REJECTED_CLAUDE_P_FLAGS];
  const allReserved = [...RESERVED_WRAPPER_FLAGS];
  const allDangerous = [...DANGEROUS_BARE_FLAGS];

  // Bundled short -p flags and bare/inline rejected flags.
  for (let i = 0; i < 1500; i += 1) {
    const bundle = randString(rng, alpha, 2, 10);
    const hasP = !bundle.startsWith("-") && bundle.includes("p");
    assert.equal(isRejectedFlag(`-${bundle}`), hasP);
    assert.equal(isRejectedFlag(`-${bundle}=val`), hasP);
    const rf = pick(rng, allRejected);
    assert.equal(isRejectedFlag(rf), true);
    assert.equal(isRejectedFlag(`${rf}=${randString(rng, alpha, 0, 12)}`), true);
  }

  // sanitizeExtraArgs security invariants across 1,500 randomized arg lists.
  const safeFlags = ["--verbose", "--model", "sonnet", "--allowedTools", "Read", "--add-dir", "/tmp"];
  for (let i = 0; i < 1500; i += 1) {
    const optIn = rng() < 0.35;
    const mode = i % 5;
    if (mode === 0) {
      // Rejected flag anywhere -> must throw.
      const bad = rng() < 0.5 ? pick(rng, allRejected) : `-${randString(rng, "abcd", 1, 3)}p`;
      assert.throws(() => sanitizeExtraArgs(["--verbose", bad], { dangerouslySkipPermissions: optIn }));
    } else if (mode === 1) {
      // Reserved wrapper flag or `--` or NUL -> must throw.
      const bad = pick(rng, [...allReserved, "--", "abc\0def"]);
      assert.throws(() => sanitizeExtraArgs([bad], { dangerouslySkipPermissions: optIn }));
    } else if (mode === 2) {
      // Dangerous flags must be stripped unless opted in (and dev-channels is ALWAYS stripped).
      const args = [
        "--verbose",
        pick(rng, allDangerous),
        "--permission-mode",
        "bypassPermissions",
        "--permission-mode=bypassPermissions",
      ];
      const { args: clean, strippedFlags } = sanitizeExtraArgs(args, { dangerouslySkipPermissions: optIn });
      assert.ok(!clean.includes("--dangerously-load-development-channels"));
      if (!optIn) {
        assert.ok(!clean.includes("--dangerously-skip-permissions"));
        assert.ok(!clean.includes("--allow-dangerously-skip-permissions"));
        assert.ok(!clean.includes("bypassPermissions"));
        assert.ok(!clean.includes("--permission-mode=bypassPermissions"));
        assert.ok(strippedFlags.length >= 3);
      }
    } else {
      // Safe args survive verbatim.
      const n = Math.floor(rng() * 8);
      const args = Array.from({ length: n }, () => pick(rng, safeFlags));
      const { args: clean, strippedFlags } = sanitizeExtraArgs(args, { dangerouslySkipPermissions: optIn });
      assert.deepEqual(clean, args);
      assert.equal(strippedFlags.length, 0);
    }
  }
});

test("sanitizeExtraArgs accepts prompt values that start with '-' without loosening other checks", () => {
  for (const flag of ["--system-prompt", "--append-system-prompt"]) {
    for (const value of ["- prefer short replies", "-p", "--print"]) {
      assert.deepEqual(sanitizeExtraArgs([flag, value, "--verbose"]).args, [flag, value, "--verbose"]);
      // Only the token right after the flag is a value.
      assert.throws(() => sanitizeExtraArgs([flag, value, "-p"]), /rejected by claude-p/);
      assert.throws(() => sanitizeExtraArgs([flag, flag, "-p"]), /rejected by claude-p/);
      assert.throws(() => sanitizeExtraArgs([`${flag}=x`, "-p"]), /rejected by claude-p/);
    }
    // Reserved flags, `--`, and permission-bypass flags are still caught in value position, because an
    // earlier value flag can swallow `flag` itself (`--model --system-prompt --extra-hook=...`).
    assert.throws(() => sanitizeExtraArgs(["--model", flag, "--extra-hook=Stop=x"]), /wrapper-managed/);
    assert.throws(() => sanitizeExtraArgs([flag, "--"]), /end-of-options/);
    assert.deepEqual(sanitizeExtraArgs(["--model", flag, "--dangerously-skip-permissions"]).strippedFlags, [
      "--dangerously-skip-permissions",
    ]);
  }
  // `claude --resume` takes an optional value, so a following flag is still a flag.
  assert.throws(() => sanitizeExtraArgs(["--resume", "-p"]), /rejected by claude-p/);
});

test("prop: redactSecrets removes synthetic API keys, GitHub tokens, Bearer tokens, and secret env vars (1,000 trials)", () => {
  const rng = mulberry32(0x4d435002);
  const chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-";
  const envKey = "CLAUDE_P_FUZZ_SECRET_TOKEN";
  const envVal = "super_secret_fuzz_value_9876543210";
  process.env[envKey] = envVal;
  try {
    for (let i = 0; i < 1000; i += 1) {
      const secrets = [
        `sk-ant-${randString(rng, chars, 12, 32)}`,
        `sk-${randString(rng, chars, 20, 36)}`,
        `ghp_${randString(rng, "abcdefghijklmnopqrstuvwxyz0123456789", 16, 36)}`,
        `github_pat_${randString(rng, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_", 16, 36)}`,
        `Bearer ${randString(rng, chars, 20, 40)}`,
        `sk-ant-trailing-dash-${randString(rng, chars, 8, 12)}-`,
        `Bearer trailing.dot.${randString(rng, chars, 12, 16)}.`,
        envVal,
      ];
      const chosen = pick(rng, secrets);
      const line = `prefix ${chosen} suffix`;
      const redacted = redactSecrets(line);
      assert.ok(!redacted.includes(chosen), `leaked secret in: ${redacted}`);
      assert.ok(redacted.includes("[REDACTED]"));
    }
  } finally {
    delete process.env[envKey];
  }
});

test("prop: attachLineReader, createBoundedCollector, parseLastJsonObject & validators across 1,000 trials", () => {
  const rng = mulberry32(0x4d435003);

  // attachLineReader: arbitrary chunk splits must produce identical lines to whole-stream split,
  // and lines > maxLineBytes are dropped cleanly without corrupting subsequent lines.
  for (let t = 0; t < 400; t += 1) {
    const maxBytes = 64;
    const srcLines = [];
    const expected = [];
    const count = 1 + Math.floor(rng() * 12);
    for (let i = 0; i < count; i += 1) {
      const oversized = rng() < 0.25;
      const len = oversized ? maxBytes + 1 + Math.floor(rng() * 80) : 1 + Math.floor(rng() * (maxBytes - 2));
      const ln = "x".repeat(len);
      srcLines.push(ln);
      if (Buffer.byteLength(ln, "utf8") <= maxBytes) expected.push(ln);
    }
    const payload = Buffer.from(`${srcLines.join("\n")}\n`, "utf8");
    const emitter = new EventEmitter();
    const got = [];
    attachLineReader(emitter, maxBytes, (ln) => got.push(ln));
    let pos = 0;
    while (pos < payload.length) {
      const step = 1 + Math.floor(rng() * 19);
      emitter.emit("data", payload.subarray(pos, Math.min(payload.length, pos + step)));
      pos += step;
    }
    emitter.emit("end");
    assert.deepEqual(got, expected);
  }

  // createBoundedCollector never exceeds maxBytes and reports truncation accurately.
  for (let t = 0; t < 300; t += 1) {
    const cap = 16 + Math.floor(rng() * 128);
    const col = createBoundedCollector(cap);
    let total = 0;
    for (let k = 0; k < 10; k += 1) {
      const n = Math.floor(rng() * 48);
      col.push(Buffer.alloc(n, 0x61));
      total += n;
    }
    assert.equal(col.bytes, Math.min(cap, total));
    assert.equal(col.truncated, total > cap);
    assert.equal(Buffer.byteLength(col.toString(), "utf8"), col.bytes);
  }

  // parseLastJsonObject never throws on arbitrary garbage and extracts final JSON object.
  for (let t = 0; t < 300; t += 1) {
    const noise = randString(rng, "{}[]\":, \n\r\t0123abc", 0, 80);
    const res = parseLastJsonObject(noise);
    assert.ok(res === null || (typeof res === "object" && !Array.isArray(res)));
    const wrapped = `${noise}\n{"type":"result","ok":true}\n`;
    const parsed = parseLastJsonObject(wrapped);
    assert.equal(parsed?.type, "result");
  }

  // Validators reject NUL, leading dashes, bad session names, and non-finite timeouts.
  assert.throws(() => validateSessionName("../bad"));
  assert.throws(() => validateSessionName("-dash"));
  assert.throws(() => validateTokenString("--injected", "model"));
  assert.throws(() => validateTokenString("a\0b", "model"));
  assert.throws(() => validateTimeoutSec(Number.NaN, 10));
  assert.throws(() => validateTimeoutSec(-1, 10, { min: 0 }));
  assert.throws(() => validatePromptText("bad\0prompt", "prompt"));
});

test("fuzz: live claude-p-mcp stdio handles split-chunk NDJSON, Content-Length, Content-Type, and malformed frames", async () => {
  const rng = mulberry32(0x4d435004);
  const child = spawn(process.execPath, [MCP_BIN], {
    stdio: ["pipe", "pipe", "pipe"],
  });

  const responses = [];
  let outBuf = Buffer.alloc(0);

  function parseStdout() {
    while (outBuf.length > 0) {
      let start = 0;
      while (start < outBuf.length && (outBuf[start] === 0x0a || outBuf[start] === 0x0d)) start += 1;
      if (start > 0) outBuf = outBuf.subarray(start);
      if (outBuf.length === 0) return;
      const prefix = outBuf.subarray(0, Math.min(32, outBuf.length)).toString("ascii");
      if (/^Content-Length:/i.test(prefix)) {
        const sep = outBuf.indexOf("\r\n\r\n");
        if (sep === -1) return;
        const m = /Content-Length:\s*(\d+)/i.exec(outBuf.subarray(0, sep).toString("ascii"));
        const len = Number.parseInt(m[1], 10);
        if (outBuf.length < sep + 4 + len) return;
        responses.push(JSON.parse(outBuf.subarray(sep + 4, sep + 4 + len).toString("utf8")));
        outBuf = outBuf.subarray(sep + 4 + len);
      } else {
        const nl = outBuf.indexOf(0x0a);
        if (nl === -1) return;
        const line = outBuf.subarray(0, nl).toString("utf8").trim();
        outBuf = outBuf.subarray(nl + 1);
        if (line.length > 0) responses.push(JSON.parse(line));
      }
    }
  }

  child.stdout.on("data", (chunk) => {
    outBuf = Buffer.concat([outBuf, chunk]);
    parseStdout();
  });

  function writeSplit(buf) {
    let pos = 0;
    while (pos < buf.length) {
      const step = 1 + Math.floor(rng() * 11);
      child.stdin.write(buf.subarray(pos, Math.min(buf.length, pos + step)));
      pos += step;
    }
  }

  // Phase 1: NDJSON valid + malformed + unknown methods/tools/resources + notifications (must produce no reply).
  const ndjsonPayloads = [
    JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-03-26" } }),
    JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }), // notification: 0 responses
    "{not valid json",
    "[]",
    JSON.stringify({ jsonrpc: "1.0", id: 2, method: "ping" }),
    JSON.stringify({ jsonrpc: "2.0", id: 3, method: "unknown/method" }),
    JSON.stringify({ jsonrpc: "2.0", id: 4, method: "tools/call", params: { name: "nonexistent" } }),
    JSON.stringify({ jsonrpc: "2.0", id: 5, method: "tools/call", params: { name: "claude_p_help", arguments: { topic: "bogus" } } }),
    JSON.stringify({ jsonrpc: "2.0", id: 6, method: "resources/read", params: { uri: "claude-p://missing" } }),
    JSON.stringify({ jsonrpc: "2.0", id: 7, method: "prompts/get", params: { name: "unknown_prompt" } }),
    JSON.stringify({ jsonrpc: "2.0", id: 8, method: "tools/call", params: { name: "claude_p_run", arguments: { prompt: "x", extraArgs: ["--", "-p"] } } }),
  ];
  writeSplit(Buffer.from(`${ndjsonPayloads.join("\n")}\n`, "utf8"));

  // Phase 2: Switch to Content-Length framing with Content-Type header first + split chunks + bad header recovery.
  const body9 = JSON.stringify({ jsonrpc: "2.0", id: 9, method: "ping" });
  const frame9 = `Content-Type: application/vscode-jsonrpc; charset=utf-8\r\nContent-Length: ${Buffer.byteLength(body9)}\r\n\r\n${body9}`;
  const badHeader = "Content-Length: not-a-number\r\n\r\n";
  const body10 = JSON.stringify({ jsonrpc: "2.0", id: 10, method: "tools/call", params: { name: "claude_p_help", arguments: { topic: "cli" } } });
  const frame10 = `Content-Length: ${Buffer.byteLength(body10)}\r\n\r\n${body10}`;
  writeSplit(Buffer.from(frame9 + badHeader + frame10, "utf8"));

  child.stdin.end();

  const exitCode = await new Promise((resolve, reject) => {
    child.on("error", reject);
    child.on("close", resolve);
  });
  assert.equal(exitCode, 0);

  const byId = new Map(responses.filter((r) => r.id !== null && r.id !== undefined).map((r) => [r.id, r]));
  assert.equal(byId.get(1)?.result?.serverInfo?.name, "claude-p-mcp");
  assert.equal(byId.get(2)?.error?.code, -32600);
  assert.equal(byId.get(3)?.error?.code, -32601);
  assert.equal(byId.get(4)?.error?.code, -32602);
  assert.equal(byId.get(5)?.result?.isError, true);
  assert.equal(byId.get(6)?.error?.code, -32002);
  assert.equal(byId.get(7)?.error?.code, -32602);
  assert.equal(byId.get(8)?.result?.isError, true);
  assert.deepEqual(byId.get(9)?.result, {});
  assert.equal(byId.get(10)?.result?.isError, false);
  // Confirm parse error responses were emitted for malformed JSON and bad Content-Length.
  const parseErrors = responses.filter((r) => r.error?.code === -32700);
  assert.ok(parseErrors.length >= 2, `expected >= 2 parse errors, got ${parseErrors.length}`);
});
