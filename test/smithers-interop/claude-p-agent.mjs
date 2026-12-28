// Example glue between claude-p and Smithers. Two public Smithers APIs read the
// same `--output-format stream-json --verbose` bytes:
//   - ClaudePAgent: `ClaudeCodeAgent` from @smthrs/agents 0.35 (the CLI-agent layer).
//   - decodeStream: `ExternalTranscript.decodeClaude` from @smthrs/harness 1.0 rc.
import { ClaudeCodeAgent } from "@smthrs/agents";
import { ExternalTranscript } from "@smthrs/harness";
import { Result } from "effect";

const usageFields = [
  "input_tokens",
  "output_tokens",
  "cache_read_input_tokens",
  "cache_creation_input_tokens",
];

function isCount(value) {
  return Number.isSafeInteger(value) && value >= 0;
}

function parseObject(line) {
  try {
    const value = JSON.parse(line);
    return value !== null && typeof value === "object" && !Array.isArray(value) ? value : undefined;
  } catch {
    return undefined;
  }
}

/** Say how a `result` line departs from claude-p's documented envelope (SPEC.md §7.1), if it does. */
export function envelopeProblem(envelope, transcriptSession) {
  if (typeof envelope.is_error !== "boolean") return "is_error is not a boolean";
  if (typeof envelope.result !== "string") return "result is not a string";
  if (typeof envelope.session_id !== "string") return "session_id is not a string";
  if (typeof envelope.subtype !== "string") return "subtype is not a string";
  if ((envelope.subtype === "success") === envelope.is_error) return "subtype contradicts is_error";
  for (const field of ["num_turns", "duration_ms", "duration_api_ms"]) {
    if (!isCount(envelope[field])) return `${field} is not a nonnegative integer`;
  }
  if (!Number.isFinite(envelope.total_cost_usd)) return "total_cost_usd is not a finite number";
  if (!Array.isArray(envelope.permission_denials)) return "permission_denials is not an array";
  const badUsage = usageFields.find((field) => !isCount(envelope.usage?.[field]));
  if (badUsage !== undefined) return `usage.${badUsage} is not a nonnegative integer`;
  if (transcriptSession !== undefined && envelope.session_id !== transcriptSession) {
    return `session_id ${envelope.session_id} is not the transcript's ${transcriptSession}`;
  }
  return undefined;
}

/**
 * Smithers' Claude Code agent, run through claude-p. It changes three things:
 * the argv claude-p would reject, the error text the stock interpreter drops,
 * and the missing or drifted `result` line the stock interpreter accepts.
 */
export class ClaudePAgent extends ClaudeCodeAgent {
  #bin;

  constructor({ claudePBin = "claude-p", ...options } = {}) {
    super(options);
    this.#bin = claudePBin;
  }

  async buildCommand(params) {
    const spec = await super.buildCommand(params);
    // claude-p is always headless and exits 2 on --print.
    const args = spec.args[0] === "--print" ? spec.args.slice(1) : [...spec.args];
    // Without `--`, claude-p reads a prompt that starts with a dash as a flag.
    // The last argument is the prompt, which can itself be "--".
    if (params.prompt && !args.slice(0, -1).includes("--")) args.splice(-1, 0, "--");
    return { ...spec, command: this.#bin, args };
  }

  createOutputInterpreter() {
    const base = super.createOutputInterpreter();
    let session;
    let sawEnvelope = false;
    return {
      ...base,
      onStdoutLine: (line) => {
        const row = parseObject(line);
        if (row?.type !== "result") {
          if (typeof row?.sessionId === "string") session ??= row.sessionId;
          return base.onStdoutLine(line);
        }
        sawEnvelope = true;
        const problem = envelopeProblem(row, session);
        if (problem !== undefined) {
          const error = `claude-p result envelope: ${problem}`;
          return base.onStdoutLine(JSON.stringify({ ...row, is_error: true, error }));
        }
        // claude-p puts a failed turn's text in `result`; the interpreter reads only `error`.
        if (row.is_error && row.error === undefined && row.result !== "") {
          return base.onStdoutLine(JSON.stringify({ ...row, error: row.result }));
        }
        return base.onStdoutLine(line);
      },
      onExit: (exit) => {
        if (sawEnvelope || (exit.exitCode ?? 0) !== 0) return base.onExit(exit);
        const error = "claude-p exited 0 without a result envelope";
        return [{ type: "completed", engine: this.cliEngine, ok: false, error, resume: session }];
      },
    };
  }
}

/**
 * Decode a finished one-shot stream. The transcript decoder knows no `result`
 * record, so the envelope is split off first and checked against the transcript session.
 * Throws the decoder's tagged error, or an Error naming the disagreement.
 */
export function decodeStream(stdout) {
  if (!stdout.endsWith("\n")) throw new Error("claude-p stream ends mid-line");
  const lines = stdout.slice(0, -1).split("\n");
  const envelope = parseObject(lines.pop());
  if (envelope?.type !== "result") throw new Error("claude-p stream has no result envelope");
  const transcript = lines.map((line) => `${line}\n`).join("");
  const decoded = ExternalTranscript.decodeClaude(ExternalTranscript.claudeStart, transcript);
  if (Result.isFailure(decoded)) throw decoded.failure;
  const { entries, state } = decoded.success;
  const problem = envelopeProblem(envelope, state.session);
  if (problem !== undefined) throw new Error(`claude-p result envelope: ${problem}`);
  // Stop can override stale transcript text, and a finished message may have no text.
  // Keep the decoded entries intact and use envelope.result as the final answer.
  return { entries, envelope };
}
