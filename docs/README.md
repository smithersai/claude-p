# Preview the documentation

Use the Node version pinned in the docs workflow. Install Google Chrome or set `CHROME_PATH` to a Chromium executable. Run these commands in the docs directory.

```sh
npm ci
node --test test/mermaid.test.mjs
npm run build
npm run preview
```

For development, use `npm run dev`. The renderer generates light and dark SVGs for each Mermaid fence during the build. A missing browser or invalid diagram fails the build. Check the reported page and browser path if rendering fails.

After a build, open a wiki page in both themes with external network access disabled. Diagrams should remain visible, with no requests for Mermaid scripts from a CDN.
