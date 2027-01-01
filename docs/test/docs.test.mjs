import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { delimiter, join } from 'node:path';
import test from 'node:test';

const page = (path) => readFileSync(new URL(`../src/content/docs/${path}`, import.meta.url), 'utf8');

test('the missing-binary fix reruns postinstall', () => {
  const lines = page('guides/debugging-and-diagnostics.mdx').split('\n');
  const row = lines.find((line) => line.startsWith('| Missing binary'));
  assert.match(row, /npm rebuild claude-p/);
  assert.doesNotMatch(row, /npm install claude-p/);
});

test('the stop_failure example keeps its error text and counters', () => {
  const lines = page('reference/daemon-protocol.mdx').split('\n');
  const example = lines.find((line) => line.startsWith('{') && line.includes('"error":"stop_failure"'));
  assert.ok(example, 'no stop_failure example');
  const frame = JSON.parse(example);
  assert.equal(frame.is_error, true);
  assert.notEqual(frame.result, '');
  assert.ok(frame.num_turns > 0);
  assert.ok(frame.usage.output_tokens > 0);
});

test('review-commit.sh reviews the commit, not the working tree', (t) => {
  const tutorial = page('tutorials/first-automation.mdx');
  const script = tutorial.match(/```bash\n(#!\/usr\/bin\/env bash\n[\s\S]*?\n)```/)?.[1];
  assert.ok(script, 'no review-commit.sh in the tutorial');
  const dir = mkdtempSync(join(tmpdir(), 'claude-p-docs-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const repo = join(dir, 'repo');
  const bin = join(dir, 'bin');
  const capture = join(dir, 'prompt.txt');
  mkdirSync(repo);
  mkdirSync(bin);
  writeFileSync(join(dir, 'review-commit.sh'), script);
  // The stub saves the prompt, then exits 2 so the script takes the branch that does not need jq.
  writeFileSync(
    join(bin, 'npx'),
    '#!/bin/sh\nwhile [ "$#" -gt 0 ]; do\n  [ "$1" != --input-file ] || cp "$2" "$CAPTURE"\n  shift\ndone\nexit 2\n',
    { mode: 0o755 },
  );
  const env = {
    ...process.env,
    PATH: `${bin}${delimiter}${process.env.PATH}`,
    CAPTURE: capture,
    GIT_CONFIG_GLOBAL: '/dev/null',
  };
  const identity = ['-c', 'user.name=Test', '-c', 'user.email=test@example.com'];
  const git = (...args) => execFileSync('git', [...identity, ...args], { cwd: repo, env });
  git('init', '-q');
  writeFileSync(join(repo, 'a.txt'), 'base\n');
  writeFileSync(join(repo, 'b.txt'), 'base\n');
  git('add', '.');
  git('commit', '-qm', 'base');
  writeFileSync(join(repo, 'a.txt'), 'in-commit\n');
  git('commit', '-qam', 'change');
  writeFileSync(join(repo, 'b.txt'), 'working-tree\n');
  const run = spawnSync('bash', [join(dir, 'review-commit.sh')], { cwd: repo, env, encoding: 'utf8' });
  assert.equal(run.status, 2, run.stderr);
  const prompt = readFileSync(capture, 'utf8');
  assert.match(prompt, /in-commit/);
  assert.doesNotMatch(prompt, /b\.txt|working-tree/);
});
