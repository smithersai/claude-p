// BigInt counters must be emitted as decimal JSON numbers, even on Node 18.
// Delegate all keys, strings, arrays and arbitrary nested values to JSON.
function encodeFields(fields, usage = false) {
  const entries = [];
  for (const [key, value] of Object.entries(fields)) {
    const encoded = usage && key === 'usage' ? encodeFields(value)
      : typeof value === 'bigint' ? String(value) : JSON.stringify(value);
    if (encoded !== undefined) entries.push(JSON.stringify(key) + ':' + encoded);
  }
  return '{' + entries.join(',') + '}';
}
export const formats = Object.freeze(['text', 'json', 'stream-json']);

export function render(summary, format, duration = 0) {
  if (format === 'text') return summary.text.endsWith('\n') ? summary.text : summary.text + '\n';
  if (!formats.includes(format)) throw Error('invalid output format');
  const data = {
    type: 'result',
    subtype: summary.subtype ?? (summary.error ? 'error_during_execution' : 'success'),
    session_id: summary.session,
    result: summary.text,
    is_error: summary.error,
    duration_ms: duration,
    duration_api_ms: summary.api,
    num_turns: summary.turns,
    total_cost_usd: Number.isFinite(summary.cost) ? summary.cost : 0,
    usage: summary.usage,
    permission_denials: summary.denials,
  };
  const result = encodeFields(data, true) + '\n';
  return format === 'stream-json' && summary.lines.length ? summary.lines.join('\n') + '\n' + result : result;
}
