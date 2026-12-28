import assert from 'node:assert/strict';
import { project } from '../src/transcript.mjs';
import { render } from '../src/output.mjs';

const sample = Buffer.from([
  '{"type":"assistant","sessionId":"sample","message":{"id":"m","usage":{"input_tokens":2},"content":[{"type":"text","text":"a"}]}}',
  '{"type":"assistant","message":{"id":"m","usage":{"output_tokens":3},"content":[{"type":"text","text":"b"}]}}',
].join('\n'));
const p = project(sample, { maxInputBytes: 1024, maxLineBytes: 512 });
assert.equal(render(p, 'text'), 'ab\n');
assert.equal(JSON.parse(render(p, 'json', 4)).usage.output_tokens, 3);
assert.throws(() => project(sample, { maxInputBytes: 32, maxLineBytes: 32 }), /limit/);
console.log('exact exported core smoke passed');

const limits = { maxInputBytes: 4096, maxLineBytes: 2048 };
const edge = Buffer.from(String.raw`{"type":"result","result":"quote \" 18446744073709551615 and 2e6","duration_api_ms":18446744073709551615,"num_turns":4294967295,"total_cost_usd":2.5e-4,"usage":{"input_tokens":9007199254740993,"output_tokens":1.0,"cache_read_input_tokens":"42","cache_creation_input_tokens":5e2},"permission_denials":[{"tool_name":"7"}]}`);
const large = project(edge, limits);
assert.equal(large.api, 18446744073709551615n);
assert.equal(large.usage.input_tokens, 9007199254740993n);
assert.equal(large.usage.output_tokens, 0n);
assert.equal(large.usage.cache_read_input_tokens, 0n);
assert.equal(large.usage.cache_creation_input_tokens, 0n);
assert.equal(large.cost, 0.00025);
for (const format of ['json', 'stream-json']) {
  const line = render(large, format);
  assert.match(line, /"duration_api_ms":18446744073709551615,/);
  assert.match(line, /"input_tokens":9007199254740993,/);
  assert.match(line, /"num_turns":4294967295,/);
  assert.deepEqual(JSON.parse(line).permission_denials, [{ tool_name: '7' }]);
  assert.equal(JSON.parse(line).result, 'quote " 18446744073709551615 and 2e6');
}
console.log('lossless integer and literal string checks passed');
