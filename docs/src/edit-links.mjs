// History and wiki pages are generated, so their default edit links would open files the next sync overwrites.
const wikiSource = 'https://github.com/smithersai/claude-p/edit/main/.smithers/wiki/pages/';

export function resolveEditUrl(id, editUrl) {
  if (id === 'history' || id === 'wiki') return undefined;
  if (id.startsWith('wiki/')) return new URL(`${id.slice('wiki/'.length)}.md`, wikiSource);
  return editUrl;
}

export function onRequest({ locals }) {
  const route = locals.starlightRoute;
  route.editUrl = resolveEditUrl(route.id, route.editUrl);
}
