// Framing properties for `bin/claude-p-mcp.mjs`, checked against oracles that see the whole payload.
// Failures are shrunk and printed with a seed. Replay one trial (raise TRIALS for a longer campaign):
//   MCP_PROP_SEED=0x4d435046 MCP_PROP_TRIALS=1 node --test tests/prop/mcp_framing_prop.mjs
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { EventEmitter } from "node:events";
import test from "node:test";
import { fileURLToPath } from "node:url";

import { attachLineReader, createBoundedCollector } from "../../bin/claude-p-mcp.mjs";

const MCP_BIN = fileURLToPath(new URL("../../bin/claude-p-mcp.mjs", import.meta.url));
const BASE_SEED = Number(process.env.MCP_PROP_SEED ?? 0x4d435046) >>> 0;
const CHARS = ["a", "{", " ", "\r", "\u00e9", "\u6f22", "\u{1f642}"]; // 1 to 4 UTF-8 bytes

function mulberry32(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}
const int = (rng, min, max) => min + Math.floor(rng() * (max - min + 1));
const pick = (rng, list) => list[int(rng, 0, list.length - 1)];
const many = (rng, min, max, make) => Array.from({ length: int(rng, min, max) }, make);

// Text of exactly `bytes` UTF-8 bytes.
function textOfBytes(rng, bytes) {
  let out = "";
  while (Buffer.byteLength(out) < bytes) {
    const next = out + pick(rng, CHARS);
    out = Buffer.byteLength(next) <= bytes ? next : `${out}b`;
  }
  return out;
}

// Chunk sizes are reused in a cycle; [] delivers the payload whole.
const chunkSizes = (rng, max) => pick(rng, [[], [1], many(rng, 1, 5, () => int(rng, 1, max))]);
function splitBytes(payload, sizes) {
  const chunks = [];
  for (let at = 0, i = 0; at < payload.length; i += 1) {
    const size = sizes.length > 0 ? sizes[i % sizes.length] : payload.length;
    chunks.push(payload.subarray(at, at + size));
    at += size;
  }
  return chunks;
}

// Greedily drop runs of elements from each array field while the case still fails.
function minimize(best, failure, runs) {
  for (const key of Object.keys(best).filter((k) => Array.isArray(best[k]))) {
    for (let size = best[key].length; size >= 1; size = Math.floor(size / 2)) {
      for (let at = 0; at < best[key].length && runs > 0; runs -= 1) {
        const candidate = { ...best, [key]: best[key].filter((_, i) => i < at || i >= at + size) };
        if (failure(candidate)) best = candidate;
        else at += size;
      }
    }
  }
  return best;
}

function runProperty({ trials, corpus, generate, check }) {
  const failure = (c) => {
    try {
      check(c);
    } catch (err) {
      return err;
    }
    return null;
  };
  for (const c of corpus) assert.equal(failure(c)?.message, undefined, `persisted case ${JSON.stringify(c)}`);
  for (let t = 0; t < Number(process.env.MCP_PROP_TRIALS ?? trials); t += 1) {
    const seed = (BASE_SEED + t) >>> 0;
    const c = generate(mulberry32(seed));
    if (!failure(c)) continue;
    const min = minimize(c, failure, 100);
    assert.fail(`MCP_PROP_SEED=${seed} MCP_PROP_TRIALS=1\nminimized: ${JSON.stringify(min)}\n${failure(min).message}`);
  }
}

test("prop: attachLineReader matches a whole-payload split for any chunking", () => {
  runProperty({
    trials: 3000,
    corpus: [
      { limit: 8, lines: ["aaaaaaaa"], end: "\n", sizes: [] }, // exactly at the limit
      { limit: 8, lines: ["aaaaaaaaa", "b"], end: "", sizes: [1] }, // over the limit, then recovery
      { limit: 8, lines: ["a"], end: "", sizes: [] }, // last line without "\n"
      { limit: 8, lines: ["\u{1f642}\r", " "], end: "\n", sizes: [1] },
    ],
    generate: (rng) => {
      const limit = int(rng, 8, 48);
      const line = () => textOfBytes(rng, pick(rng, [0, limit - 1, limit, limit + 1, int(rng, 1, 3 * limit)]));
      return { limit, lines: many(rng, 1, 10, line), end: pick(rng, ["", "\n"]), sizes: chunkSizes(rng, 2 * limit) };
    },
    check: ({ limit, lines, end, sizes }) => {
      const stream = new EventEmitter();
      const got = [];
      attachLineReader(stream, limit, (line) => got.push(line));
      for (const chunk of splitBytes(Buffer.from(lines.join("\n") + end), sizes)) stream.emit("data", chunk);
      stream.emit("end");
      assert.deepEqual(got, lines.filter((l) => Buffer.byteLength(l) <= limit && l.trim()).map((l) => l.trim()));
    },
  });
});

test("prop: createBoundedCollector keeps exactly the first `cap` bytes in order", () => {
  runProperty({
    trials: 3000,
    corpus: [
      { cap: 2, parts: ["ab"] }, // an exact fit is not truncation
      { cap: 1, parts: ["ab"] },
      { cap: 3, parts: ["\u00e9", "\u00e9"] }, // the cap may cut a character
    ],
    generate: (rng) => {
      const parts = many(rng, 1, 8, () => textOfBytes(rng, int(rng, 1, 24)));
      const total = Buffer.byteLength(parts.join(""));
      return { cap: pick(rng, [total, total + 1, int(rng, 1, total)]), parts };
    },
    check: ({ cap, parts }) => {
      const collector = createBoundedCollector(cap);
      for (const part of parts) collector.push(Buffer.from(part));
      const all = Buffer.from(parts.join(""));
      assert.equal(collector.toString(), all.subarray(0, cap).toString("utf8"));
      assert.equal(collector.truncated, all.length > cap);
    },
  });
});

// A real pipe may merge writes. This preload gives the unmodified server exactly the listed chunks.
const PRELOAD = `import fs from "node:fs"; import { Readable } from "node:stream";
const chunks = JSON.parse(fs.readFileSync(0, "utf8")).map((c) => Buffer.from(c, "base64"));
Object.defineProperty(process, "stdin", { value: Readable.from(chunks, { objectMode: false }) });`;

// Each frame is [kind, wire, id, text]; `encode` returns its bytes and the reply it must get.
function encode([kind, wire, id, text]) {
  const [message, reply] = {
    ping: [{ jsonrpc: "2.0", id, method: "ping" }, [id, {}, null]],
    unknown: [{ jsonrpc: "2.0", id, method: `x/${text}` }, [id, null, `Method not found: x/${text}`]],
    version: [{ jsonrpc: "1.0", id, method: "ping", text }, [id, null, -32600]],
    notification: [{ jsonrpc: "2.0", method: "notifications/x", params: { text } }, null],
  }[kind];
  if (wire === "\n" || wire === "\r\n") return { bytes: Buffer.from(JSON.stringify(message) + wire), reply };
  const body = JSON.stringify(message, null, 2); // a Content-Length body may contain raw newlines
  return { bytes: Buffer.from(`${wire}: ${Buffer.byteLength(body)}\r\n\r\n${body}`), reply, counted: true };
}

function decodeReplies(out) {
  const replies = [];
  const counted = [];
  for (let at = 0; at < out.length; ) {
    const header = /^Content-Length: (\d+)\r\n\r\n/.exec(out.toString("latin1", at, at + 64));
    const start = at + (header?.[0].length ?? 0);
    const end = header ? start + Number(header[1]) : out.indexOf(10, at) + 1;
    const { id, result, error } = JSON.parse(out.toString("utf8", start, end));
    replies.push([id, result ?? null, error?.code === -32601 ? error.message : (error?.code ?? null)]);
    counted.push(Boolean(header));
    at = end;
  }
  return { replies, counted };
}

test("prop: live server answers any mix of NDJSON and Content-Length frames at any chunk boundary", () => {
  const typed = "Content-Type: application/json\r\nContent-Length";
  const wires = ["\n", "\r\n", "Content-Length", "content-length", typed];
  runProperty({
    trials: 40,
    corpus: [
      { frames: [["unknown", "Content-Length", 1, "\u00e9\u6f22\u{1f642}"]], sizes: [1] },
      { frames: [["ping", "\r\n", 0, ""], ["ping", "content-length", "\u00e9", ""]], sizes: [] },
    ],
    generate: (rng) => ({
      frames: many(rng, 1, 16, () => pick(rng, ["ping", "unknown", "version", "notification"])).map((kind, i) => {
        const text = textOfBytes(rng, int(rng, 0, 20));
        return [kind, pick(rng, wires), pick(rng, [i, `\u00e9-${i}`]), text];
      }),
      sizes: chunkSizes(rng, 90),
    }),
    check: ({ frames, sizes }) => {
      const sent = frames.map(encode);
      const chunks = splitBytes(Buffer.concat(sent.map((f) => f.bytes)), sizes).map((b) => b.toString("base64"));
      const args = ["--import", `data:text/javascript,${encodeURIComponent(PRELOAD)}`, MCP_BIN];
      const child = spawnSync(process.execPath, args, { input: JSON.stringify(chunks), timeout: 20_000 });
      assert.equal(child.status, 0, String(child.error ?? child.stderr));
      const got = decodeReplies(child.stdout);
      const sorted = (list) => list.map((r) => JSON.stringify(r)).sort(); // reply order is not specified
      assert.deepEqual(sorted(got.replies), sorted(sent.map((f) => f.reply).filter(Boolean)));
      // Replies switch to Content-Length at most once, and only if a request used it.
      assert.deepEqual(got.counted, [...got.counted].sort());
      if (!sent.some((f) => f.counted)) assert.ok(!got.counted.includes(true));
    },
  });
});

test("oversized daemon lines report their type once under split and unsplit framing", () => {
  const line = '{"type":"result","result":"' + "x".repeat(5 * 1024 * 1024) + '"}\n';
  const bytes = Buffer.from(line + '{"type":"event"}\n');
  for (const chunks of [[bytes], [bytes.subarray(0, 7), bytes.subarray(7, 4700000), bytes.subarray(4700000)]]) {
    const stream = new EventEmitter();
    const got = [];
    attachLineReader(stream, 4 * 1024 * 1024, (s) => got.push(s), (prefix) => got.push(prefix.slice(0, 16)));
    for (const chunk of chunks) stream.emit("data", chunk);
    stream.emit("end");
    assert.deepEqual(got, [line.slice(0, 16), '{"type":"event"}']);
  }
});
