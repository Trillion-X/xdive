// tools/screens/do-work/build-screen-layer-host.mjs
//
// Compiles the composable Screen-Layer Host and Streaming Coordinator Desk into
// zero-external-CDN, self-contained browser bundles under tools/screens/show/built/:
//   - screen-layer-host.{js,css,html}
//   - coordinator-desk.{js,css,html}

import { execFileSync } from 'node:child_process';
import { copyFileSync, existsSync, mkdirSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { buildOverlayThemeStylesheet } from '../../screen-look/read-data/overlay-look-tokens.js';
import { generateUiCatalog } from './generate-ui-catalog.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));
const SCREENS_ROOT = resolve(HERE, '..');
const REPO_ROOT = resolve(SCREENS_ROOT, '..', '..');
const SRC_DIR = resolve(SCREENS_ROOT, 'show', 'screen-layer-host');
const DESK_SRC_DIR = resolve(SCREENS_ROOT, 'show', 'coordinator-desk');
const OUT_DIR = resolve(SCREENS_ROOT, 'show', 'built');
const SCREEN_LOOK_SHOW = resolve(REPO_ROOT, 'tools', 'screen-look', 'show');
const APP_RES_DIR = resolve(REPO_ROOT, 'app', 'Sources', 'XdiveClient', 'Resources', 'ScreenLayer');

const ENTRY_TS = resolve(SRC_DIR, 'index.ts');
const SRC_CSS = resolve(SRC_DIR, 'screen-layer-host.css');
const OUT_JS = resolve(OUT_DIR, 'screen-layer-host.js');
const OUT_CSS = resolve(OUT_DIR, 'screen-layer-host.css');
const OUT_HTML = resolve(OUT_DIR, 'screen-layer-host.html');

const DESK_ENTRY_TSX = resolve(DESK_SRC_DIR, 'index.tsx');
const DESK_RECORD_SHIM = resolve(DESK_SRC_DIR, 'record-bridge-shim.ts');
const DESK_OUT_JS = resolve(OUT_DIR, 'coordinator-desk.js');
const DESK_OUT_CSS = resolve(OUT_DIR, 'coordinator-desk.css');
const DESK_OUT_HTML = resolve(OUT_DIR, 'coordinator-desk.html');

const CANONICAL_DESK_CSS_FILES = [
  'embedded-shell.css',
  'surfaces.css',
  'chat-thread.css',
  'composer.css',
  'document-editor.css',
  'mention-picker.css',
  'record-chip.css',
  'border-beam.css',
  'reactions.css',
  'copy-button.css',
  'floating-menus.css',
  'look-bridges.css',
];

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

function resolveEsbuildBin() {
  const candidates = [
    process.env.ESBUILD_BIN,
    ...candidateNodeModulesDirs().map((dir) => resolve(dir, '.bin', 'esbuild')),
  ].filter(Boolean);

  for (const candidate of candidates) {
    if (existsSync(candidate)) return candidate;
  }
  return 'esbuild';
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

function makeCoordinatorDeskPlugin() {
  return {
    name: 'coordinator-desk-canonical-resolver',
    setup(build) {
      // 0. Pin React & ReactDOM strictly to the single copy under tools/screens/node_modules
      //    so cross-tool imports (tools/ui, tool-registry, a2ui-renderer) never bundle a second
      //    React instance (which causes `Cannot read properties of null (reading 'useContext')`).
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

      // 1. Bridge Composer's voice capture straight to native xdive.app mic (no duplicate MediaRecorder).
      build.onResolve({ filter: /record-audio\/show\/record-in-the-browser(?:\.ts)?$/ }, () => ({
        path: DESK_RECORD_SHIM,
      }));

      // 2. Map Composer's sibling `../../../documents` import to canonical `edit-a-document-together/index.ts`.
      build.onResolve({ filter: /^(?:\.\.\/)+documents$/ }, () => {
        const hit = resolveToolFile('edit-a-document-together', 'index.ts');
        return hit ? { path: hit } : null;
      });

      // 3. Resolve relative cross-tool paths (`../documents/...`, `../../ui/...`, `../../../decide-when-things-show/...`, etc.).
      build.onResolve({ filter: /^(?:\.\.\/)+([a-z0-9-]+)\/(.+)$/ }, (args) => {
        // First let normal relative resolution win if it exists right next to the importer.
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

function extractA2uiStyles(screenLayerCss) {
  const marker = '.sl-a2ui-wrap';
  const idx = screenLayerCss.indexOf(marker);
  if (idx < 0) return '';
  return screenLayerCss.slice(idx);
}

async function compileDeskTailwindUtilities(bundleSource, nodePaths) {
  let twPath = null;
  let twCssPath = null;
  for (const nm of nodePaths) {
    const candidate = resolve(nm, '@tailwindcss', 'node', 'dist', 'index.mjs');
    const cssCandidate = resolve(nm, 'tailwindcss', 'index.css');
    if (existsSync(candidate) && existsSync(cssCandidate)) {
      twPath = candidate;
      twCssPath = cssCandidate;
      break;
    }
  }
  if (!twPath || !twCssPath) return '';

  const { compile, optimize } = await import(pathToFileURL(twPath).href);
  const cossPath = resolve(SCREEN_LOOK_SHOW, 'coss-workspace.css');
  const cossCss = existsSync(cossPath) ? readFileSync(cossPath, 'utf8') : '';
  const entryCss = `@import "${twCssPath}";\n${cossCss}`;

  const compiler = await compile(entryCss, {
    base: SCREEN_LOOK_SHOW,
    onDependency: () => {},
  });

  const candidates = new Set();
  const tokenRe = /[A-Za-z0-9_@:!/\-[\]().#%,]+/g;
  for (const match of bundleSource.matchAll(tokenRe)) {
    const tok = match[0];
    if (tok.length >= 2 && tok.length <= 96) candidates.add(tok);
  }
  const built = compiler.build([...candidates]);
  return optimize(built, { minify: true }).code;
}

export async function buildCoordinatorDesk() {
  if (!existsSync(DESK_ENTRY_TSX)) return null;
  mkdirSync(OUT_DIR, { recursive: true });

  const esbuild = loadEsbuildApi();
  const nodePaths = candidateNodeModulesDirs();

  await esbuild.build({
    entryPoints: [DESK_ENTRY_TSX],
    bundle: true,
    format: 'iife',
    platform: 'browser',
    target: 'es2022',
    jsx: 'automatic',
    define: { 'process.env.NODE_ENV': '"production"' },
    minify: true,
    outfile: DESK_OUT_JS,
    nodePaths,
    plugins: [makeCoordinatorDeskPlugin()],
  });

  // Compose built CSS strictly from canonical screen-look tokens + compiled Tailwind v4 utilities
  // for tools/ui CVA primitives + canonical screen-look component stylesheets + A2UI DecisionCard styles.
  const tokenCss = buildOverlayThemeStylesheet();
  const jsSource = readFileSync(DESK_OUT_JS, 'utf8');
  const tailwindCss = await compileDeskTailwindUtilities(jsSource, nodePaths);
  const canonicalSheets = CANONICAL_DESK_CSS_FILES
    .map((name) => resolve(SCREEN_LOOK_SHOW, name))
    .filter((file) => existsSync(file))
    .map((file) => readFileSync(file, 'utf8'));
  const a2uiCss = extractA2uiStyles(readFileSync(SRC_CSS, 'utf8'));

  writeFileSync(
    DESK_OUT_CSS,
    [tokenCss, tailwindCss, ...canonicalSheets, a2uiCss].filter(Boolean).join('\n'),
    'utf8',
  );

  const deskHtml = `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>Coordinator Desk</title>
  <link rel="stylesheet" href="./coordinator-desk.css" />
</head>
<body class="screen-look-page">
  <div id="coordinator-desk-root"></div>
  <script src="./coordinator-desk.js"></script>
</body>
</html>
`;
  writeFileSync(DESK_OUT_HTML, deskHtml, 'utf8');

  if (existsSync(dirname(APP_RES_DIR))) {
    mkdirSync(APP_RES_DIR, { recursive: true });
    for (const filename of ['coordinator-desk.js', 'coordinator-desk.css', 'coordinator-desk.html']) {
      copyFileSync(resolve(OUT_DIR, filename), resolve(APP_RES_DIR, filename));
    }
  }

  return {
    js: { path: DESK_OUT_JS, bytes: statSync(DESK_OUT_JS).size },
    css: { path: DESK_OUT_CSS, bytes: statSync(DESK_OUT_CSS).size },
    html: { path: DESK_OUT_HTML, bytes: statSync(DESK_OUT_HTML).size },
  };
}

export async function buildScreenLayerHost() {
  mkdirSync(OUT_DIR, { recursive: true });
  const uiCatalog = generateUiCatalog();
  const esbuildBin = resolveEsbuildBin();
  const nodePaths = candidateNodeModulesDirs();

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
        NODE_PATH: nodePaths.join(':'),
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

  const coordinatorDesk = await buildCoordinatorDesk();

  return {
    uiCatalog,
    js: { path: OUT_JS, bytes: statSync(OUT_JS).size },
    css: { path: OUT_CSS, bytes: statSync(OUT_CSS).size },
    html: { path: OUT_HTML, bytes: statSync(OUT_HTML).size },
    coordinatorDesk,
  };
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const result = await buildScreenLayerHost();
  console.log(JSON.stringify({ built: result }, null, 2));
}
