// <claude-p-check mode="command | frames | transcript">
// Nothing loads until the reader focuses the box, and nothing they paste leaves the page.
import { advise } from './advise.mjs';
import { loadEngine } from './engine.mjs';

const MODES = {
  command: {
    label: 'Your command',
    hint: 'claude -p --allowedTools Read "Summarize the README"',
    note: 'Paste a claude -p or claude-p command. It is checked in this page and never run.',
  },
  frames: {
    label: 'Daemon input, one JSON message per line',
    hint: '{"type":"user","content":"Summarize the README"}',
    note: 'Paste what you send to claude-p daemon. It is checked in this page and never sent.',
  },
  transcript: {
    label: 'Session transcript (JSONL)',
    hint: '{"type":"assistant","message":{"id":"m1","content":[{"type":"text","text":"Done"}]}}',
    note: 'Paste or open a transcript to see the result claude-p would print. It stays in this page.',
  },
};

const STYLE = `
:host { display: block; font: inherit; color: var(--sl-color-text, #1b1b1f); --edge: var(--sl-color-hairline, #8a8a94); --good: var(--diag-green, #046443); --bad: var(--diag-rose, #b11643); }
label { display: block; font-weight: 600; }
.note { margin: .25rem 0 .5rem; font-size: .875rem; }
textarea { box-sizing: border-box; width: 100%; min-height: 6rem; padding: .75rem; resize: vertical; border: 1px solid var(--edge); border-radius: 4px; background: transparent; color: inherit; font: .875rem/1.5 var(--sl-font-mono, ui-monospace, monospace); }
:is(textarea, button, input, summary, pre):focus-visible { outline: 2px solid var(--sl-color-accent, #0b57d0); outline-offset: 2px; }
.row { display: flex; gap: .5rem; align-items: center; margin: .5rem 0; font-weight: 400; font-size: .875rem; }
.row:has(input[type=file]) { flex-wrap: wrap; }
input[type=file] { max-width: 100%; min-width: 0; }
h3 { margin: 1rem 0 .25rem; font-size: 1.125rem; }
h4 { margin: 1rem 0 .25rem; font-size: 1rem; }
.good { color: var(--good); } .bad { color: var(--bad); }
p, ul { margin: .25rem 0; } ul { padding-inline-start: 1.25rem; }
pre { margin: .25rem 0; padding: .75rem; overflow-x: auto; border: 1px solid var(--edge); border-radius: 4px; font: .875rem/1.5 var(--sl-font-mono, ui-monospace, monospace); white-space: pre-wrap; overflow-wrap: anywhere; }
table { border-collapse: collapse; width: 100%; font-size: .875rem; } th, td { padding: .25rem .5rem .25rem 0; text-align: start; vertical-align: top; border-bottom: 1px solid var(--edge); overflow-wrap: anywhere; }
button { min-height: 2.75rem; padding: 0 1rem; font: inherit; color: inherit; background: transparent; border: 1px solid var(--edge); border-radius: 4px; cursor: pointer; }
summary { padding: .625rem 0; cursor: pointer; }
`;

const ROLES = {
  prompt: 'The prompt', forwarded: 'Passed to claude', value: 'Value for the option before it',
  option: 'Read by claude-p', separator: 'Ends the options', mode: 'Starts daemon mode',
};
const FRAME = {
  user: 'Queued as a prompt', ping: 'Answered with pong', interrupt: 'Interrupts the current turn, if any',
  blank: 'Ignored', rejected: 'Rejected',
};

let engine;
/** One engine for every element on the page; a failed load can be retried. */
function sharedEngine() {
  engine ??= fetch(new URL('./claude-p.wasm', import.meta.url))
    .then((r) => (r.ok ? r.arrayBuffer() : Promise.reject(new Error(`HTTP ${r.status}`))))
    .then(loadEngine)
    .catch((error) => {
      engine = undefined;
      throw error;
    });
  return engine;
}

export class ClaudePCheck extends HTMLElement {
  #input;
  #output;
  #headless;
  #turn = 0;

  connectedCallback() {
    if (this.shadowRoot) return;
    const mode = MODES[this.getAttribute('mode')] ? this.getAttribute('mode') : 'command';
    const text = MODES[mode];
    const root = this.attachShadow({ mode: 'open' });
    this.#input = make('textarea', { id: 'in', placeholder: text.hint, spellcheck: false, autocapitalize: 'off' });
    this.#input.setAttribute('aria-describedby', 'note');
    this.#output = make('div', { role: 'status' });
    root.append(make('style', {}, STYLE), make('label', { htmlFor: 'in' }, text.label), make('p', { className: 'note', id: 'note' }, text.note), this.#input);
    if (mode === 'command') {
      this.#headless = make('input', { type: 'checkbox' });
      this.#headless.addEventListener('change', () => this.check(mode));
      root.append(make('label', { className: 'row' }, this.#headless, 'Runs without a terminal, such as CI or cron'));
    }
    if (mode === 'transcript') root.append(this.#filePicker(mode));
    root.append(this.#output);
    this.#input.addEventListener('focus', () => sharedEngine().catch(() => {}), { once: true });
    this.#input.addEventListener('input', () => this.check(mode));
  }

  get value() { return this.#input.value; }
  set value(text) { this.#input.value = text; }

  /** Check the current text and show the outcome. Later calls win. */
  async check(mode = this.getAttribute('mode') ?? 'command', text = this.#input.value) {
    const turn = (this.#turn += 1);
    if (text.trim() === '') return this.#output.replaceChildren();
    let parts;
    try {
      const ready = await sharedEngine();
      if (turn !== this.#turn) return;
      parts = render[mode](ready, text, !this.#headless?.checked);
    } catch (error) {
      if (turn !== this.#turn) return;
      parts = error.name === 'ShellError' || error.code
        ? [heading('Can’t check this', 'bad'), make('p', {}, explain(error))]
        : [heading('The checker didn’t load', 'bad'), make('p', {}, 'Check your connection, then try again.'), button('Try again', () => this.check(mode, text))];
    }
    this.#output.replaceChildren(...parts);
  }

  #filePicker(mode) {
    const file = make('input', { type: 'file', accept: '.jsonl,.json,.txt' });
    file.addEventListener('change', async () => {
      if (file.files[0]) await this.check(mode, await file.files[0].text());
    });
    return make('label', { className: 'row' }, 'Or open a file', file);
  }
}

function explain(error) {
  if (error.code === 'NoAssistantMessage') return 'The transcript has no assistant message yet, so claude-p has no result to print.';
  return error.code ?? error.message;
}

const render = {
  command(ready, text, terminal) {
    const report = advise(ready, text, terminal);
    if (!report) return [heading('No claude command found', 'bad'), make('p', {}, 'Paste the line that starts claude or claude-p.')];
    const { before, after, changes, corrected } = report;
    const lostPrompt = changes.some((c) => c.silent);
    const parts = [];
    if (before.outcome === 'refused') {
      parts.push(heading(`claude-p refuses this command (exit ${before.exit})`, 'bad'));
      if (corrected === null) parts.push(block(before.stderr, 'Error message'));
    } else if (lostPrompt) {
      parts.push(heading('This runs without your prompt', 'bad'));
    } else if (before.outcome === 'runs') {
      parts.push(heading(changes.length || report.ported ? 'This works with claude-p' : 'claude-p accepts this command', 'good'));
    } else {
      parts.push(heading(`This prints the ${before.outcome}`, 'good'));
    }
    if (corrected !== null) {
      parts.push(make('h4', {}, 'Use this command'), block(corrected, 'Corrected command'), copyButton(corrected));
    } else if (after.outcome === 'refused' && changes.length > 0) {
      parts.push(make('p', {}, 'Still refused after those changes:'), block(after.stderr, 'Remaining error'));
    }
    if (changes.length > 0) {
      parts.push(make('h4', {}, 'What changed'), make('ul', {}, ...changes.map((c) => make('li', {}, make('strong', {}, c.what), `. ${c.why}`))));
    }
    if (after.outcome === 'runs') parts.push(make('p', {}, make('strong', {}, 'Prompt: '), promptText(after)));
    if (report.notes.length > 0) parts.push(make('h4', {}, 'Before you run it'), make('ul', {}, ...report.notes.map((n) => make('li', {}, n))));
    if (before.outcome === 'refused' && corrected !== null) parts.push(details('Error message', block(before.stderr, 'Error message')));
    if (after.argv) {
      parts.push(details('What claude receives', block(after.argv.map((a) => (a === after.argv[2] ? '…' : a)).join('\n'), 'Arguments passed to claude')));
    }
    if (before.tokens) {
      parts.push(details('How each argument is read', table(['Argument', 'Read as'], report.args.map((a, i) => [a.value, ROLES[before.tokens[i]]]))));
    }
    return parts;
  },
  frames(ready, text) {
    const lines = ready.frames(text);
    const bad = lines.filter((l) => l.kind === 'rejected').length;
    const head = bad === 0 ? heading('claude-p accepts every line', 'good') : heading(`claude-p rejects ${bad} of ${lines.length} lines`, 'bad');
    const rows = lines.map((l, i) => [String(i + 1), FRAME[l.kind], l.prompt ?? l.reply ?? '']);
    return [head, table(['Line', 'What happens', 'Prompt or reply'], rows)];
  },
  transcript(ready, text) {
    const result = JSON.parse(ready.result(text, 'json'));
    // Duration is measured by a live run, so a transcript cannot give it.
    delete result.duration_ms;
    return [
      heading(result.is_error ? 'This run fails (exit 1)' : 'This run succeeds (exit 0)', result.is_error ? 'bad' : 'good'),
      make('p', {}, 'The JSON result, without duration_ms:'),
      block(JSON.stringify(result, null, 2), 'JSON result'),
    ];
  },
};

function promptText(v) {
  if (v.mode === 'daemon') return 'read from stdin, one JSON message per line';
  if (v.source === 'input_file') return 'read from the input file';
  if (v.source === 'stdin') return 'read from stdin';
  return v.prompt;
}

function make(tag, props = {}, ...children) {
  const { role, ...rest } = props;
  const node = Object.assign(document.createElement(tag), rest);
  if (role) node.setAttribute('role', role);
  node.append(...children);
  return node;
}

function heading(text, tone) {
  return make('h3', { className: tone }, text);
}

function block(text, name) {
  const pre = make('pre', { tabIndex: 0, role: 'group' }, text);
  pre.setAttribute('aria-label', name);
  return pre;
}

function button(text, action) {
  const node = make('button', { type: 'button' }, text);
  node.addEventListener('click', action);
  return node;
}

function copyButton(text) {
  const node = button('Copy', async () => {
    try {
      await navigator.clipboard.writeText(text);
      node.textContent = 'Copied';
    } catch {
      node.textContent = 'Couldn’t copy. Select the text instead.';
    }
  });
  return node;
}

function details(title, ...children) {
  return make('details', {}, make('summary', {}, title), ...children);
}

function table(head, rows) {
  const row = (cells, tag) => make('tr', {}, ...cells.map((c) => make(tag, {}, c)));
  return make('table', {}, make('thead', {}, row(head, 'th')), make('tbody', {}, ...rows.map((r) => row(r, 'td'))));
}

customElements.define('claude-p-check', ClaudePCheck);
