import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "..");
const MCP_BIN = path.join(REPO_ROOT, "bin", "claude-p-mcp.mjs");

function createMockClaudeP(dir) {
  const scriptPath = path.join(dir, "mock-claude-p.mjs");
  const source = `#!/usr/bin/env node
import fs from "node:fs";
import readline from "node:readline";

const args = process.argv.slice(2);

if (args[0] === "daemon") {
  if (process.env.MOCK_DAEMON_FAIL_INIT === "1") {
    process.stdout.write(JSON.stringify({ type: "result", subtype: "error", error: "claude_not_found", is_error: true }) + "\\n");
    process.exit(2);
  }
  process.stdout.write(JSON.stringify({ type: "system", subtype: "init", session_id: "sess-daemon-1" }) + "\\n");
  const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
  let turn = 0;
  let busyTimer = null;
  rl.on("line", (line) => {
    const trimmed = line.trim();
    if (!trimmed) return;
    let frame;
    try {
      frame = JSON.parse(trimmed);
    } catch {
      process.stdout.write(JSON.stringify({ type: "error", error: "invalid_json" }) + "\\n");
      return;
    }
    if (frame.type === "ping") {
      process.stdout.write(JSON.stringify({ type: "pong", ts: Date.now() }) + "\\n");
      return;
    }
    if (frame.type === "interrupt") {
      if (busyTimer) {
        clearTimeout(busyTimer);
        busyTimer = null;
        process.stdout.write(JSON.stringify({
          type: "result",
          subtype: "interrupted",
          error: "interrupted",
          session_id: "sess-daemon-1",
          is_error: false,
          result: "",
          num_turns: turn,
        }) + "\\n");
      }
      return;
    }
    if (frame.type === "user") {
      turn += 1;
      const content = frame.message?.content ?? frame.content ?? "";
      if (content === "__HANG__") {
        process.stdout.write(JSON.stringify({ type: "assistant", message: { content: "working..." } }) + "\\n");
        busyTimer = setTimeout(() => {
          busyTimer = null;
          process.stdout.write(JSON.stringify({
            type: "result",
            subtype: "success",
            session_id: "sess-daemon-1",
            is_error: false,
            result: "late",
            num_turns: turn,
          }) + "\\n");
        }, 5000);
        return;
      }
      process.stdout.write(JSON.stringify({ type: "assistant", turn, content }) + "\\n");
      process.stdout.write(JSON.stringify({
        type: "result",
        subtype: "success",
        session_id: "sess-daemon-1",
        is_error: false,
        result: "daemon-reply:" + content,
        num_turns: turn,
        duration_ms: 12,
      }) + "\\n");
    }
  });
  rl.on("close", () => {
    if (busyTimer) clearTimeout(busyTimer);
    process.exit(0);
  });
} else {
  let stdinData = "";
  // Not readFileSync(0): process.stdin makes the pipe non-blocking, so it can fail with EAGAIN.
  if (!process.stdin.isTTY) {
    process.stdin.setEncoding("utf8");
    for await (const chunk of process.stdin) stdinData += chunk;
  }
  const ddIdx = args.indexOf("--");
  const prompt = ddIdx >= 0 ? args[ddIdx + 1] : "";
  if (prompt === "__FAIL_STDERR__") {
    process.stderr.write("fatal leak sk-ant-secretvalue1234567890 and " + (process.env.MOCK_SECRET_TOKEN ?? "") + "\\n");
    process.stdout.write(JSON.stringify({
      type: "result",
      subtype: "error_during_execution",
      is_error: true,
      error: "boom",
      session_id: "sess-err",
      result: "",
    }) + "\\n");
    process.exit(1);
  }
  if (prompt === "__TIMEOUT_124__") {
    process.stderr.write("claude-p: StopTimeout: timed out waiting for claude to finish the turn\\n");
    process.exit(124);
  }
  if (prompt === "__SLEEP__") {
    setTimeout(() => process.exit(0), 5000);
  } else {
    process.stdout.write(JSON.stringify({
      type: "result",
      subtype: "success",
      is_error: false,
      session_id: "sess-oneshot-1",
      result: JSON.stringify({ args, prompt, stdin: stdinData }),
      num_turns: 1,
      duration_ms: 5,
      total_cost_usd: 0.001,
      usage: { input_tokens: 10, output_tokens: 5 },
    }) + "\\n");
  }
}
`;
  fs.writeFileSync(scriptPath, source, { mode: 0o755 });
  return scriptPath;
}

class McpClient {
  constructor(proc, { framing = "ndjson" } = {}) {
    this.proc = proc;
    this.framing = framing;
    this.buf = Buffer.alloc(0);
    this.pending = new Map();
    this.nextId = 1;
    this.stderr = "";

    proc.stderr.on("data", (chunk) => {
      this.stderr += chunk.toString("utf8");
    });

    proc.stdout.on("data", (chunk) => {
      this.buf = Buffer.concat([this.buf, Buffer.from(chunk)]);
      this.drain();
    });

    proc.on("close", (code, signal) => {
      for (const [, waiter] of this.pending) {
        waiter.reject(new Error(`MCP server exited (code=${code}, signal=${signal}): ${this.stderr}`));
      }
      this.pending.clear();
    });
  }

  drain() {
    while (this.buf.length > 0) {
      if (this.framing === "content-length") {
        const sep = this.buf.indexOf("\r\n\r\n");
        if (sep === -1) return;
        const header = this.buf.subarray(0, sep).toString("ascii");
        const m = /Content-Length:\s*(\d+)/i.exec(header);
        assert.ok(m, `Missing Content-Length header in: ${header}`);
        const len = Number.parseInt(m[1], 10);
        const end = sep + 4 + len;
        if (this.buf.length < end) return;
        const body = this.buf.subarray(sep + 4, end).toString("utf8");
        this.buf = this.buf.subarray(end);
        this.onMessage(JSON.parse(body));
      } else {
        const nl = this.buf.indexOf(0x0a);
        if (nl === -1) return;
        const line = this.buf.subarray(0, nl).toString("utf8").trim();
        this.buf = this.buf.subarray(nl + 1);
        if (line) this.onMessage(JSON.parse(line));
      }
    }
  }

  onMessage(msg) {
    const waiter = this.pending.get(msg.id);
    if (waiter) {
      this.pending.delete(msg.id);
      waiter.resolve(msg);
    }
  }

  sendRaw(obj) {
    const json = JSON.stringify(obj);
    if (this.framing === "content-length") {
      const bytes = Buffer.byteLength(json, "utf8");
      this.proc.stdin.write(`Content-Length: ${bytes}\r\n\r\n${json}`);
    } else {
      this.proc.stdin.write(`${json}\n`);
    }
  }

  request(method, params) {
    const id = this.nextId++;
    const payload = { jsonrpc: "2.0", id, method };
    if (params !== undefined) payload.params = params;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.sendRaw(payload);
    });
  }

  notify(method, params) {
    const payload = { jsonrpc: "2.0", method };
    if (params !== undefined) payload.params = params;
    this.sendRaw(payload);
  }

  async close() {
    return new Promise((resolve) => {
      if (this.proc.exitCode !== null) {
        resolve(this.proc.exitCode);
        return;
      }
      this.proc.once("close", (code) => resolve(code));
      this.proc.stdin.end();
    });
  }
}

function spawnMcp({ env = {}, framing = "ndjson" } = {}) {
  const proc = spawn(process.execPath, [MCP_BIN], {
    cwd: REPO_ROOT,
    env: { ...process.env, ...env },
    stdio: ["pipe", "pipe", "pipe"],
  });
  return new McpClient(proc, { framing });
}

test("skill files are synced with valid frontmatter and MCP bin is executable", () => {
  const rootSkill = fs.readFileSync(path.join(REPO_ROOT, "SKILL.md"), "utf8");
  const pkgSkill = fs.readFileSync(path.join(REPO_ROOT, "skills", "claude-p", "SKILL.md"), "utf8");
  const docsSkill = fs.readFileSync(path.join(REPO_ROOT, "docs", "public", "SKILL.md"), "utf8");

  assert.equal(pkgSkill, rootSkill, "skills/claude-p/SKILL.md must match SKILL.md");
  assert.equal(docsSkill, rootSkill, "docs/public/SKILL.md must match SKILL.md");
  assert.match(rootSkill, /^---\nname: claude-p\ndescription: .+\n---\n/);

  const stat = fs.statSync(MCP_BIN);
  assert.ok((stat.mode & 0o111) !== 0, "bin/claude-p-mcp.mjs must have executable bit set");
});

test("MCP initialize, ping, tools/list, resources/read, prompts/get, and help work over NDJSON", async () => {
  const client = spawnMcp();
  try {
    const init = await client.request("initialize", {
      protocolVersion: "2025-03-26",
      capabilities: {},
      clientInfo: { name: "test", version: "1.0.0" },
    });
    assert.equal(init.result.protocolVersion, "2025-03-26");
    assert.equal(init.result.serverInfo.name, "claude-p-mcp");

    client.notify("notifications/initialized");
    const ping = await client.request("ping");
    assert.deepEqual(ping.result, {});

    const tools = await client.request("tools/list");
    const toolNames = tools.result.tools.map((t) => t.name).sort();
    assert.deepEqual(toolNames, [
      "claude_p_daemon_interrupt",
      "claude_p_daemon_list",
      "claude_p_daemon_send",
      "claude_p_daemon_start",
      "claude_p_daemon_stop",
      "claude_p_help",
      "claude_p_run",
    ]);

    const resList = await client.request("resources/list");
    assert.deepEqual(
      resList.result.resources.map((r) => r.uri).sort(),
      ["claude-p://skill", "claude-p://spec"],
    );

    const skillRes = await client.request("resources/read", { uri: "claude-p://skill" });
    assert.match(skillRes.result.contents[0].text, /# claude-p/);

    const specRes = await client.request("resources/read", { uri: "claude-p://spec" });
    assert.ok(specRes.result.contents[0].text.length > 100);

    const missingRes = await client.request("resources/read", { uri: "claude-p://missing" });
    assert.equal(missingRes.error.code, -32002);

    const prompts = await client.request("prompts/list");
    assert.equal(prompts.result.prompts.length, 2);

    const promptGet = await client.request("prompts/get", {
      name: "claude_p_one_shot_review",
      arguments: { focus: "bin/claude-p-mcp.mjs" },
    });
    assert.match(promptGet.result.messages[0].content.text, /bin\/claude-p-mcp\.mjs/);

    const help = await client.request("tools/call", {
      name: "claude_p_help",
      arguments: { topic: "daemon" },
    });
    assert.equal(help.result.isError, false);
    assert.match(help.result.content[0].text, /Daemon NDJSON Protocol/);

    const badMethod = await client.request("nonexistent/method");
    assert.equal(badMethod.error.code, -32601);
  } finally {
    const code = await client.close();
    assert.equal(code, 0);
  }
});

test("MCP server supports Content-Length framing", async () => {
  const client = spawnMcp({ framing: "content-length" });
  try {
    const init = await client.request("initialize", {
      protocolVersion: "2024-11-05",
      capabilities: {},
      clientInfo: { name: "lsp-framed", version: "1.0.0" },
    });
    assert.equal(init.result.protocolVersion, "2024-11-05");
    assert.equal(init.result.serverInfo.name, "claude-p-mcp");
  } finally {
    const code = await client.close();
    assert.equal(code, 0);
  }
});

test("claude_p_run executes mock binary, pipes stdin, sanitizes flags, and redacts secrets", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-p-mcp-test-"));
  const mockBin = createMockClaudeP(tmpDir);
  const client = spawnMcp({
    env: {
      CLAUDE_P_BIN: mockBin,
      MOCK_SECRET_TOKEN: "supersecret_env_token_99999",
    },
  });

  try {
    await client.request("initialize", { protocolVersion: "2025-03-26", capabilities: {} });

    // Happy path with stdin + stripped dangerous extraArgs
    const runRes = await client.request("tools/call", {
      name: "claude_p_run",
      arguments: {
        prompt: "summarize",
        stdin: "diff payload",
        cwd: tmpDir,
        model: "sonnet",
        extraArgs: ["--dangerously-skip-permissions", "--permission-mode", "bypassPermissions", "--verbose"],
      },
    });
    assert.equal(runRes.result.isError, false);
    const sc = runRes.result.structuredContent;
    assert.equal(sc.ok, true);
    assert.equal(sc.sessionId, "sess-oneshot-1");
    assert.deepEqual(sc.strippedFlags, ["--dangerously-skip-permissions", "--permission-mode bypassPermissions"]);
    const echoed = JSON.parse(sc.result);
    assert.equal(echoed.prompt, "summarize");
    assert.equal(echoed.stdin, "diff payload");
    assert.ok(echoed.args.includes("--output-format"));
    assert.ok(echoed.args.includes("json"));
    assert.ok(echoed.args.includes("--model"));
    assert.ok(echoed.args.includes("sonnet"));
    assert.ok(echoed.args.includes("--verbose"));
    assert.ok(!echoed.args.includes("--dangerously-skip-permissions"));

    // Rejected flag is blocked before spawn
    const badFlag = await client.request("tools/call", {
      name: "claude_p_run",
      arguments: { prompt: "hi", extraArgs: ["--settings", "{}"] },
    });
    assert.equal(badFlag.result.isError, true);
    assert.match(badFlag.result.structuredContent.error, /rejected by claude-p/);

    // Non-zero exit + secret redaction in stderr
    const errRes = await client.request("tools/call", {
      name: "claude_p_run",
      arguments: { prompt: "__FAIL_STDERR__" },
    });
    assert.equal(errRes.result.isError, true);
    assert.equal(errRes.result.structuredContent.exitCode, 1);
    assert.ok(!errRes.result.structuredContent.stderr.includes("sk-ant-secretvalue1234567890"));
    assert.ok(!errRes.result.structuredContent.stderr.includes("supersecret_env_token_99999"));
    assert.match(errRes.result.structuredContent.stderr, /\[REDACTED\]/);
  } finally {
    const code = await client.close();
    assert.equal(code, 0);
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("claude_p_run sends prompts too large for one argv string over stdin", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-p-mcp-large-"));
  const client = spawnMcp({ env: { CLAUDE_P_BIN: createMockClaudeP(tmpDir) } });
  const run = async (args) => (await client.request("tools/call", { name: "claude_p_run", arguments: args })).result;
  // Linux rejects any single argv string of 128 KiB or more with E2BIG.
  const large = "é".repeat(100 * 1024);
  try {
    await client.request("initialize", { protocolVersion: "2025-03-26", capabilities: {} });

    const alone = await run({ prompt: large, extraArgs: ["--verbose"] });
    assert.equal(alone.isError, false, alone.structuredContent.error);
    const aloneEcho = JSON.parse(alone.structuredContent.result);
    assert.ok(aloneEcho.stdin === large, "large prompt must arrive intact on stdin");
    assert.deepEqual(aloneEcho.args.slice(-1), ["--verbose"], "large prompt must not also be passed on argv");

    // Same composition as `claude-p PROMPT < stdin`: trimmed stdin, blank line, prompt.
    const both = await run({ prompt: large, stdin: "diff\n+x\r\n\n" });
    assert.equal(both.isError, false, both.structuredContent.error);
    assert.ok(JSON.parse(both.structuredContent.result).stdin === `diff\n+x\n\n${large}`);

    const blank = await run({ prompt: large, stdin: "\r\n\n" });
    assert.ok(JSON.parse(blank.structuredContent.result).stdin === large);

    // Small prompts keep the positional form.
    const small = JSON.parse((await run({ prompt: "-hi", stdin: "ctx" })).structuredContent.result);
    assert.deepEqual(small.args.slice(-2), ["--", "-hi"]);
    assert.equal(small.stdin, "ctx");

    // Each part fits, but claude-p reads at most 16 MiB of stdin in total.
    const half = "x".repeat(9 * 1024 * 1024);
    const over = await run({ prompt: half, stdin: half });
    assert.equal(over.isError, true);
    assert.match(over.structuredContent.error, /stdin and prompt combined exceeds the 16 MiB limit/);
  } finally {
    assert.equal(await client.close(), 0);
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("claude_p_run reports timedOut when claude-p itself exits 124", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-p-mcp-timeout-"));
  const client = spawnMcp({ env: { CLAUDE_P_BIN: createMockClaudeP(tmpDir) } });
  try {
    await client.request("initialize", { protocolVersion: "2025-03-26", capabilities: {} });
    for (const [prompt, exitCode, timedOut] of [["__TIMEOUT_124__", 124, true], ["__FAIL_STDERR__", 1, false]]) {
      const res = await client.request("tools/call", { name: "claude_p_run", arguments: { prompt } });
      assert.equal(res.result.isError, true);
      assert.equal(res.result.structuredContent.exitCode, exitCode);
      assert.equal(res.result.structuredContent.timedOut, timedOut);
    }
  } finally {
    assert.equal(await client.close(), 0);
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("claude_p_daemon lifecycle: start, list, send, interrupt, stop", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-p-mcp-daemon-"));
  const mockBin = createMockClaudeP(tmpDir);
  const client = spawnMcp({ env: { CLAUDE_P_BIN: mockBin } });

  try {
    await client.request("initialize", { protocolVersion: "2025-03-26", capabilities: {} });

    const startRes = await client.request("tools/call", {
      name: "claude_p_daemon_start",
      arguments: { sessionName: "worker-1", cwd: tmpDir, model: "sonnet" },
    });
    assert.equal(startRes.result.isError, false);
    assert.equal(startRes.result.structuredContent.sessionId, "sess-daemon-1");
    assert.equal(startRes.result.structuredContent.status, "idle");

    const listRes = await client.request("tools/call", { name: "claude_p_daemon_list", arguments: {} });
    assert.equal(listRes.result.structuredContent.count, 1);
    assert.equal(listRes.result.structuredContent.sessions[0].sessionName, "worker-1");

    const sendRes = await client.request("tools/call", {
      name: "claude_p_daemon_send",
      arguments: { sessionName: "worker-1", prompt: "hello daemon", includeEvents: true },
    });
    assert.equal(sendRes.result.isError, false);
    assert.equal(sendRes.result.structuredContent.result, "daemon-reply:hello daemon");
    assert.equal(sendRes.result.structuredContent.turnsCompleted, 1);
    assert.equal(sendRes.result.structuredContent.events.length, 1);

    // Start a hanging turn, interrupt it concurrently, and verify interrupted result
    const hangingTurnPromise = client.request("tools/call", {
      name: "claude_p_daemon_send",
      arguments: { sessionName: "worker-1", prompt: "__HANG__", timeoutSec: 10 },
    });
    await new Promise((r) => setTimeout(r, 80));
    const intrRes = await client.request("tools/call", {
      name: "claude_p_daemon_interrupt",
      arguments: { sessionName: "worker-1" },
    });
    assert.equal(intrRes.result.isError, false);
    assert.equal(intrRes.result.structuredContent.sent, true);

    const interruptedTurn = await hangingTurnPromise;
    assert.equal(interruptedTurn.result.isError, false);
    assert.equal(interruptedTurn.result.structuredContent.subtype, "interrupted");

    const stopRes = await client.request("tools/call", {
      name: "claude_p_daemon_stop",
      arguments: { sessionName: "worker-1" },
    });
    assert.equal(stopRes.result.isError, false);
    assert.equal(stopRes.result.structuredContent.stopped, true);
    assert.equal(stopRes.result.structuredContent.exitCode, 0);
  } finally {
    const code = await client.close();
    assert.equal(code, 0);
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});
