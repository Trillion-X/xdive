// tools/screens/do-work/generate-ui-catalog.mjs
//
// Build-time auto-catalog generator that scans the REAL `tools/ui` component library
// from `/Users/brianakhtar/dev/tool-registry` (`origin/main`) without touching its
// working tree:
//   - `tools/ui/controls.json`
//   - `tools/ui/declared-props.json`
//   - `tools/ui/index.ts` (barrel exports)
//   - `tools/ui/show/**/*.tsx` (all exported React components + Props interfaces)
//   - `tools/ui/show/**/README.md` (family descriptions)
//
// Emits `tools/screens/show/screen-layer-host/generated-ui-catalog.json`, consumed
// directly by `createCatalog(...)` in `a2ui-catalog.tsx` so EVERY component in
// `tools/ui` is discoverable, prop-validated, and renderable inside `A2uiSurface`
// (`mountA2UIScreen`) with zero closed enum.

import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const SCREENS_ROOT = resolve(HERE, '..');
const REPO_ROOT = resolve(SCREENS_ROOT, '..', '..');
const DEFAULT_TOOL_REGISTRY = resolve(REPO_ROOT, '..', 'tool-registry');
const DEFAULT_OUT_JSON = resolve(SCREENS_ROOT, 'show', 'screen-layer-host', 'generated-ui-catalog.json');

const GIT_MAX_BUFFER = 256 * 1024 * 1024;

function runGit(repoDir, args, opts = {}) {
  return execFileSync('git', ['-C', repoDir, ...args], {
    maxBuffer: GIT_MAX_BUFFER,
    encoding: opts.encoding ?? 'utf8',
    input: opts.input,
  });
}

function resolveGitRef(repoDir, preferredRef = 'origin/main') {
  for (const ref of [preferredRef, 'HEAD']) {
    try {
      const sha = runGit(repoDir, ['rev-parse', '--verify', ref]).trim();
      if (sha) return { ref, sha };
    } catch {
      // try next ref
    }
  }
  return null;
}

function batchReadGitFiles(repoDir, ref, paths) {
  const result = new Map();
  if (paths.length === 0) return result;
  const input = `${paths.map((p) => `${ref}:${p}`).join('\n')}\n`;
  const buf = execFileSync('git', ['-C', repoDir, 'cat-file', '--batch'], {
    input,
    maxBuffer: GIT_MAX_BUFFER,
  });

  let offset = 0;
  let idx = 0;
  while (offset < buf.length && idx < paths.length) {
    const nl = buf.indexOf(10, offset);
    if (nl === -1) break;
    const header = buf.subarray(offset, nl).toString('utf8');
    const path = paths[idx++];
    if (header.endsWith(' missing')) {
      offset = nl + 1;
      continue;
    }
    const parts = header.split(' ');
    const size = Number.parseInt(parts[2] ?? '0', 10);
    const start = nl + 1;
    const end = start + size;
    result.set(path, buf.subarray(start, end).toString('utf8'));
    offset = end + 1; // trailing LF
  }
  return result;
}

function isComponentSymbolName(name) {
  if (!name || typeof name !== 'string') return false;
  if (!/^[A-Z][A-Za-z0-9_]*$/.test(name)) return false;
  // Skip ALL_CAPS constants like DEFAULT_THEME or SVG_NS
  if (/^[A-Z0-9_]+$/.test(name)) return false;
  // Skip React contexts, error classes, and pure registries/stores
  if (/(?:Context|Error|Registry|Store|Controller|Manager|Client|Service|Engine|Parser|Validator)$/.test(name)) {
    return false;
  }
  return true;
}

function parseBarrelExports(indexTs) {
  const barrel = new Map(); // componentName -> { from, family }
  const re = /export\s*\{([\s\S]*?)\}\s*from\s*['"]([^'"]+)['"]/g;
  let match;
  while ((match = re.exec(indexTs)) !== null) {
    const prefix = indexTs.slice(Math.max(0, match.index - 24), match.index);
    if (/\bexport\s+type\s*$/.test(prefix)) continue;
    const specifier = match[2];
    const familyMatch = /^\.\/show\/([^/]+)/.exec(specifier);
    const family = familyMatch ? familyMatch[1] : 'ui';
    for (const raw of match[1].split(',')) {
      const cleaned = raw.replace(/\/\*[\s\S]*?\*\//g, '').replace(/\/\/.*$/gm, '').trim();
      if (!cleaned || /^type\s+/.test(cleaned)) continue;
      const alias = cleaned.includes(' as ')
        ? cleaned.split(/\s+as\s+/)[1].trim()
        : cleaned;
      if (!isComponentSymbolName(alias)) continue;
      barrel.set(alias, { from: specifier, family });
    }
  }
  return barrel;
}

function extractTsxComponentExports(content) {
  const names = new Set();

  // 1. Direct declarations: `export [default] [async] function|const|class Foo`
  const declRe = /\bexport\s+(?:default\s+)?(?:async\s+)?(?:function|const|class)\s+([A-Z][A-Za-z0-9_]*)\b/g;
  let m;
  while ((m = declRe.exec(content)) !== null) {
    if (isComponentSymbolName(m[1])) names.add(m[1]);
  }

  // 2. Local named export blocks: `export { Foo, Bar as Baz }` (not `export type { ... }` and not `from '...'`)
  const blockRe = /\bexport\s*\{([^}]+)\}(?!\s*from\b)/g;
  while ((m = blockRe.exec(content)) !== null) {
    const prefix = content.slice(Math.max(0, m.index - 16), m.index);
    if (/\btype\s*$/.test(prefix)) continue;
    for (const raw of m[1].split(',')) {
      const cleaned = raw.replace(/\/\*[\s\S]*?\*\//g, '').replace(/\/\/.*$/gm, '').trim();
      if (!cleaned || /^type\s+/.test(cleaned)) continue;
      const alias = cleaned.includes(' as ')
        ? cleaned.split(/\s+as\s+/)[1].trim()
        : cleaned;
      if (isComponentSymbolName(alias)) names.add(alias);
    }
  }

  return Array.from(names);
}

function extractPropsForComponent(content, componentName, exportedCount) {
  const candidateNames = [`${componentName}Props`];
  if (exportedCount === 1) candidateNames.push('Props');

  for (const typeName of candidateNames) {
    const re = new RegExp(`(?:interface|type)\\s+${typeName}\\b[^{=]*=?[^{]*\\{([\\s\\S]*?)\\n\\}`, 'm');
    const match = re.exec(content);
    if (!match) continue;
    const props = [];
    const seen = new Set();
    for (const line of match[1].split('\n')) {
      const propMatch = /^\s*(?:readonly\s+)?['"]?([A-Za-z_][A-Za-z0-9_-]*)['"]?\s*\??\s*:/.exec(line);
      if (!propMatch) continue;
      const propName = propMatch[1];
      if (propName === 'className' || propName === 'style' || propName === 'ref' || propName === 'key') continue;
      if (!seen.has(propName)) {
        seen.add(propName);
        props.push(propName);
      }
      if (props.length >= 16) break;
    }
    if (props.length > 0) return props;
  }
  return [];
}

function extractFirstReadmeLine(md) {
  if (!md) return '';
  for (const rawLine of md.split('\n')) {
    const line = rawLine.trim();
    if (!line) continue;
    if (line.startsWith('#') || line.startsWith('```') || line.startsWith('---') || line.startsWith('<!--')) continue;
    const cleaned = line
      .replace(/\[([^\]]+)\]\([^)]+\)/g, '$1')
      .replace(/[`*_]/g, '')
      .replace(/\s+/g, ' ')
      .trim();
    if (cleaned.length >= 8) {
      return cleaned.length > 140 ? `${cleaned.slice(0, 137)}...` : cleaned;
    }
  }
  return '';
}

function inferArchetype(name, family, props, declaredSpec) {
  const hay = `${name} ${family}`.toLowerCase();
  const propSet = new Set(props);

  if (declaredSpec) {
    if (name === 'Container') return 'container';
    if (name === 'Input' || name === 'Textarea' || name === 'Switch' || name === 'Slider' || name === 'ChoiceTiles') {
      return 'input';
    }
    if (name === 'ScoreRing' || name === 'CompletionRing') return 'metric';
    if (name === 'Button') return 'action';
    if (name === 'Badge' || name === 'Divider') return 'badge';
  }

  if (/(?:chart|graph|sparkline|timeseries|heatgrid|heatmap|plot|histogram|diagram|flow|anatomy|map|canvas|nodeeditor|graphcanvas)/.test(hay)) {
    return 'chart';
  }
  if (/(?:meter|ring|gauge|score|metric|counter|progress|quota|usage|stat|completion|kpi|activity|telemetry)/.test(hay)) {
    return 'metric';
  }
  if (/(?:input|textarea|field|form|picker|select|slider|switch|toggle|checkbox|radio|combobox|search|filter|composer|prompt|askbar|choice|colorpicker|date|tuning|condition|spacing|\beditor\b|codeeditor|texteditor|styleeditor|actionaffordanceeditor)/.test(hay)) {
    return 'input';
  }
  if (/(?:button|action|menu|trigger|toolbar|dock|launcher|addtoit|shortcut|control|command|submit)/.test(hay)) {
    return 'action';
  }
  if (/(?:avatar|image|video|audio|waveform|media|thumbnail|mark|wordmark|logo|player|clip|gallery|lightbox|icon|photo|camera|voice)/.test(hay)) {
    return 'media';
  }
  if (/(?:list|table|tree|rows|record|board|kanban|calendar|schedule|feed|thread|message|citation|accordion|tabs|breadcrumb|pagination|step|plan|timeline|cart|file)/.test(hay)) {
    return 'list';
  }
  if (/(?:badge|pill|tag|chip|label|banner|notice|toast|alert|callout|tooltip|coachmark|divider|separator|skeleton|spinner|loader|thinking|status|persistence)/.test(hay)) {
    return 'badge';
  }
  if (/(?:container|layout|grid|stack|split|group|wrapper|root|panel|frame|drawer|sheet|dialog|modal|popover|overlay|sidebar|shell|viewport|stage|expandable|resizable|draggable)/.test(hay)) {
    return 'container';
  }
  if (propSet.has('items') || propSet.has('rows') || propSet.has('options')) return 'list';
  if (propSet.has('onChange') || propSet.has('onSubmit') || propSet.has('onValueChange')) return 'input';
  if (propSet.has('onClick') || propSet.has('onPress') || propSet.has('onAction')) return 'action';
  return 'card';
}

function buildControlPathIndex(controlsJson) {
  const map = new Map(); // normalized path fragment -> control id
  for (const ctrl of Array.isArray(controlsJson?.controls) ? controlsJson.controls : []) {
    if (!ctrl?.id || typeof ctrl.drawn_at !== 'string') continue;
    const matches = ctrl.drawn_at.match(/show\/[A-Za-z0-9_./-]+\.tsx?/g) ?? [];
    for (const rel of matches) {
      map.set(rel, ctrl.id);
    }
  }
  return map;
}

export function generateUiCatalog(options = {}) {
  const toolRegistryDir = resolve(options.toolRegistryDir ?? process.env.TOOL_REGISTRY_DIR ?? DEFAULT_TOOL_REGISTRY);
  const outPath = resolve(options.outPath ?? DEFAULT_OUT_JSON);
  const preferredRef = options.gitRef ?? process.env.TOOL_REGISTRY_REF ?? 'origin/main';
  const strict = options.strict === true;

  if (!existsSync(resolve(toolRegistryDir, '.git'))) {
    if (!strict && existsSync(outPath)) {
      const existing = JSON.parse(readFileSync(outPath, 'utf8'));
      return {
        skipped: true,
        reason: `tool-registry git repo not found at ${toolRegistryDir}; kept existing generated catalog`,
        outPath,
        bytes: statSync(outPath).size,
        stats: existing.stats,
      };
    }
    throw new Error(`tool-registry git repo not found at ${toolRegistryDir}`);
  }

  const refInfo = resolveGitRef(toolRegistryDir, preferredRef);
  if (!refInfo) {
    throw new Error(`Could not resolve git ref '${preferredRef}' in ${toolRegistryDir}`);
  }

  const allUiFiles = runGit(toolRegistryDir, [
    'ls-tree',
    '-r',
    '--name-only',
    refInfo.ref,
    '--',
    'tools/ui',
  ])
    .trim()
    .split('\n')
    .filter(Boolean);

  const coreReads = batchReadGitFiles(toolRegistryDir, refInfo.ref, [
    'tools/ui/controls.json',
    'tools/ui/declared-props.json',
    'tools/ui/index.ts',
  ]);

  const controlsJson = JSON.parse(coreReads.get('tools/ui/controls.json') ?? '{"controls":[],"cards":{}}');
  const declaredPropsJson = JSON.parse(coreReads.get('tools/ui/declared-props.json') ?? '{"parts":{}}');
  const indexTs = coreReads.get('tools/ui/index.ts') ?? '';

  const declaredParts = declaredPropsJson.parts ?? {};
  const barrelExports = parseBarrelExports(indexTs);
  const controlPathIndex = buildControlPathIndex(controlsJson);

  // Scan every real component `.tsx` file under `tools/ui/show/`
  const showTsxFiles = allUiFiles.filter(
    (f) =>
      f.startsWith('tools/ui/show/') &&
      f.endsWith('.tsx') &&
      !f.includes('.test.') &&
      !f.includes('.spec.') &&
      !f.includes('.stories.') &&
      !f.includes('/__tests__/') &&
      !f.includes('/__fixtures__/'),
  );

  // Read family READMEs for clean descriptions
  const familyReadmeFiles = allUiFiles.filter(
    (f) => /^tools\/ui\/show\/[^/]+\/README\.md$/.test(f),
  );
  const readmeMap = batchReadGitFiles(toolRegistryDir, refInfo.ref, familyReadmeFiles);
  const familyDescriptions = new Map();
  for (const [path, md] of readmeMap.entries()) {
    const fam = path.slice('tools/ui/show/'.length).split('/')[0];
    const line = extractFirstReadmeLine(md);
    if (line) familyDescriptions.set(fam, line);
  }

  const tsxContents = batchReadGitFiles(toolRegistryDir, refInfo.ref, showTsxFiles);

  // Prefer direct `tools/ui/show/<family>/*.tsx` over nested `upstream/` or `source/` copies
  // when the same component name appears in multiple files.
  const sortedTsxFiles = [...showTsxFiles].sort((a, b) => {
    const aUpstream = a.includes('/upstream/') || a.includes('/source/') ? 1 : 0;
    const bUpstream = b.includes('/upstream/') || b.includes('/source/') ? 1 : 0;
    if (aUpstream !== bUpstream) return aUpstream - bUpstream;
    return a.localeCompare(b);
  });

  const componentsMap = new Map(); // name -> record
  const familiesCount = new Map(); // family -> count

  for (const file of sortedTsxFiles) {
    const content = tsxContents.get(file);
    if (!content) continue;
    const relFromUi = file.slice('tools/ui/'.length);
    const family = relFromUi.slice('show/'.length).split('/')[0];
    const exportedNames = extractTsxComponentExports(content);

    for (const name of exportedNames) {
      if (componentsMap.has(name)) continue;
      const declaredSpec = declaredParts[name] ?? null;
      const barrelInfo = barrelExports.get(name) ?? null;
      const extractedProps = declaredSpec?.props
        ? Object.keys(declaredSpec.props)
        : extractPropsForComponent(content, name, exportedNames.length);
      const controlId = controlPathIndex.get(relFromUi) ?? null;
      const about =
        (typeof declaredSpec?.about === 'string' && declaredSpec.about.trim()) ||
        familyDescriptions.get(family) ||
        '';
      const archetype = inferArchetype(name, family, extractedProps, declaredSpec);

      const entry = {
        f: family,
        s: relFromUi,
        k: archetype,
      };
      if (barrelInfo) entry.b = 1;
      if (declaredSpec) entry.d = 1;
      if (controlId) entry.c = controlId;
      if (extractedProps.length > 0) entry.p = extractedProps;
      if (about) entry.a = about;

      componentsMap.set(name, entry);
      familiesCount.set(family, (familiesCount.get(family) ?? 0) + 1);
    }
  }

  // Ensure every `tools/ui/index.ts` barrel export and every `declared-props.json` part
  // is guaranteed to be present even if implemented in a `.ts` file instead of `.tsx`.
  for (const [name, info] of barrelExports.entries()) {
    if (componentsMap.has(name)) continue;
    const declaredSpec = declaredParts[name] ?? null;
    const relFromUi = info.from.replace(/^\.\//, '');
    const extractedProps = declaredSpec?.props ? Object.keys(declaredSpec.props) : [];
    const about =
      (typeof declaredSpec?.about === 'string' && declaredSpec.about.trim()) ||
      familyDescriptions.get(info.family) ||
      '';
    const entry = {
      f: info.family,
      s: relFromUi,
      k: inferArchetype(name, info.family, extractedProps, declaredSpec),
      b: 1,
    };
    if (declaredSpec) entry.d = 1;
    if (extractedProps.length > 0) entry.p = extractedProps;
    if (about) entry.a = about;

    componentsMap.set(name, entry);
    familiesCount.set(info.family, (familiesCount.get(info.family) ?? 0) + 1);
  }

  for (const [name, declaredSpec] of Object.entries(declaredParts)) {
    if (componentsMap.has(name)) continue;
    const props = declaredSpec?.props ? Object.keys(declaredSpec.props) : [];
    const entry = {
      f: name.toLowerCase(),
      s: 'declared-props.json',
      k: inferArchetype(name, name, props, declaredSpec),
      d: 1,
      b: 1,
    };
    if (props.length > 0) entry.p = props;
    if (declaredSpec?.about) entry.a = declaredSpec.about;
    componentsMap.set(name, entry);
    familiesCount.set(entry.f, (familiesCount.get(entry.f) ?? 0) + 1);
  }

  // Sort components and families deterministically
  const sortedComponents = {};
  for (const name of Array.from(componentsMap.keys()).sort((a, b) => a.localeCompare(b))) {
    sortedComponents[name] = componentsMap.get(name);
  }

  const sortedFamilies = Array.from(familiesCount.entries())
    .sort((a, b) => a[0].localeCompare(b[0]))
    .map(([id, count]) => ({
      id,
      count,
      ...(familyDescriptions.has(id) ? { about: familyDescriptions.get(id) } : {}),
    }));

  const declaredCount = Object.keys(declaredParts).length;
  const barrelCount = Object.values(sortedComponents).filter((c) => c.b === 1).length;
  const controlsList = Array.isArray(controlsJson.controls) ? controlsJson.controls : [];

  const catalogDocument = {
    schema_version: 1,
    source: {
      repo: 'tool-registry',
      ref: refInfo.ref,
      commit: refInfo.sha,
      ui_path: 'tools/ui',
    },
    stats: {
      total_components: Object.keys(sortedComponents).length,
      show_tsx_files: showTsxFiles.length,
      families_count: sortedFamilies.length,
      declared_props_count: declaredCount,
      barrel_exports_count: barrelCount,
      controls_count: controlsList.length,
    },
    controls: {
      controls: controlsList,
      cards: controlsJson.cards ?? {},
    },
    declared_props: declaredParts,
    families: sortedFamilies,
    components: sortedComponents,
  };

  mkdirSync(dirname(outPath), { recursive: true });
  writeFileSync(outPath, `${JSON.stringify(catalogDocument, null, 2)}\n`, 'utf8');

  return {
    skipped: false,
    outPath,
    bytes: statSync(outPath).size,
    source: catalogDocument.source,
    stats: catalogDocument.stats,
  };
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const summary = generateUiCatalog({ strict: process.argv.includes('--strict') });
  console.log(JSON.stringify(summary, null, 2));
}
