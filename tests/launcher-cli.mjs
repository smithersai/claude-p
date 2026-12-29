// Exercise the actual npm launcher and native executable. The empty PATH
// makes the dependency-absent behavior deterministic even on developer
// machines with Claude installed.
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { once } from 'node:events';
import {
  copyFileSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync,
  symlinkSync, truncateSync, writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';

const binary = resolve(process.argv[2]);
const root = mkdtempSync(join(tmpdir(), 'cli-check-'));
const launcher = join(root, 'bin/claude-p.js');
const platform = join(root, 'prebuilt', process.platform + '-' + process.arch);
const home = join(root, 'home');
const scratch = join(root, 'scratch');
const empty = join(root, 'empty');
const env = { HOME: home, TMPDIR: scratch, PATH: empty };
const version = JSON.parse(readFileSync(new URL('../package.json', import.meta.url), 'utf8')).version;
let count = 0;

function check(args, code, input = '') {
  const run = (program, argv) => {
    const result = spawnSync(program, argv, {
      cwd: root,
      env,
      input,
      encoding: 'utf8',
      timeout: 15000,
    });
    if (result.error) throw result.error;
    const { status, signal, stdout, stderr } = result;
    assert.equal(signal, null, JSON.stringify({ args, stderr }));
    assert.equal(status, code, JSON.stringify({ args, stdout, stderr }));
    assert.doesNotMatch(stderr, /panic|leaked memory/);
    assert.deepEqual(readdirSync(scratch), [], 'leaked hook directory');
    assert.deepEqual(readdirSync(home), [], 'wrote to HOME');
    return { stdout, stderr };
  };
  const native = run(binary, args);
  const wrapped = run(process.execPath, [launcher, ...args]);
  assert.deepEqual(wrapped, native, JSON.stringify(args));
  count++;
  return native;
}

function reject(args, pattern, input) {
  const { stdout, stderr } = check(args, 2, input);
  assert.equal(stdout, '');
  assert.match(stderr, pattern);
}

// Keep the input stream open. A write larger than the pipe buffer
// completes only after the native reader has installed its handlers.
async function incomplete(program, args, signal, code) {
  const child = spawn(program, [...args, '--timeout', signal ? '10' : '1'], {
    cwd: root, env, stdio: 'pipe', timeout: 15000,
  });
  const closed = once(child, 'close');
  let stdout = '';
  let stderr = '';
  child.stdout.setEncoding('utf8').on('data', s => { stdout += s; });
  child.stderr.setEncoding('utf8').on('data', s => { stderr += s; });
  try {
    if (signal) {
      if (!child.stdin.write(Buffer.alloc(4 * 1024 * 1024, 97))) await once(child.stdin, 'drain');
      assert.equal(child.kill(signal), true);
    } else {
      child.stdin.write('pending');
    }
    assert.deepEqual(await closed, [code, null], stderr);
    assert.equal(stdout, '');
    if (signal) assert.equal(stderr, '');
    else assert.match(stderr, /received 7 bytes/);
    assert.deepEqual(readdirSync(scratch), []);
    assert.deepEqual(readdirSync(home), []);
  } finally {
    child.stdin.destroy();
  }
}

try {
  for (const dir of [home, scratch, empty, platform, join(root, 'bin')]) {
    mkdirSync(dir, { recursive: true });
  }
  copyFileSync(new URL('../bin/claude-p.js', import.meta.url), launcher);
  symlinkSync(binary, join(platform, 'claude-p'));

  for (const flag of ['--version', '-v']) {
    assert.deepEqual(check([flag], 0), { stdout: 'claude-p ' + version + '\n', stderr: '' });
  }
  const help = check(['--help'], 0);
  assert.match(help.stdout, /--output-format/);
  assert.equal(help.stderr, '');
  assert.deepEqual(check(['-h'], 0), help);

  const rejected = [
    '-p', '--print', '--settings', '--bare', '--safe-mode', '--no-session-persistence',
    '--input-format', '--json-schema', '--max-budget-usd', '--max-turns', '--fallback-model',
    '--include-partial-messages', '--forward-subagent-text', '--replay-user-messages', '--verbose-thinking',
  ];
  for (const flag of rejected) {
    for (const token of [flag, flag + '=value']) {
      reject([token], /unsupported flag/);
    }
  }
  reject(['-xp'], /unsupported flag/);
  reject(['--output-format=stream-json'], /requires --verbose/);
  reject(['daemon', '--output-format', 'json'], /unsupported flag/);
  reject(['--extra-hook', 'Stop='], /expects/);
  reject(['--model'], /missing its value/);
  reject(['one', 'two'], /unexpected argument/);
  reject(['--input-file=absent'], /cannot read --input-file/);
  reject(['--input-file=absent', 'prompt'], /positional argument/);
  reject([], /empty prompt/, '\r\n');
  writeFileSync(join(root, 'input'), '\n');
  reject(['--input-file=input'], /empty prompt/);
  truncateSync(join(root, 'input'), 16 * 1024 * 1024 + 1);
  reject(['--input-file=input'], /16 MiB prompt limit/);

  reject(['--', '--print'], /claude executable not found[\s\S]*SpawnFailed/);
  reject([], /claude executable not found[\s\S]*SpawnFailed/, 'piped input\n');
  reject(['prompt'], /claude executable not found[\s\S]*SpawnFailed/, 'context\n');
  reject(['--cwd', 'absent', 'prompt'], /InvalidCwd/);
  env.TMPDIR = join(root, 'absent');
  reject(['prompt'], /could not create the hook directory under `[^`]*absent`: \w+; point TMPDIR[\s\S]*SpawnFailed/);
  env.TMPDIR = scratch;
  for (const [args, stage, reason] of [
    [[], 'resolve_claude', 'claude_not_found'],
    [['--cwd', 'absent'], 'cwd', 'spawn_failed'],
    [['--setting-json=[]'], 'hook_settings', 'spawn_failed'],
  ]) {
    const { stdout } = check(['daemon', ...args], 2);
    assert.equal(stdout.trimEnd().split('\n').length, 1);
    const frame = JSON.parse(stdout);
    assert.equal(frame.type, 'result');
    assert.equal(frame.subtype, 'error');
    assert.equal(frame.is_error, true);
    assert.equal(frame.error, reason);
    assert.equal(frame.stage, stage);
  }
  for (const [signal, code] of [['SIGINT', 130], ['SIGTERM', 143], ['SIGHUP', 129], [null, 124]]) {
    await incomplete(binary, [], signal, code);
    await incomplete(process.execPath, [launcher], signal, code);
    count++;
  }
  console.log('native and npm launchers agreed on ' + count + ' cases');
} finally {
  rmSync(root, { recursive: true, force: true });
}
