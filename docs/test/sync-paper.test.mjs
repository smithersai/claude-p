import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import {
  copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, utimesSync, writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import test from 'node:test';

// The CLI writes relative to its own URL. Run an unchanged copy from a different cwd.
function fixture(t) {
  const root = mkdtempSync(join(tmpdir(), 'claude-p-paper-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const sourceCss = join(root, 'upstream/packages/smithers/ui/design/paper.css');
  const sourceMark = join(root, 'upstream/packages/ci/scripts/site/mark.svg');
  const css = join(root, 'docs/src/styles/paper.css');
  const mark = join(root, 'docs/src/styles/mark.svg');
  for (const file of [sourceCss, sourceMark, css]) mkdirSync(dirname(file), { recursive: true });
  copyFileSync(new URL('../sync-paper.mjs', import.meta.url), join(root, 'docs/sync-paper.mjs'));

  function run(...args) {
    const result = spawnSync(process.execPath, ['docs/sync-paper.mjs', 'upstream', ...args], {
      cwd: root, encoding: 'utf8', timeout: 10_000, env: {},
    });
    if (result.error) throw result.error;
    return result;
  }
  return { sourceCss, sourceMark, css, mark, run };
}

const light = scope => `  /* Paper */\n${scope} {\n  --sm-paper: #fff;\n}`;
const dark = scope => `${scope}[data-theme=dark] {\n  --sm-paper: #123;\n}`;
const similar = scope => `${scope} {\n  background-color: var(--sm-paper);\n}`;
const background = scope => `${scope} {\n  background: var(--sm-paper);\n}`;
const svg = '<svg viewBox="0 0 2 2"><svg x="1"><title>É</title></svg></svg>';
const expectedMark = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 2 2"><svg x="1"><title>É</title></svg></svg>\n';
const read = path => readFileSync(path, 'utf8');

test('sync keeps exactly the token rules preceding the first background rule', (t) => {
  const f = fixture(t);
  const inputMark = ` \n${svg}\t\n`;
  writeFileSync(f.sourceMark, inputMark);

  // All 3³ ordered triples after the light rule. The model operates on whole
  // rules, without scanning CSS strings or substituting selectors.
  const rules = [dark, similar, background];
  const triples = rules.flatMap(a => rules.flatMap(b => rules.map(c => [a, b, c])));
  const gap = '\n\n \t\n';
  for (const triple of triples) {
    const page = [light, ...triple];
    const input = page.map(rule => rule('.sm-paper')).join(gap);
    writeFileSync(f.sourceCss, input);
    writeFileSync(f.css, 'old CSS');
    writeFileSync(f.mark, 'old mark');
    const { status, stderr } = f.run('--write');
    assert.equal(read(f.sourceCss), input);
    assert.equal(read(f.sourceMark), inputMark);
    if (!page.includes(background)) {
      assert.equal(status, 1, input);
      assert.match(stderr, /Error: Review the Paper token boundary/);
      assert.equal(read(f.css), 'old CSS', input);
      assert.equal(read(f.mark), 'old mark', input);
    } else {
      const kept = [];
      for (const rule of page) {
        if (rule === background) break;
        kept.push(rule(':root'));
      }
      assert.equal(status, 0, stderr);
      assert.equal(read(f.css), kept.join(gap) + '\n', input);
      assert.equal(read(f.mark), expectedMark, input);
    }
  }
});

test('initial sync creates both assets and edits past the boundary leave them current', (t) => {
  const f = fixture(t);
  const media = scope =>
    `@media (prefers-color-scheme: dark) {\r\n  ${scope}:not([data-theme=light]) { --sm-paper: #123; }\r\n}`;
  const source = media('.sm-paper') + '\r\n' + background('.sm-paper');
  writeFileSync(f.sourceCss, source);
  writeFileSync(f.sourceMark, svg);
  const write = f.run('--write');
  assert.equal(write.status, 0, write.stderr);
  assert.equal(read(f.css), media(':root') + '\n');
  assert.equal(read(f.mark), expectedMark);

  // Backdate the files so even a byte-identical rewrite is observable.
  const assets = [f.css, f.mark];
  for (const path of assets) utimesSync(path, 1_000_000_000, 1_000_000_000);
  const modified = () => assets.map(path => statSync(path).mtimeMs);
  const before = modified();
  writeFileSync(f.sourceCss, source + '\n' + dark('.sm-paper'));
  const check = f.run();
  assert.equal(check.status, 0, check.stderr);
  assert.deepEqual(modified(), before);
});

test('check detects drift without repairing it and --write restores both assets', (t) => {
  const f = fixture(t);
  const expectedCss = light(':root') + '\n';
  writeFileSync(f.sourceCss, light('.sm-paper') + '\n' + background('.sm-paper'));
  writeFileSync(f.sourceMark, svg);

  for (const css of [expectedCss, expectedCss + '\n', 'old CSS']) {
    for (const mark of [expectedMark, svg + '\n', 'old mark']) {
      writeFileSync(f.css, css);
      writeFileSync(f.mark, mark);
      const check = f.run();
      const drift = css !== expectedCss ? 'paper.css' : mark !== expectedMark ? 'mark.svg' : null;
      assert.equal(check.status, drift ? 1 : 0, check.stderr);
      if (drift) assert.ok(check.stderr.includes(`Error: Paper drift in src/styles/${drift}`), check.stderr);
      assert.equal(read(f.css), css);
      assert.equal(read(f.mark), mark);

      const write = f.run('--write');
      assert.equal(write.status, 0, write.stderr);
      assert.equal(read(f.css), expectedCss);
      assert.equal(read(f.mark), expectedMark);
    }
  }
});

test('a missing upstream mark fails before --write can replace the CSS', (t) => {
  const f = fixture(t);
  writeFileSync(f.sourceCss, light('.sm-paper') + '\n' + background('.sm-paper'));
  writeFileSync(f.css, 'old CSS');
  writeFileSync(f.mark, 'old mark');
  const { status, stderr } = f.run('--write');
  assert.equal(status, 1, stderr);
  assert.match(stderr, /ENOENT.*mark\.svg/);
  assert.equal(read(f.css), 'old CSS');
  assert.equal(read(f.mark), 'old mark');
});
