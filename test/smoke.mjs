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
