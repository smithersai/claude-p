import assert from 'node:assert/strict';
import test from 'node:test';
import { onRequest } from '../src/edit-links.mjs';

const original = 'https://example.com/page.mdx';
const editLink = (id) => {
  const locals = { starlightRoute: { id, editUrl: new URL(original) } };
  onRequest({ locals });
  return locals.starlightRoute.editUrl?.href;
};

test('generated pages do not link to their generated MDX', () => {
  assert.equal(editLink('history'), undefined);
  assert.equal(editLink('wiki'), undefined);
  const source = 'https://github.com/smithersai/claude-p/edit/main/.smithers/wiki/pages/daemon-protocol.md';
  assert.equal(editLink('wiki/daemon-protocol'), source);
});

test('handwritten pages keep their edit link', () => {
  assert.equal(editLink('reference/daemon-protocol'), original);
});
