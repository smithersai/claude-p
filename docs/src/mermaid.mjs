// Renders ```mermaid fences to light and dark SVG at build time, so pages load no Mermaid runtime.
// Needs Google Chrome, or set CHROME_PATH to another Chromium binary.
import { createRequire } from 'node:module';
import { chromium } from 'playwright-core';

const mermaidPath = createRequire(import.meta.url).resolve('@mermaid-js/tiny');
const themes = { light: 'default', dark: 'dark' };

export function createRenderer(executablePath = process.env.CHROME_PATH) {
  let browser;
  const launch = () => {
    const launching = chromium
      .launch(executablePath ? { executablePath } : { channel: 'chrome' })
      .catch((cause) => {
        // Forget a failed launch so the next render retries it.
        if (browser === launching) browser = undefined;
        throw new Error('Mermaid diagrams need Google Chrome at build time; install it or set CHROME_PATH', { cause });
      });
    return launching;
  };
  return {
    async render(id, source) {
      // Mermaid keeps global state and documents compile concurrently, so every diagram gets its own page.
      const page = await (await (browser ??= launch())).newPage();
      try {
        await page.addScriptTag({ path: mermaidPath });
        return await page.evaluate(
          async ({ id, source, themes }) => {
            let html = '';
            for (const [name, theme] of Object.entries(themes)) {
              // Arial has metric-compatible substitutes on Linux, so labels measured in CI fit in readers' browsers.
              const fontFamily = 'Arial, Helvetica, sans-serif';
              mermaid.initialize({ startOnLoad: false, theme, securityLevel: 'strict', fontFamily, themeVariables: { fontFamily } });
              const { svg } = await mermaid.render(`${id}-${name}`, source);
              html += `<div class="cp-mermaid-${name}">${svg}</div>`;
            }
            return html;
          },
          { id, source, themes },
        );
      } finally {
        await page.close();
      }
    },
    async close() {
      const closing = browser;
      browser = undefined;
      await (await closing?.catch(() => {}))?.close();
    },
  };
}

export default function mermaid() {
  const renderer = createRenderer();
  // A factory runs once per document, so ids are unique on a page and stable across builds.
  const plugin = () => {
    let count = 0;
    return {
      name: 'cp-mermaid',
      element: {
        filter: ['pre'],
        async visit(node, ctx) {
          const className = node.children[0]?.properties?.className ?? [];
          if (![className].flat().includes('language-mermaid')) return;
          const id = `cp-mermaid-${count++}`;
          const source = ctx.textContent(node).trim();
          const value = await renderer.render(id, source).catch((cause) => {
            throw new Error(`Mermaid diagram failed in ${ctx.fileURL}: ${cause.message}`, { cause });
          });
          return {
            type: 'element',
            tagName: 'figure',
            // Pagefind skips SVG text, so index the source to keep diagrams searchable.
            properties: { className: ['cp-diagram', 'cp-mermaid'], 'data-source': source, 'data-pagefind-index-attrs': 'data-source' },
            children: [{ type: 'raw', value }],
          };
        },
      },
    };
  };
  return {
    name: 'cp-mermaid',
    hooks: {
      // Must precede Starlight, whose Expressive Code plugin claims every remaining <pre>.
      'astro:config:setup': ({ config }) => void config.markdown.processor.options.hastPlugins.unshift(plugin),
      'astro:build:done': () => renderer.close(),
      'astro:server:done': () => renderer.close(),
    },
  };
}
