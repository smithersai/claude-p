import assert from 'node:assert/strict';
import test from 'node:test';
import { createRenderer } from '../src/mermaid.mjs';

test('both themes are inline and an invalid diagram does not spoil a later render', async (t) => {
  const renderer = createRenderer();
  t.after(() => renderer.close());
  const diagram = 'flowchart LR\n A[Input] --> B[Output]';
  const first = await renderer.render('diagram', diagram);
  for (const theme of ['light', 'dark']) {
    assert.ok(first.includes(`class="cp-mermaid-${theme}"`));
    assert.ok(first.includes(`id="diagram-${theme}"`));
  }
  assert.equal(first.match(/<svg\b/g)?.length, 2);
  assert.doesNotMatch(first, /<script\b|cdn\.jsdelivr\.net/i);
  await assert.rejects(renderer.render('broken', 'not a diagram'));
  assert.equal(await renderer.render('diagram', diagram), first);
});

test('a missing browser gives an actionable setup error', async (t) => {
  const renderer = createRenderer('/nonexistent/claude-p/chromium');
  t.after(() => renderer.close());
  await assert.rejects(renderer.render('diagram', 'flowchart LR\n A --> B'), /CHROME_PATH/);
});

test('closing a renderer before rendering succeeds', async () => {
  const renderer = createRenderer('');
  await renderer.close();
});
