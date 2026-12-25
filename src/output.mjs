const rawInt = n => typeof n === 'bigint' ? JSON.rawJSON(String(n)) : n;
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
    duration_api_ms: rawInt(summary.api),
    num_turns: rawInt(summary.turns),
    total_cost_usd: Number.isFinite(summary.cost) ? summary.cost : 0,
    usage: Object.fromEntries(Object.entries(summary.usage).map(([k, n]) => [k, rawInt(n)])),
    permission_denials: summary.denials,
  };
  const result = JSON.stringify(data) + '\n';
  return format === 'stream-json' && summary.lines.length ? summary.lines.join('\n') + '\n' + result : result;
}
