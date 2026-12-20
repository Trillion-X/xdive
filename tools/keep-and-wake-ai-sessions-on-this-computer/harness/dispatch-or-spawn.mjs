// tools/keep-and-wake-ai-sessions-on-this-computer/harness/dispatch-or-spawn.mjs
//
// Canonical Physics for effortless flow-state multi-agent routing and auto-spawning:
//   - Modality-agnostic: voice, silent speech, gesture, eye gaze, button, typed, or ANY future
//     modality declared in DATA (dispatch-or-spawn.json or caller-supplied `modalities`) is handled
//     through the exact same code path with zero modality-specific branches.
//   - Zero keywords required: never forces the person to memorize magic wake words or name agents.
//     If an eligible matching session is ready/idle, wake it; if all eligible sessions are busy (or
//     the trigger requests parallel work / carries multiple intents), auto-spawn a fresh parallel
//     worker slot without interrupting the active one.
//   - Optional explicit naming: when the person DOES name an actor (via text or target_actors),
//     reuses harness/line-routing.mjs (`aiNamesToWake`, `isAnswerRow`, `mayRelay`, `causeOfLine`).
//   - Computer-use & window surface filtering (`filterActorSurfaces`): lets the person choose which
//     actors' computer-use activity, cursors, or windows they want to watch.
import { readFileSync } from 'node:fs';
import { lineRoutingData, isAnswerRow, aiNamesToWake, mayRelay, causeOfLine } from './line-routing.mjs';

export const dispatchData = JSON.parse(readFileSync(new URL('./dispatch-or-spawn.json', import.meta.url), 'utf8'));

function nextSpawnActor(existingSessions, reservedNames, prefix) {
  const taken = new Set([
    ...existingSessions.map(s => String(s?.actor ?? '').toLowerCase()),
    ...[...reservedNames].map(n => n.toLowerCase()),
  ]);
  for (let i = 1; ; i += 1) {
    const candidate = `${prefix}-${i}`;
    if (!taken.has(candidate.toLowerCase())) {
      reservedNames.add(candidate);
      return candidate;
    }
  }
}

function parseMaxParallel(raw) {
  if (raw === null || raw === undefined) return null;
  if (typeof raw === 'string') {
    const trimmed = raw.trim().toLowerCase();
    if (!trimmed || trimmed === 'null' || trimmed === 'none' || trimmed === 'unbounded' || trimmed === 'infinite' || trimmed === '0') {
      return null;
    }
    const parsed = Number(trimmed);
    return Number.isInteger(parsed) && parsed > 0 ? parsed : null;
  }
  if (typeof raw === 'number') {
    return Number.isFinite(raw) && raw > 0 ? Math.floor(raw) : null;
  }
  return null;
}

function resolveMaxParallelSpawns(options) {
  const optCfg = options?.config;
  if (optCfg && typeof optCfg === 'object' && Object.hasOwn(optCfg, 'max_parallel_spawns')) {
    return parseMaxParallel(optCfg.max_parallel_spawns);
  }
  if (typeof process !== 'undefined' && process?.env && Object.hasOwn(process.env, 'XDIVE_MAX_PARALLEL_SPAWNS')) {
    const rawEnv = String(process.env.XDIVE_MAX_PARALLEL_SPAWNS ?? '').trim();
    if (rawEnv) return parseMaxParallel(rawEnv);
  }
  return parseMaxParallel(dispatchData.max_parallel_spawns);
}

function resolveModality(modalityName, config) {
  const key = String(modalityName ?? '').trim();
  if (!key) return null;
  const table = config.modalities ?? dispatchData.modalities;
  return Object.hasOwn(table, key) ? { id: key, ...table[key] } : null;
}

function decideOneIntent(item, sessions, config, reservedSessionIds, reservedSpawnNames) {
  const readyStates = new Set(config.ready_states ?? dispatchData.ready_states);
  const busyStates = new Set(config.busy_states ?? dispatchData.busy_states);
  const autoSpawnWhenBusy = config.auto_spawn_when_busy ?? dispatchData.auto_spawn_when_busy;
  const steerWhenBusyIfSupported = Boolean(config.steer_when_busy_if_supported ?? dispatchData.steer_when_busy_if_supported);
  const prefix = config.default_spawn_slot_prefix ?? dispatchData.default_spawn_slot_prefix;

  const explicitNames = Array.isArray(item.target_actors) && item.target_actors.length
    ? item.target_actors.map(n => String(n).trim()).filter(Boolean)
    : aiNamesToWake({ by: item.by ?? lineRoutingData.person_by, text: item.text ?? '' }, sessions.map(s => s.actor).filter(Boolean));

  // 1. Optional explicit actor names (never required)
  if (explicitNames.length > 0) {
    return explicitNames.map(actorName => {
      const lower = actorName.toLowerCase();
      const matching = sessions.filter(s => String(s?.actor ?? '').toLowerCase() === lower);
      const ready = matching.find(s => readyStates.has(s.state) && !reservedSessionIds.has(s.session_id));
      if (ready && !item.force_spawn) {
        reservedSessionIds.add(ready.session_id);
        return {
          decision: 'wake',
          session_id: ready.session_id,
          actor: ready.actor,
          reason: 'named-session-ready',
          modality: item.modality,
          made_by: item.made_by,
          cause: item.cause,
          intent: item.intent,
        };
      }
      const steerable = !item.force_spawn
        ? matching.find(s => busyStates.has(s.state) && s.supports_steer === true)
        : null;
      if (steerable && (steerWhenBusyIfSupported || item.prefer_steer || !autoSpawnWhenBusy)) {
        return {
          decision: 'steer',
          session_id: steerable.session_id,
          actor: steerable.actor,
          reason: 'named-actor-busy-steer',
          modality: item.modality,
          made_by: item.made_by,
          cause: item.cause,
          intent: item.intent,
        };
      }
      if (autoSpawnWhenBusy || item.force_spawn || matching.length === 0) {
        return {
          decision: 'spawn',
          session_id: null,
          actor: matching.length === 0 ? actorName : nextSpawnActor(sessions, reservedSpawnNames, actorName),
          reason: matching.length === 0 ? 'named-actor-not-open-auto-spawn' : 'named-actor-busy-auto-spawn',
          modality: item.modality,
          made_by: item.made_by,
          cause: item.cause,
          intent: item.intent,
        };
      }
      return {
        decision: 'queue',
        session_id: matching[0].session_id,
        actor: matching[0].actor,
        reason: 'named-actor-busy-queued',
        modality: item.modality,
        made_by: item.made_by,
        cause: item.cause,
        intent: item.intent,
      };
    });
  }

  // 2. Zero-keyword effortless flow: match by optional space/work_key first, else any ready open session
  const matchesScope = s =>
    (!item.space || !s.space || s.space === item.space) &&
    (!item.work_key || !s.work_key || s.work_key === item.work_key);

  const scoped = sessions.filter(matchesScope);
  const ready = scoped.find(s => readyStates.has(s.state) && !reservedSessionIds.has(s.session_id));

  if (ready && !item.force_spawn) {
    reservedSessionIds.add(ready.session_id);
    return [{
      decision: 'wake',
      session_id: ready.session_id,
      actor: ready.actor,
      reason: 'idle-session-ready',
      modality: item.modality,
      made_by: item.made_by,
      cause: item.cause,
      intent: item.intent,
    }];
  }

  const steerableScoped = !item.force_spawn
    ? scoped.find(s => busyStates.has(s.state) && s.supports_steer === true)
    : null;
  if (steerableScoped && (steerWhenBusyIfSupported || item.prefer_steer || !autoSpawnWhenBusy)) {
    return [{
      decision: 'steer',
      session_id: steerableScoped.session_id,
      actor: steerableScoped.actor,
      reason: 'busy-session-steer',
      modality: item.modality,
      made_by: item.made_by,
      cause: item.cause,
      intent: item.intent,
    }];
  }

  // All matching sessions are busy, none are open, or trigger explicitly asks for parallel spawn -> auto-spawn!
  if (item.can_auto_spawn && (autoSpawnWhenBusy || item.force_spawn || scoped.length === 0)) {
    const anyBusy = scoped.some(s => busyStates.has(s.state) || reservedSessionIds.has(s.session_id));
    const actor = nextSpawnActor(sessions, reservedSpawnNames, prefix);
    return [{
      decision: 'spawn',
      session_id: null,
      actor,
      reason: item.force_spawn
        ? 'parallel-trigger-auto-spawn'
        : anyBusy
          ? 'all-matching-busy-auto-spawn'
          : 'no-open-session-auto-spawn',
      modality: item.modality,
      made_by: item.made_by,
      cause: item.cause,
      intent: item.intent,
    }];
  }

  return [{
    decision: 'refuse',
    session_id: null,
    actor: null,
    reason: 'no-ready-session-and-auto-spawn-disabled',
    modality: item.modality,
    made_by: item.made_by,
    cause: item.cause,
    intent: item.intent,
  }];
}

/**
 * Decides whether a trigger wakes an existing idle session or auto-spawns one or more fresh parallel
 * agent sessions. Works identically for voice, silent speech, gesture, eye gaze, button, typed, or
 * any custom DATA modality row.
 */
export function decideDispatch(trigger, sessions = [], options = {}) {
  const config = {
    ...dispatchData,
    ...(options.config ?? {}),
    modalities: { ...dispatchData.modalities, ...(options.modalities ?? {}) },
  };
  const openSessions = Array.isArray(sessions) ? sessions : [];

  // Never let an AI answer row self-wake a loop (V30 line-routing invariant)
  if (isAnswerRow(trigger)) {
    return { ok: false, refused: 'answer-row-never-wakes', actions: [] };
  }

  const cause = causeOfLine(trigger);
  const relayCheck = mayRelay(cause.hop, options.maxHops);
  if (!relayCheck.allowed) {
    return { ok: false, refused: relayCheck.why, stopped_at: relayCheck.stopped_at, actions: [] };
  }

  const modality = resolveModality(trigger?.modality, config);
  if (!modality) {
    return { ok: false, refused: `undeclared-modality:${String(trigger?.modality ?? '')}`, actions: [] };
  }

  const madeBy = String(trigger?.made_by ?? trigger?.by ?? lineRoutingData.person_by);
  const rawIntents = Array.isArray(trigger?.intents) && trigger.intents.length
    ? trigger.intents
    : [{
        text: trigger?.text ?? '',
        space: trigger?.space ?? null,
        work_key: trigger?.work_key ?? null,
        target_actors: trigger?.target_actors ?? null,
        force_spawn: Boolean(trigger?.force_spawn),
        payload: trigger?.payload ?? null,
      }];

  const maxParallel = resolveMaxParallelSpawns(options);
  if (maxParallel !== null && rawIntents.length > maxParallel) {
    return { ok: false, refused: `too-many-parallel-intents:${rawIntents.length}>${maxParallel}`, actions: [] };
  }

  const reservedSessionIds = new Set();
  const reservedSpawnNames = new Set();
  const actions = [];

  for (const intent of rawIntents) {
    const normalized = typeof intent === 'string'
      ? {
          text: intent,
          space: trigger?.space ?? null,
          work_key: trigger?.work_key ?? null,
          target_actors: null,
          force_spawn: Boolean(trigger?.force_spawn),
          prefer_steer: Boolean(trigger?.prefer_steer),
          payload: null,
        }
      : {
          text: intent?.text ?? '',
          space: intent?.space ?? trigger?.space ?? null,
          work_key: intent?.work_key ?? trigger?.work_key ?? null,
          target_actors: intent?.target_actors ?? trigger?.target_actors ?? null,
          force_spawn: Boolean(intent?.force_spawn ?? trigger?.force_spawn),
          prefer_steer: Boolean(intent?.prefer_steer ?? trigger?.prefer_steer),
          payload: intent?.payload ?? trigger?.payload ?? null,
        };
    actions.push(...decideOneIntent(
      {
        ...normalized,
        by: trigger?.by ?? lineRoutingData.person_by,
        modality: modality.id,
        can_auto_spawn: Boolean(modality.can_auto_spawn),
        made_by: madeBy,
        cause,
        intent: normalized,
      },
      openSessions,
      config,
      reservedSessionIds,
      reservedSpawnNames,
    ));
  }

  return { ok: true, refused: null, modality: modality.id, actions };
}

/**
 * Filters visible actor surfaces (cursors, computer-use streams, windows, placed items) so the person
 * can choose exactly which actors' work they want to watch on screen.
 */
export function filterActorSurfaces(surfaces = [], filter = {}) {
  const list = Array.isArray(surfaces) ? surfaces : [];
  const actorIds = Array.isArray(filter.actor_ids) && filter.actor_ids.length
    ? new Set(filter.actor_ids.map(id => String(id).toLowerCase()))
    : null;
  const spaces = Array.isArray(filter.spaces) && filter.spaces.length
    ? new Set(filter.spaces)
    : null;
  const onlyActive = Boolean(filter.only_active);
  const includeUnassigned = filter.include_unassigned !== false;

  return list.filter(surface => {
    const actor = surface?.actor_id ?? surface?.made_by ?? null;
    if (!actor && !includeUnassigned) return false;
    if (actorIds && actor && !actorIds.has(String(actor).toLowerCase())) return false;
    if (actorIds && !actor && !includeUnassigned) return false;
    if (spaces && (!surface?.space || !spaces.has(surface.space))) return false;
    if (onlyActive && surface?.active !== true) return false;
    return true;
  });
}
