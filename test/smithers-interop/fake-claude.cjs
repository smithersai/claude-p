// Offline stand-in for the interactive `claude` TUI. It calls no model and opens
// no socket. It speaks only the parts of the interface claude-p drives: raw PTY
// input with bracketed paste, `--settings` hooks, and an on-disk transcript.
//
// FAKE_CLAUDE_SCENARIO names a JSON file: { transcript, records, stop, argvLog }.
// The string "$PROMPT" inside a record becomes the prompt that was pasted.
const { spawnSync } = require("node:child_process");
const fs = require("node:fs");

const argv = process.argv.slice(2);
const scenario = JSON.parse(fs.readFileSync(process.env.FAKE_CLAUDE_SCENARIO, "utf8"));
fs.writeFileSync(scenario.argvLog, JSON.stringify(argv));

const settings = JSON.parse(argv[argv.indexOf("--settings") + 1]);
function hook(event, payload) {
  const { command } = settings.hooks[event][0].hooks[0];
  const run = spawnSync("/bin/sh", ["-c", command], { input: JSON.stringify(payload) });
  if (run.status !== 0) throw new Error(`${event} hook exited ${run.status}: ${run.stderr}`);
}

const common = { session_id: scenario.sessionId, transcript_path: scenario.transcript };
const pasteStart = "\x1b[200~";
const pasteEnd = "\x1b[201~";
let input = "";
let submitted = false;

process.stdin.setRawMode(true);
process.stdin.setEncoding("utf8");
process.stdin.on("data", (chunk) => {
  input += chunk;
  const end = input.indexOf(pasteEnd);
  if (submitted || end < 0 || input.indexOf("\r", end) < 0) return;
  submitted = true;
  const prompt = input.slice(input.indexOf(pasteStart) + pasteStart.length, end);
  hook("UserPromptSubmit", { ...common, prompt });
  const quoted = JSON.stringify(prompt).slice(1, -1);
  const lines = scenario.records.map((record) => JSON.stringify(record).replaceAll("$PROMPT", () => quoted));
  fs.appendFileSync(scenario.transcript, lines.map((line) => `${line}\n`).join(""));
  hook(scenario.stop.event, { ...common, ...scenario.stop.payload });
});

fs.writeFileSync(scenario.transcript, "");
process.stdout.write("Ready");
hook("SessionStart", common);
