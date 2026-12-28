// End-to-end journeys across every local process boundary of an installed
// package: MCP client -> bin/claude-p-mcp.mjs -> bin/claude-p.js -> the native
// binary -> PTY -> a scripted `claude`, and back over hook.sh, the FIFO and the
// session transcript. Nothing here contacts Anthropic or reads `~/.claude`.
//
// Needs a native build: `zig build && node --test test/mcp-native-e2e.test.mjs`,
// or set CLAUDE_P_BIN to an existing binary. Skips when neither is present.

import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const NATIVE_BIN = process.env.CLAUDE_P_BIN || path.join(REPO_ROOT, "zig-out", "bin", "claude-p");
const skip =
  !process.env.CLAUDE_P_BIN && !fs.existsSync(NATIVE_BIN) ? "run `zig build` first or set CLAUDE_P_BIN" : false;

// Scripted interactive `claude`. It starts only after claude-p answers its DA1
// query, takes prompts only as bracketed paste + Enter, and reports through the
// relay commands claude-p put in `--settings`.
const FAKE_CLAUDE = String.raw`
const fs = require("node:fs");
const path = require("node:path");
const { execFileSync } = require("node:child_process");
const settings = JSON.parse(process.argv[process.argv.indexOf("--settings") + 1]);
const transcript = path.join(process.cwd(), "session-" + process.pid + ".jsonl");
const session = "sess-" + process.pid;
const log = (entry) => fs.appendFileSync("journal.jsonl", JSON.stringify({ pid: process.pid, ...entry }) + "\n");
const record = (entry) => fs.appendFileSync(transcript, JSON.stringify({ sessionId: session, ...entry }) + "\n");
const hook = (event, payload) => execFileSync("/bin/sh", ["-c", settings.hooks[event][0].hooks[0].command], {
  input: JSON.stringify({ session_id: session, transcript_path: transcript, hook_event_name: event, ...payload }),
});
let input = "";
let ready = false;
let blocked = false;
let turn = 0;
function submit(prompt) {
  turn += 1;
  log({ event: "prompt", prompt });
  record({ type: "user", uuid: "u" + turn, message: { role: "user", content: prompt } });
  hook("UserPromptSubmit", { prompt });
  if (prompt.includes("CRASH")) process.exit(7);
  if (prompt.includes("NEEDS_PERMISSION")) {
    blocked = true;
    hook("PermissionRequest", { tool_name: "Bash" });
    return;
  }
  const text = "reply " + turn + " to " + prompt.slice(-24);
  record({ type: "assistant", uuid: "a" + turn, message: { id: "m" + turn, role: "assistant",
    content: [{ type: "text", text }], stop_reason: "end_turn", usage: { input_tokens: 10 * turn, output_tokens: turn } } });
  record({ type: "system", subtype: "stop_hook_summary", uuid: "s" + turn, preventedContinuation: false });
  hook("Stop", { last_assistant_message: text });
}
process.stdin.setRawMode(true);
process.stdin.setEncoding("utf8");
process.stdin.on("data", (chunk) => {
  input += chunk;
  if (!ready) {
    if (!/\x1b\[\?[0-9;]*c/.test(input)) return;
    ready = true;
    input = "";
    log({ event: "start" });
    fs.writeFileSync(transcript, "");
    hook("SessionStart", { source: "startup" });
    return;
  }
  if (blocked && input.includes("\x1b") && !input.includes("\x1b[")) {
    blocked = false;
    input = "";
    log({ event: "escape" });
    return;
  }
  const paste = /\x1b\[200~([\s\S]*?)\x1b\[201~\r/.exec(input);
  if (!paste) return;
  input = "";
  submit(paste[1]);
});
process.stdout.write("\x1b[c");
`;

const isAlive = (pid) => {
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return err.code !== "ESRCH";
  }
};

async function waitFor(check, label, timeoutMs = 10_000) {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const value = await check();
    if (value) return value;
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${label}`);
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
}

/** Lay out an installed package, a private PATH/HOME/TMPDIR, and start the MCP server. */
async function withInstalledServer(run) {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "cp-e2e-")));
  const dir = (...parts) => path.join(root, ...parts);
  const prebuilt = dir("pkg", "prebuilt", `${process.platform}-${process.arch}`);
  for (const d of [dir("pkg", "bin"), prebuilt, dir("path"), dir("home"), dir("t"), dir("work")]) {
    fs.mkdirSync(d, { recursive: true });
  }
  for (const file of ["package.json", "bin/claude-p.js", "bin/claude-p-mcp.mjs"]) {
    fs.copyFileSync(path.join(REPO_ROOT, file), dir("pkg", file));
  }
  fs.copyFileSync(NATIVE_BIN, path.join(prebuilt, "claude-p"));
  fs.chmodSync(path.join(prebuilt, "claude-p"), 0o755);
  fs.writeFileSync(dir("fake-claude.cjs"), FAKE_CLAUDE);
  fs.writeFileSync(dir("path", "claude"), `#!/bin/sh\nexec '${process.execPath}' '${dir("fake-claude.cjs")}' "$@"\n`, {
    mode: 0o755,
  });

  const server = spawn(process.execPath, [dir("pkg", "bin", "claude-p-mcp.mjs")], {
    cwd: dir("work"),
    env: { PATH: `${dir("path")}:/usr/bin:/bin`, HOME: dir("home"), TMPDIR: dir("t"), TERM: "xterm-256color" },
    stdio: ["pipe", "pipe", "pipe"],
  });
  const closed = new Promise((resolve) => server.once("close", resolve));
  const pending = new Map();
  let stdout = "";
  let stderr = "";
  let nextId = 0;
  server.stderr.on("data", (chunk) => (stderr += chunk));
  server.stdout.setEncoding("utf8").on("data", (chunk) => {
    stdout += chunk;
    for (let nl = stdout.indexOf("\n"); nl >= 0; nl = stdout.indexOf("\n")) {
      const msg = JSON.parse(stdout.slice(0, nl));
      stdout = stdout.slice(nl + 1);
      pending.get(msg.id)?.(msg);
      pending.delete(msg.id);
    }
  });
  const request = (method, params) => {
    const id = ++nextId;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error(`${method} got no reply; stderr: ${stderr}`)), 30_000);
      pending.set(id, (msg) => {
        clearTimeout(timer);
        resolve(msg);
      });
      server.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
    });
  };
  const journal = () => {
    const file = dir("work", "journal.jsonl");
    if (!fs.existsSync(file)) return [];
    return fs.readFileSync(file, "utf8").trim().split("\n").map((line) => JSON.parse(line));
  };

  try {
    const init = await request("initialize", {
      protocolVersion: "2025-06-18",
      capabilities: {},
      clientInfo: { name: "e2e", version: "1" },
    });
    assert.ok(init.result?.serverInfo, JSON.stringify(init));
    await run({
      work: dir("work"),
      journal,
      prompts: () => journal().filter((e) => e.event === "prompt").map((e) => e.prompt),
      call: async (name, args) => {
        const { result, error } = await request("tools/call", { name, arguments: args });
        assert.ok(result, `${name} failed: ${JSON.stringify(error)}`);
        const payload = result.structuredContent ?? JSON.parse(result.content[0].text);
        return { ...payload, toolError: Boolean(result.isError) };
      },
      // Every claude has exited and every hook harness directory is gone.
      assertClean: async () => {
        await waitFor(() => journal().every((e) => !isAlive(e.pid)), "claude processes to exit");
        await waitFor(() => fs.readdirSync(dir("t")).every((n) => !n.startsWith("claude-p-")), "harness cleanup");
      },
    });
    server.stdin.end();
    assert.equal(await closed, 0, stderr);
  } finally {
    if (server.exitCode === null && server.signalCode === null) server.kill("SIGTERM");
    await closed;
    fs.rmSync(root, { recursive: true, force: true });
  }
}

test("daemon session survives a blocked permission prompt and answers the next turn", { skip, timeout: 90_000 }, () =>
  withInstalledServer(async ({ call, work, journal, prompts, assertClean }) => {
    const started = await call("claude_p_daemon_start", { sessionName: "s", cwd: work, timeoutSec: 20 });
    assert.equal(started.ok, true, JSON.stringify(started));
    const claudePid = journal()[0].pid;
    assert.equal(started.sessionId, `sess-${claudePid}`);

    // Larger than one 512-byte paste chunk, with multi-byte text and newlines.
    const long = `${"línea ✓ 日本語\n".repeat(90)}first question`;
    const first = await call("claude_p_daemon_send", { sessionName: "s", prompt: long, timeoutSec: 20, includeEvents: true });
    assert.equal(first.ok, true, JSON.stringify(first));
    assert.equal(first.result, `reply 1 to ${long.slice(-24)}`);
    assert.deepEqual([first.usage.input_tokens, first.usage.output_tokens], [10, 1]);
    assert.ok(first.events.some((e) => e.type === "assistant" && e.message.id === "m1"));

    const blocked = await call("claude_p_daemon_send", { sessionName: "s", prompt: "NEEDS_PERMISSION", timeoutSec: 20 });
    assert.equal(blocked.toolError, true);
    assert.equal(blocked.error, "permission_prompt_blocked");
    assert.equal(blocked.status, "idle");
    await waitFor(() => journal().some((e) => e.event === "escape"), "ESC to dismiss the permission prompt");

    const next = await call("claude_p_daemon_send", { sessionName: "s", prompt: "after recovery", timeoutSec: 20 });
    assert.equal(next.ok, true, JSON.stringify(next));
    assert.equal(next.result, "reply 3 to after recovery");
    assert.equal(next.sessionId, started.sessionId);
    assert.deepEqual([next.usage.input_tokens, next.usage.output_tokens], [30, 3]);

    // Each prompt reached the one claude process once, byte for byte.
    assert.deepEqual(prompts(), [long, "NEEDS_PERMISSION", "after recovery"]);
    assert.deepEqual([...new Set(journal().map((e) => e.pid))], [claudePid]);

    const stopped = await call("claude_p_daemon_stop", { sessionName: "s" });
    assert.equal(stopped.ok, true, JSON.stringify(stopped));
    await assertClean();
  }),
);

test("a daemon whose claude crashes mid-turn reports it and restarts under the same name", { skip, timeout: 90_000 }, () =>
  withInstalledServer(async ({ call, work, journal, prompts, assertClean }) => {
    const start = () => call("claude_p_daemon_start", { sessionName: "s", cwd: work, timeoutSec: 20 });
    const before = await start();
    assert.equal(before.ok, true, JSON.stringify(before));
    const crashed = await call("claude_p_daemon_send", { sessionName: "s", prompt: "CRASH", timeoutSec: 20 });
    assert.equal(crashed.toolError, true);
    assert.equal(crashed.error, "child_exited");
    const exited = await waitFor(async () => {
      const { sessions } = await call("claude_p_daemon_list", {});
      return sessions.find((s) => s.sessionName === "s" && s.status === "exited");
    }, "the daemon to exit");
    assert.equal(exited.exitCode, 2);
    await assertClean();

    const after = await start();
    assert.equal(after.ok, true, JSON.stringify(after));
    assert.notEqual(after.sessionId, before.sessionId);
    const reply = await call("claude_p_daemon_send", { sessionName: "s", prompt: "back again", timeoutSec: 20 });
    assert.equal(reply.result, "reply 1 to back again", JSON.stringify(reply));
    assert.deepEqual(prompts(), ["CRASH", "back again"]);
    assert.equal(new Set(journal().map((e) => e.pid)).size, 2);
    await call("claude_p_daemon_stop", { sessionName: "s" });
    await assertClean();
  }),
);

test("one-shot run fails fast on a permission prompt, then succeeds with stdin context", { skip, timeout: 90_000 }, () =>
  withInstalledServer(async ({ call, work, prompts, assertClean }) => {
    const blocked = await call("claude_p_run", { prompt: "NEEDS_PERMISSION", cwd: work, timeoutSec: 20 });
    assert.equal(blocked.toolError, true);
    assert.equal(blocked.exitCode, 2);
    assert.equal(blocked.timedOut, false);
    assert.match(blocked.stderr, /PermissionPromptBlocked|permission prompt/i);
    await assertClean();

    const ok = await call("claude_p_run", { prompt: "summarize", stdin: "piped context", cwd: work, timeoutSec: 20 });
    assert.equal(ok.ok, true, JSON.stringify(ok));
    assert.equal(ok.exitCode, 0);
    assert.equal(ok.result, "reply 1 to piped context\n\nsummarize");
    assert.deepEqual([ok.usage.input_tokens, ok.usage.output_tokens], [10, 1]);
    assert.deepEqual(prompts(), ["NEEDS_PERMISSION", "piped context\n\nsummarize"]);
    await assertClean();
  }),
);
