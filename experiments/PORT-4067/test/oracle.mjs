// Compares the browser engine with a real claude-p binary driving a synthetic
// `claude`, and reports how often the published rules alone give the same answer.
// Usage: CLAUDE_P_BIN=/path/to/claude-p node test/oracle.mjs [random cases] [seed]
// CLAUDE_P_WASM checks another engine build, such as a deliberately wrong one.
import { execFile, spawn } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, copyFileSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { loadEngine } from '../web/engine.mjs';
import { findInvocation, quote } from '../web/shell.mjs';
import { byTheDocs } from './docs_rules.mjs';
import { PASTED, random, randomArgs } from './corpus.mjs';

const here = new URL('.', import.meta.url);
const bin = process.env.CLAUDE_P_BIN;
if (!bin) throw new Error('Set CLAUDE_P_BIN to a claude-p binary built from this checkout.');
const count = Number(process.argv[2] ?? 500);
const seed = Number(process.argv[3] ?? 4067);
const engine = await loadEngine(readFileSync(process.env.CLAUDE_P_WASM ?? new URL('../web/claude-p.wasm', here)));

const work = mkdtempSync(join(tmpdir(), 'claude-p-oracle-'));
mkdirSync(join(work, 'bin'));
copyFileSync(new URL('fake_claude.py', here), join(work, 'bin/claude'));
chmodSync(join(work, 'bin/claude'), 0o755);

const RELAY = /'?\/[^" ]*?claude-p-[^/]+\/hook\.sh'?/g;
let serial = 0;

/** Run the real binary; `piped` text goes to stdin, or null for a terminal. */
function native(argv, piped, turn) {
  const out = join(work, `run-${(serial += 1)}`);
  const env = { PATH: `${join(work, 'bin')}:${process.env.PATH}`, HOME: work, TMPDIR: work, FAKE_OUT: out, FAKE_TURN: turn ? '1' : '0' };
  const child = piped === null
    ? spawn('script', ['-qefc', [bin, ...argv].map(quote).join(' '), '/dev/null'], { env, cwd: work, stdio: ['pipe', 'pipe', 'pipe'] })
    : spawn(bin, argv, { env, cwd: work });
  child.stdin.on('error', () => {});
  if (piped !== null) child.stdin.write(piped);
  if (piped !== null && argv[0] !== 'daemon') child.stdin.end();
  let stdout = '';
  let stderr = '';
  child.stdout.on('data', (d) => (stdout += d));
  child.stderr.on('data', (d) => (stderr += d));
  return new Promise((resolve, reject) => {
    // Once argv is recorded there is nothing more to learn without a turn.
    const poll = setInterval(() => !turn && existsSync(out) && child.kill('SIGTERM'), 5);
    const limit = setTimeout(() => {
      child.kill('SIGKILL');
      reject(new Error(`timed out: ${JSON.stringify(argv)} ${stderr}`));
    }, 30_000);
    child.on('close', (exit) => {
      clearInterval(poll);
      clearTimeout(limit);
      const read = (path) => (existsSync(path) ? readFileSync(path, 'utf8') : null);
      const started = read(out);
      resolve({ exit, stdout, stderr: piped === null ? stdout : stderr, argv: started && JSON.parse(started), prompt: read(`${out}.prompt`) });
    });
  });
}

const settle = (argv) => argv?.map((a) => a.replace(RELAY, 'RELAY'));
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);

/** Why `said` is wrong about `real`, or null. */
function wrong(said, real) {
  if (said.outcome === 'refused') {
    if (real.argv) return 'said refused, claude started';
    if (real.exit !== said.exit) return `said exit ${said.exit}, got ${real.exit}`;
    const line = said.stderr;
    return real.stderr.replaceAll('\r', '').split('\n').includes(line) || real.stderr.includes(`${line}\n`) ? null : `message differs: ${real.stderr}`;
  }
  if (said.outcome === 'help') return real.exit === 0 && real.stdout.startsWith('Usage: claude-p') ? null : 'help differs';
  if (said.outcome === 'version') return real.exit === 0 && real.stdout.startsWith('claude-p ') ? null : 'version differs';
  return same(settle(said.argv.slice(1)), settle(real.argv)) ? null : `argv differs: ${JSON.stringify(real.argv)} exit ${real.exit} ${real.stderr}`;
}

/** The outcome in the terms a reader needs: does it start, and with what prompt? */
const gist = (v) => ({ outcome: v.outcome, prompt: v.outcome === 'runs' ? v.prompt : null });
const tally = () => ({ cases: 0, engineWrong: 0, docsWrong: 0, docsMissed: [] });
const report = { pasted: tally(), typed: tally(), random: tally() };
const failures = [];

async function compare(group, argv, piped, turn) {
  const said = engine.command(argv, piped === null);
  const real = await native(argv, piped, turn && said.outcome === 'runs' && said.mode === 'one-shot');
  let why = wrong(said, real);
  if (!why && real.prompt !== null) {
    const typed = [piped?.trimEnd() || null, said.prompt].filter((p) => p !== null).join('\n\n');
    if (real.prompt !== typed) why = `typed ${JSON.stringify(real.prompt)}, expected ${JSON.stringify(typed)}`;
    else if (real.exit !== 0 || real.stdout.trim() !== 'done') why = `turn failed: ${real.exit} ${real.stderr}`;
    else group.turns = (group.turns ?? 0) + 1;
  }
  group.cases += 1;
  if (why) {
    group.engineWrong += 1;
    failures.push({ argv, piped, why });
  } else if (!same(gist(said), gist(byTheDocs(argv, piped === null)))) {
    group.docsWrong += 1;
    if (group.docsMissed.length < 12) group.docsMissed.push(argv.join(' ␣ '));
  }
}

for (const { use } of PASTED) {
  const argv = findInvocation(use).args.map((a) => a.value);
  await compare(report.pasted, argv, null, false);
  await compare(report.typed, argv, 'from the pipe\n', true);
}
const pick = random(seed);
for (let i = 0; i < count; i += 1) await compare(report.random, randomArgs(pick), 'from the pipe\n', false);

console.log(JSON.stringify({ binary: await version(), seed, ...report }, null, 2));
if (failures.length > 0) {
  console.error(JSON.stringify(failures.slice(0, 10), null, 2));
  process.exit(1);
}

function version() {
  return new Promise((resolve) => execFile(bin, ['--version'], (_, out) => resolve(out.trim())));
}
