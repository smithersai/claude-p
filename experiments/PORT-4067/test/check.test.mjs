import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { advise } from '../web/advise.mjs';
import { loadEngine } from '../web/engine.mjs';
import { findInvocation, readShell } from '../web/shell.mjs';
import { PASTED, random, randomArgs } from './corpus.mjs';

const bytes = readFileSync(new URL('../web/claude-p.wasm', import.meta.url));
const engine = await loadEngine(bytes);
const words = (text) => findInvocation(text)?.args.map((a) => a.value);
const corrected = (text, terminal) => advise(engine, text, terminal)?.corrected;

test('every pasted command gets the documented outcome', () => {
  for (const { use, want } of PASTED) {
    const { before, after, changes, corrected: fix } = advise(engine, use);
    const refusedAtStart = want.refused || (want.prompt === null && !want.daemon);
    assert.equal(before.outcome, refusedAtStart ? 'refused' : 'runs', use);
    if (!refusedAtStart) assert.equal(before.prompt, want.prompt, use);
    assert.equal(after.outcome === 'runs' ? after.prompt : undefined, want.fixed ?? (refusedAtStart ? undefined : want.prompt), use);
    assert.equal(fix !== null, want.fixed !== undefined, use);
    assert.equal(changes.some((c) => c.cost), want.cost === true, use);
  }
});

test('a corrected command needs no further correction', () => {
  for (const { use } of PASTED) {
    const fix = corrected(use);
    if (!fix) continue;
    const again = advise(engine, fix);
    assert.deepEqual([again.before.outcome, again.changes.length, again.corrected], ['runs', 0, null], fix);
  }
});

test('corrections keep quoting, variables, pipes and line breaks', () => {
  const cases = [
    ['git diff | claude -p "Review $BRANCH" > out.md', 'git diff | claude-p "Review $BRANCH" > out.md'],
    ['X=$(claude -p \'say "hi"\' < /dev/null)', 'X=$(claude-p \'say "hi"\' < /dev/null)'],
    ['claude \\\n  -p \\\n  --model opus \\\n  "Go"', 'claude-p \\\n  --model opus \\\n  "Go"'],
    ['claude -p "Go" --max-turns 3 --verbose', 'claude-p "Go" --verbose'],
    ['CI=1 npx claude@2.1 -pc "Go"', 'CI=1 npx claude-p -c "Go"'],
    ["claude-p --allowedTools Read 'it'\\''s'", "claude-p --allowedTools Read -- 'it'\\''s'"],
  ];
  for (const [from, to] of cases) assert.equal(corrected(from), to);
});

test('with piped stdin, a prompt taken by a flag is still found', () => {
  const report = advise(engine, 'git diff | claude-p --allowedTools Read "Review this"');
  assert.equal(report.before.outcome, 'runs');
  assert.equal(report.before.prompt, null);
  assert.equal(report.corrected, 'git diff | claude-p --allowedTools Read -- "Review this"');
  assert.equal(advise(engine, 'git diff | claude-p --allowedTools Read').corrected, null);
});

test('arguments the shell may change are reported, and unknown syntax is refused', () => {
  assert.match(advise(engine, 'claude-p $FLAGS "Go"').notes.join(' '), /\$FLAGS into zero or more/);
  for (const text of ['claude -p "open', "claude -p 'open", 'claude --allowedTools Bash(git log)', 'claude -p <<EOF\nhi\nEOF', "claude -p $'a'", 'claude -p $(open']) {
    assert.throws(() => advise(engine, text), { name: 'ShellError' }, text);
  }
});

test('text that only mentions claude is not a command', () => {
  for (const text of ['echo claude -p', 'grep -r claude .', 'npm install claude-p', '# claude -p "x"', '']) assert.equal(advise(engine, text), null, text);
});

test('words are split exactly as bash splits them', () => {
  const pick = random(7);
  const parts = ['a', 'B-c', ' ', '  ', '\\ ', "'", '"', '\\"', "\\'", '\\\\', '""', "''", "'x y'", '"x y"', '=', '--f', 'é', '#', '\\\n', '\t'];
  let compared = 0;
  for (let i = 0; i < 1500; i += 1) {
    const line = `f x${Array.from({ length: 1 + pick(9) }, () => parts[pick(parts.length)]).join('')}`;
    let mine;
    try {
      const commands = readShell(line);
      if (commands.length > 1) continue; // A comment ended the line; bash would run the rest.
      mine = commands[0].words.slice(1).map((w) => w.value);
    } catch (error) {
      assert.equal(error.name, 'ShellError');
    }
    let real;
    try {
      const out = execFileSync('bash', ['-c', `f() { printf '%s\\0' "$@"; }\n${line}`], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] });
      real = out.split('\0').slice(0, -1);
    } catch {
      real = undefined;
    }
    // Bash ignores a lone trailing backslash at end of input; this reader refuses it.
    if (mine === undefined && line.endsWith('\\')) continue;
    assert.deepEqual(mine, real, JSON.stringify(line));
    compared += 1;
  }
  assert.ok(compared > 1400);
});

test('token roles account for every argument, and the prompt is one of them', () => {
  const pick = random(11);
  for (let i = 0; i < 5000; i += 1) {
    const argv = randomArgs(pick);
    const v = engine.command(argv);
    if (!v.tokens) continue;
    assert.equal(v.tokens.length, argv.length);
    const prompts = argv.filter((_, j) => v.tokens[j] === 'prompt');
    assert.deepEqual(prompts, v.prompt === null ? [] : [v.prompt], JSON.stringify(argv));
  }
});

test('each daemon line gets its own answer', () => {
  const lines = ['{"type":"user","content":"Hi"}', '', '{"type":"ping"}', '{"type":"interrupt"}', 'nope', '{"type":"control"}',
    '{"type":"user","content":""}', '{"type":"user","message":{"role":"user","content":[{"type":"image"}]}}', '{"type":"user","message":{"content":[{"type":"text","text":"a"},{"type":"text","text":"b"}]}}'];
  const got = engine.frames(lines.join('\n'));
  assert.deepEqual(got.map((f) => f.kind), ['user', 'blank', 'ping', 'interrupt', 'rejected', 'rejected', 'rejected', 'rejected', 'user']);
  assert.deepEqual(got.filter((f) => f.reply).map((f) => JSON.parse(f.reply).error), ['invalid_json', 'unsupported_frame_type', 'invalid_user_message', 'unsupported_content_block']);
  assert.equal(got.at(-1).prompt, 'ab');
});

test('a transcript gives the documented result, and counts a repeated message once', () => {
  const line = (id, text, extra = {}) => JSON.stringify({ type: 'assistant', sessionId: 's', message: { id, content: [{ type: 'text', text }], usage: { input_tokens: 5, output_tokens: 2 } }, ...extra });
  const ok = JSON.parse(engine.result([line('m1', 'one'), line('m2', 'two'), line('m2', ' more')].join('\n')));
  assert.deepEqual([ok.result, ok.num_turns, ok.usage.input_tokens, ok.is_error], ['two more', 2, 10, false]);
  assert.equal(JSON.parse(engine.result(line('m1', 'limit', { isApiErrorMessage: true }))).is_error, true);
  assert.throws(() => engine.result('{"type":"user"}'), { code: 'NoAssistantMessage' });
});

test('the engine has no imports and survives repeated and hostile input', () => {
  assert.deepEqual(WebAssembly.Module.imports(new WebAssembly.Module(bytes)), []);
  const deep = `{"a":${'['.repeat(200)}${']'.repeat(200)}}`;
  assert.equal(engine.command(['--setting-json', deep, 'x']).error, 'InvalidExtraSettings');
  assert.equal(engine.frames('['.repeat(200_000))[0].kind, 'rejected');
  for (let i = 0; i < 200; i += 1) engine.result(`${'x'.repeat(100_000)}\n{"type":"result","result":"ok"}`, 'text');
  assert.equal(engine.command(['\ud800'], true).outcome, 'runs');
});
