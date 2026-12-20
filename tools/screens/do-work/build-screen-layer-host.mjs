// tools/screens/do-work/build-screen-layer-host.mjs
//
// Compiles the composable Screen-Layer Host into a zero-external-CDN,
// self-contained browser bundle under tools/screens/show/built/:
//   - screen-layer-host.js
//   - screen-layer-host.css (with canonical screen-look dark/light token declarations)
//   - screen-layer-host.html

import { execFileSync } from 'node:child_process';
import { copyFileSync, existsSync, mkdirSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { buildOverlayThemeStylesheet } from '../../screen-look/read-data/overlay-look-tokens.js';
import { generateUiCatalog } from './generate-ui-catalog.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));
const SCREENS_ROOT = resolve(HERE, '..');
const REPO_ROOT = resolve(SCREENS_ROOT, '..', '..');
const SRC_DIR = resolve(SCREENS_ROOT, 'show', 'screen-layer-host');
const OUT_DIR = resolve(SCREENS_ROOT, 'show', 'built');
const APP_RES_DIR = resolve(REPO_ROOT, 'app', 'Sources', 'XdiveClient', 'Resources', 'ScreenLayer');

const ENTRY_TS = resolve(SRC_DIR, 'index.ts');
const SRC_CSS = resolve(SRC_DIR, 'screen-layer-host.css');
const OUT_JS = resolve(OUT_DIR, 'screen-layer-host.js');
const OUT_CSS = resolve(OUT_DIR, 'screen-layer-host.css');
const OUT_HTML = resolve(OUT_DIR, 'screen-layer-host.html');

function resolveEsbuildBin() {
  const candidates = [
    process.env.ESBUILD_BIN,
    resolve(SCREENS_ROOT, 'node_modules', '.bin', 'esbuild'),
    resolve(REPO_ROOT, 'node_modules', '.bin', 'esbuild'),
    resolve(REPO_ROOT, '..', 'trillion-apps', 'node_modules', '.bin', 'esbuild'),
    resolve(REPO_ROOT, '..', 'trillion-workshop', 'node_modules', '.bin', 'esbuild'),
  ].filter(Boolean);

  for (const candidate of candidates) {
    if (existsSync(candidate)) return candidate;
  }
  return 'esbuild';
}

export function buildScreenLayerHost() {
  mkdirSync(OUT_DIR, { recursive: true });
  const uiCatalog = generateUiCatalog();
  const esbuildBin = resolveEsbuildBin();
  const screensNodeModules = resolve(SCREENS_ROOT, 'node_modules');

  execFileSync(
    esbuildBin,
    [
      ENTRY_TS,
      '--bundle',
      '--format=iife',
      '--platform=browser',
      '--target=es2022',
      '--jsx=automatic',
      '--define:process.env.NODE_ENV="production"',
      '--minify',
      `--outfile=${OUT_JS}`,
    ],
    {
      stdio: 'inherit',
      env: {
        ...process.env,
        NODE_PATH: [screensNodeModules, process.env.NODE_PATH].filter(Boolean).join(':'),
      },
    },
  );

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

  // Keep offline WKWebView fallback bundle 100% synced with tools/screens/show/built/.
  if (existsSync(dirname(APP_RES_DIR))) {
    mkdirSync(APP_RES_DIR, { recursive: true });
    for (const filename of ['screen-layer-host.js', 'screen-layer-host.css', 'screen-layer-host.html']) {
      copyFileSync(resolve(OUT_DIR, filename), resolve(APP_RES_DIR, filename));
    }
  }

  return {
    uiCatalog,
    js: { path: OUT_JS, bytes: statSync(OUT_JS).size },
    css: { path: OUT_CSS, bytes: statSync(OUT_CSS).size },
    html: { path: OUT_HTML, bytes: statSync(OUT_HTML).size },
  };
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const result = buildScreenLayerHost();
  console.log(JSON.stringify({ built: result }, null, 2));
}
