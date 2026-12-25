// tools/screens/do-work/build-screen-layer-host.mjs
//
// Compiles the composable Screen-Layer Host into a zero-external-CDN,
// self-contained browser bundle under tools/screens/show/built/:
//   - screen-layer-host.{js,css,html}

import { copyFileSync, existsSync, mkdirSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { buildOverlayThemeStylesheet } from '../../screen-look/read-data/overlay-look-tokens.js';
import { generateUiCatalog } from './generate-ui-catalog.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));
const SCREENS_ROOT = resolve(HERE, '..');
const REPO_ROOT = resolve(SCREENS_ROOT, '..', '..');
const SRC_DIR = resolve(SCREENS_ROOT, 'show', 'screen-layer-host');
const OUT_DIR = resolve(SCREENS_ROOT, 'show', 'built');
/** The same page, for the app without its service and for the page a friend opens. */
const COPIES = [
  { folder: resolve(REPO_ROOT, 'app', 'Sources', 'XdiveClient', 'Resources', 'ScreenLayer'), kinds: ['js', 'css', 'html'] },
  { folder: resolve(REPO_ROOT, 'tools', 'share-live-screens-and-surfaces', 'show'), kinds: ['js', 'css'] },
];

const ENTRY_TS = resolve(SRC_DIR, 'index.ts');
const SRC_CSS = resolve(SRC_DIR, 'screen-layer-host.css');
const OUT_JS = resolve(OUT_DIR, 'screen-layer-host.js');
const OUT_CSS = resolve(OUT_DIR, 'screen-layer-host.css');
const OUT_HTML = resolve(OUT_DIR, 'screen-layer-host.html');

function candidateNodeModulesDirs() {
  const devRoot = process.env.XDIVE_DEV_ROOT ? resolve(process.env.XDIVE_DEV_ROOT) : null;
  return [
    resolve(SCREENS_ROOT, 'node_modules'),
    resolve(REPO_ROOT, 'node_modules'),
    resolve(REPO_ROOT, '..', 'trillion-apps', 'node_modules'),
    resolve(REPO_ROOT, '..', 'trillion-workshop', 'node_modules'),
    ...(devRoot ? [resolve(devRoot, 'trillion-apps', 'node_modules')] : []),
    ...(process.env.NODE_PATH ? process.env.NODE_PATH.split(':') : []),
  ].filter((dir, idx, arr) => Boolean(dir) && existsSync(dir) && arr.indexOf(dir) === idx);
}

function loadEsbuildApi() {
  const req = createRequire(import.meta.url);
  for (const nm of candidateNodeModulesDirs()) {
    const pkgPath = resolve(nm, 'esbuild');
    if (existsSync(pkgPath)) {
      return req(pkgPath);
    }
  }
  return req('esbuild');
}

function resolveToolFile(toolName, subpath) {
  const devRoot = process.env.XDIVE_DEV_ROOT ? resolve(process.env.XDIVE_DEV_ROOT) : null;
  const roots = [
    resolve(REPO_ROOT, 'tools', toolName),
    resolve(REPO_ROOT, '..', 'tool-registry', 'tools', toolName),
    resolve(REPO_ROOT, '..', 'trillion-workshop', 'tools', toolName),
    ...(devRoot
      ? [
          resolve(devRoot, 'tool-registry', 'tools', toolName),
          resolve(devRoot, 'trillion-workshop', 'tools', toolName),
        ]
      : []),
  ];
  const exts = ['', '.ts', '.tsx', '.js', '.mjs', '.json', '/index.ts', '/index.tsx', '/index.js'];
  for (const root of roots) {
    if (!existsSync(root)) continue;
    for (const ext of exts) {
      const candidate = resolve(root, `${subpath}${ext}`);
      if (existsSync(candidate) && statSync(candidate).isFile()) {
        return candidate;
      }
    }
  }
  return null;
}

const PINNED_REACT_ENTRIES = Object.freeze({
  react: resolve(SCREENS_ROOT, 'node_modules', 'react', 'index.js'),
  'react-dom': resolve(SCREENS_ROOT, 'node_modules', 'react-dom', 'index.js'),
  'react-dom/client': resolve(SCREENS_ROOT, 'node_modules', 'react-dom', 'client.js'),
  'react/jsx-runtime': resolve(SCREENS_ROOT, 'node_modules', 'react', 'jsx-runtime.js'),
  'react/jsx-dev-runtime': resolve(SCREENS_ROOT, 'node_modules', 'react', 'jsx-dev-runtime.js'),
});

function makeScreenLayerPlugin() {
  return {
    name: 'screen-layer-canonical-resolver',
    setup(build) {
      build.onResolve(
        { filter: /^(?:react|react-dom|react-dom\/client|react\/jsx-runtime|react\/jsx-dev-runtime)$/ },
        (args) => {
          const pinned = PINNED_REACT_ENTRIES[args.path];
          if (pinned && existsSync(pinned)) {
            return { path: pinned };
          }
          return null;
        },
      );

      build.onResolve({ filter: /^(?:\.\.\/)+documents$/ }, () => {
        const hit = resolveToolFile('edit-a-document-together', 'index.ts');
        return hit ? { path: hit } : null;
      });

      build.onResolve({ filter: /^(?:\.\.\/)+([a-z0-9-]+)\/(.+)$/ }, (args) => {
        const direct = resolve(args.resolveDir, args.path);
        const exts = ['', '.ts', '.tsx', '.js', '.mjs', '.json', '/index.ts', '/index.tsx', '/index.js'];
        for (const ext of exts) {
          const candidate = `${direct}${ext}`;
          if (existsSync(candidate) && statSync(candidate).isFile()) {
            return { path: candidate };
          }
        }
        const match = args.path.match(/^(?:\.\.\/)+([a-z0-9-]+)\/(.+)$/);
        if (!match) return null;
        const [, toolName, rest] = match;
        const hit = resolveToolFile(toolName, rest);
        return hit ? { path: hit } : null;
      });
    },
  };
}

export async function buildScreenLayerHost() {
  mkdirSync(OUT_DIR, { recursive: true });
  const uiCatalog = generateUiCatalog();
  const esbuild = loadEsbuildApi();
  const nodePaths = candidateNodeModulesDirs();

  await esbuild.build({
    entryPoints: [ENTRY_TS],
    bundle: true,
    format: 'iife',
    platform: 'browser',
    target: 'es2022',
    jsx: 'automatic',
    define: { 'process.env.NODE_ENV': '"production"' },
    minify: true,
    outfile: OUT_JS,
    nodePaths,
    plugins: [makeScreenLayerPlugin()],
  });

  // Compose built CSS directly from canonical tools/screen-look tokens + component stylesheet.
  const tokenCss = buildOverlayThemeStylesheet();
  const componentCss = readFileSync(SRC_CSS, 'utf8');
  writeFileSync(OUT_CSS, `${tokenCss}\n${componentCss}`, 'utf8');

  const html = `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>Screen Layer</title>
  <link rel="stylesheet" href="./screen-layer-host.css" />
</head>
<body>
  <div id="screen-layer-root"></div>
  <script src="./screen-layer-host.js"></script>
</body>
</html>
`;
  writeFileSync(OUT_HTML, html, 'utf8');

  for (const { folder, kinds } of COPIES) {
    if (!existsSync(dirname(folder))) continue;
    mkdirSync(folder, { recursive: true });
    for (const kind of kinds) copyFileSync(resolve(OUT_DIR, `screen-layer-host.${kind}`), resolve(folder, `screen-layer-host.${kind}`));
  }

  return {
    uiCatalog,
    js: { path: OUT_JS, bytes: statSync(OUT_JS).size },
    css: { path: OUT_CSS, bytes: statSync(OUT_CSS).size },
    html: { path: OUT_HTML, bytes: statSync(OUT_HTML).size },
  };
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const result = await buildScreenLayerHost();
  console.log(JSON.stringify({ built: result }, null, 2));
}
