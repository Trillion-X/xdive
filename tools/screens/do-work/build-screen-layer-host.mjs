// tools/screens/do-work/build-screen-layer-host.mjs
//
// Compiles the composable Screen-Layer Host into a zero-external-CDN,
// self-contained browser bundle under tools/screens/show/built/:
//   - screen-layer-host.{js,css,html}
//   - sheet.html: the sheet of paper the app lays over a page that an AI made from a drawing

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
  {
    folder: resolve(REPO_ROOT, 'app', 'Sources', 'XdiveClient', 'Resources', 'ScreenLayer'),
    files: ['screen-layer-host.js', 'screen-layer-host.css', 'screen-layer-host.html', 'sheet.html'],
  },
  { folder: resolve(REPO_ROOT, 'tools', 'share-live-screens-and-surfaces', 'show'), files: ['screen-layer-host.js', 'screen-layer-host.css'] },
];

const ENTRY_TS = resolve(SRC_DIR, 'index.ts');
const OUT_JS = resolve(OUT_DIR, 'screen-layer-host.js');
const OUT_CSS = resolve(OUT_DIR, 'screen-layer-host.css');
const OUT_HTML = resolve(OUT_DIR, 'screen-layer-host.html');
const OUT_SHEET = resolve(OUT_DIR, 'sheet.html');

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

function copyOutputs(only) {
  for (const { folder, files } of COPIES) {
    if (!existsSync(dirname(folder))) continue;
    mkdirSync(folder, { recursive: true });
    for (const file of files) {
      const source = resolve(OUT_DIR, file);
      if (!only || source === only) copyFileSync(source, resolve(folder, file));
    }
  }
}

export async function buildScreenLayerHost({ cssOnly = false } = {}) {
  mkdirSync(OUT_DIR, { recursive: true });
  const esbuild = loadEsbuildApi();
  const nodePaths = candidateNodeModulesDirs();

  // The app shows this in WebKit, down to macOS 14, and that has names of its own for some of the styles.
  const styles = async (files) =>
    (await esbuild.transform(files.map((file) => readFileSync(resolve(SRC_DIR, file), 'utf8')).join('\n'), { loader: 'css', target: 'safari17' })).code;

  // Keep the theme's selectors as written. esbuild drops their quotes.
  const components = await styles(['screen-layer-host.css', 'sheet.css']);
  writeFileSync(OUT_CSS, buildOverlayThemeStylesheet() + '\n' + components, 'utf8');
  const css = { path: OUT_CSS, bytes: statSync(OUT_CSS).size };
  if (cssOnly) {
    copyOutputs(OUT_CSS);
    return { css };
  }

  const uiCatalog = generateUiCatalog();
  const bundled = { loader: { '.mp3': 'dataurl' }, bundle: true, format: 'iife', platform: 'browser', target: 'es2022', minify: true };
  const [, sheet] = await Promise.all([
    esbuild.build({
      ...bundled,
      entryPoints: [ENTRY_TS],
      jsx: 'automatic',
      define: { 'process.env.NODE_ENV': '"production"' },
      outfile: OUT_JS,
      nodePaths,
      plugins: [makeScreenLayerPlugin()],
    }),
    esbuild.build({ ...bundled, entryPoints: [resolve(SRC_DIR, 'sheet-page.ts')], write: false }),
    // The listening test supplies its own recordings. This bundle stays out of the app.
    esbuild.build({ ...bundled, entryPoints: [resolve(SRC_DIR, 'sound.ts')], globalName: 'Sound', outfile: resolve(SCREENS_ROOT, '.scratch/sound.js') }),
  ]);
  writeFileSync(OUT_SHEET, `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <title>Your drawing</title>
  <style>html, body { margin: 0; height: 100%; overflow: hidden; background: transparent; }
${await styles(['sheet.css'])}</style>
</head>
<body>
<script>${sheet.outputFiles[0].text.replaceAll('</script', '<\\/script')}</script>
</body>
</html>
`, 'utf8');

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

  copyOutputs();

  return {
    uiCatalog,
    js: { path: OUT_JS, bytes: statSync(OUT_JS).size },
    css,
    html: { path: OUT_HTML, bytes: statSync(OUT_HTML).size },
    sheet: { path: OUT_SHEET, bytes: statSync(OUT_SHEET).size },
  };
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const result = await buildScreenLayerHost({ cssOnly: process.argv.includes('--css-only') });
  console.log(JSON.stringify({ built: result }, null, 2));
}
