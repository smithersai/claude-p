import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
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
  if (process.env.MOCK_IGNORE_SIGTERM === "1") {
    process.on("SIGTERM", () => {});
    setInterval(() => {}, 1000);
  }
  if (process.env.MOCK_DAEMON_FAIL_INIT === "1") {
    if (process.env.MOCK_LONG_STDERR === "1") {
      // The 64 KiB tail starts 10 characters into the secret.
      const rest = "\\nnewest failure";
      const secret = process.env.MOCK_SECRET_TOKEN;
      fs.writeSync(2, secret + "e".repeat(64 * 1024 - rest.length - (secret.length - 10)) + rest);
    }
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
      if (content === "__LARGE__" || content === "__OVERSIZE__") {
        const huge = "x".repeat((content === "__LARGE__" ? 5 : 17) * 1024 * 1024);
        process.stdout.write(JSON.stringify({ type: "assistant", content: huge }) + "\\n");
        process.stdout.write(JSON.stringify({ type: "result", result: huge, is_error: false }) + "\\n");
        return;
      }
      if (content === "idle_timeout" || content === "permission_prompt_blocked") {
        process.stdout.write(JSON.stringify({ type: "result", is_error: true, error: content }) + "\\n");
        if (content === "idle_timeout") setTimeout(() => process.exit(124), 800);
        return;
      }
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
      const finishLate = (ms) => setTimeout(() => {
        busyTimer = null;
        process.stdout.write(JSON.stringify({
          type: "result", subtype: "success", session_id: "sess-daemon-1", is_error: false, result: "late", num_turns: turn,
        }) + "\\n");
      }, ms);
      if (content === "__FOLLOWUP__") {
        busyTimer = finishLate(900);
        return;
      }
      if (content === "__DEAF__") return; // Never answers and ignores interrupts.
      if (content === "__LATE__") {
        finishLate(900); // Ignores interrupts, then succeeds after the caller timed out.
        return;
      }
      if (content === "__QUEUED__") {
        // Not busy yet, so an early interrupt is ignored like in src/daemon/runtime.zig.
        setTimeout(() => {
          busyTimer = finishLate(5000);
        }, 700);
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
    if (process.env.MOCK_IGNORE_SIGTERM !== "1") process.exit(0);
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
  if (prompt === "__SECRET_AT_CUT__") {
    process.stdout.write("o".repeat(16384 - 20) + process.env.MOCK_SECRET_TOKEN + " tail");
    process.exitCode = 1;
  } else if (prompt === "__TIMEOUT_124__") {
    process.stderr.write("claude-p: StopTimeout: timed out waiting for claude to finish the turn\\n");
    process.exit(124);
  }
  if (prompt === "__TICK__") {
    const log = (line) => fs.appendFileSync(process.env.MOCK_TICK_LOG, line + "\\n");
    process.on("SIGTERM", () => {
      log("sigterm");
      if (process.env.MOCK_IGNORE_SIGTERM !== "1") process.exit(143);
    });
    log("pid " + process.pid);
    setInterval(() => log("tick"), 20);
    setTimeout(() => process.exit(0), 20000);
  } else if (prompt === "__SLOW__") {
    setTimeout(() => {
      process.stdout.write(JSON.stringify({ type: "result", subtype: "success", is_error: false, result: "slow-reply:" + stdinData }) + "\\n");
    }, 400);
  } else if (prompt === "__SLEEP__") {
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
    this.received = [];
    this.nextId = 1;
    this.stderr = "";

    proc.stderr.on("data", (chunk) => {
      this.stderr += chunk.toString("utf8");
    });

    // Large NDJSON replies can span hundreds of chunks. Join them once per
    // complete line instead of copying the entire prefix on every read.
    const chunks = [];
    proc.stdout.on("data", (chunk) => {
      chunks.push(chunk);
      if (this.framing === "ndjson" && !chunk.includes(0x0a)) return;
      this.buf = Buffer.concat([this.buf, ...chunks]);
      chunks.length = 0;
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
    this.received.push(msg);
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

function installedMock(dir) {
  const bin = path.join(dir, "bin");
  const prebuilt = path.join(dir, "prebuilt", process.platform + "-" + process.arch);
  fs.mkdirSync(bin);
  fs.mkdirSync(prebuilt, { recursive: true });
  for (const file of ["claude-p.js", "claude-p-mcp.mjs"]) {
    fs.copyFileSync(path.join(REPO_ROOT, "bin", file), path.join(bin, file));
  }
  fs.symlinkSync(createMockClaudeP(dir), path.join(prebuilt, "claude-p"));
  return path.join(bin, "claude-p-mcp.mjs");
}

function spawnMcp({ env = {}, framing = "ndjson", entry = MCP_BIN } = {}) {
  const proc = spawn(process.execPath, [entry], {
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

test("MCP initializes through an npm-style bin symlink", (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-p-bin-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const entry = path.join(dir, "claude-p-mcp");
  fs.symlinkSync(MCP_BIN, entry);
  const request = {
    jsonrpc: "2.0",
    id: 1,
    method: "initialize",
    params: { protocolVersion: "2025-03-26", capabilities: {} },
  };
  const result = spawnSync(process.execPath, [entry], {
    input: JSON.stringify(request) + "\n",
    encoding: "utf8",
    timeout: 5000,
  });
  assert.ifError(result.error);
  assert.equal(result.status, 0, result.stderr);
  assert.ok(result.stdout.trim(), "symlinked server exited without a reply");
  assert.equal(JSON.parse(result.stdout).result.serverInfo.name, "claude-p-mcp");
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
    const listed = await client.request("prompts/list");
    for (const name of [...toolNames, ...resList.result.resources.map((r) => r.uri), ...listed.result.prompts.map((p) => p.name)]) {
      assert.ok(skillRes.result.contents[0].text.includes("`" + name + "`"), `SKILL.md omits ${name}`);
    }

    const specRes = await client.request("resources/read", { uri: "claude-p://spec" });
    const spec = specRes.result.contents[0].text;
    const zig = fs.readFileSync(path.join(REPO_ROOT, "src/root.zig"), "utf8");
    assert.match(spec, /^## \d+\. Public Zig library API /m);
    assert.deepEqual(spec.match(/^pub const version: .*;/gm), zig.match(/^pub const version: .*;/gm));
    for (const [, exported] of zig.matchAll(/pub const (\w+) = @import/g)) {
      assert.ok(spec.split("Submodules re-exported:")[1].split("---")[0].includes("`" + exported + "`"));
    }

    const missingRes = await client.request("resources/read", { uri: "claude-p://missing" });
    assert.equal(missingRes.error.code, -32002);

    const prompts = await client.request("prompts/list");
    assert.deepEqual(
      prompts.result.prompts.map((p) => p.name).sort(),
      ["claude_p_daemon_workflow", "claude_p_one_shot_review"],
    );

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

test("a secret on a truncation boundary is redacted whole", async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "mcp-cut-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const client = spawnMcp({
    env: {
      CLAUDE_P_BIN: createMockClaudeP(dir),
      MOCK_SECRET_TOKEN: "supersecret_env_token_99999",
      MOCK_DAEMON_FAIL_INIT: "1",
      MOCK_LONG_STDERR: "1",
    },
  });
  t.after(() => client.close());
  const run = await client.request("tools/call", { name: "claude_p_run", arguments: { prompt: "__SECRET_AT_CUT__" } });
  const { rawStdout } = run.result.structuredContent;
  assert.equal(rawStdout.length, 16384);
  assert.doesNotMatch(rawStdout, /supersecret/);

  const start = await client.request("tools/call", { name: "claude_p_daemon_start", arguments: { sessionName: "cut" } });
  const { stderr } = start.result.structuredContent;
  assert.doesNotMatch(stderr, /env_token/);
  assert.match(stderr, /newest failure$/);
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

    // The cutoff counts bytes. Positional prompts preserve even a final LF.
    const atLimit = "é".repeat(32 * 1024 - 1) + "x\n";
    const exact = JSON.parse((await run({ prompt: atLimit })).structuredContent.result);
    assert.equal(exact.prompt, atLimit);
    assert.equal(exact.stdin, "");
    for (const suffix of ["\r", "\n"]) {
      const lossy = await run({ prompt: "é".repeat(32 * 1024) + suffix, stdin: "ctx" });
      assert.equal(lossy.isError, true);
      assert.match(lossy.structuredContent.error, /trailing/);
    }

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

    // Exercise immediate delivery and a daemon that ignores interrupts until busy.
    for (const prompt of ["__HANG__", "__QUEUED__"]) {
      const hangingTurnPromise = client.request("tools/call", {
        name: "claude_p_daemon_send",
        arguments: { sessionName: "worker-1", prompt, timeoutSec: 10 },
      });
      const intrRes = await client.request("tools/call", {
        name: "claude_p_daemon_interrupt",
        arguments: { sessionName: "worker-1" },
      });
      assert.equal(intrRes.result.isError, false);
      assert.equal(intrRes.result.structuredContent.sent, true);

      const interruptedTurn = await hangingTurnPromise;
      assert.equal(interruptedTurn.result.isError, false);
      assert.equal(interruptedTurn.result.structuredContent.subtype, "interrupted");
    }
    const next = await client.request("tools/call", {
      name: "claude_p_daemon_send", arguments: { sessionName: "worker-1", prompt: "__FOLLOWUP__" },
    });
    assert.equal(next.result.structuredContent.result, "late");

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

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function isAlive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

// Start `count` ticking `claude_p_run` calls and wait until every child is working.
async function withTickingRuns({ count = 1, env = {} }, body) {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-p-mcp-cancel-"));
  const tickLog = path.join(tmpDir, "ticks.log");
  const lines = () => (fs.existsSync(tickLog) ? fs.readFileSync(tickLog, "utf8").split("\n").filter(Boolean) : []);
  const pids = () => lines().filter((l) => l.startsWith("pid ")).map((l) => Number(l.slice(4)));
  const client = spawnMcp({
    entry: installedMock(tmpDir),
    env: { CLAUDE_P_BIN: "", MOCK_TICK_LOG: tickLog, ...env },
  });
  try {
    const ids = [];
    for (let i = 0; i < count; i += 1) {
      ids.push(client.nextId);
      client
        .request("tools/call", { name: "claude_p_run", arguments: { prompt: "__TICK__" } })
        .catch(() => {});
      const deadline = Date.now() + 10_000;
      while (pids().length <= i) {
        assert.ok(Date.now() < deadline, "mock child never started");
        await sleep(10);
      }
    }
    await body({ client, ids, lines, pids: pids() });
  } finally {
    for (const pid of pids()) if (isAlive(pid)) process.kill(pid, "SIGKILL");
    client.proc.kill("SIGKILL");
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

async function waitForDeath(pid, ms) {
  const deadline = Date.now() + ms;
  while (isAlive(pid) && Date.now() < deadline) await sleep(10);
  return !isAlive(pid);
}

test("notifications/cancelled stops only the named claude_p_run and sends no response", async () => {
  await withTickingRuns({ count: 2 }, async ({ client, ids, lines, pids }) => {
    // Malformed, unknown, and wrongly typed ids are ignored.
    for (const params of [undefined, null, [], {}, { requestId: null }, { requestId: 999 }, { requestId: String(ids[0]) }]) {
      client.notify("notifications/cancelled", params);
    }
    await client.request("ping");
    await sleep(100);
    assert.ok(pids.every(isAlive), "an invalid cancel must not stop a run");

    client.notify("notifications/cancelled", { requestId: ids[0], reason: "test" });
    assert.ok(await waitForDeath(pids[0], 1000), "cancelled child must stop within 1 s");
    assert.equal(lines().filter((l) => l === "sigterm").length, 1);
    assert.ok(isAlive(pids[1]), "the other run must keep going");

    // A repeated cancel is harmless, and the last cancel lets the server drain and exit.
    client.notify("notifications/cancelled", { requestId: ids[0] });
    client.notify("notifications/cancelled", { requestId: ids[1] });
    assert.ok(await waitForDeath(pids[1], 1000));
    assert.equal(await client.close(), 0);
    assert.deepEqual(client.received.filter((m) => ids.includes(m.id)), []);
  });
});

test("cancel escalates to SIGKILL when the child ignores SIGTERM", async () => {
  await withTickingRuns({ env: { MOCK_IGNORE_SIGTERM: "1" } }, async ({ client, ids, lines, pids }) => {
    client.notify("notifications/cancelled", { requestId: ids[0] });
    assert.ok(await waitForDeath(pids[0], 4000));
    assert.ok(lines().includes("sigterm"));
    assert.equal(await client.close(), 0);
    assert.ok(!client.received.some((m) => m.id === ids[0]));
  });
});

for (const [sig, expected] of [["SIGTERM", 143], ["SIGINT", 130], ["SIGHUP", 129]]) {
  test(`${sig} to the server stops in-flight claude_p_run children before it exits`, async () => {
    await withTickingRuns({ count: 2 }, async ({ client, pids }) => {
      const closed = new Promise((resolve) => client.proc.once("exit", resolve));
      client.proc.kill(sig);
      assert.equal(await closed, expected);
      assert.deepEqual(pids.filter(isAlive), [], "no child may outlive the server");
    });
  });
}

test("closing stdin still lets an in-flight claude_p_run answer", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-p-mcp-piped-"));
  const client = spawnMcp({ env: { CLAUDE_P_BIN: createMockClaudeP(tmpDir) } });
  try {
    const pending = client.request("tools/call", {
      name: "claude_p_run",
      arguments: { prompt: "__SLOW__", stdin: "payload" },
    });
    const closed = client.close();
    assert.equal((await pending).result.structuredContent.result, "slow-reply:payload");
    assert.equal(await closed, 0);
  } finally {
    client.proc.kill("SIGKILL");
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("claude_p_daemon_send: a timed-out turn is interrupted and its result never answers a later prompt", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-p-mcp-timeout-"));
  const client = spawnMcp({ env: { CLAUDE_P_BIN: createMockClaudeP(tmpDir) } });
  const call = async (name, args = {}) =>
    (await client.request("tools/call", { name: `claude_p_daemon_${name}`, arguments: args })).result.structuredContent;

  try {
    // __HANG__ stops on interrupt, __LATE__ still succeeds late, __QUEUED__ misses the first interrupt.
    await Promise.all(
      ["__HANG__", "__LATE__", "__QUEUED__"].map(async (prompt) => {
        const sessionName = `w${prompt}`;
        await call("start", { sessionName, cwd: tmpDir });
        const timedOut = await call("send", { sessionName, prompt, timeoutSec: 0.3, includeEvents: true });
        assert.equal(timedOut.ok, false);
        assert.match(timedOut.error, /^Timed out after 0\.3s waiting for daemon turn result/);
        assert.equal(timedOut.status, "busy");

        const started = Date.now();
        for (let i = 0; i < 5; i += 1) {
          const next = await call("send", { sessionName, prompt: `after-${i}`, timeoutSec: 5 });
          assert.equal(next.ok, true, `${prompt}: ${next.error}`);
          assert.equal(next.result, `daemon-reply:after-${i}`, prompt);
        }
        // All three end well before the mock's 5 s turn would.
        assert.ok(Date.now() - started < 3000, `${prompt}: turn was not interrupted`);
      }),
    );
    const { sessions } = await call("list");
    assert.deepEqual(sessions.map((s) => s.status), ["idle", "idle", "idle"]);
  } finally {
    assert.equal(await client.close(), 0);
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("claude_p_daemon_send: a daemon that never ends a timed-out turn is stopped after a bounded wait", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-p-mcp-deaf-"));
  const client = spawnMcp({ env: { CLAUDE_P_BIN: createMockClaudeP(tmpDir) } });
  const call = async (name, args = {}) =>
    (await client.request("tools/call", { name: `claude_p_daemon_${name}`, arguments: args })).result;
  const deaf = (sessionName) => call("send", { sessionName, prompt: "__DEAF__", timeoutSec: 0.2 });

  try {
    await Promise.all(["deaf", "stopped"].map((sessionName) => call("start", { sessionName, cwd: tmpDir })));
    await Promise.all(["deaf", "stopped"].map(deaf));

    // An explicit stop releases a prompt that is waiting for the old turn.
    const waiting = call("send", { sessionName: "stopped", prompt: "x" });
    const stopped = await call("stop", { sessionName: "stopped" });
    assert.equal(stopped.structuredContent.stopped, true);
    assert.equal((await waiting).isError, true);

    const started = Date.now();
    const next = await call("send", { sessionName: "deaf", prompt: "after" });
    const waitedMs = Date.now() - started;
    assert.equal(next.isError, true);
    assert.match(next.content[0].text, /not active \(status: exited\)/);
    assert.ok(waitedMs < 13_000, `session stayed busy for ${waitedMs} ms`);
    const [listed] = (await call("list")).structuredContent.sessions;
    assert.equal(listed.status, "exited");
    assert.match(listed.lastError, /did not end after interrupt/);

    // The same name can be started again and works.
    assert.equal((await call("start", { sessionName: "deaf", cwd: tmpDir })).isError, false);
    const again = await call("send", { sessionName: "deaf", prompt: "fresh" });
    assert.equal(again.structuredContent.result, "daemon-reply:fresh");
  } finally {
    assert.equal(await client.close(), 0);
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

/**
 * Daemon that answers strictly in order, like src/daemon/runtime.zig: a prompt
 * waits in a queue while a turn runs, and an interrupt ends the turn after a
 * short window. Each turn emits its transcript event just before its result.
 */
function createScriptedDaemon(dir) {
  const scriptPath = path.join(dir, "scripted-daemon.mjs");
  fs.writeFileSync(scriptPath, `#!/usr/bin/env node
import readline from "node:readline";

const emit = (frame) => process.stdout.write(JSON.stringify(frame) + "\\n");
const script = {
  slow: { resultMs: 5000 },
  fifo: { fifoErrorMs: 0, resultMs: 200 },
  "fifo-late": { fifoErrorMs: 500, resultMs: 900, ignoresInterrupt: true },
};
const queue = [];
let turn = null;

function finish(result) {
  clearTimeout(turn.timer);
  emit({ type: "assistant", content: turn.prompt });
  emit({ type: "result", session_id: "s-1", is_error: false, ...result });
  turn = null;
  next();
}
function next() {
  if (turn || queue.length === 0) return;
  const prompt = queue.shift();
  const plan = script[prompt] ?? { resultMs: 0 };
  turn = { prompt, plan, interrupted: false };
  turn.timer = setTimeout(() => finish({ subtype: "success", result: "reply:" + prompt }), plan.resultMs);
  if (plan.fifoErrorMs !== undefined) {
    setTimeout(() => emit({ type: "error", error: "fifo_line_too_large" }), plan.fifoErrorMs);
  }
}

emit({ type: "system", subtype: "init", session_id: "s-1" });
const rl = readline.createInterface({ input: process.stdin });
rl.on("line", (line) => {
  const frame = JSON.parse(line);
  if (frame.type === "interrupt") {
    if (!turn || turn.interrupted || turn.plan.ignoresInterrupt) return;
    turn.interrupted = true;
    clearTimeout(turn.timer);
    turn.timer = setTimeout(() => finish({ subtype: "interrupted", error: "interrupted", result: "" }), 200);
  } else if (frame.message.content === "rejected") {
    emit({ type: "error", error: "unsupported_content_block" });
  } else {
    queue.push(frame.message.content);
    next();
  }
});
rl.on("close", () => process.exit(0));
`, { mode: 0o755 });
  return scriptPath;
}

/** Run `body` with one scripted daemon session and a helper that calls its tools. */
async function withScriptedDaemon(body) {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "claude-p-mcp-turns-"));
  const client = spawnMcp({ env: { CLAUDE_P_BIN: createScriptedDaemon(tmpDir) } });
  const call = async (name, args = {}) =>
    (await client.request("tools/call", {
      name: `claude_p_daemon_${name}`,
      arguments: { sessionName: "s", ...args },
    })).result.structuredContent;
  try {
    assert.equal((await call("start", { cwd: tmpDir })).ok, true);
    await body(call);
  } finally {
    assert.equal(await client.close(), 0);
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

/** Send adjacent prompts and require each to get only its own result and events. */
async function assertOwnReplies(call, prompts = ["next-1", "next-2"]) {
  for (const prompt of prompts) {
    const reply = await call("send", { prompt, timeoutSec: 3, includeEvents: true });
    assert.equal(reply.ok, true, `${prompt}: ${reply.error}`);
    assert.equal(reply.subtype, "success", prompt);
    assert.equal(reply.result, `reply:${prompt}`);
    assert.deepEqual(reply.events.map((event) => event.content), [prompt]);
  }
}

test("claude_p_daemon_send: a prompt sent right after a timeout gets its own reply", async () => {
  await withScriptedDaemon(async (call) => {
    assert.match((await call("send", { prompt: "slow", timeoutSec: 0.3 })).error, /^Timed out/);
    await assertOwnReplies(call);
  });
});

test("claude_p_daemon_send: a prompt sent right after a timeout and an interrupt gets its own reply", async () => {
  await withScriptedDaemon(async (call) => {
    assert.match((await call("send", { prompt: "slow", timeoutSec: 0.3 })).error, /^Timed out/);
    assert.equal((await call("interrupt")).sent, true);
    await assertOwnReplies(call);
  });
});

test("claude_p_daemon_send: fifo_line_too_large before the first event does not end the turn", async () => {
  await withScriptedDaemon((call) => assertOwnReplies(call, ["fifo", "next-1", "next-2"]));
});

test("claude_p_daemon_send: fifo_line_too_large does not release a prompt waiting on a timed-out turn", async () => {
  await withScriptedDaemon(async (call) => {
    assert.match((await call("send", { prompt: "fifo-late", timeoutSec: 0.3 })).error, /^Timed out/);
    await assertOwnReplies(call);
  });
});

test("claude_p_daemon_send: a rejected user frame still ends its turn at once", async () => {
  await withScriptedDaemon(async (call) => {
    const rejected = await call("send", { prompt: "rejected", timeoutSec: 3 });
    assert.equal(rejected.ok, false);
    assert.equal(rejected.error, "unsupported_content_block");
    assert.equal(rejected.status, "idle");
    await assertOwnReplies(call);
  });
});

for (const framing of ["ndjson", "content-length"]) {
  test("large prompt and stdout drain after EOF with " + framing, async (t) => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "mcp-drain-"));
    t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
    const client = spawnMcp({ framing, env: { CLAUDE_P_BIN: createMockClaudeP(dir) } });
    const prompt = "x".repeat(1024 * 1024);
    const stdin = framing === "ndjson" ? "prefix\r\n" : undefined;
    client.proc.stdout.pause();
    const response = client.request("tools/call", { name: "claude_p_run", arguments: { prompt, stdin } });
    const closed = client.close();
    await sleep(300);
    client.proc.stdout.resume();
    const actual = JSON.parse((await response).result.structuredContent.result);
    assert.equal(actual.prompt, "");
    assert.equal(actual.stdin, (stdin ? "prefix\n\n" : "") + prompt);
    assert.equal(await closed, 0);
  });
}

test("installed MCP manages the native process, classifies timeouts and rejects lossy input", async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "mcp-native-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const log = path.join(dir, "ticks");
  const client = spawnMcp({ entry: installedMock(dir), env: {
    CLAUDE_P_BIN: "", MOCK_IGNORE_SIGTERM: "1", MOCK_TICK_LOG: log,
  } });
  t.after(() => client.close());
  const call = async (name, args) => (await client.request("tools/call", { name, arguments: args })).result;
  const invalid = await call("claude_p_run", { prompt: "x".repeat(1024 * 1024) + "\r\n" });
  assert.equal(invalid.isError, true);
  assert.match(invalid.content[0].text, /trailing/);
  for (const prompt of ["__TIMEOUT_124__", "__TICK__"]) {
    const result = await call("claude_p_run", { prompt, timeoutSec: 0.5 });
    assert.equal(result.structuredContent.timedOut, true);
    assert.equal(result.structuredContent.exitCode, 124);
  }
  assert.equal(isAlive(Number(fs.readFileSync(log, "utf8").match(/pid (\d+)/)[1])), false);
  const sessionName = "native";
  const { structuredContent: { pid } } = await call("claude_p_daemon_start", { sessionName });
  const stopped = await call("claude_p_daemon_stop", { sessionName, force: true });
  assert.equal(stopped.structuredContent.signal, "SIGKILL");
  assert.equal(isAlive(pid), false);
});

test("daemon accounts for large events, reports oversized results and retires fatal sessions", async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "mcp-frames-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const client = spawnMcp({ env: { CLAUDE_P_BIN: createMockClaudeP(dir) } });
  t.after(() => client.close());
  const call = async (name, prompt) => (await client.request("tools/call", {
    name: "claude_p_daemon_" + name, arguments: { sessionName: "frames", prompt, includeEvents: true, timeoutSec: 8 },
  })).result;
  await call("start");
  const large = (await call("send", "__LARGE__")).structuredContent;
  assert.equal(large.result.length, 5 * 1024 * 1024);
  assert.equal(large.eventCount, 1);
  assert.equal(large.eventsTruncated, true);
  const huge = (await call("send", "__OVERSIZE__")).structuredContent;
  assert.equal(huge.error, "daemon_result_too_large");
  assert.equal(huge.eventCount, 1);
  assert.equal(huge.eventsTruncated, true);
  assert.equal((await call("send", "permission_prompt_blocked")).structuredContent.status, "idle");
  assert.equal((await call("send", "hello")).structuredContent.result, "daemon-reply:hello");
  assert.equal((await call("send", "idle_timeout")).structuredContent.status, "stopping");
  assert.notEqual((await call("list")).structuredContent.sessions[0].status, "idle");
  assert.match((await call("send", "ignored")).content[0].text, /not active/);
});

test("an oversized line costs one error and no neighboring request", async (t) => {
  const client = spawnMcp({ env: { CLAUDE_P_BIN: "" } });
  t.after(() => client.close());
  const ping = (id) => `${JSON.stringify({ jsonrpc: "2.0", id, method: "ping" })}\n`;
  const oversized = "x".repeat(20 * 1024 * 1024 + 100_000);
  client.proc.stdin.write(`${ping("before")}${oversized}\n${ping("after")}`);
  assert.deepEqual((await client.request("ping", {})).result, {});
  assert.deepEqual(client.received.map((m) => m.error?.code ?? m.id).slice(0, 3), ["before", -32700, "after"]);
  assert.equal(client.received.filter((m) => m.error).length, 1);
});

test("a signal during a graceful exit kills the remaining daemon and sets the exit code", async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "mcp-signal-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const client = spawnMcp({ env: { CLAUDE_P_BIN: createMockClaudeP(dir), MOCK_IGNORE_SIGTERM: "1" } });
  const started = await client.request("tools/call", {
    name: "claude_p_daemon_start", arguments: { sessionName: "slow" },
  });
  const { pid } = started.result.structuredContent;
  const exited = new Promise((resolve) => client.proc.once("exit", (code) => resolve(code)));
  client.proc.stdin.end();
  await new Promise((resolve) => setTimeout(resolve, 200));
  client.proc.kill("SIGTERM");
  assert.equal(await exited, 128 + os.constants.signals.SIGTERM);
  assert.equal(isAlive(pid), false);
});

test("smithers-auth refuses a flag without a value", () => {
  const script = path.join(REPO_ROOT, "scripts", "smithers-auth.mjs");
  for (const args of [["--format"], ["--scope", "--dry-run"], ["--ttl", ""]]) {
    const run = spawnSync(process.execPath, [script, "--dry-run", ...args], { encoding: "utf8" });
    assert.equal(run.status, 2, args.join(" "));
    assert.match(run.stderr, /requires a value/);
  }
});

test("smithers-auth reports a mint only for an smt1 token", (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "smithers-auth-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const smthrs = path.join(dir, "smthrs");
  fs.writeFileSync(smthrs, '#!/bin/sh\nprintf "%s" "$MOCK_STDOUT"\n', { mode: 0o755 });
  const mint = (stdout) => {
    const run = spawnSync(process.execPath, [
      path.join(REPO_ROOT, "scripts", "smithers-auth.mjs"), "--offline", "--format", "json",
    ], {
      encoding: "utf8",
      env: { ...process.env, SMTHRS_BIN: smthrs, SMITHERS_TOKEN: "master", SMITHERS_GATEWAY_URL: "", MOCK_STDOUT: stdout },
    });
    return JSON.parse(run.stdout).gatewayAttenuatedToken;
  };
  const good = mint(JSON.stringify({ token: "smt1.claims.sig", expiresAt: "2030-01-01T00:00:00Z" }));
  assert.equal(good.minted, true);
  assert.equal(good.token, "smt1.claims.sig");
  for (const stdout of ["", "null", "{}", '{"token":"master"}', 'warning\n{"token":"smt1.claims.sig"}']) {
    const bad = mint(stdout);
    assert.equal(bad.minted, false, stdout);
    assert.equal(bad.mode, "mint-failed", stdout);
    assert.equal(bad.token, undefined, stdout);
    assert.doesNotMatch(bad.error, /claims|master/);
  }
});
