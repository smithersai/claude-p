// Turns a pasted command into a verdict and, when possible, a corrected command.
// Every correction is an edit that the engine has already accepted.
import { findInvocation, quote } from './shell.mjs';

const BUDGET = 'The run has no turn or spend limit. claude-p cannot enforce one, only --timeout.';
/** What removing a refused flag costs. `null`: nothing. `value`: takes a value. */
const REFUSED = {
  '-p': { cost: null },
  '--print': { cost: null },
  '--settings': { value: true, cost: 'These settings no longer apply. Pass inline JSON with --setting-json and hooks with --extra-hook.' },
  '--bare': { cost: 'The run loads your normal hooks, plugins and CLAUDE.md files.' },
  '--safe-mode': { cost: 'The run loads your normal customizations.' },
  '--no-session-persistence': { cost: 'The session transcript stays on disk.' },
  '--input-format': { value: true, cost: 'Input is read as plain text. For JSON messages on stdin, use claude-p daemon.' },
  '--json-schema': { value: true, cost: 'The answer is not held to a schema. Ask for JSON in the prompt and validate it yourself.' },
  '--max-budget-usd': { value: true, cost: BUDGET },
  '--max-turns': { value: true, cost: BUDGET },
  '--fallback-model': { value: true, cost: 'An overloaded model fails the run instead of switching models.' },
  '--include-partial-messages': { cost: 'Output arrives one message at a time, not token by token.' },
  '--forward-subagent-text': { cost: 'Subagent text is not in the output.' },
  '--replay-user-messages': { cost: 'User messages are not echoed back.' },
  '--verbose-thinking': { cost: 'Thinking is not added to the output.' },
};

/** Check pasted shell `text`. `terminal`: the shell it runs in has one. */
export function advise(engine, text, terminal = true) {
  const found = findInvocation(text);
  if (!found) return null;
  const tty = terminal && !found.stdin;
  const run = (args) => engine.command(args.map((a) => a.value), tty);
  const before = run(found.args);
  const changes = [];
  let args = found.args;
  let verdict = before;

  for (let step = 0; step <= found.args.length; step += 1) {
    const next = correct(args, verdict, tty, run);
    if (!next) break;
    changes.push(next.change);
    args = next.args;
    verdict = run(args);
  }

  const renamed = found.name === 'claude';
  const report = {
    ported: renamed, terminal: tty, args: found.args, before, after: verdict, changes,
    notes: notes(found, verdict, renamed), corrected: null,
  };
  if ((changes.length > 0 || renamed) && verdict.outcome === 'runs') {
    const corrected = rewrite(text, found, args, renamed);
    // Read the edited text back: it must give exactly the arguments just accepted.
    const again = findInvocation(corrected);
    const same = again?.name === 'claude-p' && JSON.stringify(again.args.map((a) => a.value)) === JSON.stringify(args.map((a) => a.value));
    if (same) report.corrected = corrected;
  }
  return report;
}

function correct(args, verdict, tty, run) {
  if (verdict.error === 'UnsupportedFlag') return dropRefused(args, verdict);
  if (verdict.error === 'StreamJsonRequiresVerbose') {
    return { args: [word('--verbose'), ...args], change: { what: 'Added --verbose', why: 'stream-json output needs it.' } };
  }
  if (verdict.error === 'UnknownFlag') return joinPrompt(args, run);
  const noPrompt = verdict.mode === 'one-shot' && verdict.prompt === null && verdict.source !== 'input_file';
  return noPrompt ? freePrompt(args, verdict, tty, run) : null;
}

function dropRefused(args, { near, mode }) {
  const at = args.findIndex((a) => a.value === near || a.value.startsWith(`${near}=`));
  if (at < 0) return null;
  const rule = REFUSED[near];
  const flag = args[at];
  if (!rule) {
    // `-pc` bundles -p with other short flags.
    const rest = /^-[a-zA-Z]+$/.test(flag.value) ? flag.value.replaceAll('p', '') : flag.value;
    if (rest === flag.value) return null;
    const kept = rest === '-' ? [] : [{ ...word(rest), replaces: flag }];
    return { args: args.toSpliced(at, 1, ...kept), change: { what: `Took p out of ${flag.value}`, why: 'claude-p always runs in print mode.' } };
  }
  const takesNext = rule.value && !flag.value.includes('=') && args[at + 1] && !args[at + 1].value.startsWith('-');
  return {
    args: args.toSpliced(at, takesNext ? 2 : 1),
    change: { what: `Removed ${near}`, why: rule.cost ?? 'claude-p always runs in print mode.', cost: rule.cost !== null },
  };
}

/** `--allowedTools Read "Fix it"` hands the prompt to the flag. */
function freePrompt(args, verdict, tty, run) {
  const at = args.length - 1;
  const last = args[at];
  if (!last || last.value.startsWith('-') || verdict.tokens?.[at] !== 'forwarded') return null;
  if (!tty && !/\s/.test(last.value)) return null; // Piped stdin can be the prompt.
  const next = args.toSpliced(at, 0, word('--'));
  const fixed = run(next);
  if (fixed.outcome !== 'runs' || fixed.prompt !== last.value) return null;
  const flag = args.findLast((a, i) => i < at && a.value.startsWith('-')).value;
  return { args: next, change: { what: 'Added -- before the prompt', why: `${flag} had taken the prompt as its value.`, silent: true } };
}

/** `claude -p fix the bug` passes three positionals. */
function joinPrompt(args, run) {
  if (args[0].value === 'daemon') return null; // Daemon mode takes no prompt.
  let from = args.length;
  while (from > 0 && !args[from - 1].value.startsWith('-')) from -= 1;
  const words = args.slice(from);
  for (let skip = 0; skip < words.length - 1; skip += 1) {
    const tail = words.slice(skip);
    if (tail.some((w) => w.dynamic || w.splits)) return null;
    const joined = { ...word(tail.map((w) => w.value).join(' ')), replaces: tail[0], last: tail.at(-1) };
    const next = [...args.slice(0, from + skip), joined];
    const fixed = run(next);
    if (fixed.outcome === 'runs' && fixed.prompt === joined.value) {
      return { args: next, change: { what: 'Quoted the prompt', why: 'claude-p takes the prompt as one argument.' } };
    }
  }
  return null;
}

function word(value) {
  return { value, inserted: true };
}

function notes(found, verdict, renamed) {
  const list = [];
  for (const w of found.args) {
    if (w.splits) list.push(`The shell may expand ${w.value} into zero or more arguments. Quote it to keep it as one.`);
  }
  if (found.args.some((w) => w.dynamic)) list.push('Variables are shown by name. Their values were not checked.');
  if (verdict.outcome !== 'runs') return list;
  if (verdict.source === 'positional_with_stdin') {
    list.push('Text on stdin is added before the prompt. If nothing arrives in 3 seconds, claude-p runs without it. Add < /dev/null to skip the wait.');
  }
  if (!renamed) return list;
  if (verdict.timeout > 0 && verdict.mode === 'one-shot') list.push(`claude-p stops the run after ${verdict.timeout} seconds. Change that with --timeout.`);
  if (verdict.format === 'stream_json') list.push('Event lines use sessionId, not session_id, and there is no init line. Read session_id from the last line.');
  return list;
}

/** Apply the edits to the original text so quoting, variables and pipes survive. */
function rewrite(text, found, args, renamed) {
  const edits = [];
  if (renamed) {
    const { start, end } = found.program;
    edits.push([start, end, text.slice(start, end).replace(/claude(@[\w.-]+)?$/, 'claude-p')]);
  }
  const kept = new Set(args.flatMap((a) => (a.inserted ? (a.replaces ? [a.replaces.start] : []) : [a.start])));
  for (const a of found.args) if (!kept.has(a.start)) edits.push([a.gap, a.end, '']);
  let at = found.program.end;
  for (const a of args) {
    if (!a.inserted) {
      at = a.end;
    } else if (a.replaces) {
      edits.push([a.replaces.start, a.replaces.end, quote(a.value)]);
      at = a.replaces.end;
    } else {
      edits.push([at, at, ` ${quote(a.value)}`]);
    }
  }
  edits.sort((x, y) => x[0] - y[0] || x[1] - y[1]);
  let out = '';
  let pos = 0;
  for (const [start, end, replacement] of edits) {
    out += text.slice(pos, start) + replacement;
    pos = Math.max(pos, end);
  }
  return out + text.slice(pos);
}
