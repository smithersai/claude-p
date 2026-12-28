export const counters = Object.freeze([
  'input_tokens', 'output_tokens', 'cache_read_input_tokens', 'cache_creation_input_tokens',
]);
const max64 = (1n << 64n) - 1n;
const max32 = (1n << 32n) - 1n;
const zero = () => Object.fromEntries(counters.map(k => [k, 0n]));
const add = (a, b) => a + b > max64 ? max64 : a + b;
const object = x => x !== null && typeof x === 'object' && !Array.isArray(x);
const str = x => typeof x === 'string' ? x : undefined;
const trim = x => x.replace(/^[ \r\n\t]+|[ \r\n\t]+$/g, '');
const decoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });

function uniqueKeys(source) {
  // Syntax has already been validated. Only strings and nesting matter here.
  const scopes = [];
  for (const match of source.matchAll(/"(?:[^"\\]|\\.)*"|[{}\[\]]/gu)) {
    const token = match[0];
    if (token === '{' || token === '[') scopes.push(token === '{' ? new Set() : null);
    else if (token === '}' || token === ']') scopes.pop();
    else {
      const keys = scopes.at(-1);
      if (!keys) continue;
      let end = match.index + token.length;
      while (/[ \t\r\n]/.test(source[end] ?? '')) end++;
      if (source[end] !== ':') continue;
      const key = JSON.parse(token);
      if (keys.has(key)) return false;
      keys.add(key);
    }
  }
  return true;
}

function parseLine(bytes) {
  try {
    const raw = decoder.decode(bytes);
    const event = JSON.parse(raw);
    if (!object(event) || !uniqueKeys(raw)) return null;
    // Older Node versions do not provide a reviver's source context. Keep a
    // parallel view with numeric tokens quoted, skipping complete strings.
    // Inspect the original values to distinguish numbers from numeric strings.
    const tokens = JSON.parse(raw.replace(
      /"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g,
      token => token[0] === '"' ? token : '"' + token + '"',
    ));
    const numbers = new WeakMap();
    const remember = (owner, source) => {
      if (!object(owner)) return;
      const fields = new Map();
      for (const key of Object.keys(owner)) {
        if (typeof owner[key] === 'number') fields.set(key, source[key]);
      }
      numbers.set(owner, fields);
    };
    remember(event, tokens);
    remember(event.usage, tokens.usage);
    remember(event.message?.usage, tokens.message?.usage);
    return { event, raw, numbers };
  } catch (e) {
    if (!(e instanceof SyntaxError || e instanceof TypeError || e instanceof RangeError)) throw e;
  }
  return null;
}

function uint(source, max = max64) {
  if (!/^-?[0-9]{1,20}$/.test(source ?? '')) return undefined;
  const n = BigInt(source);
  return n >= 0n && n <= max ? n : undefined;
}

function cost(value, source) {
  if (!Number.isFinite(value)) return 0;
  if (/[eE.]/.test(source)) return value;
  const limit = 1n << 63n;
  return source.length <= 20 && BigInt(source) >= -limit && BigInt(source) < limit ? value : 0;
}

function collect(input, start, end, maxLineBytes, wanted) {
  let session = '', text = '', error = false, seen = false, turns = 0;
  let lastId, terminal = {}, matchEnd = 0;
  const usage = zero(), messages = new Map(), ids = new Set(), lines = [];
  while (start < end) {
    let lf = input.indexOf(10, start);
    if (lf < 0 || lf > end) lf = end;
    const line = input.subarray(start, lf);
    start = lf + 1;
    if (line.length > maxLineBytes) continue;
    const item = parseLine(line.at(-1) === 13 ? line.subarray(0, -1) : line);
    if (!item) continue;
    const { event, raw, numbers } = item;
    const number = (o, key, max) => uint(numbers.get(o)?.get(key), max);
    if (event.type !== 'result') lines.push(raw);
    const id = str(event.uuid);
    if (id !== undefined && ids.has(id)) continue;
    if (id !== undefined) ids.add(id);
    session ||= str(event.sessionId) ?? str(event.session_id) ?? '';
    if (event.type === 'assistant') {
      const msg = object(event.message) ? event.message : {};
      const msgId = str(msg.id);
      if (msgId === undefined || msgId !== lastId) text = '';
      lastId = msgId;
      seen = true;
      terminal = {};
      if (msgId === undefined || !messages.has(msgId)) turns++;
      if (msgId !== undefined && !messages.has(msgId)) messages.set(msgId, zero());
      for (const key of counters) {
        const value = number(msg.usage, key) ?? 0n;
        if (msgId === undefined) usage[key] = add(usage[key], value);
        else if (value > 0n) messages.get(msgId)[key] = value;
      }
      if (Array.isArray(msg.content)) {
        text += msg.content.filter(b => object(b) && b.type === 'text' && typeof b.text === 'string')
          .map(b => b.text).join('');
      }
      error = event.isApiErrorMessage === true || msg.model === '<synthetic>';
      if (error) terminal.subtype = 'error_during_execution';
    } else if (event.type === 'result') {
      lastId = undefined;
      const subtype = str(event.subtype);
      const result = str(event.result);
      if (typeof event.is_error === 'boolean') error = event.is_error;
      else if (subtype !== undefined) error = subtype.startsWith('error');
      else if (result !== undefined && trim(result) !== trim(text)) error = false;
      if (result !== undefined) {
        text = result;
        seen = true;
      } else if (error && Array.isArray(event.errors)) {
        text = event.errors.filter(x => typeof x === 'string').join('\n');
        seen = true;
      }
      terminal = {
        subtype, turns: number(event, 'num_turns', max32),
        api: number(event, 'duration_api_ms'),
        cost: cost(event.total_cost_usd, numbers.get(event)?.get('total_cost_usd')),
        usage: counters.map(k => number(event.usage, k)),
        denials: Array.isArray(event.permission_denials) ? event.permission_denials : [],
      };
    } else continue;
    if (wanted && trim(wanted) === trim(text)) matchEnd = Math.min(start, end);
  }
  if (!seen) throw Error('no assistant or result text');
  for (const totals of messages.values()) for (const k of counters) usage[k] = add(usage[k], totals[k]);
  counters.forEach((k, i) => { usage[k] = terminal.usage?.[i] ?? usage[k]; });
  return { text, session, error, subtype: terminal.subtype, turns: terminal.turns ?? BigInt(turns),
    api: terminal.api ?? 0n, cost: terminal.cost ?? 0, usage, denials: terminal.denials ?? [],
    lines, matchEnd };
}

export function project(input, limits, { offset = 0, stopText } = {}) {
  if (!Buffer.isBuffer(input)) throw Error('input must be a byte buffer');
  if (!Number.isSafeInteger(offset) || offset < 0) throw Error('invalid offset');
  if (input.length > limits.maxInputBytes) throw Error('input byte limit exceeded');
  let start = offset;
  if (start > 0 && start < input.length && input[start - 1] !== 10) {
    const newline = input.indexOf(10, start);
    start = newline < 0 ? input.length : newline + 1;
  }
  const result = collect(input, start, input.length, limits.maxLineBytes, stopText);
  if (result.matchEnd && trim(result.text) !== trim(stopText)) {
    return collect(input, start, result.matchEnd, limits.maxLineBytes);
  }
  return result;
}
