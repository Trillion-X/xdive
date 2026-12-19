// do-work/avatar_creator.mjs
// Open living-avatar driver catalog, BYO asset importer, preset chooser, and describe-and-create
// recipe builder. Pure, universal, provider-agnostic, and actor-symmetric (works identically for
// humans, friends, coworkers, AIs, scripts, or any other actor). All drivers, platform aliases,
// extension hints, presets, and guided creation flow metadata live in DATA (`read-data/`),
// never as closed enums or hardcoded vendor/model names in code.
import { createHash } from 'node:crypto';
import { existsSync, readFileSync, realpathSync, statSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, extname, join, parse as parsePath } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const TOOL_ROOT = dirname(HERE);
const READ_DATA_DIR = join(TOOL_ROOT, 'read-data');
const DEFAULT_DRIVERS_PATH = join(READ_DATA_DIR, 'avatar-drivers.json');
const DEFAULT_STYLES_PATH = join(READ_DATA_DIR, 'styles.json');

const FORBIDDEN_KEYS = new Set(['__proto__', 'constructor', 'prototype', 'exec', 'shell', 'eval']);
const BLOCKED_URI_SCHEMES = new Set(['javascript', 'vbscript', 'data']);

const isObject = value => typeof value === 'object' && value !== null && !Array.isArray(value);
const cleanText = value => (typeof value === 'string' ? value.trim() : '');
const clone = value => structuredClone(value);

function assertNoForbiddenKeys(value, path = 'root') {
  if (Array.isArray(value)) {
    value.forEach((item, idx) => assertNoForbiddenKeys(item, `${path}[${idx}]`));
    return;
  }
  if (isObject(value)) {
    for (const key of Object.keys(value)) {
      if (FORBIDDEN_KEYS.has(key)) {
        throw new Error(`forbidden key '${key}' at ${path}`);
      }
      assertNoForbiddenKeys(value[key], `${path}.${key}`);
    }
  }
}

export function canonicalJson(value) {
  if (Array.isArray(value)) {
    return `[${value.map(item => canonicalJson(item ?? null)).join(',')}]`;
  }
  if (isObject(value)) {
    const keys = Object.keys(value)
      .filter(k => value[k] !== undefined)
      .sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
    return `{${keys.map(k => `${JSON.stringify(k)}:${canonicalJson(value[k])}`).join(',')}}`;
  }
  return JSON.stringify(value);
}

export function hashBytes(buf) {
  const sha256 = createHash('sha256').update(buf).digest('hex');
  return {
    sha256,
    blake3: null,
    bytes: buf.length,
  };
}

export function hashJson(value) {
  const encoded = Buffer.from(canonicalJson(value), 'utf8');
  const digest = hashBytes(encoded);
  return {
    sha256: digest.sha256,
    blake3: digest.blake3,
  };
}

export function loadDriverCatalog(catalogPath = null, extraDrivers = null) {
  const target = catalogPath || DEFAULT_DRIVERS_PATH;
  const data = JSON.parse(readFileSync(target, 'utf8'));
  assertNoForbiddenKeys(data, 'catalog');
  if (Array.isArray(extraDrivers) && extraDrivers.length > 0) {
    assertNoForbiddenKeys(extraDrivers, 'extra_drivers');
    const merged = Array.isArray(data.drivers) ? clone(data.drivers) : [];
    const indexById = new Map();
    merged.forEach((row, idx) => {
      if (isObject(row) && cleanText(row.id)) indexById.set(cleanText(row.id), idx);
    });
    for (const row of extraDrivers) {
      if (!isObject(row) || !cleanText(row.id)) {
        throw new Error("each extra driver row must be an object with a non-empty 'id'");
      }
      const copyRow = clone(row);
      const rowId = cleanText(copyRow.id);
      copyRow.id = rowId;
      if (indexById.has(rowId)) {
        merged[indexById.get(rowId)] = copyRow;
      } else {
        indexById.set(rowId, merged.length);
        merged.push(copyRow);
      }
    }
    data.drivers = merged;
  }
  return data;
}

export function normalizePlatform(platform, catalog = null) {
  const raw = cleanText(platform).toLowerCase();
  if (!raw) return 'unknown';
  const cat = catalog || loadDriverCatalog();
  const aliases = isObject(cat.platform_aliases) ? cat.platform_aliases : {};
  const mapped = aliases[raw] ?? raw;
  return String(mapped).trim().toLowerCase();
}

function driverCompatibility(driver, assetKind, normPlatform, ramGb, localOnly, catalog, availableDrivers) {
  const reasons = [];
  const driverId = cleanText(driver.id);

  if (availableDrivers !== null && !availableDrivers.has(driverId)) {
    reasons.push('weights_unavailable');
  }
  if (localOnly && !Boolean(driver.local_capable)) {
    reasons.push('not_local_capable');
  }

  const minRam = Number(driver.min_ram_gb || 0);
  if (ramGb < minRam) {
    reasons.push(`insufficient_ram:${ramGb}<${minRam}`);
  }

  const rawPlatforms = Array.isArray(driver.platforms)
    ? driver.platforms.map(p => String(p).trim().toLowerCase()).filter(Boolean)
    : [];
  const normPlatforms = new Set(
    rawPlatforms.map(p => (p === '*' ? '*' : normalizePlatform(p, catalog))),
  );
  const exactPlatform = normPlatforms.has(normPlatform);
  if (!exactPlatform && !normPlatforms.has('*')) {
    reasons.push(`unsupported_platform:${normPlatform}`);
  }

  const inputKinds = new Set(
    (Array.isArray(driver.input_asset_kinds) ? driver.input_asset_kinds : [])
      .map(k => String(k).trim().toLowerCase())
      .filter(Boolean),
  );
  const exactAsset = inputKinds.has(assetKind);
  if (!exactAsset && !inputKinds.has('*')) {
    reasons.push(`unsupported_asset_kind:${assetKind}`);
  }

  return { ok: reasons.length === 0, reasons, exactAsset, exactPlatform };
}

function driverScore(driver, exactAsset, exactPlatform) {
  const effectivePriority =
    driver.priority !== undefined && driver.priority !== null
      ? Number(driver.priority)
      : exactAsset
        ? 50
        : 20;
  return [
    effectivePriority,
    exactAsset ? 1 : 0,
    driver.audio_driven ? 1 : 0,
    exactPlatform ? 1 : 0,
    Number(driver.realtime_fps || 0),
    -Number(driver.min_ram_gb || 0),
  ];
}

function compareScoreDesc(a, b) {
  for (let i = 0; i < a.score.length; i += 1) {
    if (a.score[i] !== b.score[i]) return b.score[i] - a.score[i];
  }
  const idA = cleanText(a.row.id);
  const idB = cleanText(b.row.id);
  return idA < idB ? 1 : idA > idB ? -1 : 0;
}

export function selectDriver(
  assetKind,
  platform,
  ramGb,
  preferredDriverId = null,
  localOnly = true,
  options = {},
) {
  const cat = options.catalog || loadDriverCatalog();
  assertNoForbiddenKeys(cat, 'catalog');
  const drivers = (Array.isArray(cat.drivers) ? cat.drivers : []).filter(
    row => isObject(row) && cleanText(row.id),
  );
  const byId = new Map(drivers.map(row => [cleanText(row.id), row]));

  const normAsset = cleanText(assetKind).toLowerCase() || '*';
  const normPlatform = normalizePlatform(platform, cat);
  let ramValue = Number(ramGb);
  if (!Number.isFinite(ramValue) || ramValue < 0) ramValue = 0;

  const availSet =
    options.available_drivers !== undefined && options.available_drivers !== null
      ? new Set(Array.from(options.available_drivers, item => String(item).trim()))
      : options.availableDrivers !== undefined && options.availableDrivers !== null
        ? new Set(Array.from(options.availableDrivers, item => String(item).trim()))
        : null;

  const fallbackTrace = [];
  const pref = cleanText(preferredDriverId);

  if (pref && pref.toLowerCase() !== 'auto') {
    const visited = new Set();
    let currId = pref;
    while (currId) {
      if (visited.has(currId)) {
        fallbackTrace.push({ driver_id: currId, skipped_reason: 'fallback_cycle' });
        break;
      }
      visited.add(currId);
      const candidate = byId.get(currId);
      if (!candidate) {
        fallbackTrace.push({ driver_id: currId, skipped_reason: 'unknown_driver' });
        break;
      }
      const check = driverCompatibility(
        candidate,
        normAsset,
        normPlatform,
        ramValue,
        Boolean(localOnly),
        cat,
        availSet,
      );
      if (check.ok) {
        return {
          driver_id: cleanText(candidate.id),
          driver: clone(candidate),
          selected_via: currId === pref ? 'preferred' : 'fallback_chain',
          normalized_platform: normPlatform,
          asset_kind: normAsset,
          ram_gb: ramValue,
          local_only: Boolean(localOnly),
          fallback_trace: fallbackTrace,
        };
      }
      fallbackTrace.push({ driver_id: currId, skipped_reason: check.reasons.join(',') });
      currId = cleanText(candidate.fallback_driver_id) || null;
    }
  }

  const compatible = [];
  const skippedRelevant = [];

  for (const row of drivers) {
    const check = driverCompatibility(
      row,
      normAsset,
      normPlatform,
      ramValue,
      Boolean(localOnly),
      cat,
      availSet,
    );
    if (check.ok) {
      compatible.push({ score: driverScore(row, check.exactAsset, check.exactPlatform), row });
    } else if (
      check.exactAsset &&
      (check.exactPlatform ||
        (Array.isArray(row.platforms) && row.platforms.map(p => String(p).trim()).includes('*')))
    ) {
      skippedRelevant.push({
        priority: Number(row.priority || 0),
        driver_id: cleanText(row.id),
        skipped_reason: check.reasons.join(','),
      });
    }
  }

  skippedRelevant.sort((a, b) =>
    b.priority !== a.priority
      ? b.priority - a.priority
      : a.driver_id < b.driver_id
        ? -1
        : a.driver_id > b.driver_id
          ? 1
          : 0,
  );
  const seenTrace = new Set(fallbackTrace.map(item => item.driver_id));
  for (const item of skippedRelevant) {
    if (!seenTrace.has(item.driver_id)) {
      fallbackTrace.push({ driver_id: item.driver_id, skipped_reason: item.skipped_reason });
      seenTrace.add(item.driver_id);
    }
  }

  if (compatible.length === 0) {
    return {
      driver_id: null,
      driver: null,
      selected_via: 'none',
      normalized_platform: normPlatform,
      asset_kind: normAsset,
      ram_gb: ramValue,
      local_only: Boolean(localOnly),
      fallback_trace: fallbackTrace,
    };
  }

  compatible.sort(compareScoreDesc);
  const winner = compatible[0].row;
  return {
    driver_id: cleanText(winner.id),
    driver: clone(winner),
    selected_via: !pref || pref.toLowerCase() === 'auto' ? 'auto' : 'fallback_auto',
    normalized_platform: normPlatform,
    asset_kind: normAsset,
    ram_gb: ramValue,
    local_only: Boolean(localOnly),
    fallback_trace: fallbackTrace,
  };
}

export function listPresets(options = {}) {
  const cat = options.catalog || loadDriverCatalog();
  const stylesPath = options.stylesPath || options.styles_path || DEFAULT_STYLES_PATH;
  const presets = [];
  const seenIds = new Set();

  if (existsSync(stylesPath)) {
    const kindDefaults = isObject(cat.preset_kind_default_drivers) ? cat.preset_kind_default_drivers : {};
    const styleRows = JSON.parse(readFileSync(stylesPath, 'utf8'));
    for (const row of styleRows) {
      if (!isObject(row) || !cleanText(row.id)) continue;
      const presetId = cleanText(row.id);
      const rawKind = cleanText(row.kind).toLowerCase() || 'procedural';
      const licenseName = isObject(row.licence) ? row.licence.name : row.licence ?? null;
      const recDriver = cleanText(kindDefaults[rawKind]) || 'auto';
      presets.push({
        preset_id: presetId,
        name: cleanText(row.name) || presetId,
        asset_kind: rawKind,
        source_ref: `read-data/styles.json#${presetId}`,
        source: row.source !== undefined && row.source !== null ? clone(row.source) : null,
        recommended_driver_id: recDriver,
        license: licenseName,
        local_only_ready: true,
      });
      seenIds.add(presetId);
    }
  }

  for (const row of Array.isArray(cat.extra_presets) ? cat.extra_presets : []) {
    if (!isObject(row) || !cleanText(row.id)) continue;
    const presetId = cleanText(row.id);
    if (seenIds.has(presetId)) continue;
    presets.push({
      preset_id: presetId,
      name: cleanText(row.name) || presetId,
      asset_kind: cleanText(row.asset_kind).toLowerCase() || 'procedural',
      description: cleanText(row.description),
      source_ref: cleanText(row.source_ref) || `preset:${presetId}`,
      source: null,
      recommended_driver_id: cleanText(row.recommended_driver_id) || 'auto',
      license: 'original',
      local_only_ready: row.local_only_ready !== undefined ? Boolean(row.local_only_ready) : true,
    });
    seenIds.add(presetId);
  }

  const wantedKind = options.assetKind ?? options.asset_kind;
  if (wantedKind !== undefined && wantedKind !== null) {
    const wanted = cleanText(wantedKind).toLowerCase();
    return presets.filter(p => p.asset_kind === wanted);
  }
  return presets;
}

export function choosePresetAvatar(actorId, presetId, options = {}) {
  const cleanActor = cleanText(actorId);
  if (!cleanActor) throw new Error('actor_id must be a non-empty string');
  const cleanPreset = cleanText(presetId);
  if (!cleanPreset) throw new Error('preset_id must be a non-empty string');
  if (options.metadata !== undefined && options.metadata !== null) {
    assertNoForbiddenKeys(options.metadata, 'metadata');
  }

  const cat = options.catalog || loadDriverCatalog();
  const presets = listPresets({ stylesPath: options.stylesPath || options.styles_path, catalog: cat });
  const chosen = presets.find(row => row.preset_id === cleanPreset);
  if (!chosen) throw new Error(`unknown preset_id: '${cleanPreset}'`);

  const prefDriver =
    cleanText(options.preferredDriverId ?? options.preferred_driver_id) ||
    cleanText(chosen.recommended_driver_id) ||
    'auto';
  const platform = options.platform ?? null;
  const ramGb = options.ramGb ?? options.ram_gb ?? 16;
  const localOnly = options.localOnly ?? options.local_only ?? true;
  const resolvedDriver =
    platform !== null
      ? selectDriver(chosen.asset_kind, platform, ramGb, prefDriver, localOnly, { catalog: cat })
      : null;

  const digest = hashJson({
    origin: 'preset',
    preset_id: chosen.preset_id,
    asset_kind: chosen.asset_kind,
    source_ref: chosen.source_ref,
  });

  const actorKind = cleanText(options.actorKind ?? options.actor_kind) || 'unspecified';
  const madeBy = cleanText(options.madeBy ?? options.made_by) || cleanActor;

  return {
    schema_version: '1.0.0',
    format: 'avatar-asset-portable',
    asset_id: `avatar:${cleanActor}:${digest.sha256.slice(0, 12)}`,
    actor_id: cleanActor,
    actor_kind: actorKind,
    origin: 'preset',
    preset_id: chosen.preset_id,
    asset_kind: chosen.asset_kind,
    label: cleanText(options.label) || chosen.name,
    source: {
      uri: chosen.source_ref,
      source_kind: 'preset',
      extension: '',
    },
    content_identity: {
      sha256: digest.sha256,
      blake3: digest.blake3,
      bytes: null,
      verified_bytes: false,
    },
    preferred_driver_id: prefDriver,
    resolved_driver: resolvedDriver,
    made_by: madeBy,
    profile_attachment_path: 'identity.avatar_asset',
    metadata: options.metadata ? clone(options.metadata) : {},
  };
}

function expandHome(filePath) {
  if (filePath === '~') return homedir();
  if (filePath.startsWith('~/')) return join(homedir(), filePath.slice(2));
  return filePath;
}

function inspectSource(sourcePathOrUrl) {
  const raw = cleanText(sourcePathOrUrl);
  if (!raw) throw new Error('source_path_or_url must be a non-empty string');
  for (let i = 0; i < raw.length; i += 1) {
    if (raw.charCodeAt(i) < 32) {
      throw new Error('source_path_or_url contains control characters');
    }
  }

  const schemeMatch = raw.match(/^([a-zA-Z][a-zA-Z0-9+.-]*):/);
  if (schemeMatch) {
    const scheme = schemeMatch[1].toLowerCase();
    if (BLOCKED_URI_SCHEMES.has(scheme)) {
      throw new Error(`blocked URI scheme: '${scheme}'`);
    }
    if (scheme === 'http' || scheme === 'https') {
      let parsed;
      try {
        parsed = new URL(raw);
      } catch {
        throw new Error('remote URL is malformed');
      }
      if (!parsed.host) throw new Error('remote URL must include a hostname');
      const ext = extname(decodeURIComponent(parsed.pathname)).toLowerCase();
      return { sourceKind: 'remote_url', localPath: null, normalizedUri: raw, ext };
    }
    if (scheme === 'file') {
      const localPath = expandHome(fileURLToPath(raw));
      return {
        sourceKind: 'local_file',
        localPath,
        normalizedUri: localPath,
        ext: extname(localPath).toLowerCase(),
      };
    }
    if (scheme.length > 1) {
      throw new Error(`unsupported URI scheme: '${scheme}'`);
    }
  }

  const localPath = expandHome(raw);
  return {
    sourceKind: 'local_file',
    localPath,
    normalizedUri: localPath,
    ext: extname(localPath).toLowerCase(),
  };
}

export function importAvatarAsset(
  actorId,
  sourcePathOrUrl,
  assetKind,
  label = null,
  options = {},
) {
  const cleanActor = cleanText(actorId);
  if (!cleanActor) throw new Error('actor_id must be a non-empty string');
  if (options.metadata !== undefined && options.metadata !== null) {
    assertNoForbiddenKeys(options.metadata, 'metadata');
  }

  const cat = options.catalog || loadDriverCatalog();
  const { sourceKind, localPath, normalizedUri, ext } = inspectSource(sourcePathOrUrl);

  let cleanKind = cleanText(assetKind).toLowerCase();
  if (!cleanKind) throw new Error('asset_kind must be a non-empty string');
  if (cleanKind === 'auto') {
    const extMap = isObject(cat.extension_asset_kinds) ? cat.extension_asset_kinds : {};
    const inferred = cleanText(extMap[ext]).toLowerCase();
    if (!inferred) {
      throw new Error(`cannot infer asset_kind from extension '${ext}'; supply an explicit asset_kind`);
    }
    cleanKind = inferred;
  }

  let contentIdentity;
  let defaultLabel;
  let canonicalUri;

  if (sourceKind === 'local_file') {
    if (!existsSync(localPath) || !statSync(localPath).isFile()) {
      throw new Error(`avatar asset file not found: ${localPath}`);
    }
    const rawBytes = readFileSync(localPath);
    if (rawBytes.length === 0) {
      throw new Error(`avatar asset file is empty: ${localPath}`);
    }
    const digest = hashBytes(rawBytes);
    contentIdentity = {
      sha256: digest.sha256,
      blake3: digest.blake3,
      bytes: digest.bytes,
      verified_bytes: true,
    };
    const parsedFile = parsePath(localPath);
    defaultLabel = parsedFile.name || parsedFile.base;
    canonicalUri = realpathSync(localPath);
  } else {
    const digest = hashBytes(Buffer.from(normalizedUri, 'utf8'));
    contentIdentity = {
      sha256: digest.sha256,
      blake3: digest.blake3,
      bytes: null,
      verified_bytes: false,
    };
    const parsedUrl = new URL(normalizedUri);
    const parsedPath = parsePath(decodeURIComponent(parsedUrl.pathname));
    defaultLabel = parsedPath.name || 'Remote Avatar';
    canonicalUri = normalizedUri;
  }

  const prefDriver = cleanText(options.preferredDriverId ?? options.preferred_driver_id) || 'auto';
  const platform = options.platform ?? null;
  const ramGb = options.ramGb ?? options.ram_gb ?? 16;
  const localOnly = options.localOnly ?? options.local_only ?? true;
  const resolvedDriver =
    platform !== null
      ? selectDriver(cleanKind, platform, ramGb, prefDriver, localOnly, { catalog: cat })
      : null;

  const actorKind = cleanText(options.actorKind ?? options.actor_kind) || 'unspecified';
  const madeBy = cleanText(options.madeBy ?? options.made_by) || cleanActor;

  return {
    schema_version: '1.0.0',
    format: 'avatar-asset-portable',
    asset_id: `avatar:${cleanActor}:${contentIdentity.sha256.slice(0, 12)}`,
    actor_id: cleanActor,
    actor_kind: actorKind,
    origin: 'byo',
    asset_kind: cleanKind,
    label: cleanText(label) || defaultLabel,
    source: {
      uri: canonicalUri,
      source_kind: sourceKind,
      extension: ext,
    },
    content_identity: contentIdentity,
    preferred_driver_id: prefDriver,
    resolved_driver: resolvedDriver,
    made_by: madeBy,
    profile_attachment_path: 'identity.avatar_asset',
    metadata: options.metadata ? clone(options.metadata) : {},
  };
}

export function buildAvatarCreationRecipe(
  actorId,
  description,
  styleRef = null,
  generatorId = null,
  driverId = 'auto',
  options = {},
) {
  const cleanActor = cleanText(actorId);
  if (!cleanActor) throw new Error('actor_id must be a non-empty string');
  const cleanDesc = cleanText(description);
  if (!cleanDesc) throw new Error('description must be a non-empty string');
  const cleanAssetKind = cleanText(options.assetKind ?? options.asset_kind ?? 'photo').toLowerCase();
  if (!cleanAssetKind) throw new Error('asset_kind must be a non-empty string');
  if (options.metadata !== undefined && options.metadata !== null) {
    assertNoForbiddenKeys(options.metadata, 'metadata');
  }

  let cleanStyleRef = null;
  if (styleRef !== null && styleRef !== undefined && cleanText(styleRef)) {
    const candidate = cleanText(styleRef);
    const schemeMatch = candidate.match(/^([a-zA-Z][a-zA-Z0-9+.-]*):/);
    if (schemeMatch && BLOCKED_URI_SCHEMES.has(schemeMatch[1].toLowerCase())) {
      throw new Error(`blocked URI scheme in style_ref: '${schemeMatch[1].toLowerCase()}'`);
    }
    cleanStyleRef = candidate;
  }

  const cat = options.catalog || loadDriverCatalog();
  const guidedFlow = clone(cat.guided_creation_flow || {});
  let cleanGenerator = cleanText(generatorId);
  if (!cleanGenerator || cleanGenerator.toLowerCase() === 'auto') {
    cleanGenerator = 'configured-default';
  }

  const cleanDriver = cleanText(driverId) || 'auto';
  const platform = options.platform ?? null;
  const ramGb = options.ramGb ?? options.ram_gb ?? 16;
  const localOnly = options.localOnly ?? options.local_only ?? true;
  const resolvedDriver =
    platform !== null
      ? selectDriver(cleanAssetKind, platform, ramGb, cleanDriver, localOnly, { catalog: cat })
      : null;

  const actorKind = cleanText(options.actorKind ?? options.actor_kind) || 'unspecified';
  const madeBy = cleanText(options.madeBy ?? options.made_by) || cleanActor;

  const promptSpec = {
    description: cleanDesc,
    style_ref: cleanStyleRef,
    framing: cleanText(options.framing) || 'head-and-shoulders',
    aspect_ratio: cleanText(options.aspectRatio ?? options.aspect_ratio) || '1:1',
    lip_sync_ready_guidance: Array.isArray(guidedFlow.lip_sync_framing_tips)
      ? [...guidedFlow.lip_sync_framing_tips]
      : [],
  };

  const digest = hashJson({
    actor_id: cleanActor,
    actor_kind: actorKind,
    target_asset_kind: cleanAssetKind,
    generator_id: cleanGenerator,
    prompt_spec: promptSpec,
    requested_driver_id: cleanDriver,
  });

  return {
    schema_version: '1.0.0',
    format: 'avatar-creation-recipe',
    recipe_id: `avatar-recipe:${cleanActor}:${digest.sha256.slice(0, 12)}`,
    actor_id: cleanActor,
    actor_kind: actorKind,
    origin: 'describe_and_create',
    label: cleanText(options.label) || cleanDesc.slice(0, 64),
    target_asset_kind: cleanAssetKind,
    generator: {
      generator_id: cleanGenerator,
      provider_agnostic: true,
    },
    prompt_spec: promptSpec,
    driver: {
      requested_driver_id: cleanDriver,
      resolved: resolvedDriver,
    },
    guided_flow: guidedFlow,
    content_identity: digest,
    made_by: madeBy,
    profile_attachment_path: 'identity.avatar_asset',
    metadata: options.metadata ? clone(options.metadata) : {},
  };
}

export function attachAvatarToProfileIdentity(profile, avatarAsset) {
  if (!isObject(profile)) throw new Error('profile must be an object');
  if (!isObject(avatarAsset)) throw new Error('avatar_asset must be an object');
  assertNoForbiddenKeys(profile, 'profile');
  assertNoForbiddenKeys(avatarAsset, 'avatar_asset');
  const out = clone(profile);
  if (!isObject(out.identity)) out.identity = {};
  out.identity.avatar_asset = clone(avatarAsset);
  return out;
}

// Snake-case aliases for ergonomic cross-runtime parity.
export const load_driver_catalog = loadDriverCatalog;
export const normalize_platform = normalizePlatform;
export const select_driver = selectDriver;
export const list_presets = listPresets;
export const choose_preset_avatar = choosePresetAvatar;
export const import_avatar_asset = importAvatarAsset;
export const build_avatar_creation_recipe = buildAvatarCreationRecipe;
export const attach_avatar_to_profile_identity = attachAvatarToProfileIdentity;

async function runCli() {
  const [command, payloadArg] = process.argv.slice(2);
  if (!command) {
    console.error('usage: node do-work/avatar_creator.mjs <list-presets|choose-preset|import|create-recipe|select-driver> [json]');
    process.exit(2);
  }
  const args = payloadArg ? JSON.parse(payloadArg) : {};
  let result;
  if (command === 'list-presets') {
    result = listPresets(args);
  } else if (command === 'choose-preset') {
    result = choosePresetAvatar(args.actor_id, args.preset_id, args);
  } else if (command === 'import') {
    result = importAvatarAsset(args.actor_id, args.source_path_or_url, args.asset_kind, args.label ?? null, args);
  } else if (command === 'create-recipe') {
    result = buildAvatarCreationRecipe(
      args.actor_id,
      args.description,
      args.style_ref ?? null,
      args.generator_id ?? null,
      args.driver_id ?? 'auto',
      args,
    );
  } else if (command === 'select-driver') {
    result = selectDriver(
      args.asset_kind,
      args.platform,
      args.ram_gb,
      args.preferred_driver_id ?? null,
      args.local_only ?? true,
      args,
    );
  } else {
    throw new Error(`unknown command: ${command}`);
  }
  process.stdout.write(`${JSON.stringify(result, null, 2)}\n`);
}

if (process.argv[1] && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href) {
  runCli().catch(err => {
    console.error(err.message || String(err));
    process.exit(1);
  });
}
