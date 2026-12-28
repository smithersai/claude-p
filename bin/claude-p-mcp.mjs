#!/usr/bin/env node
// Zero-dependency MCP JSON-RPC 2.0 stdio server for `claude-p`.
// Requires Node >= 18 and exposes one-shot runs, long-lived NDJSON daemon
// sessions, verified CLI/protocol help, and SKILL/SPEC resources.

import { spawn } from "node:child_process";
import fs from "node:fs";
import { createRequire } from "node:module";
import os from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "..");

const SUPPORTED_PROTOCOL_VERSIONS = ["2025-06-18", "2025-03-26", "2024-11-05"];
const DEFAULT_PROTOCOL_VERSION = "2025-03-26";

const MAX_RPC_BUFFER_BYTES = 20 * 1024 * 1024;
const MAX_PROMPT_BYTES = 16 * 1024 * 1024;
// Linux fails exec with E2BIG for any argv string of 128 KiB or more, and macOS
// caps argv plus the environment at 1 MiB. Larger prompts go over stdin.
const MAX_ARGV_PROMPT_BYTES = 64 * 1024;
const MAX_STDOUT_BYTES = 4 * 1024 * 1024;
const MAX_STDERR_BYTES = 256 * 1024;
const MAX_DAEMON_STDERR_BYTES = 64 * 1024;
const MAX_DAEMON_LINE_BYTES = 16 * 1024 * 1024;
const SESSION_END_ERRORS = new Set([
  "claude_not_found", "spawn_failed", "unexpected_startup_dialog", "prompt_truncated",
  "child_exited", "session_start_timeout", "idle_timeout", "transcript_stalled",
]);
const MAX_TURN_EVENTS = 200;
const MAX_TURN_EVENTS_BYTES = 512 * 1024;
const MAX_TOOL_STDERR_CHARS = 16384;
const MAX_EXTRA_ARGS = 64;
const MAX_EXTRA_ARG_BYTES = 8192;
const MAX_DAEMONS = 16;
const INTERRUPT_FRAME = '{"type":"interrupt"}\n';
const INTERRUPT_REPEAT_MS = 250;
// Covers the daemon's resume settle (6 s) plus its interrupt window (1.5 s).
const DRAIN_BASE_MS = 10_000;
// The daemon reads stdin in 4 KiB steps, so a large prompt delays the interrupt.
const DRAIN_PROMPT_BYTES_PER_MS = 200;
// `type:"error"` reasons that reject a stdin line, so the prompt on it gets no result.
// Any other reason, such as `fifo_line_too_large`, leaves the running turn alone.
const REJECTED_INPUT_ERRORS = new Set([
  "invalid_json",
  "unsupported_frame_type",
  "invalid_user_message",
  "unsupported_content_block",
  "stdin_line_too_large",
  "queue_full",
]);

const SESSION_NAME_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/;

const REJECTED_CLAUDE_P_FLAGS = new Set([
  "-p",
  "--print",
  "--settings",
  "--bare",
  "--safe-mode",
  "--no-session-persistence",
  "--input-format",
  "--json-schema",
  "--max-budget-usd",
  "--max-turns",
  "--fallback-model",
  "--include-partial-messages",
  "--forward-subagent-text",
  "--replay-user-messages",
  "--verbose-thinking",
]);

const RESERVED_WRAPPER_FLAGS = new Set([
  "--output-format",
  "--cwd",
  "--input-file",
  "--extra-hook",
  "--setting-json",
]);

// Flags whose next token is always free text, so it may start with "-".
const PROMPT_VALUE_FLAGS = new Set(["--system-prompt", "--append-system-prompt"]);

const DANGEROUS_BARE_FLAGS = new Set([
  "--dangerously-skip-permissions",
  "--allow-dangerously-skip-permissions",
  "--dangerously-load-development-channels",
]);

function readPackageVersion() {
  try {
    const pkg = JSON.parse(fs.readFileSync(path.join(REPO_ROOT, "package.json"), "utf8"));
    if (typeof pkg.version === "string" && pkg.version.length > 0) return pkg.version;
  } catch {
    // Fallback below if package.json cannot be read.
  }
  return "0.2.0";
}

const PACKAGE_VERSION = readPackageVersion();

// ---------------------------------------------------------------------------
// Binary and resource resolution
// ---------------------------------------------------------------------------

function resolveClaudePBinary() {
  const override = process.env.CLAUDE_P_BIN;
  if (typeof override === "string" && override.trim().length > 0) {
    return { command: override.trim(), prefixArgs: [] };
  }
  const siblingShim = path.join(__dirname, "claude-p.js");
  if (fs.existsSync(siblingShim)) {
    // Escalation must reach the native process. A shim cannot forward SIGKILL.
    const { binaryPath } = createRequire(import.meta.url)(siblingShim);
    return { command: binaryPath(), prefixArgs: [] };
  }
  return { command: "claude-p", prefixArgs: [] };
}

function readResourceFile(candidates, label) {
  for (const rel of candidates) {
    const full = path.join(REPO_ROOT, rel);
    if (fs.existsSync(full)) {
      return fs.readFileSync(full, "utf8");
    }
  }
  throw new Error(`${label} file not found in package root`);
}

// ---------------------------------------------------------------------------
// Security: validation, flag sanitization, env hygiene, and secret redaction
// ---------------------------------------------------------------------------

function isPlainObject(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function assertNoNul(value, label) {
  if (value.includes("\0")) {
    throw new Error(`${label} must not contain NUL bytes`);
  }
}

function validateCwd(cwd) {
  if (cwd === undefined || cwd === null) return undefined;
  if (typeof cwd !== "string" || cwd.trim().length === 0) {
    throw new Error("cwd must be a non-empty string path");
  }
  assertNoNul(cwd, "cwd");
  const resolved = path.resolve(cwd);
  let stat;
  try {
    stat = fs.statSync(resolved);
  } catch (err) {
    throw new Error(`cwd does not exist or is inaccessible: ${resolved} (${err.code ?? err.message})`);
  }
  if (!stat.isDirectory()) {
    throw new Error(`cwd is not a directory: ${resolved}`);
  }
  return resolved;
}

function validateTokenString(value, label, { allowSpaces = false } = {}) {
  if (value === undefined || value === null) return undefined;
  if (typeof value !== "string" || value.trim().length === 0) {
    throw new Error(`${label} must be a non-empty string`);
  }
  assertNoNul(value, label);
  if (value.length > 256) {
    throw new Error(`${label} exceeds 256 characters`);
  }
  if (value.startsWith("-")) {
    throw new Error(`${label} must not start with '-'`);
  }
  if (!allowSpaces && /\s/.test(value)) {
    throw new Error(`${label} must not contain whitespace`);
  }
  return value;
}

function validateSessionName(name) {
  if (typeof name !== "string" || !SESSION_NAME_RE.test(name)) {
    throw new Error("sessionName must match /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/");
  }
  return name;
}

function validateTimeoutSec(value, defaultSec, { min = 1, max = 3600, label = "timeoutSec" } = {}) {
  if (value === undefined || value === null) return defaultSec;
  if (typeof value !== "number" || !Number.isFinite(value)) {
    throw new Error(`${label} must be a finite number`);
  }
  if (value < min || value > max) {
    throw new Error(`${label} must be between ${min} and ${max}`);
  }
  return value;
}

function validatePromptText(value, label, { required = false } = {}) {
  if (value === undefined || value === null) {
    if (required) throw new Error(`${label} is required`);
    return undefined;
  }
  if (typeof value !== "string") {
    throw new Error(`${label} must be a string`);
  }
  assertNoNul(value, label);
  if (required && value.length === 0) {
    throw new Error(`${label} must be a non-empty string`);
  }
  if (Buffer.byteLength(value, "utf8") > MAX_PROMPT_BYTES) {
    throw new Error(`${label} exceeds the 16 MiB limit`);
  }
  return value;
}

// Decide how one-shot text reaches claude-p. Large prompts are joined with `stdin`
// the way claude-p joins piped stdin and a positional PROMPT.
function planPromptDelivery(prompt, stdinText) {
  const stdin = stdinText ?? "";
  if (!prompt) return { promptArgs: [], stdin };
  if (Buffer.byteLength(prompt, "utf8") <= MAX_ARGV_PROMPT_BYTES) return { promptArgs: ["--", prompt], stdin };
  // The CLI trims trailing CR/LF only when reading the prompt from stdin.
  if (prompt.endsWith("\r") || prompt.endsWith("\n")) {
    throw new Error("Large prompt with trailing CR or LF cannot be sent exactly over stdin");
  }
  let end = stdin.length;
  while (end > 0 && (stdin[end - 1] === "\n" || stdin[end - 1] === "\r")) end -= 1;
  const combined = end > 0 ? `${stdin.slice(0, end)}\n\n${prompt}` : prompt;
  return { promptArgs: [], stdin: validatePromptText(combined, "stdin and prompt combined") };
}

function isRejectedFlag(arg) {
  const name = arg.split("=", 1)[0];
  if (REJECTED_CLAUDE_P_FLAGS.has(name)) return true;
  if (name.length > 2 && name.startsWith("-") && !name.startsWith("--") && name.slice(1).includes("p")) {
    return true;
  }
  return false;
}

function sanitizeExtraArgs(extraArgs, { dangerouslySkipPermissions = false } = {}) {
  if (extraArgs === undefined || extraArgs === null) {
    return { args: [], strippedFlags: [] };
  }
  if (!Array.isArray(extraArgs)) {
    throw new Error("extraArgs must be an array of strings");
  }
  if (extraArgs.length > MAX_EXTRA_ARGS) {
    throw new Error(`extraArgs exceeds maximum of ${MAX_EXTRA_ARGS} items`);
  }
  const clean = [];
  const strippedFlags = [];
  let promptValueNext = false;

  for (let i = 0; i < extraArgs.length; i += 1) {
    const raw = extraArgs[i];
    if (typeof raw !== "string") {
      throw new Error(`extraArgs[${i}] must be a string`);
    }
    assertNoNul(raw, `extraArgs[${i}]`);
    if (Buffer.byteLength(raw, "utf8") > MAX_EXTRA_ARG_BYTES) {
      throw new Error(`extraArgs[${i}] exceeds ${MAX_EXTRA_ARG_BYTES} bytes`);
    }
    if (raw === "--") {
      throw new Error("extraArgs cannot contain end-of-options marker '--'");
    }
    const name = raw.split("=", 1)[0];
    const isPromptValue = promptValueNext;
    promptValueNext = !isPromptValue && PROMPT_VALUE_FLAGS.has(raw);

    // claude-p rejects these flags itself, so skipping a prompt value here is safe.
    if (!isPromptValue && isRejectedFlag(raw)) {
      throw new Error(`extraArgs contains flag rejected by claude-p: ${name}`);
    }
    if (RESERVED_WRAPPER_FLAGS.has(name)) {
      throw new Error(`extraArgs cannot set wrapper-managed flag: ${name}`);
    }

    if (DANGEROUS_BARE_FLAGS.has(name)) {
      const canKeep =
        dangerouslySkipPermissions &&
        (name === "--dangerously-skip-permissions" || name === "--allow-dangerously-skip-permissions");
      if (!canKeep) {
        strippedFlags.push(raw);
        continue;
      }
    }

    if (name === "--permission-mode") {
      const hasInline = raw.includes("=");
      const val = hasInline ? raw.slice(raw.indexOf("=") + 1) : extraArgs[i + 1];
      if (val === "bypassPermissions" && !dangerouslySkipPermissions) {
        strippedFlags.push(hasInline ? raw : `${raw} ${val}`);
        if (!hasInline) i += 1;
        continue;
      }
    }

    clean.push(raw);
  }

  return { args: clean, strippedFlags };
}

function buildSanitizedChildEnv() {
  const env = { ...process.env };
  delete env.CLAUDE_P_FIFO;
  return env;
}

const SECRET_ENV_KEY_RE = /(?:^|_)(?:KEY|TOKEN|SECRET|PASSWORD|PASSWD|CREDENTIAL|AUTH)(?:$|_)/i;
const GENERIC_SECRET_PATTERNS = [
  /\bsk-ant-[A-Za-z0-9_-]{8,}/g,
  /\bsk-[A-Za-z0-9_-]{16,}/g,
  /\bgh[pousr]_[A-Za-z0-9]{12,}/g,
  /\bgithub_pat_[A-Za-z0-9_]{12,}/g,
  /\bBearer\s+[A-Za-z0-9._-]{16,}/g,
];

function redactSecrets(text) {
  if (typeof text !== "string" || text.length === 0) return "";
  let out = text;
  for (const [key, val] of Object.entries(process.env)) {
    if (!SECRET_ENV_KEY_RE.test(key)) continue;
    if (typeof val !== "string" || val.length < 8) continue;
    if (val.startsWith("/") || val === "localhost") continue;
    if (out.includes(val)) {
      out = out.split(val).join("[REDACTED]");
    }
  }
  for (const re of GENERIC_SECRET_PATTERNS) {
    out = out.replace(re, "[REDACTED]");
  }
  return out;
}

function trimStderr(text) {
  const redacted = redactSecrets(text).trim();
  if (redacted.length <= MAX_TOOL_STDERR_CHARS) return redacted;
  return `${redacted.slice(0, MAX_TOOL_STDERR_CHARS)}\n...[stderr truncated]`;
}

// The tail is cut at its front, possibly inside a secret. Redact what is whole,
// then keep only the newest text so the cut edge is never shown.
function trimStderrTail(text) {
  const redacted = redactSecrets(text).trim();
  if (redacted.length <= MAX_TOOL_STDERR_CHARS) return redacted;
  return `[stderr truncated]...\n${redacted.slice(-MAX_TOOL_STDERR_CHARS)}`;
}

function createBoundedCollector(maxBytes) {
  const chunks = [];
  let bytes = 0;
  let truncated = false;
  return {
    push(chunk) {
      const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
      if (bytes >= maxBytes) {
        truncated = true;
        return;
      }
      const remaining = maxBytes - bytes;
      if (buf.length > remaining) {
        chunks.push(buf.subarray(0, remaining));
        bytes += remaining;
        truncated = true;
      } else {
        chunks.push(buf);
        bytes += buf.length;
      }
    },
    get truncated() {
      return truncated;
    },
    get bytes() {
      return bytes;
    },
    toString() {
      return Buffer.concat(chunks, bytes).toString("utf8");
    },
  };
}

// ---------------------------------------------------------------------------
// Verified help reference
// ---------------------------------------------------------------------------

const HELP_SECTIONS = {
  cli: [
    "# claude-p CLI Usage",
    "",
    "Usage:",
    "  claude-p [OPTIONS] [PROMPT]",
    "  claude-p daemon [OPTIONS]",
    "",
    "Prompt sources: positional PROMPT, --input-file <path> (not both), or piped stdin (up to 16 MiB).",
    "With both PROMPT and piped stdin, sends `<stdin>\\n\\n<PROMPT>` (3 s first-byte grace on silent pipe).",
    "",
    "Key options (every value flag also accepts --option=<value>):",
    "  --output-format <fmt>               text | json | stream-json (default: text, stream-json requires --verbose)",
    "  --model <name>                      Forwarded to claude --model",
    "  --allowedTools <rule>...            Repeatable variadic allow rules (alias --allowed-tools)",
    "  --disallowedTools <rule>...         Repeatable variadic deny rules (alias --disallowed-tools)",
    "  --permission-mode <mode>            acceptEdits|auto|bypassPermissions|manual|default|dontAsk|plan",
    "  --dangerously-skip-permissions      Bypass permission prompts",
    "  --system-prompt <text>              Override default system prompt",
    "  --append-system-prompt <text>       Append to default system prompt",
    "  --add-dir <dir>...                  Additional allowed directories (repeatable, variadic)",
    "  --mcp-config <cfg>...               MCP server config files or JSON (repeatable, variadic)",
    "  --setting-sources <list>            Comma-separated: user,project,local",
    "  --resume, -r <id>                   Resume a prior session by ID",
    "  --continue, -c                      Continue the most recent session",
    "  --session-id <uuid>                 Force a specific session UUID",
    "  --name, -n <name>                   Session display name",
    "  --cwd <path>                        Working directory for claude",
    "  --input-file <path>                 Read prompt from file (one-shot only)",
    "  --verbose                           Required with --output-format stream-json",
    "  --timeout <seconds>                 One-shot wall cap or daemon SessionStart deadline (default: 300, 0 disables)",
    "  --idle-timeout <seconds>            Daemon busy PTY silence watchdog (default: 180, 0 disables)",
    "  --transcript-idle-timeout <seconds> Transcript growth watchdog in both modes (default: 600, 0 disables)",
    "  --extra-hook <Event>=<cmd>          Append hook command to generated inline --settings (repeatable)",
    "  --setting-json <json>               Merge JSON object into inline --settings (hooks key excluded)",
    "  --debug                             Emit timestamped diagnostics and daemon [pty-trace] to stderr",
    "  --                                  End of options, remaining token is PROMPT",
    "",
    "Rejected flags (exit 2, including <flag>=<value> and bundled -p):",
    "  -p, --print, --settings, --bare, --safe-mode, --no-session-persistence,",
    "  --input-format, --json-schema, --max-budget-usd, --max-turns, --fallback-model,",
    "  --include-partial-messages, --forward-subagent-text, --replay-user-messages, --verbose-thinking",
  ].join("\n"),

  daemon: [
    "# claude-p Daemon NDJSON Protocol",
    "",
    "Command: claude-p daemon [OPTIONS] (always outputs stream-json, rejects PROMPT and --input-file).",
    "",
    "Stdin frames (client -> daemon, max 16 MiB per line, queue cap 64 prompts / 64 MiB):",
    '  {"type":"user","message":{"role":"user","content":"..."}}   Queue and submit prompt when idle',
    '  {"type":"ping"}                                             Immediate {"type":"pong","ts":<unix_ms>}',
    '  {"type":"interrupt"}                                        Send ESC while busy (1.5 s Stop window)',
    "  EOF (close stdin)                                           Drain queued turns, terminate claude, exit 0",
    "",
    "Stdout frames (daemon -> client):",
    '  {"type":"system","subtype":"init","session_id":"..."}       Emitted once on SessionStart',
    "  Raw session transcript JSONL lines                          Streamed live as claude flushes them",
    '  {"type":"result",...}                                       Per-turn summary envelope on confirmed Stop',
    '  {"type":"pong","ts":<unix_ms>}                              Reply to ping',
    '  {"type":"error","error":"<reason>"}                         Protocol error (session stays open)',
    '  {"type":"result","subtype":"error|error_during_execution|interrupted","error":"<reason>",...}',
    "",
    "Watchdogs (all exit 124 with structured error result frame):",
    "  --timeout (300 s): session_start_timeout",
    "  --idle-timeout (180 s): idle_timeout (busy PTY silence)",
    "  --transcript-idle-timeout (600 s): transcript_stalled (busy transcript stall)",
  ].join("\n"),

  "exit-codes": [
    "# claude-p Exit Codes",
    "",
    "  0         Success (is_error: false) or clean daemon shutdown on EOF",
    "  1         Assistant error (is_error: true, including StopFailure)",
    "  2         CLI usage/rejected flag error, missing binary, PermissionPromptBlocked, InvalidCwd,",
    "            PromptNotAccepted, PromptTruncated, TranscriptUnavailable, UnexpectedStartupDialog,",
    "            or daemon fatal startup/session error",
    "  124       Timeout: SessionStartTimeout, StopTimeout, TranscriptStalled, session_start_timeout,",
    "            idle_timeout, or transcript_stalled",
    "  128+sig   Terminated by SIGINT (130), SIGTERM (143), or SIGHUP (129) after cleanup",
  ].join("\n"),

  mcp: [
    "# claude-p-mcp Local Stdio MCP Server",
    "",
    "Tools:",
    "  claude_p_run              One-shot prompt via `claude-p --output-format json`",
    "  claude_p_daemon_start     Start a named `claude-p daemon` session and wait for init",
    "  claude_p_daemon_send      Send a follow-up turn to an active daemon session",
    "  claude_p_daemon_interrupt Send interrupt frame to a busy daemon session",
    "  claude_p_daemon_list      List daemon sessions managed by this MCP server",
    "  claude_p_daemon_stop      Close stdin cleanly and stop a daemon session",
    "  claude_p_help             Return verified CLI, daemon, exit-code, and MCP reference",
    "",
    "Resources:",
    "  claude-p://skill          Embedded SKILL.md agent guide",
    "  claude-p://spec           Full SPEC.md technical specification",
    "",
    "Environment:",
    "  CLAUDE_P_BIN              Optional path to a custom claude-p binary (defaults to sibling bin/claude-p.js)",
  ].join("\n"),
};

// ---------------------------------------------------------------------------
// One-shot execution (`claude_p_run`)
// ---------------------------------------------------------------------------

function parseLastJsonObject(stdoutText) {
  const trimmed = stdoutText.trim();
  if (!trimmed) return null;
  try {
    const parsed = JSON.parse(trimmed);
    if (isPlainObject(parsed)) return parsed;
  } catch {
    // Fall through to line-by-line scan.
  }
  const lines = trimmed.split(/\r?\n/);
  for (let i = lines.length - 1; i >= 0; i -= 1) {
    const line = lines[i].trim();
    if (!line.startsWith("{")) continue;
    try {
      const parsed = JSON.parse(line);
      if (isPlainObject(parsed)) return parsed;
    } catch {
      // Continue scanning upward.
    }
  }
  return null;
}

function summarizeEnvelope(envelope) {
  if (!isPlainObject(envelope)) return {};
  return {
    result: typeof envelope.result === "string" ? envelope.result : "",
    sessionId: typeof envelope.session_id === "string" ? envelope.session_id : null,
    subtype: typeof envelope.subtype === "string" ? envelope.subtype : null,
    isError: Boolean(envelope.is_error),
    error: typeof envelope.error === "string" ? envelope.error : null,
    durationMs: typeof envelope.duration_ms === "number" ? envelope.duration_ms : null,
    durationApiMs: typeof envelope.duration_api_ms === "number" ? envelope.duration_api_ms : null,
    numTurns: typeof envelope.num_turns === "number" ? envelope.num_turns : null,
    totalCostUsd: typeof envelope.total_cost_usd === "number" ? envelope.total_cost_usd : null,
    usage: isPlainObject(envelope.usage) ? envelope.usage : null,
    permissionDenials: Array.isArray(envelope.permission_denials) ? envelope.permission_denials : [],
  };
}

// Live `claude_p_run` children, stopped when the server receives a signal.
const oneShotChildren = new Set();

async function handleClaudePRun(rawArgs, { signal: cancelSignal } = {}) {
  if (shuttingDown) throw new Error("claude-p-mcp is shutting down");
  const args = rawArgs ?? {};
  if (!isPlainObject(args)) throw new Error("arguments must be an object");

  const prompt = validatePromptText(args.prompt, "prompt");
  const stdinText = validatePromptText(args.stdin, "stdin");
  if ((!prompt || prompt.length === 0) && (!stdinText || stdinText.length === 0)) {
    throw new Error("Provide a non-empty prompt or stdin");
  }

  const cwd = validateCwd(args.cwd);
  const model = validateTokenString(args.model, "model");
  const resume = validateTokenString(args.resume, "resume");
  const continueSession = Boolean(args.continueSession);
  if (resume && continueSession) {
    throw new Error("resume and continueSession cannot be used together");
  }
  const dangerouslySkipPermissions = Boolean(args.dangerouslySkipPermissions);
  const timeoutSec = validateTimeoutSec(args.timeoutSec, 300, { min: 0.1, max: 3600 });
  const { args: extraArgs, strippedFlags } = sanitizeExtraArgs(args.extraArgs, {
    dangerouslySkipPermissions,
  });

  const cliArgs = ["--output-format", "json", "--timeout", String(Math.ceil(timeoutSec))];
  if (cwd) cliArgs.push("--cwd", cwd);
  if (model) cliArgs.push("--model", model);
  if (resume) cliArgs.push("--resume", resume);
  if (continueSession) cliArgs.push("--continue");
  if (dangerouslySkipPermissions) cliArgs.push("--dangerously-skip-permissions");
  const delivery = planPromptDelivery(prompt, stdinText);
  cliArgs.push(...extraArgs, ...delivery.promptArgs);

  const bin = resolveClaudePBinary();
  const hasStdin = delivery.stdin.length > 0;

  return new Promise((resolve) => {
    const stdoutBuf = createBoundedCollector(MAX_STDOUT_BYTES);
    const stderrBuf = createBoundedCollector(MAX_STDERR_BYTES);
    let settled = false;
    let timedOut = false;
    let killTimer = null;

    const child = spawn(bin.command, [...bin.prefixArgs, ...cliArgs], {
      cwd: cwd ?? process.cwd(),
      env: buildSanitizedChildEnv(),
      stdio: [hasStdin ? "pipe" : "ignore", "pipe", "pipe"],
    });
    boundInheritedPipes(child);
    oneShotChildren.add(child);
    child.once("exit", () => oneShotChildren.delete(child));

    const timeoutMs = Math.ceil(timeoutSec * 1000);
    const hardGraceMs = Math.min(2000, Math.max(250, Math.round(timeoutMs * 0.25)));
    const watchdog = setTimeout(() => {
      timedOut = true;
      try {
        child.kill("SIGTERM");
      } catch {
        // Ignore if already exited.
      }
      killTimer = setTimeout(() => {
        try {
          child.kill("SIGKILL");
        } catch {
          // Ignore if already exited.
        }
      }, 1500);
      killTimer.unref();
    }, timeoutMs + hardGraceMs);
    watchdog.unref();

    function finish(payload, isError) {
      if (settled) return;
      settled = true;
      clearTimeout(watchdog);
      if (killTimer) clearTimeout(killTimer);
      resolve(makeToolResult(payload, isError));
    }

    // The caller drops the response of a cancelled request, so only wait for the child.
    cancelSignal?.addEventListener(
      "abort",
      () => {
        void stopOneShotChild(child).then(() => finish({ ok: false, error: "cancelled" }, true));
      },
      { once: true },
    );

    child.stdout.on("data", (chunk) => stdoutBuf.push(chunk));
    child.stderr.on("data", (chunk) => stderrBuf.push(chunk));

    if (hasStdin && child.stdin) {
      child.stdin.on("error", () => {});
      child.stdin.end(delivery.stdin, "utf8");
    }

    child.on("error", (err) => {
      if (child.pid === undefined) oneShotChildren.delete(child);
      finish(
        {
          ok: false,
          exitCode: 2,
          timedOut: false,
          error: `Failed to spawn claude-p: ${redactSecrets(err.message)}`,
          stderr: trimStderr(stderrBuf.toString()),
          strippedFlags,
        },
        true,
      );
    });

    child.on("close", (code, signal) => {
      const stdoutRaw = stdoutBuf.toString();
      const stderrClean = trimStderr(stderrBuf.toString());
      const envelope = parseLastJsonObject(stdoutRaw);
      const summary = summarizeEnvelope(envelope);
      const exitCode = timedOut ? 124 : (code ?? (signal ? 128 + (os.constants.signals[signal] ?? 15) : 2));
      const isError = timedOut || exitCode !== 0 || Boolean(summary.isError) || !envelope;

      const payload = {
        ok: !isError,
        exitCode,
        signal: signal ?? null,
        // claude-p enforces --timeout itself and exits 124 before the watchdog above fires.
        timedOut: exitCode === 124,
        ...summary,
        envelope: envelope ?? null,
        rawStdout: envelope ? undefined : redactSecrets(stdoutRaw).slice(0, MAX_TOOL_STDERR_CHARS),
        stderr: stderrClean,
        stdoutTruncated: stdoutBuf.truncated,
        stderrTruncated: stderrBuf.truncated,
        strippedFlags,
      };
      finish(payload, isError);
    });
  });
}

// ---------------------------------------------------------------------------
// Daemon session manager (`claude_p_daemon_*`)
// ---------------------------------------------------------------------------

const daemons = new Map();

function appendDaemonStderr(session, chunk) {
  const text = Buffer.isBuffer(chunk) ? chunk.toString("utf8") : String(chunk);
  session.stderrTail += text;
  if (session.stderrTail.length > MAX_DAEMON_STDERR_BYTES) {
    session.stderrTail = session.stderrTail.slice(session.stderrTail.length - MAX_DAEMON_STDERR_BYTES);
  }
}

function attachLineReader(stream, maxLineBytes, onLine, onOversize = () => {}) {
  let chunks = [];
  let bytes = 0;
  let prefix = null;

  function append(part) {
    if (!part.length || prefix !== null) return;
    if (bytes + part.length > maxLineBytes) {
      // The native emitter puts "type" first. Keep a bounded prefix even
      // when the first chunk alone exceeds the limit.
      prefix = Buffer.concat([...chunks, part], Math.min(512, bytes + part.length)).toString("utf8");
      chunks = [];
      bytes = 0;
      onOversize(prefix);
    } else {
      chunks.push(part);
      bytes += part.length;
    }
  }

  function flush() {
    if (bytes) {
      const line = Buffer.concat(chunks, bytes).toString("utf8").trim();
      if (line) onLine(line);
    }
    chunks = [];
    bytes = 0;
    prefix = null;
  }

  stream.on("data", (chunk) => {
    const data = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
    let start = 0;
    for (let nl; (nl = data.indexOf(0x0a, start)) !== -1; start = nl + 1) {
      append(data.subarray(start, nl));
      flush();
    }
    append(data.subarray(start));
  });
  stream.on("end", flush);
}

function oversizedDaemonFrame(session, prefix) {
  if (/^\s*\{\s*"type"\s*:\s*"result"/.test(prefix)) {
    handleDaemonFrame(session, '{"type":"result","is_error":true,"error":"daemon_result_too_large"}');
  } else if (session.pendingTurn) {
    session.pendingTurn.eventCount++;
    session.pendingTurn.eventsTruncated = true;
  }
}

function handleDaemonFrame(session, line) {
  let frame;
  try {
    frame = JSON.parse(line);
  } catch {
    return;
  }
  if (!isPlainObject(frame)) return;

  if (frame.type === "pong") {
    session.lastPongTs = typeof frame.ts === "number" ? frame.ts : Date.now();
    return;
  }

  if (frame.type === "system" && frame.subtype === "init") {
    session.sessionId = typeof frame.session_id === "string" ? frame.session_id : session.sessionId;
    session.status = "idle";
    if (session.initWaiter) {
      const waiter = session.initWaiter;
      session.initWaiter = null;
      waiter.resolve(frame);
    }
    return;
  }

  if (frame.type === "error") {
    const reason = typeof frame.error === "string" ? frame.error : "protocol_error";
    session.lastError = reason;
    if (REJECTED_INPUT_ERRORS.has(reason) && session.pendingTurn && session.pendingTurn.eventCount === 0) {
      const turn = session.pendingTurn;
      session.pendingTurn = null;
      session.status = "idle";
      turn.resolve({ protocolError: frame });
    }
    return;
  }

  if (frame.type === "result") {
    if (SESSION_END_ERRORS.has(frame.error)) session.status = "stopping";
    if (typeof frame.session_id === "string" && frame.session_id.length > 0) {
      session.sessionId = frame.session_id;
    }
    if (typeof frame.error === "string" && frame.error.length > 0) {
      session.lastError = frame.error;
    }
    if (session.initWaiter) {
      const waiter = session.initWaiter;
      session.initWaiter = null;
      waiter.reject(new Error(`Daemon failed before init: ${frame.error ?? frame.subtype ?? "error"}`));
      return;
    }
    if (session.pendingTurn) {
      const turn = session.pendingTurn;
      session.pendingTurn = null;
      session.turnsCompleted += 1;
      if (session.status !== "stopping" && session.status !== "exited") {
        session.status = "idle";
      }
      turn.resolve({ envelope: frame, events: turn.events, eventCount: turn.eventCount, eventsTruncated: turn.eventsTruncated });
    }
    return;
  }

  if (session.pendingTurn) {
    session.pendingTurn.eventCount += 1;
    if (session.pendingTurn.includeEvents && !session.pendingTurn.eventsTruncated) {
      const serializedBytes = Buffer.byteLength(line, "utf8");
      if (
        session.pendingTurn.events.length < MAX_TURN_EVENTS &&
        session.pendingTurn.eventsBytes + serializedBytes <= MAX_TURN_EVENTS_BYTES
      ) {
        session.pendingTurn.events.push(frame);
        session.pendingTurn.eventsBytes += serializedBytes;
      } else {
        session.pendingTurn.eventsTruncated = true;
      }
    }
  }
}

// Descendants may inherit the pipes. Allow buffered output to drain on
// normal exit, but never wait indefinitely for an unrelated writer to close.
function boundInheritedPipes(child) {
  child.once("exit", () => {
    const timer = setTimeout(() => {
      for (const stream of child.stdio) stream?.destroy();
    }, 500);
    timer.unref();
    child.once("close", () => clearTimeout(timer));
  });
}

function stopChildProcess(child, { force = false, graceMs = 3000, settleOn = "close" } = {}) {
  return new Promise((resolve) => {
    if (!child || child.exitCode !== null || child.signalCode !== null) {
      resolve({ exitCode: child?.exitCode ?? null, signal: child?.signalCode ?? null });
      return;
    }

    let termTimer = null;
    let killTimer = null;

    const cleanup = (code, signal) => {
      if (termTimer) clearTimeout(termTimer);
      if (killTimer) clearTimeout(killTimer);
      resolve({ exitCode: code, signal });
    };

    child.once(settleOn, cleanup);

    try {
      if (child.stdin && !child.stdin.destroyed) {
        child.stdin.end();
      }
    } catch {
      // Ignore broken pipe on close.
    }

    const sendTerm = () => {
      try {
        child.kill("SIGTERM");
      } catch {
        // Ignore if already exited.
      }
      killTimer = setTimeout(() => {
        try {
          child.kill("SIGKILL");
        } catch {
          // Ignore if already exited.
        }
      }, 1500);
      killTimer.unref();
    };

    if (force) {
      sendTerm();
    } else {
      termTimer = setTimeout(sendTerm, graceMs);
      termTimer.unref();
    }
  });
}

// SIGTERM lets claude-p stop `claude` and remove its temp dir; SIGKILL follows after 1.5 s.
// Settles on "exit": a descendant holding the output pipes must not block the server.
function stopOneShotChild(child) {
  return stopChildProcess(child, { force: true, settleOn: "exit" });
}

/**
 * Interrupt a turn whose caller timed out and discard its late result.
 * The session stays busy until that result arrives, so it can never answer a
 * later prompt. The daemon ignores an interrupt it reads before the turn is
 * busy, so the frame is repeated. If no result arrives in time, stop the daemon.
 */
function drainTimedOutTurn(session, turn, frameBytes) {
  clearInterval(turn.interruptTimer);
  turn.includeEvents = false;
  turn.events = [];
  session.draining = new Promise((resolve) => {
    const sendInterrupt = () => {
      if (session.proc.stdin.writable) session.proc.stdin.write(INTERRUPT_FRAME, "utf8");
    };
    const repeatTimer = setInterval(sendInterrupt, INTERRUPT_REPEAT_MS);
    const boundMs = DRAIN_BASE_MS + Math.ceil(frameBytes / DRAIN_PROMPT_BYTES_PER_MS);
    const boundTimer = setTimeout(async () => {
      clearInterval(repeatTimer);
      session.pendingTurn = null;
      session.status = "stopping";
      session.lastError = "timed-out turn did not end after interrupt; daemon stopped";
      await stopChildProcess(session.proc, { force: true });
      session.draining = null;
      resolve();
    }, boundMs);
    repeatTimer.unref();
    boundTimer.unref();

    const finish = () => {
      clearInterval(repeatTimer);
      clearTimeout(boundTimer);
      session.draining = null;
      resolve();
    };
    turn.resolve = finish;
    turn.reject = finish;
    sendInterrupt();
  });
}

async function handleDaemonStart(rawArgs) {
  const args = rawArgs ?? {};
  if (!isPlainObject(args)) throw new Error("arguments must be an object");

  const sessionName = validateSessionName(args.sessionName);
  const existing = daemons.get(sessionName);
  if (existing && existing.status !== "exited") {
    throw new Error(`Daemon session "${sessionName}" is already running (status: ${existing.status})`);
  }
  const activeCount = [...daemons.values()].filter((s) => s.status !== "exited").length;
  if (activeCount >= MAX_DAEMONS) {
    throw new Error(`Maximum concurrent daemon sessions (${MAX_DAEMONS}) reached`);
  }

  const cwd = validateCwd(args.cwd);
  const model = validateTokenString(args.model, "model");
  const resume = validateTokenString(args.resume, "resume");
  const continueSession = Boolean(args.continueSession);
  if (resume && continueSession) {
    throw new Error("resume and continueSession cannot be used together");
  }
  const dangerouslySkipPermissions = Boolean(args.dangerouslySkipPermissions);
  const timeoutSec = validateTimeoutSec(args.timeoutSec, 60, { min: 0.2, max: 3600 });
  const idleTimeoutSec =
    args.idleTimeoutSec === undefined
      ? undefined
      : validateTimeoutSec(args.idleTimeoutSec, 180, { min: 0, max: 3600, label: "idleTimeoutSec" });
  const transcriptIdleTimeoutSec =
    args.transcriptIdleTimeoutSec === undefined
      ? undefined
      : validateTimeoutSec(args.transcriptIdleTimeoutSec, 600, {
          min: 0,
          max: 3600,
          label: "transcriptIdleTimeoutSec",
        });

  const cliArgs = ["daemon", "--timeout", String(Math.ceil(timeoutSec))];
  if (cwd) cliArgs.push("--cwd", cwd);
  if (model) cliArgs.push("--model", model);
  if (resume) cliArgs.push("--resume", resume);
  if (continueSession) cliArgs.push("--continue");
  if (dangerouslySkipPermissions) cliArgs.push("--dangerously-skip-permissions");
  if (idleTimeoutSec !== undefined) cliArgs.push("--idle-timeout", String(Math.ceil(idleTimeoutSec)));
  if (transcriptIdleTimeoutSec !== undefined) {
    cliArgs.push("--transcript-idle-timeout", String(Math.ceil(transcriptIdleTimeoutSec)));
  }

  const bin = resolveClaudePBinary();
  const child = spawn(bin.command, [...bin.prefixArgs, ...cliArgs], {
    cwd: cwd ?? process.cwd(),
    env: buildSanitizedChildEnv(),
    stdio: ["pipe", "pipe", "pipe"],
  });

  const session = {
    sessionName,
    proc: child,
    pid: child.pid ?? null,
    status: "starting",
    sessionId: null,
    cwd: cwd ?? process.cwd(),
    model: model ?? null,
    startedAt: new Date().toISOString(),
    turnsCompleted: 0,
    lastError: null,
    lastPongTs: null,
    exitCode: null,
    signal: null,
    stderrTail: "",
    initWaiter: null,
    pendingTurn: null,
    draining: null,
  };
  daemons.set(sessionName, session);

  boundInheritedPipes(child);
  child.stdin.on("error", () => {});
  child.stderr.on("data", (chunk) => appendDaemonStderr(session, chunk));
  attachLineReader(child.stdout, MAX_DAEMON_LINE_BYTES,
    (line) => handleDaemonFrame(session, line),
    (prefix) => oversizedDaemonFrame(session, prefix));

  child.on("error", (err) => {
    session.status = "exited";
    session.lastError = redactSecrets(err.message);
    if (session.initWaiter) {
      const waiter = session.initWaiter;
      session.initWaiter = null;
      waiter.reject(new Error(`Failed to spawn claude-p daemon: ${session.lastError}`));
    }
    if (session.pendingTurn) {
      const turn = session.pendingTurn;
      session.pendingTurn = null;
      turn.reject(new Error(`Daemon process error: ${session.lastError}`));
    }
  });

  child.on("close", (code, signal) => {
    session.status = "exited";
    session.exitCode = code;
    session.signal = signal;
    if (session.initWaiter) {
      const waiter = session.initWaiter;
      session.initWaiter = null;
      waiter.reject(new Error(`Daemon exited before init (code=${code}, signal=${signal ?? "none"})`));
    }
    if (session.pendingTurn) {
      const turn = session.pendingTurn;
      session.pendingTurn = null;
      turn.reject(new Error(`Daemon exited mid-turn (code=${code}, signal=${signal ?? "none"})`));
    }
  });

  try {
    await new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        if (session.initWaiter) {
          session.initWaiter = null;
          reject(new Error(`Timed out after ${timeoutSec}s waiting for daemon init frame`));
        }
      }, Math.ceil(timeoutSec * 1000) + 500);
      timer.unref();

      session.initWaiter = {
        resolve: (val) => {
          clearTimeout(timer);
          resolve(val);
        },
        reject: (err) => {
          clearTimeout(timer);
          reject(err);
        },
      };
    });
  } catch (err) {
    await stopChildProcess(child, { force: true });
    daemons.delete(sessionName);
    return makeToolResult(
      {
        ok: false,
        sessionName,
        error: redactSecrets(err.message),
        stderr: trimStderrTail(session.stderrTail),
      },
      true,
    );
  }

  return makeToolResult(
    {
      ok: true,
      sessionName: session.sessionName,
      status: session.status,
      sessionId: session.sessionId,
      pid: session.pid,
      cwd: session.cwd,
      model: session.model,
      startedAt: session.startedAt,
    },
    false,
  );
}

async function handleDaemonSend(rawArgs) {
  const args = rawArgs ?? {};
  if (!isPlainObject(args)) throw new Error("arguments must be an object");

  const sessionName = validateSessionName(args.sessionName);
  const prompt = validatePromptText(args.prompt, "prompt", { required: true });
  const timeoutSec = validateTimeoutSec(args.timeoutSec, 300, { min: 0.2, max: 3600 });
  const includeEvents = Boolean(args.includeEvents);

  const session = daemons.get(sessionName);
  if (!session) {
    throw new Error(`No daemon session named "${sessionName}". Call claude_p_daemon_start first.`);
  }
  // A timed-out turn may still be ending. Wait for it (bounded) before accepting a prompt.
  if (session.draining) await session.draining;
  if (session.status === "exited" || session.status === "stopping") {
    throw new Error(`Daemon session "${sessionName}" is not active (status: ${session.status})`);
  }
  if (session.status === "busy" || session.pendingTurn) {
    throw new Error(`Daemon session "${sessionName}" is currently busy. Wait or call claude_p_daemon_interrupt.`);
  }
  if (session.status !== "idle") {
    throw new Error(`Daemon session "${sessionName}" is not ready (status: ${session.status})`);
  }

  session.status = "busy";
  const frame = JSON.stringify({
    type: "user",
    message: { role: "user", content: prompt },
  });

  let outcome;
  try {
    outcome = await new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        if (session.pendingTurn) {
          drainTimedOutTurn(session, session.pendingTurn, Buffer.byteLength(frame, "utf8"));
          reject(new Error(`Timed out after ${timeoutSec}s waiting for daemon turn result; interrupting the turn`));
        }
      }, Math.ceil(timeoutSec * 1000));
      timer.unref();

      const turn = {
        frameBytes: Buffer.byteLength(frame),
        includeEvents,
        events: [],
        eventsBytes: 0,
        eventCount: 0,
        eventsTruncated: false,
        resolve: (val) => {
          clearInterval(turn.interruptTimer);
          clearTimeout(timer);
          resolve(val);
        },
        reject: (err) => {
          clearTimeout(timer);
          clearInterval(turn.interruptTimer);
          reject(err);
        },
      };
      session.pendingTurn = turn;

      try {
        session.proc.stdin.write(`${frame}\n`, "utf8");
      } catch (writeErr) {
        clearTimeout(timer);
        session.pendingTurn = null;
        session.status = "exited";
        reject(new Error(`Failed to write to daemon stdin: ${redactSecrets(writeErr.message)}`));
      }
    });
  } catch (err) {
    return makeToolResult(
      {
        ok: false,
        sessionName,
        sessionId: session.sessionId,
        status: session.status,
        error: redactSecrets(err.message),
        stderr: trimStderrTail(session.stderrTail),
      },
      true,
    );
  }

  if (outcome.protocolError) {
    return makeToolResult(
      {
        ok: false,
        sessionName,
        sessionId: session.sessionId,
        status: session.status,
        protocolError: outcome.protocolError,
        error: outcome.protocolError.error ?? "protocol_error",
      },
      true,
    );
  }

  const envelope = outcome.envelope;
  const summary = summarizeEnvelope(envelope);
  const isInterrupted = summary.subtype === "interrupted" || summary.error === "interrupted";
  const isError = Boolean(summary.isError) || (Boolean(summary.error) && !isInterrupted);

  const payload = {
    ok: !isError,
    sessionName,
    status: session.status,
    turnsCompleted: session.turnsCompleted,
    ...summary,
    envelope,
    eventCount: outcome.eventCount,
    eventsTruncated: outcome.eventsTruncated,
  };
  if (includeEvents) {
    payload.events = outcome.events;
  }
  return makeToolResult(payload, isError);
}

async function handleDaemonInterrupt(rawArgs) {
  const args = rawArgs ?? {};
  if (!isPlainObject(args)) throw new Error("arguments must be an object");

  const sessionName = validateSessionName(args.sessionName);
  const session = daemons.get(sessionName);
  if (!session) {
    throw new Error(`No daemon session named "${sessionName}"`);
  }
  if (session.status === "exited" || session.status === "stopping") {
    throw new Error(`Daemon session "${sessionName}" is not active (status: ${session.status})`);
  }

  const turn = session.pendingTurn;
  if (turn && !session.draining && !turn.interruptTimer) {
    const until = Date.now() + DRAIN_BASE_MS + Math.ceil(turn.frameBytes / DRAIN_PROMPT_BYTES_PER_MS);
    turn.interruptTimer = setInterval(() => {
      if (session.pendingTurn !== turn || session.status !== "busy" || Date.now() >= until) {
        clearInterval(turn.interruptTimer);
        turn.interruptTimer = null;
        return;
      }
      if (session.proc.stdin.writable) session.proc.stdin.write(INTERRUPT_FRAME, "utf8");
    }, INTERRUPT_REPEAT_MS);
    turn.interruptTimer.unref();
  }
  if (turn) session.proc.stdin.write(INTERRUPT_FRAME, "utf8");
  return makeToolResult(
    {
      ok: true,
      sessionName,
      sent: Boolean(turn),
      status: session.status,
      sessionId: session.sessionId,
    },
    false,
  );
}

async function handleDaemonList() {
  const sessions = [...daemons.values()].map((s) => ({
    sessionName: s.sessionName,
    status: s.status,
    sessionId: s.sessionId,
    pid: s.pid,
    cwd: s.cwd,
    model: s.model,
    startedAt: s.startedAt,
    turnsCompleted: s.turnsCompleted,
    exitCode: s.exitCode,
    signal: s.signal,
    lastError: s.lastError,
  }));
  return makeToolResult({ ok: true, count: sessions.length, sessions }, false);
}

async function handleDaemonStop(rawArgs) {
  const args = rawArgs ?? {};
  if (!isPlainObject(args)) throw new Error("arguments must be an object");

  const sessionName = validateSessionName(args.sessionName);
  const force = Boolean(args.force);
  const session = daemons.get(sessionName);
  if (!session) {
    throw new Error(`No daemon session named "${sessionName}"`);
  }

  session.status = "stopping";
  if (session.pendingTurn) {
    const turn = session.pendingTurn;
    session.pendingTurn = null;
    turn.reject(new Error(`Daemon session "${sessionName}" stopped by caller`));
  }

  const { exitCode, signal } = await stopChildProcess(session.proc, { force });
  daemons.delete(sessionName);

  return makeToolResult(
    {
      ok: true,
      sessionName,
      stopped: true,
      exitCode,
      signal,
      turnsCompleted: session.turnsCompleted,
    },
    false,
  );
}

async function handleHelp(rawArgs) {
  const args = rawArgs ?? {};
  if (!isPlainObject(args)) throw new Error("arguments must be an object");
  const topic = args.topic ?? "all";
  if (topic === "all") {
    const text = [
      HELP_SECTIONS.cli,
      "",
      HELP_SECTIONS.daemon,
      "",
      HELP_SECTIONS["exit-codes"],
      "",
      HELP_SECTIONS.mcp,
    ].join("\n");
    return {
      content: [{ type: "text", text }],
      structuredContent: { ok: true, topic: "all", version: PACKAGE_VERSION },
      isError: false,
    };
  }
  if (!Object.prototype.hasOwnProperty.call(HELP_SECTIONS, topic)) {
    throw new Error(`Unknown help topic "${topic}". Choose one of: all, cli, daemon, exit-codes, mcp`);
  }
  return {
    content: [{ type: "text", text: HELP_SECTIONS[topic] }],
    structuredContent: { ok: true, topic, version: PACKAGE_VERSION },
    isError: false,
  };
}

function makeToolResult(structured, isError) {
  return {
    content: [{ type: "text", text: JSON.stringify(structured, null, 2) }],
    structuredContent: structured,
    isError: Boolean(isError),
  };
}

// ---------------------------------------------------------------------------
// MCP tool, resource, and prompt catalogs
// ---------------------------------------------------------------------------

const TOOLS = [
  {
    name: "claude_p_run",
    description:
      "Run a one-shot headless Claude Code prompt via `claude-p --output-format json` and return the structured result envelope, exit code, session ID, and token usage.",
    annotations: { readOnlyHint: false, openWorldHint: false },
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        prompt: {
          type: "string",
          description: "Required unless stdin is set. Prompts over 64 KiB share the 16 MiB stdin limit and cannot end in CR or LF.",
        },
        cwd: { type: "string", description: "Existing working directory path for the Claude Code session." },
        model: { type: "string", description: "Model alias or name forwarded to claude --model." },
        stdin: { type: "string", description: "Optional stdin payload piped ahead of prompt (up to 16 MiB)." },
        timeoutSec: {
          type: "number",
          minimum: 0.1,
          maximum: 3600,
          default: 300,
          description: "Wall-clock timeout in seconds (default: 300).",
        },
        resume: { type: "string", description: "Resume a prior session by session ID." },
        continueSession: { type: "boolean", default: false, description: "Continue the most recent session in cwd." },
        dangerouslySkipPermissions: {
          type: "boolean",
          default: false,
          description: "Explicitly opt in to --dangerously-skip-permissions.",
        },
        extraArgs: {
          type: "array",
          items: { type: "string" },
          description: "Optional extra CLI arguments forwarded to claude-p (dangerous flags stripped unless opted in).",
        },
      },
    },
  },
  {
    name: "claude_p_daemon_start",
    description:
      "Start a named long-lived `claude-p daemon` multi-turn NDJSON session and wait until the system/init frame arrives.",
    annotations: { readOnlyHint: false, openWorldHint: false },
    inputSchema: {
      type: "object",
      additionalProperties: false,
      required: ["sessionName"],
      properties: {
        sessionName: {
          type: "string",
          pattern: "^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$",
          description: "Unique identifier for this daemon session within the MCP server.",
        },
        cwd: { type: "string", description: "Existing working directory path for the daemon." },
        model: { type: "string", description: "Model alias or name forwarded to claude --model." },
        timeoutSec: {
          type: "number",
          minimum: 0.2,
          maximum: 3600,
          default: 60,
          description: "SessionStart initialization deadline in seconds (default: 60).",
        },
        idleTimeoutSec: {
          type: "number",
          minimum: 0,
          maximum: 3600,
          description: "Busy-turn PTY silence watchdog in seconds (0 disables).",
        },
        transcriptIdleTimeoutSec: {
          type: "number",
          minimum: 0,
          maximum: 3600,
          description: "Busy-turn transcript growth watchdog in seconds (0 disables).",
        },
        resume: { type: "string", description: "Resume an existing session ID." },
        continueSession: { type: "boolean", default: false, description: "Continue the most recent session in cwd." },
        dangerouslySkipPermissions: {
          type: "boolean",
          default: false,
          description: "Explicitly opt in to --dangerously-skip-permissions.",
        },
      },
    },
  },
  {
    name: "claude_p_daemon_send",
    description:
      "Send a user turn to a running `claude-p daemon` session and return the turn's structured result envelope.",
    annotations: { readOnlyHint: false, openWorldHint: false },
    inputSchema: {
      type: "object",
      additionalProperties: false,
      required: ["sessionName", "prompt"],
      properties: {
        sessionName: { type: "string", description: "Name of an active daemon session." },
        prompt: { type: "string", description: "User prompt for the next turn." },
        timeoutSec: {
          type: "number",
          minimum: 0.2,
          maximum: 3600,
          default: 300,
          description: "Maximum seconds to wait for the turn result envelope (default: 300).",
        },
        includeEvents: {
          type: "boolean",
          default: false,
          description: "Include bounded intermediate transcript JSONL events emitted during the turn.",
        },
      },
    },
  },
  {
    name: "claude_p_daemon_interrupt",
    description: 'Send {"type":"interrupt"} to a busy `claude-p daemon` session so it returns to idle.',
    annotations: { readOnlyHint: false, openWorldHint: false },
    inputSchema: {
      type: "object",
      additionalProperties: false,
      required: ["sessionName"],
      properties: {
        sessionName: { type: "string", description: "Name of the daemon session to interrupt." },
      },
    },
  },
  {
    name: "claude_p_daemon_list",
    description: "List daemon sessions managed by this MCP process with status, session IDs, and turn counts.",
    annotations: { readOnlyHint: true, openWorldHint: false },
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {},
    },
  },
  {
    name: "claude_p_daemon_stop",
    description: "Close stdin cleanly and shut down a managed `claude-p daemon` session.",
    annotations: { readOnlyHint: false, destructiveHint: true, openWorldHint: false },
    inputSchema: {
      type: "object",
      additionalProperties: false,
      required: ["sessionName"],
      properties: {
        sessionName: { type: "string", description: "Name of the daemon session to stop." },
        force: { type: "boolean", default: false, description: "Send SIGTERM immediately after closing stdin." },
      },
    },
  },
  {
    name: "claude_p_help",
    description: "Return verified `claude-p` CLI flags, rejected flags, NDJSON daemon protocol, exit codes, and MCP reference.",
    annotations: { readOnlyHint: true, openWorldHint: false },
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        topic: {
          type: "string",
          enum: ["all", "cli", "daemon", "exit-codes", "mcp"],
          default: "all",
          description: "Help section to return (default: all).",
        },
      },
    },
  },
];

const TOOL_HANDLERS = {
  claude_p_run: handleClaudePRun,
  claude_p_daemon_start: handleDaemonStart,
  claude_p_daemon_send: handleDaemonSend,
  claude_p_daemon_interrupt: handleDaemonInterrupt,
  claude_p_daemon_list: handleDaemonList,
  claude_p_daemon_stop: handleDaemonStop,
  claude_p_help: handleHelp,
};

const RESOURCES = [
  {
    uri: "claude-p://skill",
    name: "claude-p-skill",
    title: "claude-p Agent Skill (SKILL.md)",
    description: "Dense agent reference covering claude-p one-shot CLI, NDJSON daemon protocol, watchdogs, exit codes, install trust model, and claude-p-mcp.",
    mimeType: "text/markdown",
  },
  {
    uri: "claude-p://spec",
    name: "claude-p-spec",
    title: "claude-p Technical Specification (SPEC.md)",
    description: "Full technical specification of claude-p architecture, zmux PTY lifecycle, DEC queries, hook FIFO, daemon frames, and release trust root.",
    mimeType: "text/markdown",
  },
];

const PROMPTS = [
  {
    name: "claude_p_one_shot_review",
    description: "Run a structured one-shot code review or analysis using claude_p_run.",
    arguments: [
      { name: "cwd", description: "Repository directory to inspect", required: false },
      { name: "focus", description: "Area or diff to review", required: true },
      { name: "model", description: "Optional Claude model name", required: false },
    ],
  },
  {
    name: "claude_p_daemon_workflow",
    description: "Coordinate a multi-turn investigation session using claude_p_daemon_start, claude_p_daemon_send, and claude_p_daemon_stop.",
    arguments: [
      { name: "sessionName", description: "Daemon session name", required: true },
      { name: "goal", description: "Overall multi-turn task objective", required: true },
      { name: "cwd", description: "Working directory for the session", required: false },
    ],
  },
];

// ---------------------------------------------------------------------------
// JSON-RPC 2.0 request dispatcher and stdio framing
// ---------------------------------------------------------------------------

let transportFraming = "ndjson"; // "ndjson" (standard MCP stdio) or "content-length"

function writeMessage(msg) {
  const json = JSON.stringify(msg);
  const framed = transportFraming === "content-length"
    ? `Content-Length: ${Buffer.byteLength(json)}\r\n\r\n${json}`
    : `${json}\n`;
  if (!process.stdout.write(framed) && !process.stdin.isPaused()) {
    process.stdin.pause();
    process.stdout.once("drain", () => process.stdin.resume());
  }
}

function sendResult(id, result) {
  writeMessage({ jsonrpc: "2.0", id, result });
}

function sendError(id, code, message, data) {
  const error = { code, message };
  if (data !== undefined) error.data = data;
  writeMessage({ jsonrpc: "2.0", id, error });
}

// In-flight `claude_p_run` requests by JSON-RPC id, for `notifications/cancelled`.
const cancellableRuns = new Map();

async function dispatchRequest(req) {
  if (!isPlainObject(req) || req.jsonrpc !== "2.0" || typeof req.method !== "string") {
    const id = isPlainObject(req) && (typeof req.id === "string" || typeof req.id === "number") ? req.id : null;
    sendError(id, -32600, "Invalid Request");
    return;
  }

  const hasId = Object.prototype.hasOwnProperty.call(req, "id") && req.id !== undefined;
  const { id, method, params } = req;

  // Notifications carry no id and must never receive a response.
  if (!hasId) {
    if (method === "notifications/cancelled" && isPlainObject(params)) {
      cancellableRuns.get(params.requestId)?.abort();
    }
    return;
  }

  try {
    switch (method) {
      case "initialize": {
        const clientVersion = isPlainObject(params) && typeof params.protocolVersion === "string" ? params.protocolVersion : "";
        const protocolVersion = SUPPORTED_PROTOCOL_VERSIONS.includes(clientVersion)
          ? clientVersion
          : DEFAULT_PROTOCOL_VERSION;
        sendResult(id, {
          protocolVersion,
          capabilities: {
            tools: {},
            resources: {},
            prompts: {},
          },
          serverInfo: {
            name: "claude-p-mcp",
            version: PACKAGE_VERSION,
          },
          instructions:
            "Local stdio MCP server for claude-p. Use claude_p_run for one-shot headless runs, claude_p_daemon_* for multi-turn NDJSON daemon sessions, claude_p_help for verified CLI and protocol reference, and claude-p://skill or claude-p://spec resources for full documentation.",
        });
        return;
      }

      case "ping": {
        sendResult(id, {});
        return;
      }

      case "tools/list": {
        sendResult(id, { tools: TOOLS });
        return;
      }

      case "tools/call": {
        if (!isPlainObject(params) || typeof params.name !== "string") {
          sendError(id, -32602, "Invalid params: tools/call requires a tool name");
          return;
        }
        const handler = TOOL_HANDLERS[params.name];
        if (!handler) {
          sendError(id, -32602, `Unknown tool: ${params.name}`);
          return;
        }
        if (params.arguments !== undefined && !isPlainObject(params.arguments)) {
          sendError(id, -32602, "Invalid params: tool arguments must be an object");
          return;
        }
        const cancel = new AbortController();
        if (params.name === "claude_p_run") cancellableRuns.set(id, cancel);
        let result;
        try {
          result = await handler(params.arguments ?? {}, { signal: cancel.signal });
        } catch (toolErr) {
          const message = redactSecrets(toolErr instanceof Error ? toolErr.message : String(toolErr));
          result = makeToolResult({ ok: false, error: message }, true);
        } finally {
          if (cancellableRuns.get(id) === cancel) cancellableRuns.delete(id);
        }
        // MCP: a cancelled request gets no response.
        if (!cancel.signal.aborted) sendResult(id, result);
        return;
      }

      case "resources/list": {
        sendResult(id, { resources: RESOURCES });
        return;
      }

      case "resources/read": {
        if (!isPlainObject(params) || typeof params.uri !== "string") {
          sendError(id, -32602, "Invalid params: resources/read requires uri");
          return;
        }
        if (params.uri === "claude-p://skill") {
          const text = readResourceFile(["skills/claude-p/SKILL.md", "SKILL.md"], "SKILL.md");
          sendResult(id, { contents: [{ uri: params.uri, mimeType: "text/markdown", text }] });
          return;
        }
        if (params.uri === "claude-p://spec") {
          const text = readResourceFile(["SPEC.md"], "SPEC.md");
          sendResult(id, { contents: [{ uri: params.uri, mimeType: "text/markdown", text }] });
          return;
        }
        sendError(id, -32002, `Resource not found: ${params.uri}`);
        return;
      }

      case "prompts/list": {
        sendResult(id, { prompts: PROMPTS });
        return;
      }

      case "prompts/get": {
        if (!isPlainObject(params) || typeof params.name !== "string") {
          sendError(id, -32602, "Invalid params: prompts/get requires name");
          return;
        }
        const promptArgs = isPlainObject(params.arguments) ? params.arguments : {};
        if (params.name === "claude_p_one_shot_review") {
          const focus = typeof promptArgs.focus === "string" && promptArgs.focus.trim() ? promptArgs.focus.trim() : "recent changes";
          const cwdNote = typeof promptArgs.cwd === "string" && promptArgs.cwd.trim() ? ` in ${promptArgs.cwd.trim()}` : "";
          const modelNote = typeof promptArgs.model === "string" && promptArgs.model.trim() ? ` with model ${promptArgs.model.trim()}` : "";
          sendResult(id, {
            description: "Structured one-shot review through claude_p_run",
            messages: [
              {
                role: "user",
                content: {
                  type: "text",
                  text: `Use the claude_p_run tool${cwdNote}${modelNote} to review ${focus}. Keep permissions safe by default, inspect the structured result and usage fields, and summarize actionable findings.`,
                },
              },
            ],
          });
          return;
        }
        if (params.name === "claude_p_daemon_workflow") {
          const sessionName =
            typeof promptArgs.sessionName === "string" && promptArgs.sessionName.trim()
              ? promptArgs.sessionName.trim()
              : "session-1";
          const goal = typeof promptArgs.goal === "string" && promptArgs.goal.trim() ? promptArgs.goal.trim() : "investigate the codebase";
          const cwdNote = typeof promptArgs.cwd === "string" && promptArgs.cwd.trim() ? ` in ${promptArgs.cwd.trim()}` : "";
          sendResult(id, {
            description: "Multi-turn daemon lifecycle workflow",
            messages: [
              {
                role: "user",
                content: {
                  type: "text",
                  text: `Start a multi-turn session named "${sessionName}"${cwdNote} with claude_p_daemon_start, drive focused turns via claude_p_daemon_send to accomplish "${goal}", interrupt with claude_p_daemon_interrupt if a turn stalls, and clean up with claude_p_daemon_stop when finished.`,
                },
              },
            ],
          });
          return;
        }
        sendError(id, -32602, `Unknown prompt: ${params.name}`);
        return;
      }

      default:
        sendError(id, -32601, `Method not found: ${method}`);
    }
  } catch (err) {
    const message = redactSecrets(err instanceof Error ? err.message : String(err));
    sendError(id, -32603, message);
  }
}

// ---------------------------------------------------------------------------
// Stdio loop and graceful child cleanup
// ---------------------------------------------------------------------------

let stdinBuffer = Buffer.alloc(0);
let discardingLine = false;
let inFlightCount = 0;
let stdinEnded = false;
let shuttingDown = false;

async function shutdownAllDaemons({ force = false } = {}) {
  // Sessions stay listed until their processes exit, so a forced pass can still reach a slow graceful stop.
  const active = [...daemons.values()];
  await Promise.all(
    active.map((session) => {
      session.status = "stopping";
      return stopChildProcess(session.proc, { force, graceMs: force ? 0 : 1500 });
    }),
  );
  daemons.clear();
}

async function maybeExitAfterDrain() {
  if (!stdinEnded || inFlightCount > 0 || shuttingDown) return;
  shuttingDown = true;
  await shutdownAllDaemons({ force: false });
  // An empty write's callback runs after every preceding response.
  await new Promise((resolve) => process.stdout.write("", resolve));
  process.exitCode = 0;
}

function enqueueRawMessage(rawText) {
  let parsed;
  try {
    parsed = JSON.parse(rawText);
  } catch {
    sendError(null, -32700, "Parse error");
    return;
  }

  inFlightCount += 1;
  Promise.resolve()
    .then(() => dispatchRequest(parsed))
    .catch((err) => {
      process.stderr.write(`claude-p-mcp: internal error: ${redactSecrets(err?.message ?? String(err))}\n`);
    })
    .finally(() => {
      inFlightCount -= 1;
      void maybeExitAfterDrain();
    });
}

function drainStdinBuffer() {
  while (stdinBuffer.length > 0) {
    // Trim leading blank lines / CR / LF before checking framing.
    let start = 0;
    while (start < stdinBuffer.length && (stdinBuffer[start] === 0x0a || stdinBuffer[start] === 0x0d)) {
      start += 1;
    }
    if (start > 0) {
      stdinBuffer = stdinBuffer.subarray(start);
      if (stdinBuffer.length === 0) return;
    }

    // Detect LSP/MCP header framing (Content-Length or Content-Type header first).
    const prefix = stdinBuffer.subarray(0, Math.min(64, stdinBuffer.length)).toString("ascii");
    if (/^(?:Content-Length|Content-Type):/i.test(prefix)) {
      const sepIdx = stdinBuffer.indexOf("\r\n\r\n");
      if (sepIdx === -1) return;
      const headerStr = stdinBuffer.subarray(0, sepIdx).toString("ascii");
      const match = /(?:^|\r\n)Content-Length:\s*(\d+)\s*(?:\r\n|$)/i.exec(headerStr);
      if (!match) {
        stdinBuffer = stdinBuffer.subarray(sepIdx + 4);
        sendError(null, -32700, "Parse error: invalid Content-Length header");
        continue;
      }
      const len = Number.parseInt(match[1], 10);
      if (!Number.isSafeInteger(len) || len < 0 || len > MAX_RPC_BUFFER_BYTES) {
        stdinBuffer = Buffer.alloc(0);
        sendError(null, -32700, "Parse error: invalid Content-Length value");
        return;
      }
      const total = sepIdx + 4 + len;
      if (stdinBuffer.length < total) return;
      transportFraming = "content-length";
      const body = stdinBuffer.subarray(sepIdx + 4, total).toString("utf8");
      stdinBuffer = stdinBuffer.subarray(total);
      enqueueRawMessage(body);
      continue;
    }

    // Standard MCP newline-delimited JSON framing.
    const nlIdx = stdinBuffer.indexOf(0x0a);
    if (nlIdx === -1) return;
    if (nlIdx > MAX_RPC_BUFFER_BYTES) {
      stdinBuffer = stdinBuffer.subarray(nlIdx + 1);
      sendError(null, -32700, "Parse error: message exceeds maximum size");
      continue;
    }
    const line = stdinBuffer.subarray(0, nlIdx).toString("utf8").trim();
    stdinBuffer = stdinBuffer.subarray(nlIdx + 1);
    if (line.length > 0) {
      enqueueRawMessage(line);
    }
  }
}

function installProcessHandlers() {
  let signalled = false;
  for (const sig of ["SIGINT", "SIGTERM", "SIGHUP"]) {
    process.on(sig, () => {
      // A graceful exit may already be waiting for children. A signal cuts that wait short.
      if (signalled) return;
      signalled = true;
      shuttingDown = true;
      const sigNum = os.constants.signals[sig] ?? 15;
      Promise.all([shutdownAllDaemons({ force: true }), ...[...oneShotChildren].map(stopOneShotChild)])
        .catch(() => {})
        .finally(() => {
          process.exit(128 + sigNum);
        });
    });
  }

  process.on("exit", () => {
    for (const session of daemons.values()) {
      try {
        session.proc.kill("SIGKILL");
      } catch {
        // Ignore already dead child.
      }
    }
  });
}

function main() {
  installProcessHandlers();

  process.stdin.on("data", (chunk) => {
    let buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
    if (discardingLine) {
      const end = buf.indexOf(0x0a);
      if (end === -1) return;
      discardingLine = false;
      buf = buf.subarray(end + 1);
    }
    stdinBuffer = stdinBuffer.length === 0 ? buf : Buffer.concat([stdinBuffer, buf]);
    drainStdinBuffer();
    // What remains is one unfinished message. Requests that arrived with it were already read.
    if (stdinBuffer.length > MAX_RPC_BUFFER_BYTES) {
      // A header-framed message has no closing newline to wait for.
      discardingLine = !/^Content-(?:Length|Type):/i.test(stdinBuffer.subarray(0, 64).toString("ascii"));
      stdinBuffer = Buffer.alloc(0);
      sendError(null, -32700, "Parse error: message exceeds maximum size");
    }
  });

  process.stdin.on("end", () => {
    if (stdinBuffer.length > 0) {
      const trailing = stdinBuffer.toString("utf8").trim();
      stdinBuffer = Buffer.alloc(0);
      if (trailing.length > 0) {
        enqueueRawMessage(trailing);
      }
    }
    stdinEnded = true;
    void maybeExitAfterDrain();
  });

  process.stdin.resume();
}

export {
  REJECTED_CLAUDE_P_FLAGS,
  RESERVED_WRAPPER_FLAGS,
  DANGEROUS_BARE_FLAGS,
  isRejectedFlag,
  sanitizeExtraArgs,
  redactSecrets,
  trimStderr,
  createBoundedCollector,
  parseLastJsonObject,
  attachLineReader,
  validateSessionName,
  validateTokenString,
  validateTimeoutSec,
  validatePromptText,
};

function isMainModule() {
  if (typeof import.meta.main === "boolean") return import.meta.main;
  // Older Node versions resolve npm's .bin symlink for import.meta.url but
  // leave argv[1] unchanged. Also handle --preserve-symlinks-main.
  const entry = process.argv[1];
  if (!entry) return false;
  if (import.meta.url === pathToFileURL(entry).href) return true;
  try {
    return import.meta.url === pathToFileURL(fs.realpathSync(entry)).href;
  } catch {
    // A program importing these helpers may have no on-disk entry point.
    return false;
  }
}

if (isMainModule()) {
  main();
}
