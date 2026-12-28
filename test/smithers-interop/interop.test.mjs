// Runs the real claude-p binary against an offline `claude` stand-in and reads its
// stdout with three published Smithers packages. See README.md for how to run it.
import { ClaudeCodeAgent } from "@smthrs/agents";
import * as AgentSession from "@smthrs/build-cli/AgentSession";
import { ExternalTranscript } from "@smthrs/harness";
import { Effect, Result } from "effect";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test, { after } from "node:test";
import { fileURLToPath } from "node:url";
import { ClaudePAgent, decodeStream } from "./claude-p-agent.mjs";

const here = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(here, "..", "..");
const readJson = (...parts) => JSON.parse(fs.readFileSync(path.join(...parts), "utf8"));
const claudePBin = path.resolve(process.env.CLAUDE_P_BIN ?? path.join(repoRoot, "zig-out", "bin", "claude-p"));
const root = fs.mkdtempSync(path.join(os.tmpdir(), "claude-p-interop-"));
after(() => fs.rmSync(root, { recursive: true, force: true }));

const sessionId = "00000000-0000-4000-8000-000000000001";
const prompt = "--name the \"café\" tests\nthen $stop";
const answer = "Two tests pass.";
const usage = { input_tokens: 11, output_tokens: 5, cache_read_input_tokens: 3, cache_creation_input_tokens: 7 };

let runs = 0;
/** One private HOME, PATH and transcript per run; `claude` on that PATH is only ever the stand-in. */
function sandbox({ records = turn(), stop = stopped(answer), withClaude = true } = {}) {
  const dir = path.join(root, String(runs++));
  const [bin, home, tmp] = ["bin", "home", "tmp"].map((name) => path.join(dir, name));
  for (const each of [bin, home, tmp]) fs.mkdirSync(each, { recursive: true });
  const argvLog = path.join(dir, "argv.json");
  const scenario = path.join(dir, "scenario.json");
  const transcript = path.join(home, "session.jsonl");
  fs.writeFileSync(scenario, JSON.stringify({ argvLog, records, sessionId, stop, transcript }));
  if (withClaude) {
    const launcher = `#!/bin/sh\nexec '${process.execPath}' '${path.join(here, "fake-claude.cjs")}' "$@"\n`;
    fs.writeFileSync(path.join(bin, "claude"), launcher, { mode: 0o755 });
  }
  const env = {
    CLAUDE_CONFIG_DIR: path.join(home, ".claude"),
    FAKE_CLAUDE_SCENARIO: scenario,
    HOME: home,
    // The stand-in comes first. Without it, PATH holds nothing, so an installed `claude` is never started.
    PATH: withClaude ? `${bin}:/usr/bin:/bin` : bin,
    TERM: "xterm-256color",
    TMPDIR: tmp,
  };
  return { argvLog, dir, env, tmp };
}

const base = (n) => ({
  uuid: `00000000-0000-4000-8000-0000000001${String(n).padStart(2, "0")}`,
  timestamp: `2026-01-01T00:00:0${n}.000Z`,
  sessionId,
  version: "2.1.300",
  isSidechain: false,
});
const says = (id, content, stop_reason) => ({
  type: "assistant",
  message: { id, role: "assistant", content, stop_reason, usage },
});
/** A turn with one tool call. Message m1 spans two records, as Claude Code writes them. */
function turn({ version, extra = [] } = {}) {
  const records = [
    { ...base(1), type: "user", promptId: "p1", message: { role: "user", content: "$PROMPT" } },
    { ...base(2), ...says("m1", [{ type: "text", text: "Counting." }], "tool_use") },
    { ...base(3), ...says("m1", [{ type: "tool_use", id: "t1", name: "Bash", input: { command: "ls" } }], "tool_use") },
    {
      ...base(4),
      type: "user",
      message: { role: "user", content: [{ type: "tool_result", tool_use_id: "t1", content: "a\nb" }] },
    },
    { ...base(5), ...says("m2", [{ type: "text", text: answer }], "end_turn") },
    ...extra,
    { ...base(9), type: "system", subtype: "stop_hook_summary", preventedContinuation: false },
  ];
  return version === undefined ? records : records.map((record) => ({ ...record, version }));
}
/** A turn Claude Code ends with a synthetic API-error message and a StopFailure hook. */
const overloaded = "API Error: 529 overloaded";
const failedTurn = () => ({
  records: [
    turn()[0],
    { ...base(2), ...says("m1", [{ type: "text", text: overloaded }], "stop_sequence"), isApiErrorMessage: true },
  ],
  stop: { event: "StopFailure", payload: { error: overloaded } },
});
const stopped = (text) => ({ event: "Stop", payload: { last_assistant_message: text } });

const agentOptions = (box) => ({ cwd: box.dir, env: box.env, inheritEnv: false, timeoutMs: 60_000, yolo: false });
/** Run through Smithers' public `generate`, keeping its events and the exact stdout. */
async function generate(box, Agent = ClaudePAgent) {
  const events = [];
  const agent = new Agent({ ...agentOptions(box), claudePBin });
  const outcome = await agent.generate({ prompt, onEvent: (event) => void events.push(event) }).then(
    (value) => ({ value }),
    (error) => ({ error }),
  );
  return { ...outcome, completed: events.filter(({ type }) => type === "completed"), events };
}
function runClaudeP(box, args) {
  const run = spawnSync(claudePBin, args, { cwd: box.dir, encoding: "utf8", env: box.env, input: "", timeout: 60_000 });
  assert.equal(run.error, undefined);
  return run;
}
const stream = (box) => runClaudeP(box, ["--output-format", "stream-json", "--verbose", "--", prompt]);
/** Ask through Smithers 1.0's CLI session layer, with `executable` in place of its `claude`. */
function ask(box, executable) {
  const factory = AgentSession.makeCliSessionFactory({
    agents: undefined,
    environment: box.env,
    executables: { claude: executable },
    timeoutMs: 60_000,
    workspaceRoot: box.dir,
  });
  const run = Effect.gen(function* () {
    const session = yield* factory.open({ _tag: "AgentClaudeCode", model: "stub" });
    return yield* session.run({ prompt, purpose: "lint" });
  });
  return Effect.runPromise(Effect.result(run));
}
/** Write an executable that runs claude-p without the three flags it rejects. */
function withoutRejectedFlags(box) {
  const file = path.join(box.dir, "claude-p-lenient");
  const rejected = "-p|--safe-mode|--no-session-persistence";
  const drop = `for a do shift; case $a in ${rejected}) ;; *) set -- "$@" "$a" ;; esac; done`;
  fs.writeFileSync(file, `#!/bin/sh\n${drop}\nexec '${claudePBin}' "$@"\n`, { mode: 0o755 });
  return file;
}
/** Feed captured lines to an agent's interpreter the way BaseCliAgent does, and return how it completed. */
function interpret(Agent, stdout, exitCode = 0) {
  const interpreter = new Agent({ inheritEnv: false }).createOutputInterpreter();
  const events = stdout.split("\n").filter(Boolean).flatMap((line) => interpreter.onStdoutLine(line));
  return [...events, ...interpreter.onExit({ exitCode })].findLast(({ type }) => type === "completed");
}
const editEnvelope = (stdout, edit) => {
  const lines = stdout.trimEnd().split("\n");
  const envelope = JSON.parse(lines.pop());
  edit(envelope);
  return `${[...lines, JSON.stringify(envelope)].join("\n")}\n`;
};
const sha256 = (text) => createHash("sha256").update(text).digest("hex");

test("the binary and every Smithers package are the versions this suite pins", () => {
  assert.ok(fs.existsSync(claudePBin), `no claude-p at ${claudePBin}: run \`zig build\` or set CLAUDE_P_BIN`);
  const version = runClaudeP(sandbox(), ["--version"]).stdout.trim();
  assert.equal(version, `claude-p ${readJson(repoRoot, "package.json").version}`);
  for (const [name, pin] of Object.entries(readJson(here, "package.json").dependencies)) {
    assert.equal(readJson(here, "node_modules", name, "package.json").version, pin, name);
  }
  assert.deepEqual(ExternalTranscript.claudeReleases, ["2.1"]);
});

test("claude-p refuses the stock ClaudeCodeAgent argv before it starts claude", async () => {
  const box = sandbox();
  const stock = await new ClaudeCodeAgent(agentOptions(box)).buildCommand({ prompt: "hi", cwd: box.dir, options: {} });
  assert.equal(stock.args[0], "--print");
  const run = runClaudeP(box, stock.args);
  assert.equal(run.status, 2);
  assert.equal(run.stdout, "");
  assert.match(run.stderr, /--print/);
  assert.equal(fs.existsSync(box.argvLog), false);
});

test("a literal -- prompt follows its own option separator", async () => {
  const box = sandbox();
  const agent = new ClaudePAgent({ ...agentOptions(box), claudePBin });
  const { args } = await agent.buildCommand({ prompt: "--", cwd: box.dir, options: {} });
  assert.deepEqual(args.slice(-2), ["--", "--"]);
  const run = runClaudeP(box, args);
  assert.equal(run.status, 0, run.stderr);
  assert.equal(decodeStream(run.stdout).entries[0].part.text, "--");
});

test("success: generate returns claude-p's answer, usage and session", async () => {
  const box = sandbox();
  const { completed, error, events, value } = await generate(box);
  assert.equal(error, undefined);
  assert.equal(value.text, answer);
  // m1 is written twice but counted once: 2 messages, not 3 records.
  assert.equal(value.usage.inputTokens, 22);
  assert.equal(value.usage.outputTokens, 10);
  assert.equal(value.usage.inputTokenDetails.cacheReadTokens, 6);
  assert.equal(completed.length, 1);
  assert.equal(completed[0].ok, true);
  assert.equal(completed[0].resume, sessionId);
  assert.equal(completed[0].usage.cache_creation_input_tokens, 14);
  // @smthrs/agents 0.35 drops cache writes from `generate` usage; the event above still has them.
  assert.equal(value.usage.inputTokenDetails.cacheWriteTokens, undefined);
  const tool = events.find(({ action, phase }) => action?.id === "t1" && phase === "completed");
  assert.equal(tool.ok, true);
  // One-shot claude-p writes no system/init line, so Smithers never sees a `started` event.
  assert.equal(events.some(({ type }) => type === "started"), false);
  assert.equal(readJson(box.argvLog).includes("--print"), false);
  assert.deepEqual(fs.readdirSync(box.tmp).filter((name) => name.startsWith("claude-p-")), []);
});

test("success: the harness decodes the same stream once the envelope is split off", () => {
  const run = stream(sandbox());
  assert.equal(run.status, 0, run.stderr);
  const { entries, envelope } = decodeStream(run.stdout);
  assert.equal(envelope.num_turns, 2);
  assert.deepEqual(entries.map(({ role, part }) => [role, part.type, part.text ?? part.output]), [
    ["user", "prompt", prompt],
    ["assistant", "text", "Counting."],
    ["assistant", "tool", "a\nb"],
    ["assistant", "text", answer],
  ]);
  assert.ok(entries.every((entry) => entry.session_id === sessionId && entry.format_version === "claude-code/2.1"));
  // Fed whole, the decoder stops at the `result` line and still hands back every entry before it.
  const whole = ExternalTranscript.decodeClaude(ExternalTranscript.claudeStart, run.stdout);
  assert.ok(Result.isFailure(whole));
  assert.equal(whole.failure.code, "unsupported_record");
  assert.match(whole.failure.message, /result/);
  assert.deepEqual(whole.failure.decoded.entries, entries);
});

test("success: Stop can supersede stale transcript text", () => {
  const run = stream(sandbox({ stop: stopped("Updated by Stop") }));
  assert.equal(run.status, 0, run.stderr);
  const { entries, envelope } = decodeStream(run.stdout);
  assert.equal(entries.at(-1).part.text, answer);
  assert.equal(envelope.result, "Updated by Stop");
});

test("success: a finished assistant message can have no text", () => {
  const records = turn();
  records[4] = { ...records[4], ...says("m2", [], "end_turn") };
  const run = stream(sandbox({ records, stop: stopped("") }));
  assert.equal(run.status, 0, run.stderr);
  const { envelope } = decodeStream(run.stdout);
  assert.equal(envelope.result, "");
  assert.equal(envelope.num_turns, 2);
});

test("failure: an API error keeps its text only through the adapter", async () => {
  const { completed, error } = await generate(sandbox(failedTurn()));
  assert.equal(error.code, "AGENT_CLI_ERROR");
  assert.match(error.message, /529 overloaded/);
  assert.equal(completed[0].ok, false);

  const run = stream(sandbox(failedTurn()));
  assert.equal(run.status, 1);
  const { entries, envelope } = decodeStream(run.stdout);
  assert.equal(envelope.subtype, "error_during_execution");
  assert.deepEqual(entries.at(-1).part, { type: "error", message: overloaded });
  // The stock interpreter reads `error`, which the one-shot envelope does not carry.
  assert.equal(interpret(ClaudeCodeAgent, run.stdout, 1).error, "Claude run failed");
  assert.equal(interpret(ClaudePAgent, run.stdout, 1).error, overloaded);
});

test("failure: an error envelope still requires a subtype", () => {
  const run = stream(sandbox(failedTurn()));
  assert.equal(run.status, 1);
  const bytes = editEnvelope(run.stdout, (it) => void delete it.subtype);
  assert.match(interpret(ClaudePAgent, bytes, 1).error, /subtype/);
  assert.throws(() => decodeStream(bytes), /subtype/);
});

test("failure: a missing claude reaches the caller as claude-p's own message", async () => {
  const box = sandbox({ withClaude: false });
  const { error, value } = await generate(box);
  assert.equal(value, undefined);
  assert.equal(error.code, "AGENT_CLI_ERROR");
  assert.match(error.message, /claude executable not found/);
  assert.equal(fs.existsSync(box.argvLog), false);
});

test("Smithers 1.0 sessions: claude-p refuses the argv, and its json envelope is readable", async () => {
  const reply = JSON.stringify({ findings: [], note: answer });
  const records = turn();
  records[4] = { ...records[4], ...says("m2", [{ type: "text", text: reply }], "end_turn") };
  const refusedBox = sandbox({ records, stop: stopped(reply) });
  const refused = await ask(refusedBox, claudePBin);
  assert.ok(Result.isFailure(refused));
  assert.match(refused.failure.message, /exited 2: .*-p/s);
  assert.equal(fs.existsSync(refusedBox.argvLog), false);

  const box = sandbox({ records, stop: stopped(reply) });
  const read = await ask(box, withoutRejectedFlags(box));
  assert.ok(Result.isSuccess(read), String(read.failure));
  assert.equal(read.success.note, answer);

  const badBox = sandbox(failedTurn());
  const bad = await ask(badBox, withoutRejectedFlags(badBox));
  assert.ok(Result.isFailure(bad));
  assert.match(bad.failure.message, /exited 1: .*529 overloaded/s);
});

test("drift: a Claude Code release or record the harness does not know is refused, not guessed", async () => {
  const cases = [
    ["unsupported_version", turn({ version: "2.2.0" })],
    ["missing_version", turn({ version: "" })],
    ["unsupported_record", turn({ extra: [{ ...base(6), type: "new-record-kind" }] })],
    ["malformed_record", turn().map(({ uuid, ...record }) => record)],
  ];
  for (const [code, records] of cases) {
    const run = stream(sandbox({ records }));
    // claude-p forwards transcript lines as they are, so it exits 0 here.
    assert.equal(run.status, 0, run.stderr);
    assert.throws(() => decodeStream(run.stdout), { _tag: "harness/ExternalTranscriptError", code });
  }
  // The CLI-agent layer reads no `version`; it answers from the envelope and cannot see this drift.
  const { value } = await generate(sandbox({ records: turn({ version: "2.2.0" }) }));
  assert.equal(value.text, answer);
});

test("wrong data: a cut, drifted or mismatched envelope fails closed", () => {
  const { stdout } = stream(sandbox());
  const cut = `${stdout.trimEnd().split("\n").slice(0, -1).join("\n")}\n`;
  const cases = [
    ["no envelope", cut, /without a result envelope|no result envelope/],
    ["foreign session", editEnvelope(stdout, (it) => void (it.session_id = "other")), /session_id other/],
    ["renamed flag", editEnvelope(stdout, (it) => void delete it.is_error), /is_error is not a boolean/],
    ["string usage", editEnvelope(stdout, (it) => void (it.usage.input_tokens = "22")), /usage\.input_tokens/],
    ["negative usage", editEnvelope(stdout, (it) => void (it.usage.output_tokens = -1)), /usage\.output_tokens/],
    ["missing turns", editEnvelope(stdout, (it) => void delete it.num_turns), /num_turns/],
    ["missing duration", editEnvelope(stdout, (it) => void delete it.duration_ms), /duration_ms/],
    ["missing API duration", editEnvelope(stdout, (it) => void delete it.duration_api_ms), /duration_api_ms/],
    ["invalid cost", editEnvelope(stdout, (it) => void (it.total_cost_usd = null)), /total_cost_usd/],
    ["invalid denials", editEnvelope(stdout, (it) => void (it.permission_denials = {})), /permission_denials/],
    ["contradiction", editEnvelope(stdout, (it) => void (it.subtype = "error_during_execution")), /contradicts/],
  ];
  for (const [name, bytes, pattern] of cases) {
    // Each of these is a success to the stock interpreter.
    assert.equal(interpret(ClaudeCodeAgent, bytes).ok, true, name);
    const completed = interpret(ClaudePAgent, bytes);
    assert.equal(completed.ok, false, name);
    assert.match(completed.error, pattern, name);
    assert.throws(() => decodeStream(bytes), pattern, name);
  }
  assert.throws(() => decodeStream(stdout.slice(0, -1)), /ends mid-line/);
});

test("reproducibility: repeated runs differ only in duration_ms", (t) => {
  const count = Number(process.env.INTEROP_RUNS ?? 5);
  assert.ok(Number.isSafeInteger(count) && count >= 2, "INTEROP_RUNS must be an integer of at least 2");
  const raw = new Set();
  const stable = new Set();
  const decoded = new Set();
  for (let i = 0; i < count; i++) {
    const { status, stdout, stderr } = stream(sandbox());
    assert.equal(status, 0, stderr);
    raw.add(sha256(stdout));
    stable.add(sha256(editEnvelope(stdout, (it) => {
      assert.ok(Number.isSafeInteger(it.duration_ms) && it.duration_ms >= 0);
      it.duration_ms = 0;
    })));
    decoded.add(sha256(JSON.stringify(decodeStream(stdout).entries)));
  }
  t.diagnostic(`runs=${count} raw=${raw.size} without_duration_ms=${stable.size} decoded=${decoded.size}`);
  t.diagnostic(`stream sha256 ${[...stable]}`);
  t.diagnostic(`entries sha256 ${[...decoded]}`);
  assert.equal(stable.size, 1);
  assert.equal(decoded.size, 1);
});
