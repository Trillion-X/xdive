// tools/keep-and-wake-ai-sessions-on-this-computer/harness/line-routing.mjs
//
// Pure rules (voice plan V30) for four questions the router asks of a row before waking anything:
//   1. Is this row a line the person said? An answer row (by = answer_by) never is, and neither is a row with no `by`.
//   2. Which AI names does a row wake? An answer row wakes none, so an AI mentioned inside an answer is not woken by it.
//   3. May an AI-to-AI chain of causes relay again? A chain stops after max_hops relays.
//   4. Is this person line a spoken correction? If so, start correction_workflow and keep its run_id beside the seeds row.
// Every structural setting uses clean defaults (optional override via `loadLineRoutingData`),
// with zero hardcoded English correction phrase lists (L244).
import { randomUUID } from 'node:crypto';
import { existsSync, readFileSync } from 'node:fs';

export const DEFAULT_LINE_ROUTING_DATA = Object.freeze({
  person_by: 'person',
  answer_by: 'ai',
  max_hops: 3,
  correction_workflow: 'workflow:make-a-correction-hold-everywhere',
  seed_table: 'seeds',
  seed_correction_field: 'correction_run_id',
  correction_cues: [],
});

export function loadLineRoutingData(overridePath = null) {
  if (overridePath && existsSync(overridePath)) {
    try {
      const parsed = JSON.parse(readFileSync(overridePath, 'utf8'));
      if (parsed && typeof parsed === 'object') {
        return { ...DEFAULT_LINE_ROUTING_DATA, ...parsed };
      }
    } catch {
      // Fall through to structural defaults on unreadable override.
    }
  }
  return { ...DEFAULT_LINE_ROUTING_DATA };
}

export const lineRoutingData = loadLineRoutingData();

/** True only for a row the person said: its `by` is the person_by value from the DATA. */
export const isLineFromPerson = row => row?.by === lineRoutingData.person_by;

/** True for a row an AI wrote: its `by` is the answer_by value from the DATA. */
export const isAnswerRow = row => row?.by === lineRoutingData.answer_by;

const wordsIn = text => new Set(String(text ?? '').toLowerCase().match(/[\p{L}\p{N}_-]+/gu) ?? []);

/** The AI names a row wakes: none for an answer row, otherwise each of `aiNames` the row's text says as a word. */
export function aiNamesToWake(row, aiNames = []) {
  if (isAnswerRow(row)) return [];
  const said = wordsIn(row?.text);
  return aiNames.filter(name => said.has(String(name).toLowerCase()));
}

/**
 * Relays one cause chain may still make. `hop` is how many AI-to-AI relays the chain has already made (0 for a line
 * from the person). A relay is allowed only while hop is below max_hops.
 */
export function mayRelay(hop, maxHops = lineRoutingData.max_hops) {
  return Number.isInteger(hop) && hop >= 0 && hop < maxHops
    ? { allowed: true, hop }
    : { allowed: false, hop, stopped_at: maxHops, why: 'the cause chain reached max_hops' };
}

/**
 * Runs a chain of relays from `start` to the cap, where each relay hands the next one on. `relay(hop)` returns the
 * next row's hop (hop + 1). Returns how many relays were made and the refusal that stopped it (null when none).
 */
export function runChainToCap(relay, maxHops = lineRoutingData.max_hops) {
  let hop = 0;
  const made = [];
  for (;;) {
    const verdict = mayRelay(hop, maxHops);
    if (!verdict.allowed) return { relays: made.length, made, refused: verdict };
    made.push(relay(hop));
    hop += 1;
  }
}

/** The cause block a taken line carries: its relay's cause_id and hop (input.cause), or a new chain at hop 0. */
export const causeOfLine = item => item?.input?.cause
  ? { cause_id: item.input.cause.cause_id, hop: item.input.cause.hop }
  : { cause_id: item?.handoff_id, hop: 0 };

/** The by=ai answer row an AI's answer becomes: the same chain, one hop further on. */
export const answerRowOf = (cause, text) => ({ by: lineRoutingData.answer_by, cause_id: cause.cause_id, hop: cause.hop + 1, text: String(text) });

/**
 * True only when `row` is from the person (self-reference guard: an AI answer row NEVER triggers a correction)
 * AND carries explicit `is_correction: true` or a spoken cue from `line-routing.json` (`correction_cues`).
 */
export function isSpokenCorrection(row, data = lineRoutingData) {
  if (!isLineFromPerson(row)) return false;
  if (row?.is_correction === true) return true;
  const lowered = String(row?.text ?? '').trim().toLowerCase();
  if (!lowered) return false;
  const cues = Array.isArray(data?.correction_cues) ? data.correction_cues : [];
  return cues.some(cue => {
    const needle = String(cue ?? '').trim().toLowerCase();
    return needle.length > 0 && lowered.includes(needle);
  });
}

/**
 * Start `correction_workflow` for a person's spoken correction and record `correction_run_id`
 * directly beside the `seeds` row. Refuses non-person rows (self-reference guard) and non-corrections.
 */
export async function recordSeedAndStartCorrection(
  row,
  { startWorkflow, writeSeed, nowIso = () => new Date().toISOString() } = {},
  data = lineRoutingData,
) {
  if (!isLineFromPerson(row)) {
    return {
      started: false,
      reason: isAnswerRow(row) ? 'answer_row_refused_by_self_reference_guard' : 'not_from_person',
      workflow: null,
      correction_run_id: null,
      seed: null,
    };
  }
  if (!isSpokenCorrection(row, data)) {
    return {
      started: false,
      reason: 'not_a_spoken_correction',
      workflow: null,
      correction_run_id: null,
      seed: null,
    };
  }
  const workflow = String(data?.correction_workflow || 'workflow:make-a-correction-hold-everywhere');
  const seedId = row.seed_id || `seed:${randomUUID()}`;
  const causeId = row.cause_id || row.handoff_id || `cause:${randomUUID()}`;
  const hop = Number.isInteger(row.hop) ? row.hop : 0;
  const speaker = String(row.speaker || row.person || 'person');
  const exactWords = String(row.text ?? '');
  const startedAt = nowIso();

  let runId = null;
  if (typeof startWorkflow === 'function') {
    const started = await startWorkflow({
      workflow,
      seed_id: seedId,
      cause_id: causeId,
      hop,
      speaker,
      exact_words: exactWords,
      started_at: startedAt,
    });
    runId = typeof started === 'string' ? started : (started?.run_id ?? started?.id ?? null);
  } else {
    runId = `run:${workflow}:${randomUUID()}`;
  }

  const field = String(data?.seed_correction_field || 'correction_run_id');
  const seed = {
    id: seedId,
    table: String(data?.seed_table || 'seeds'),
    by: data.person_by,
    speaker,
    exact_words: exactWords,
    cause_id: causeId,
    hop,
    workflow_id: workflow,
    [field]: runId,
    created_at: startedAt,
  };
  if (typeof writeSeed === 'function') {
    await writeSeed(seed);
  }
  return {
    started: true,
    reason: 'started',
    workflow,
    correction_run_id: runId,
    seed,
    cause: { cause_id: causeId, hop },
  };
}
