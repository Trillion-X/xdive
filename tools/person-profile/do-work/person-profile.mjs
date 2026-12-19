// tools/person-profile/do-work/person-profile.mjs
//
// Unified Multimodal Actor Profiles (BUDAG Primitive #4 / V80-4):
//   - Every actor (human, AI, service) uses ONE DATA profile schema (`actor_kind` is a fact, never a branch).
//   - Holds voice_signature (Nuraphone-style harmonic bands + Apache-2.0 caramel-2 0.2s TTFA local TTS config),
//     silent_speech_model_ref (links canonical tool:read-silently-mouthed-words-from-headphone-motion),
//     face_gaze_calibration (affine matrix + accuracy receipt), gesture_bindings (preconfigured + custom editable),
//     talk_shortcut (e.g. ⌥X, Fn, ⌥Space), and completed_calibrations (every setup returnable & re-calibratable anytime).
//   - Pure & immutable: every mutation returns a freshly validated profile copy without mutating inputs.
import { createHash } from 'node:crypto';
import { readFileSync, realpathSync } from 'node:fs';
import { text as readStdin } from 'node:stream/consumers';
import { pathToFileURL } from 'node:url';

export const profileSchema = JSON.parse(
  readFileSync(new URL('../read-data/profile-schema.json', import.meta.url), 'utf8'),
);

export const starterPacks = JSON.parse(
  readFileSync(new URL('../read-data/starter-packs.json', import.meta.url), 'utf8'),
);

const CALIBRATION_KINDS = new Set(profileSchema.calibration_kinds);
const TALK_MODES = new Set(profileSchema.talk_shortcut_modes);
const FORBIDDEN_KEYS = new Set(profileSchema.forbidden_keys);
const FACET_NAMES = profileSchema.profile_facets || [
  'identity',
  'trigger_bindings',
  'naming_and_presence',
  'cold_start_dispatch',
  'spatial_chrome',
  'chimes_and_audio',
  'schedules',
  'safety_and_privacy',
  'memory_scope',
  'inheritance',
];
const AVAILABILITY_PRIORITY = profileSchema.availability_priority || {
  lock: 400,
  dnd: 300,
  knock: 200,
  open: 100,
};
const AVAILABILITY_POLICIES = profileSchema.availability_policies || {
  lock: { allow_chimes: false, allow_screen_drops: false, default_drop_channel: 'inbox' },
  dnd: { allow_chimes: false, allow_screen_drops: false, default_drop_channel: 'inbox' },
  knock: { allow_chimes: true, allow_screen_drops: false, default_drop_channel: 'knock_prompt' },
  open: { allow_chimes: true, allow_screen_drops: true, default_drop_channel: 'screen_layer' },
};

const isObject = value => typeof value === 'object' && value !== null && !Array.isArray(value);
const cleanText = value => (typeof value === 'string' ? value.trim() : '');
const clone = value => structuredClone(value);

function slugify(value, maxLen = 48) {
  return cleanText(value)
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, '-')
    .replace(/^-+|-+$/g, '')
    .slice(0, maxLen);
}

function chimeRowKey(row) {
  if (!isObject(row)) return null;
  if (cleanText(row.id)) return `id:${cleanText(row.id)}`;
  if (row.actor !== undefined && row.event !== undefined) return `ae:${row.actor}|${row.event}`;
  return null;
}

function mergeKeyedList(baseItems, overlayItems, keyFn) {
  const ordered = [];
  const byKey = new Map();
  const unkeyed = [];
  for (const item of baseItems || []) {
    const k = isObject(item) ? keyFn(item) : null;
    if (k) {
      if (!byKey.has(k)) ordered.push(k);
      byKey.set(k, clone(item));
    } else {
      unkeyed.push(clone(item));
    }
  }
  for (const item of overlayItems || []) {
    const k = isObject(item) ? keyFn(item) : null;
    if (k) {
      if (item.$delete || item.$remove) {
        byKey.delete(k);
        const idx = ordered.indexOf(k);
        if (idx >= 0) ordered.splice(idx, 1);
        continue;
      }
      if (byKey.has(k) && isObject(byKey.get(k)) && !item.$replace) {
        const merged = deepMerge(byKey.get(k), item);
        delete merged.$replace;
        byKey.set(k, merged);
      } else {
        const fresh = clone(item);
        delete fresh.$replace;
        if (!byKey.has(k)) ordered.push(k);
        byKey.set(k, fresh);
      }
    } else {
      unkeyed.push(clone(item));
    }
  }
  return [...ordered.filter(k => byKey.has(k)).map(k => byKey.get(k)), ...unkeyed];
}

function deepMerge(base, overlay, path = []) {
  if (overlay === undefined || overlay === null) return clone(base);
  if (isObject(overlay)) {
    if (overlay.$replace === true) {
      const replaced = clone(overlay);
      delete replaced.$replace;
      return replaced;
    }
    if (!isObject(base)) return clone(overlay);
    const out = clone(base);
    for (const [k, v] of Object.entries(overlay)) {
      if (k === '$replace') continue;
      if (isObject(v) && (v.$delete || v.$remove)) {
        delete out[k];
        continue;
      }
      const nextPath = [...path, k];
      out[k] = k in out ? deepMerge(out[k], v, nextPath) : clone(v);
    }
    return out;
  }
  if (Array.isArray(overlay) && Array.isArray(base)) {
    const joined = path.join('.');
    if (joined === 'trigger_bindings' || joined === 'schedules') {
      return mergeKeyedList(base, overlay, x => cleanText(x?.id) || null);
    }
    if (joined === 'chimes_and_audio.matrix') {
      return mergeKeyedList(base, overlay, chimeRowKey);
    }
    return clone(overlay);
  }
  return clone(overlay);
}

function assertNoForbiddenKeys(obj, label, depth = 0) {
  if (depth > 10 || !obj || typeof obj !== 'object') return;
  if (Array.isArray(obj)) {
    for (let i = 0; i < obj.length; i += 1) {
      assertNoForbiddenKeys(obj[i], `${label}[${i}]`, depth + 1);
    }
    return;
  }
  for (const key of Object.keys(obj)) {
    if (FORBIDDEN_KEYS.has(key)) {
      throw new Error(`Forbidden key "${key}" refused in ${label}`);
    }
    assertNoForbiddenKeys(obj[key], `${label}.${key}`, depth + 1);
  }
}

export function getTtsEngineConfig(engineId = profileSchema.default_tts_engine) {
  const id = cleanText(engineId) || profileSchema.default_tts_engine;
  const cfg = profileSchema.tts_engines[id];
  if (!cfg) {
    throw new Error(
      `Unknown TTS engine "${id}"; available engines: ${Object.keys(profileSchema.tts_engines).join(', ')}`,
    );
  }
  return clone(cfg);
}

function validateHarmonicBands(bands) {
  if (!Array.isArray(bands) || bands.length === 0) {
    throw new Error('voice_signature requires a non-empty harmonic_bands array');
  }
  return bands.map((band, idx) => {
    if (typeof band === 'number') {
      if (!Number.isFinite(band)) throw new Error(`harmonic_bands[${idx}] must be a finite number`);
      const center = profileSchema.default_harmonic_band_centers_hz[idx] ?? Math.round(125 * 2 ** idx);
      return { hz: center, gain_db: Number(band.toFixed(3)) };
    }
    if (!isObject(band)) {
      throw new Error(`harmonic_bands[${idx}] must be { hz, gain_db } or a finite number`);
    }
    const hz = Number(band.hz);
    const gainDb = Number(band.gain_db);
    if (!Number.isFinite(hz) || hz <= 0 || hz > 48000) {
      throw new Error(`harmonic_bands[${idx}].hz must be a finite frequency in (0, 48000]`);
    }
    if (!Number.isFinite(gainDb) || gainDb < -60 || gainDb > 60) {
      throw new Error(`harmonic_bands[${idx}].gain_db must be a finite number in [-60, 60]`);
    }
    return { hz: Number(hz.toFixed(2)), gain_db: Number(gainDb.toFixed(3)) };
  });
}

function validateAffineMatrix(matrix) {
  if (!Array.isArray(matrix) || (matrix.length !== 2 && matrix.length !== 3)) {
    throw new Error('face_gaze affine_matrix must be a 2x3 or 3x3 numeric matrix');
  }
  return matrix.map((row, rIdx) => {
    if (!Array.isArray(row) || row.length !== 3) {
      throw new Error(`face_gaze affine_matrix row ${rIdx} must have exactly 3 finite numbers`);
    }
    return row.map((val, cIdx) => {
      const n = Number(val);
      if (!Number.isFinite(n)) {
        throw new Error(`face_gaze affine_matrix[${rIdx}][${cIdx}] must be a finite number`);
      }
      return n;
    });
  });
}

function validateAccuracyReceipt(receipt, label) {
  if (!isObject(receipt)) {
    throw new Error(`${label} requires an accuracy_receipt object`);
  }
  assertNoForbiddenKeys(receipt, `${label}.accuracy_receipt`);
  const sampleCount = Number(receipt.sample_count);
  if (!Number.isInteger(sampleCount) || sampleCount < 1) {
    throw new Error(`${label} accuracy_receipt.sample_count must be an integer >= 1`);
  }
  const errPx = receipt.mean_error_px !== undefined ? Number(receipt.mean_error_px) : undefined;
  const errDeg = receipt.mean_error_deg !== undefined ? Number(receipt.mean_error_deg) : undefined;
  if (errPx === undefined && errDeg === undefined) {
    throw new Error(`${label} accuracy_receipt requires mean_error_px or mean_error_deg`);
  }
  if (errPx !== undefined && (!Number.isFinite(errPx) || errPx < 0)) {
    throw new Error(`${label} accuracy_receipt.mean_error_px must be a finite number >= 0`);
  }
  if (errDeg !== undefined && (!Number.isFinite(errDeg) || errDeg < 0)) {
    throw new Error(`${label} accuracy_receipt.mean_error_deg must be a finite number >= 0`);
  }
  return {
    sample_count: sampleCount,
    ...(errPx !== undefined ? { mean_error_px: errPx } : {}),
    ...(errDeg !== undefined ? { mean_error_deg: errDeg } : {}),
    ...(cleanText(receipt.screen_size) ? { screen_size: cleanText(receipt.screen_size) } : {}),
    calibrated_at: cleanText(receipt.calibrated_at) || new Date().toISOString(),
  };
}

function validateGestureSpec(gestureId, actionSpec, { markCustom = true } = {}) {
  const cleanId = slugify(gestureId, 64);
  if (!cleanId || cleanId !== cleanText(gestureId).toLowerCase()) {
    // Allow readable slug normalization while refusing empty or malformed ids.
    if (!cleanId) throw new Error('gestureId must be a non-empty slug');
  }
  if (!isObject(actionSpec)) {
    throw new Error(`gesture "${cleanId}" actionSpec must be an object`);
  }
  assertNoForbiddenKeys(actionSpec, `gesture(${cleanId})`);
  const action = cleanText(actionSpec.action);
  if (!action) {
    throw new Error(`gesture "${cleanId}" requires a non-empty action string`);
  }
  const params = actionSpec.params === undefined ? {} : actionSpec.params;
  if (!isObject(params)) {
    throw new Error(`gesture "${cleanId}" params must be an object`);
  }
  return {
    gesture_id: cleanId,
    label: cleanText(actionSpec.label) || cleanId.replaceAll('-', ' '),
    action,
    trigger_modality: cleanText(actionSpec.trigger_modality) || 'hand_gesture',
    enabled: actionSpec.enabled === undefined ? true : Boolean(actionSpec.enabled),
    custom: markCustom ? true : Boolean(actionSpec.custom),
    params: clone(params),
  };
}

/**
 * Creates a canonical unified multimodal actor profile (human, AI, or service — one schema for all).
 */
export function createProfile(input = {}, options = {}) {
  if (!isObject(input)) throw new Error('profile input must be an object');
  assertNoForbiddenKeys(input, 'createProfile');

  const displayName = cleanText(input.display_name);
  if (!displayName) throw new Error('display_name is required');

  const actorKind = input.actor_kind === undefined ? 'human' : slugify(input.actor_kind, 48);
  if (!actorKind) {
    throw new Error('actor_kind must be a non-empty slug');
  }

  const rawActorId = cleanText(input.actor_id);
  const actorSlug = slugify(rawActorId || displayName);
  if (!actorSlug) throw new Error('actor_id or display_name must produce a valid identifier');
  const actorId = rawActorId || `${actorKind}:${actorSlug}`;

  const ttsEngineId = cleanText(input.preferred_tts_engine) || profileSchema.default_tts_engine;
  const ttsConfig = getTtsEngineConfig(ttsEngineId);
  const tone = cleanText(input.tts_tone) || ttsConfig.default_tone;
  if (!ttsConfig.tones.includes(tone)) {
    throw new Error(`invalid tone "${tone}" for TTS engine "${ttsConfig.id}"; allowed: ${ttsConfig.tones.join(', ')}`);
  }

  const talkShortcut = cleanText(input.talk_shortcut) || profileSchema.default_talk_shortcut;
  const talkMode = cleanText(input.talk_shortcut_mode) || 'hold_or_tap';
  if (!TALK_MODES.has(talkMode)) {
    throw new Error(`invalid talk_shortcut_mode "${talkMode}"; allowed: ${profileSchema.talk_shortcut_modes.join(', ')}`);
  }

  const gestureBindings = clone(profileSchema.default_gesture_bindings);
  if (isObject(input.gesture_bindings)) {
    for (const [gid, spec] of Object.entries(input.gesture_bindings)) {
      const normalized = validateGestureSpec(gid, spec, { markCustom: Boolean(spec?.custom ?? true) });
      gestureBindings[normalized.gesture_id] = normalized;
    }
  }

  const now = (options.now instanceof Date ? options.now : new Date()).toISOString();
  const completedCalibrations = {};
  if (cleanText(input.talk_shortcut)) {
    completedCalibrations.talk_shortcut = {
      completed_at: now,
      revision: 1,
      re_calibratable: true,
      summary: `${talkShortcut} (${talkMode})`,
    };
  }

  const starterBase = clone(starterPacks.bases?.[starterPacks.default_base_id || 'base:default'] || {});
  const identityFacet = deepMerge(starterBase.identity || {}, isObject(input.identity) ? input.identity : {});
  identityFacet.actor_id = actorId;
  identityFacet.display_name = displayName;
  identityFacet.actor_kind = actorKind;

  const profile = {
    schema_version: profileSchema.schema_version,
    display_name: displayName,
    actor_id: actorId,
    actor_kind: actorKind,
    identity: identityFacet,
    trigger_bindings: Array.isArray(input.trigger_bindings)
      ? mergeKeyedList(starterBase.trigger_bindings || [], input.trigger_bindings, x => x?.id)
      : clone(starterBase.trigger_bindings || []),
    naming_and_presence: deepMerge(
      starterBase.naming_and_presence || {},
      isObject(input.naming_and_presence) ? input.naming_and_presence : {},
    ),
    cold_start_dispatch: deepMerge(
      starterBase.cold_start_dispatch || {},
      isObject(input.cold_start_dispatch) ? input.cold_start_dispatch : {},
    ),
    spatial_chrome: deepMerge(
      starterBase.spatial_chrome || {},
      isObject(input.spatial_chrome) ? input.spatial_chrome : {},
    ),
    chimes_and_audio: deepMerge(
      starterBase.chimes_and_audio || {},
      isObject(input.chimes_and_audio) ? input.chimes_and_audio : {},
      ['chimes_and_audio'],
    ),
    schedules: Array.isArray(input.schedules)
      ? mergeKeyedList(starterBase.schedules || [], input.schedules, x => x?.id)
      : clone(starterBase.schedules || []),
    safety_and_privacy: deepMerge(
      starterBase.safety_and_privacy || {},
      isObject(input.safety_and_privacy) ? input.safety_and_privacy : {},
    ),
    memory_scope: deepMerge(
      starterBase.memory_scope || {},
      isObject(input.memory_scope) ? input.memory_scope : {},
    ),
    inheritance: deepMerge(
      starterBase.inheritance || { extends: [], overlay_order: [], portable_format_version: '2.0.0' },
      isObject(input.inheritance) ? input.inheritance : {},
    ),
    voice_signature: {
      calibrated: false,
      harmonic_bands: [],
      fundamental_hz: null,
      preferred_tts_engine: ttsConfig.id,
      tts_tone: tone,
      tts_config: ttsConfig,
    },
    silent_speech_model_ref: {
      calibrated: false,
      tool_id: profileSchema.silent_speech_tool_id,
      model_ref: null,
      trained_words: [],
      bud_loc: 'default',
      confidence_threshold: 0.85,
      accuracy_receipt: null,
    },
    face_gaze_calibration: {
      calibrated: false,
      affine_matrix: null,
      accuracy_receipt: null,
    },
    gesture_bindings: gestureBindings,
    talk_shortcut: talkShortcut,
    talk_shortcut_mode: talkMode,
    completed_calibrations: completedCalibrations,
    created_at: now,
    updated_at: now,
  };

  const check = validateProfile(profile);
  if (!check.valid) throw new Error(`Invalid profile: ${check.errors.join('; ')}`);
  return profile;
}

/**
 * Validates an entire profile object fail-closed.
 */
export function validateProfile(profile) {
  const errors = [];
  if (!isObject(profile)) return { valid: false, errors: ['profile must be an object'] };
  try {
    assertNoForbiddenKeys(profile, 'profile');
  } catch (err) {
    errors.push(String(err.message));
  }
  if (!cleanText(profile.display_name)) errors.push('display_name is required');
  if (!cleanText(profile.actor_id)) errors.push('actor_id is required');
  if (!slugify(profile.actor_kind, 48)) {
    errors.push('actor_kind must be a non-empty slug');
  }
  if (!isObject(profile.voice_signature)) {
    errors.push('voice_signature must be an object');
  } else {
    const engineId = cleanText(profile.voice_signature.preferred_tts_engine);
    if (!engineId || !profileSchema.tts_engines[engineId]) {
      errors.push(`voice_signature.preferred_tts_engine "${engineId}" is unknown`);
    }
  }
  if (!isObject(profile.silent_speech_model_ref)) {
    errors.push('silent_speech_model_ref must be an object');
  } else if (profile.silent_speech_model_ref.tool_id !== profileSchema.silent_speech_tool_id) {
    errors.push(`silent_speech_model_ref.tool_id must be "${profileSchema.silent_speech_tool_id}"`);
  }
  if (!isObject(profile.face_gaze_calibration)) {
    errors.push('face_gaze_calibration must be an object');
  }
  if (!isObject(profile.gesture_bindings)) {
    errors.push('gesture_bindings must be an object');
  }
  if (!cleanText(profile.talk_shortcut)) {
    errors.push('talk_shortcut must be a non-empty string');
  }
  if (!isObject(profile.completed_calibrations)) {
    errors.push('completed_calibrations must be an object');
  }
  return { valid: errors.length === 0, errors };
}

/**
 * Updates one calibration modality immutably and records/increments completed_calibrations[kind]
 * so every setup remains returnable & re-calibratable anytime.
 */
export function updateCalibration(profile, kind, data = {}, options = {}) {
  const check = validateProfile(profile);
  if (!check.valid) throw new Error(`Invalid profile: ${check.errors.join('; ')}`);

  const cleanKind = cleanText(kind);
  if (!CALIBRATION_KINDS.has(cleanKind)) {
    throw new Error(
      `Invalid calibration kind "${cleanKind}"; allowed: ${profileSchema.calibration_kinds.join(', ')}`,
    );
  }
  if (!isObject(data)) throw new Error('calibration data must be an object');
  assertNoForbiddenKeys(data, `calibration(${cleanKind})`);

  const next = clone(profile);
  const now = (options.now instanceof Date ? options.now : new Date()).toISOString();
  const prevEntry = next.completed_calibrations[cleanKind];
  const nextRevision = (Number.isInteger(prevEntry?.revision) ? prevEntry.revision : 0) + 1;
  let summary = '';

  if (cleanKind === 'voice_signature') {
    const bands = validateHarmonicBands(data.harmonic_bands);
    const engineId = cleanText(data.preferred_tts_engine) || next.voice_signature.preferred_tts_engine || profileSchema.default_tts_engine;
    const ttsConfig = getTtsEngineConfig(engineId);
    const tone = cleanText(data.tts_tone) || next.voice_signature.tts_tone || ttsConfig.default_tone;
    if (!ttsConfig.tones.includes(tone)) {
      throw new Error(`Invalid tts_tone "${tone}" for engine "${ttsConfig.id}"; allowed: ${ttsConfig.tones.join(', ')}`);
    }
    let fundamentalHz = next.voice_signature.fundamental_hz;
    if (data.fundamental_hz !== undefined && data.fundamental_hz !== null) {
      const f0 = Number(data.fundamental_hz);
      if (!Number.isFinite(f0) || f0 < 40 || f0 > 1200) {
        throw new Error('voice_signature.fundamental_hz must be a finite Hz value in [40, 1200]');
      }
      fundamentalHz = Number(f0.toFixed(2));
    }
    next.voice_signature = {
      calibrated: true,
      harmonic_bands: bands,
      fundamental_hz: fundamentalHz,
      preferred_tts_engine: ttsConfig.id,
      tts_tone: tone,
      tts_config: ttsConfig,
      calibrated_at: now,
    };
    summary = `${bands.length} harmonic bands, TTS=${ttsConfig.id} (${tone}, ${ttsConfig.ttfa_seconds}s TTFA)`;
  } else if (cleanKind === 'silent_speech') {
    const modelRef = cleanText(data.model_ref);
    if (!modelRef) {
      throw new Error('silent_speech calibration requires non-empty model_ref');
    }
    const trainedWords = Array.isArray(data.trained_words)
      ? [...new Set(data.trained_words.map(w => cleanText(w)).filter(Boolean))]
      : [];
    const threshold = data.confidence_threshold === undefined ? 0.85 : Number(data.confidence_threshold);
    if (!Number.isFinite(threshold) || threshold <= 0 || threshold > 1) {
      throw new Error('silent_speech confidence_threshold must be in (0, 1]');
    }
    const budLoc = cleanText(data.bud_loc) || 'default';
    if (!['left', 'right', 'default', 'unknown'].includes(budLoc)) {
      throw new Error(`silent_speech bud_loc "${budLoc}" must be left, right, default, or unknown`);
    }
    const receipt = isObject(data.accuracy_receipt) ? clone(data.accuracy_receipt) : null;
    next.silent_speech_model_ref = {
      calibrated: true,
      tool_id: profileSchema.silent_speech_tool_id,
      model_ref: modelRef,
      trained_words: trainedWords,
      bud_loc: budLoc,
      confidence_threshold: threshold,
      accuracy_receipt: receipt,
      calibrated_at: now,
    };
    summary = `model=${modelRef} (${trainedWords.length} words, bar=${threshold})`;
  } else if (cleanKind === 'face_gaze') {
    const matrix = validateAffineMatrix(data.affine_matrix);
    const receipt = validateAccuracyReceipt(data.accuracy_receipt, 'face_gaze');
    next.face_gaze_calibration = {
      calibrated: true,
      affine_matrix: matrix,
      accuracy_receipt: receipt,
      calibrated_at: now,
    };
    const metric = receipt.mean_error_px !== undefined
      ? `${receipt.mean_error_px}px`
      : `${receipt.mean_error_deg}deg`;
    summary = `${matrix.length}x3 affine (${receipt.sample_count} samples, err=${metric})`;
  } else if (cleanKind === 'hand_gestures') {
    if (isObject(data.gesture_bindings)) {
      for (const [gid, spec] of Object.entries(data.gesture_bindings)) {
        const normalized = validateGestureSpec(gid, spec, { markCustom: Boolean(spec?.custom ?? true) });
        next.gesture_bindings[normalized.gesture_id] = normalized;
      }
    }
    const enabledCount = Object.values(next.gesture_bindings).filter(g => g.enabled !== false).length;
    summary = `${enabledCount} active gestures`;
  } else if (cleanKind === 'talk_shortcut') {
    const shortcut = cleanText(data.shortcut ?? data.talk_shortcut);
    if (!shortcut || shortcut.length > 32) {
      throw new Error('talk_shortcut calibration requires a non-empty shortcut string (<= 32 chars)');
    }
    const mode = cleanText(data.mode ?? data.talk_shortcut_mode) || next.talk_shortcut_mode || 'hold_or_tap';
    if (!TALK_MODES.has(mode)) {
      throw new Error(`invalid talk_shortcut mode "${mode}"; allowed: ${profileSchema.talk_shortcut_modes.join(', ')}`);
    }
    next.talk_shortcut = shortcut;
    next.talk_shortcut_mode = mode;
    summary = `${shortcut} (${mode})`;
  }

  next.completed_calibrations[cleanKind] = {
    completed_at: now,
    revision: nextRevision,
    re_calibratable: true,
    summary,
  };
  next.updated_at = now;
  return next;
}

/**
 * Adds or updates a user-custom (or overrides a preconfigured) editable gesture binding on the profile.
 */
export function setCustomGesture(profile, gestureId, actionSpec, options = {}) {
  const check = validateProfile(profile);
  if (!check.valid) throw new Error(`Invalid profile: ${check.errors.join('; ')}`);

  const cleanId = slugify(gestureId, 64);
  if (!cleanId) throw new Error('gestureId must be a non-empty slug');

  const next = clone(profile);
  const normalized = validateGestureSpec(cleanId, actionSpec, { markCustom: true });
  next.gesture_bindings[cleanId] = normalized;
  next.updated_at = (options.now instanceof Date ? options.now : new Date()).toISOString();
  return next;
}

/**
 * Single source of truth for Onboarding AND Settings:
 * returns exact readiness, completion status, revision, and progress across every returnable setup.
 */
export function listReturnableSetups(profile) {
  const check = validateProfile(profile);
  if (!check.valid) throw new Error(`Invalid profile: ${check.errors.join('; ')}`);

  const setups = profileSchema.returnable_setups.map(def => {
    const entry = profile.completed_calibrations?.[def.kind] ?? null;
    const completed = Boolean(entry && entry.completed_at);
    return {
      id: def.id,
      kind: def.kind,
      label: def.label,
      description: def.description,
      linked_tool: def.linked_tool,
      status: completed ? 'complete' : 'needs_calibration',
      completed,
      re_calibratable: true,
      revision: completed ? entry.revision : 0,
      completed_at: completed ? entry.completed_at : null,
      summary: completed ? entry.summary : null,
    };
  });

  const completedCount = setups.filter(s => s.completed).length;
  const totalCount = setups.length;
  return {
    actor_id: profile.actor_id,
    display_name: profile.display_name,
    actor_kind: profile.actor_kind,
    completed_count: completedCount,
    total_count: totalCount,
    progress_ratio: totalCount > 0 ? Number((completedCount / totalCount).toFixed(4)) : 1,
    all_complete: completedCount === totalCount,
    setups,
  };
}

const DAY_INDEX = {
  mon: 0, monday: 0, '0': 0,
  tue: 1, tues: 1, tuesday: 1, '1': 1,
  wed: 2, weds: 2, wednesday: 2, '2': 2,
  thu: 3, thur: 3, thurs: 3, thursday: 3, '3': 3,
  fri: 4, friday: 4, '4': 4,
  sat: 5, saturday: 5, '5': 5,
  sun: 6, sunday: 6, '6': 6,
};

function getLocalParts(date, timeZone) {
  const fmt = new Intl.DateTimeFormat('en-US', {
    timeZone: timeZone || 'UTC',
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
    weekday: 'short',
    hour: '2-digit',
    minute: '2-digit',
    second: '2-digit',
    hour12: false,
  });
  const parts = Object.fromEntries(fmt.formatToParts(date).map(p => [p.type, p.value]));
  const hour = Number(parts.hour) % 24;
  return {
    dateStr: `${parts.year}-${parts.month}-${parts.day}`,
    weekday: DAY_INDEX[parts.weekday.toLowerCase()] ?? 0,
    secondsOfDay: hour * 3600 + Number(parts.minute) * 60 + Number(parts.second),
  };
}

function parseSecondsOfDay(str) {
  const [h, m, s = '0'] = String(str).trim().split(':');
  const hour = Number(h);
  const minute = Number(m);
  const second = Number(s);
  if (hour === 24 && minute === 0 && second === 0) return 86400;
  return hour * 3600 + minute * 60 + second;
}

function contextMatches(rule, context = {}) {
  if (!rule.when) return true;
  if (!isObject(rule.when)) return false;
  for (const [key, expected] of Object.entries(rule.when)) {
    let exists = key in context;
    let actual = context[key];
    if (!exists && key.includes('.')) {
      let cur = context;
      exists = true;
      for (const seg of key.split('.')) {
        if (isObject(cur) && seg in cur) cur = cur[seg];
        else { exists = false; actual = undefined; break; }
      }
      if (exists) actual = cur;
    }
    if (isObject(expected)) {
      for (const [op, target] of Object.entries(expected)) {
        if (op === 'exists') { if (exists !== Boolean(target)) return false; }
        else if (!exists) return false;
        else if (op === 'eq' && actual !== target) return false;
        else if (op === 'ne' && actual === target) return false;
        else if (op === 'in' && (!Array.isArray(target) || !target.includes(actual))) return false;
        else if (op === 'not_in' && Array.isArray(target) && target.includes(actual)) return false;
        else if (op === 'gt' && !(typeof actual === 'number' && actual > target)) return false;
        else if (op === 'gte' && !(typeof actual === 'number' && actual >= target)) return false;
        else if (op === 'lt' && !(typeof actual === 'number' && actual < target)) return false;
        else if (op === 'lte' && !(typeof actual === 'number' && actual <= target)) return false;
        else if (op === 'contains' && !(typeof actual === 'string' ? actual.includes(String(target)) : Array.isArray(actual) && actual.includes(target))) return false;
      }
    } else if (!exists || actual !== expected) {
      return false;
    }
  }
  return true;
}

function dayMatches(weekday, rule) {
  if (Array.isArray(rule.days)) {
    const allowed = new Set(rule.days.map(d => DAY_INDEX[String(d).toLowerCase()]).filter(x => x !== undefined));
    if (!allowed.has(weekday)) return false;
  }
  const rec = cleanText(rule.recurrence).toLowerCase();
  if (!rec || rec === 'always' || rec === 'daily' || rec === 'custom' || rec === 'once' || rec === 'date_range') return true;
  if (rec === 'weekdays') return weekday < 5;
  if (rec === 'weekends') return weekday >= 5;
  if (rec in DAY_INDEX) return weekday === DAY_INDEX[rec];
  return true;
}

export function evaluateAvailability(schedules = [], nowDt = new Date(), context = {}, options = {}) {
  const dt = nowDt instanceof Date ? nowDt : new Date(nowDt || Date.now());
  const defaultState = cleanText(options.defaultState) || 'open';
  const priorities = { ...AVAILABILITY_PRIORITY, ...(options.priorityOrder || {}) };
  const policies = { ...AVAILABILITY_POLICIES, ...(options.statePolicies || {}) };

  const matched = [];
  for (let idx = 0; idx < (schedules || []).length; idx += 1) {
    const rule = schedules[idx];
    if (!isObject(rule) || rule.enabled === false) continue;
    if (!contextMatches(rule, context)) continue;
    if (rule.start_at && dt < new Date(rule.start_at)) continue;
    if (rule.end_at && dt >= new Date(rule.end_at)) continue;

    const tz = cleanText(rule.timezone) || cleanText(context.timezone) || 'UTC';
    const local = getLocalParts(dt, tz);
    let anchorDateStr = local.dateStr;
    let anchorWeekday = local.weekday;

    if (rule.start && rule.end) {
      const startSec = parseSecondsOfDay(rule.start);
      const endSec = parseSecondsOfDay(rule.end);
      if (startSec <= endSec) {
        if (!(local.secondsOfDay >= startSec && local.secondsOfDay < endSec)) continue;
      } else if (local.secondsOfDay >= startSec) {
        // today
      } else if (local.secondsOfDay < endSec) {
        const prev = getLocalParts(new Date(dt.getTime() - 86400_000), tz);
        anchorDateStr = prev.dateStr;
        anchorWeekday = prev.weekday;
      } else {
        continue;
      }
    }

    if (rule.start_date && anchorDateStr < String(rule.start_date).slice(0, 10)) continue;
    if (rule.end_date && anchorDateStr > String(rule.end_date).slice(0, 10)) continue;
    if (!dayMatches(anchorWeekday, rule)) continue;

    const state = cleanText(rule.state) || 'dnd';
    const stateRank = priorities[state] ?? 150;
    const priority = typeof rule.priority === 'number' ? rule.priority : stateRank;
    const overlays = [
      ...(cleanText(rule.auto_overlay) ? [cleanText(rule.auto_overlay)] : []),
      ...(Array.isArray(rule.overlays) ? rule.overlays.map(cleanText).filter(Boolean) : []),
    ];
    matched.push({
      priority,
      stateRank,
      idx,
      summary: {
        id: cleanText(rule.id) || `rule-${idx}`,
        label: cleanText(rule.label) || cleanText(rule.id) || `rule-${idx}`,
        state,
        priority,
        overlays,
        ...(rule.allow_chimes !== undefined ? { allow_chimes: Boolean(rule.allow_chimes) } : {}),
        ...(rule.allow_screen_drops !== undefined ? { allow_screen_drops: Boolean(rule.allow_screen_drops) } : {}),
        ...(cleanText(rule.drop_channel) ? { drop_channel: cleanText(rule.drop_channel) } : {}),
      },
    });
  }

  if (matched.length === 0) {
    const basePol = policies[defaultState] || AVAILABILITY_POLICIES.open;
    return {
      state: defaultState,
      priority: priorities[defaultState] ?? 100,
      active_rules: [],
      active_overlays: [],
      allow_chimes: Boolean(basePol.allow_chimes ?? true),
      allow_screen_drops: Boolean(basePol.allow_screen_drops ?? true),
      default_drop_channel: basePol.default_drop_channel || 'screen_layer',
      evaluated_at: dt.toISOString(),
    };
  }

  matched.sort((a, b) => (b.priority - a.priority) || (b.stateRank - a.stateRank) || (a.idx - b.idx));
  const activeRules = matched.map(m => m.summary);
  const winner = activeRules[0];
  const pol = policies[winner.state] || { allow_chimes: false, allow_screen_drops: false, default_drop_channel: 'inbox' };
  const activeOverlays = [];
  for (let i = activeRules.length - 1; i >= 0; i -= 1) {
    for (const ov of activeRules[i].overlays) {
      const pos = activeOverlays.indexOf(ov);
      if (pos >= 0) activeOverlays.splice(pos, 1);
      activeOverlays.push(ov);
    }
  }
  return {
    state: winner.state,
    priority: winner.priority,
    active_rules: activeRules,
    active_overlays: activeOverlays,
    allow_chimes: winner.allow_chimes !== undefined ? winner.allow_chimes : Boolean(pol.allow_chimes),
    allow_screen_drops: winner.allow_screen_drops !== undefined ? winner.allow_screen_drops : Boolean(pol.allow_screen_drops),
    default_drop_channel: winner.drop_channel || pol.default_drop_channel || 'inbox',
    evaluated_at: dt.toISOString(),
  };
}

export function resolveProfile(profileIdOrObj, overlays = [], context = {}, options = {}) {
  const store = isObject(options.store) ? options.store : {};
  const lookup = id => {
    if (store[id]) return clone(store[id]);
    if (starterPacks.bases?.[id]) return clone(starterPacks.bases[id]);
    if (starterPacks.overlays?.[id]) return clone(starterPacks.overlays[id]);
    throw new Error(`profile or overlay not found: "${id}"`);
  };

  const visited = new Set();
  const stack = [];
  const layers = [];
  const visit = ref => {
    if (isObject(ref)) {
      assertNoForbiddenKeys(ref, 'inline_profile');
      const lid = cleanText(ref.profile_id || ref.actor_id || ref.identity?.actor_id) || '<inline>';
      if (stack.includes(lid)) throw new Error(`profile inheritance cycle detected: ${[...stack, lid].join(' -> ')}`);
      stack.push(lid);
      const exts = ref.inheritance?.extends ?? ref.extends ?? [];
      for (const p of Array.isArray(exts) ? exts : [exts].filter(Boolean)) visit(p);
      stack.pop();
      layers.push([lid, clone(ref)]);
      return;
    }
    const lid = cleanText(ref);
    if (stack.includes(lid)) throw new Error(`profile inheritance cycle detected: ${[...stack, lid].join(' -> ')}`);
    if (visited.has(lid)) return;
    const obj = lookup(lid);
    assertNoForbiddenKeys(obj, `profile(${lid})`);
    stack.push(lid);
    const exts = obj.inheritance?.extends ?? obj.extends ?? [];
    for (const p of Array.isArray(exts) ? exts : [exts].filter(Boolean)) visit(p);
    stack.pop();
    visited.add(lid);
    layers.push([lid, obj]);
  };

  const defaultBase = starterPacks.default_base_id || 'base:default';
  if (options.includeDefaultBase !== false && starterPacks.bases?.[defaultBase]) visit(defaultBase);
  visit(profileIdOrObj);

  let effective = {};
  const sourceChain = [];
  for (const [lid, layer] of layers) {
    effective = deepMerge(effective, layer);
    sourceChain.push(lid);
  }

  const appliedOverlays = [];
  const allOverlays = [...(effective.inheritance?.overlay_order || []), ...(overlays || [])];
  for (let i = 0; i < allOverlays.length; i += 1) {
    const ov = allOverlays[i];
    if (isObject(ov)) {
      assertNoForbiddenKeys(ov, `overlay[${i}]`);
      effective = deepMerge(effective, ov);
      appliedOverlays.push(cleanText(ov.overlay_id || ov.id) || `<inline-overlay-${i}>`);
    } else if (cleanText(ov)) {
      const ovId = cleanText(ov);
      const ovObj = lookup(ovId);
      assertNoForbiddenKeys(ovObj, `overlay(${ovId})`);
      effective = deepMerge(effective, ovObj);
      appliedOverlays.push(ovId);
    }
  }

  const ctx = { ...context };
  if (!ctx.timezone && effective.identity?.timezone) ctx.timezone = effective.identity.timezone;
  const availability = evaluateAvailability(
    effective.schedules || [],
    options.nowDt || new Date(),
    ctx,
    { defaultState: effective.naming_and_presence?.default_availability_state || 'open' },
  );

  const scheduleOverlays = [];
  for (const ovId of availability.active_overlays) {
    if (appliedOverlays.includes(ovId)) continue;
    try {
      const ovObj = lookup(ovId);
      assertNoForbiddenKeys(ovObj, `schedule_overlay(${ovId})`);
      effective = deepMerge(effective, ovObj);
      appliedOverlays.push(ovId);
      scheduleOverlays.push(ovId);
    } catch {
      // Ignore unknown optional schedule overlays gracefully
    }
  }

  effective._resolved = {
    source_chain: sourceChain,
    applied_overlays: appliedOverlays,
    schedule_overlays: scheduleOverlays,
    availability,
    resolved_at: availability.evaluated_at,
  };
  return effective;
}

function canonicalJson(val) {
  if (Array.isArray(val)) return `[${val.map(canonicalJson).join(',')}]`;
  if (isObject(val)) {
    return `{${Object.keys(val).sort().map(k => `${JSON.stringify(k)}:${canonicalJson(val[k])}`).join(',')}}`;
  }
  return JSON.stringify(val);
}

export function exportPortable(profile, options = {}) {
  assertNoForbiddenKeys(profile, 'exportPortable');
  const keys = Array.isArray(options.facets)
    ? options.facets
    : FACET_NAMES.filter(k => k in profile);
  const exported = {};
  for (const k of keys) {
    if (k in profile) exported[k] = clone(profile[k]);
  }
  const body = {
    format: 'actor-profile-portable',
    version: '2.0.0',
    exported_at: (options.exportedAt instanceof Date ? options.exportedAt : new Date()).toISOString(),
    source_actor_id: cleanText(profile.identity?.actor_id || profile.actor_id),
    facet_keys: Object.keys(exported).sort(),
    facets: exported,
  };
  const digest = `sha256:${createHash('sha256').update(canonicalJson(body)).digest('hex')}`;
  return { ...body, digest };
}

export function importPortable(bundle, options = {}) {
  if (!isObject(bundle)) throw new Error('portable bundle must be an object');
  assertNoForbiddenKeys(bundle, 'importPortable');
  if (bundle.format !== 'actor-profile-portable') {
    throw new Error(`unsupported portable format: "${bundle.format}"`);
  }
  if (!isObject(bundle.facets)) throw new Error('portable bundle missing facets object');
  if (options.verifyDigest !== false) {
    const checkBody = { ...bundle };
    delete checkBody.digest;
    const expected = `sha256:${createHash('sha256').update(canonicalJson(checkBody)).digest('hex')}`;
    if (bundle.digest !== expected) {
      throw new Error(`portable bundle digest mismatch: expected ${expected}, got ${bundle.digest}`);
    }
  }
  const base = isObject(options.targetProfile)
    ? clone(options.targetProfile)
    : clone(starterPacks.bases?.[starterPacks.default_base_id || 'base:default'] || {});
  return options.mode === 'replace'
    ? { ...base, ...clone(bundle.facets) }
    : deepMerge(base, bundle.facets);
}

export function runCommand(input = {}) {
  if (!isObject(input)) throw new Error('input must be a JSON object');
  const verb = cleanText(input.verb);
  if (verb === 'create') {
    return { profile: createProfile(input) };
  }
  if (verb === 'update-calibration') {
    return { profile: updateCalibration(input.profile, input.kind, input.data) };
  }
  if (verb === 'set-gesture') {
    return { profile: setCustomGesture(input.profile, input.gesture_id, input.action_spec) };
  }
  if (verb === 'list-setups') {
    return listReturnableSetups(input.profile);
  }
  if (verb === 'validate') {
    return validateProfile(input.profile);
  }
  if (verb === 'tts-config') {
    return { engine: getTtsEngineConfig(input.engine_id) };
  }
  if (verb === 'resolve') {
    return {
      profile: resolveProfile(input.profile_id ?? input.profile, input.overlays || [], input.context || {}, {
        store: input.store,
        nowDt: input.now_dt,
      }),
    };
  }
  if (verb === 'evaluate-schedules') {
    return evaluateAvailability(input.schedules || [], input.now_dt, input.context || {});
  }
  if (verb === 'export-portable') {
    return { bundle: exportPortable(input.profile, { facets: input.facets }) };
  }
  if (verb === 'import-portable') {
    return {
      profile: importPortable(input.bundle, {
        targetProfile: input.target_profile,
        mode: input.mode,
        verifyDigest: input.verify_digest,
      }),
    };
  }
  throw new Error(
    `unknown verb "${verb || '(empty)'}": use create, update-calibration, set-gesture, list-setups, validate, tts-config, resolve, evaluate-schedules, export-portable, or import-portable`,
  );
}

if (import.meta.url === (process.argv[1] ? pathToFileURL(realpathSync(process.argv[1])).href : '')) {
  try {
    const raw = (await readStdin(process.stdin)) || '{}';
    const parsed = JSON.parse(raw);
    const verb = process.argv[2] || parsed.verb;
    const result = runCommand({ ...parsed, verb });
    console.log(JSON.stringify({ result }));
  } catch (err) {
    console.log(JSON.stringify({ error: String(err?.message ?? err) }));
    process.exitCode = 1;
  }
}
