// Drives the real page in Chromium: load cost, latency, keyboard use,
// layout, and what a reader sees. Needs Playwright (PLAYWRIGHT=/path/to/playwright).
// Usage: node test/browser.mjs [screenshot dir]
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { readFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { join } from 'node:path';

const { chromium } = createRequire(import.meta.url)(process.env.PLAYWRIGHT ?? 'playwright');
const root = new URL('../web/', import.meta.url).pathname;
const shots = process.argv[2];
const TYPES = { html: 'text/html', mjs: 'text/javascript', wasm: 'application/wasm' };
let broken = false;
const hits = [];
const server = createServer(async (req, res) => {
  const name = req.url === '/' ? 'index.html' : req.url.slice(1);
  hits.push(name);
  if (broken && name.endsWith('.wasm')) return res.writeHead(503).end();
  try {
    const body = await readFile(join(root, name));
    // Stands in for the strictest policy that still allows WebAssembly.
    res.writeHead(200, { 'content-type': TYPES[name.split('.').at(-1)], 'content-security-policy': "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'" });
    res.end(body);
  } catch {
    res.writeHead(404).end();
  }
});
await new Promise((done) => server.listen(0, '127.0.0.1', done));
const url = `http://127.0.0.1:${server.address().port}/`;
const browser = await chromium.launch();
const out = {};

const page = await browser.newPage({ viewport: { width: 1280, height: 900 } });
const problems = [];
page.on('pageerror', (e) => problems.push(String(e)));
page.on('request', (r) => r.url().startsWith(url) || problems.push(`outside request ${r.url()}`));
await page.goto(url, { waitUntil: 'networkidle' });
assert.ok(!hits.some((h) => h.endsWith('.wasm')), 'the engine must not load before it is needed');
const box = page.getByLabel('Your command');
const status = page.locator('claude-p-check[mode=command] [role=status]');

const started = performance.now();
await box.fill('claude-p --allowedTools Read "Fix the bug"');
await status.getByRole('heading', { name: /refuses this command/ }).waitFor();
out.firstAnswerMs = Math.round(performance.now() - started);
await status.getByText('claude-p --allowedTools Read -- "Fix the bug"', { exact: true }).waitFor();
if (shots) await page.screenshot({ path: join(shots, 'desktop.png'), fullPage: true });

await page.getByLabel(/without a terminal/).check();
await status.getByRole('heading', { name: 'This runs without your prompt' }).waitFor();
if (shots) await page.screenshot({ path: join(shots, 'silent.png'), fullPage: true });

// Pasted text is data: markup must never become elements.
await box.fill('claude-p \'<img src=x onerror="document.title=1">\'');
await status.getByRole('heading', { name: 'claude-p accepts this command' }).waitFor();
assert.equal(await status.locator('img').count(), 0);

await page.getByLabel(/Daemon input/).fill('{"type":"user","content":"Hi"}\nnope');
await page.getByRole('heading', { name: 'claude-p rejects 1 of 2 lines' }).waitFor();
await page.getByLabel(/Session transcript/).fill('{"type":"assistant","sessionId":"s","message":{"id":"m","content":[{"type":"text","text":"Done"}]}}');
await page.getByRole('heading', { name: 'This run succeeds (exit 0)' }).waitFor();
await box.fill('claude --allowedTools Bash(git log)');
await status.getByText(/Quote the word that starts with “Bash”/).waitFor();
if (shots) await page.screenshot({ path: join(shots, 'all.png'), fullPage: true });

const timing = (work) => page.evaluate(work);
out.editMs = await timing(async () => {
  const el = document.querySelector('claude-p-check');
  const times = [];
  for (let i = 0; i < 300; i += 1) {
    const start = performance.now();
    await el.check('command', `claude -p --max-turns 3 --output-format stream-json --allowedTools Read "Fix bug ${i}"`);
    el.shadowRoot.querySelector('[role=status]').getBoundingClientRect();
    times.push(performance.now() - start);
  }
  times.sort((a, b) => a - b);
  return { p50: +times[150].toFixed(2), p95: +times[285].toFixed(2), max: +times[299].toFixed(2) };
});
out.transcript = await timing(async () => {
  const line = (i) => JSON.stringify({ type: 'assistant', uuid: `u${i}`, sessionId: 's', message: { id: `m${i}`, usage: { input_tokens: 1 }, content: [{ type: 'text', text: 'lorem ipsum '.repeat(80) }] } });
  const text = Array.from({ length: 10_000 }, (_, i) => line(i)).join('\n');
  const start = performance.now();
  await document.querySelector('[mode=transcript]').check('transcript', text);
  return { megabytes: +(text.length / 1e6).toFixed(1), ms: Math.round(performance.now() - start) };
});

for (const [name, options] of Object.entries({ phone: { viewport: { width: 320, height: 640 } }, dark: { viewport: { width: 1280, height: 900 }, colorScheme: 'dark' } })) {
  const other = await browser.newPage(options);
  await other.goto(url);
  await other.getByLabel('Your command').fill('claude -p --json-schema \'{"type":"object"}\' --allowedTools Read "List TODOs"');
  await other.getByRole('heading', { name: 'Use this command' }).waitFor();
  const wide = await other.evaluate(() => document.documentElement.scrollWidth - innerWidth);
  assert.ok(wide <= 0, `${name} scrolls sideways by ${wide}px`);
  if (shots) await other.screenshot({ path: join(shots, `${name}.png`), fullPage: true });
}

// Keyboard only: reach the box, get an answer, reach Copy.
const keys = await browser.newPage();
await keys.goto(url);
await keys.keyboard.press('Tab');
await keys.keyboard.type('claude -p "Hi"');
await keys.getByRole('button', { name: 'Copy' }).waitFor();
await keys.keyboard.press('Tab');
await keys.keyboard.press('Tab');
await keys.keyboard.press('Tab');
assert.equal(await keys.evaluate(() => document.activeElement.shadowRoot.activeElement.textContent), 'Copy');

// A failed download is reported, and Try again recovers.
broken = true;
const flaky = await browser.newPage();
await flaky.goto(url);
await flaky.getByLabel('Your command').fill('claude -p "Hi"');
await flaky.getByRole('heading', { name: 'The checker didn’t load' }).waitFor();
broken = false;
await flaky.getByRole('button', { name: 'Try again' }).click();
await flaky.getByRole('heading', { name: 'Use this command' }).waitFor();

assert.deepEqual(problems, []);
console.log(JSON.stringify(out, null, 2));
await browser.close();
server.close();
