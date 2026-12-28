import { defineConfig } from 'astro/config';
import starlight from '@astrojs/starlight';
import mermaid from './src/mermaid.mjs';

export default defineConfig({
  site: 'https://smithersai.github.io',
  base: '/claude-p',
  integrations: [
    mermaid(),
    starlight({
      title: 'claude-p',
      components: { SiteTitle: './src/components/SiteTitle.astro' },
      favicon: '/favicon.svg',
      description:
        'Emulates claude -p by driving the interactive claude UI inside an in-process zmux PTY session. text and json match claude -p; stream-json is filtered transcript JSONL plus a claude -p-shaped result.',
      social: [
        {
          icon: 'github',
          label: 'GitHub',
          href: 'https://github.com/smithersai/claude-p',
        },
      ],
      editLink: {
        baseUrl: 'https://github.com/smithersai/claude-p/edit/main/docs/',
      },
      routeMiddleware: './src/edit-links.mjs',
      customCss: ['./src/styles/custom.css'],
      sidebar: [
        {
          label: 'Start Here',
          items: [{ label: 'Getting Started', slug: 'getting-started' }],
        },
        {
          label: 'Coding Factory',
          items: [
            { label: 'Lighthouse Audit Report', slug: 'factory/audit' },
            { label: 'Mythical History', slug: 'history' },
            { label: 'Engineering Wiki', items: [{ autogenerate: { directory: 'wiki' } }] },
          ],
        },
        {
          label: 'Tutorials',
          items: [{ autogenerate: { directory: 'tutorials' } }],
        },
        {
          label: 'How-to Guides',
          items: [{ autogenerate: { directory: 'guides' } }],
        },
        {
          label: 'How It Works',
          items: [{ autogenerate: { directory: 'internals' } }],
        },
        {
          label: 'Reference',
          items: [{ autogenerate: { directory: 'reference' } }],
        },
      ],
    }),
  ],
});
