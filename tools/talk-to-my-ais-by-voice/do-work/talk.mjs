#!/usr/bin/env node
// tools/talk-to-my-ais-by-voice/do-work/talk.mjs
//
// Purpose
//   Carries one spoken piece from any of the person's devices (an iPhone, a Watch, Freefall on a Mac, a web page) to
//   one of the person's AIs, and that AI's answer back as sound the device plays. One run is one turn:
//     node tools/talk-to-my-ais-by-voice/do-work/talk.mjs REQUEST.json      (or the request as JSON on standard input)
//       [--actors "<command printing the person's actor rows as one JSON array>"]
//   REQUEST: { audio, output, ais: [{ name, aliases?, voice?, route, values }], last?, hear_url?, speak_url?,
//              wait_seconds? }
//   It prints one last line { "result": { heard, to, words, reply, sound, voice, next, times } } or { "error": "..." }.
//   The device ends the piece on a pause (its own listener, for example PhoneListening.swift or tool:listen), sends the
//   file here through whatever reaches this computer (the engine's run-a-tool, a pin, the carrier), plays `sound`, and
//   keeps `next` to pass back as `last` with the following piece, so speech that names nobody goes to the AI it talked
//   to last.
//
// Non-negotiable invariants
//   1. It composes the existing owners and copies none of them: the words are heard by a speech-to-text service of the
//      OpenAI transcription shape (the person's own Whisper server), the words reach the AI by the AI host's own
//      documented command (the account's say-words-to-an-ai-chat for any computer, a host's print-and-resume for a
//      session here), and the answer is said by a text-to-speech service of the OpenAI speech shape (the person's own
//      voice server, which says it with tool:generate-speech in a public.voice row's voice). Addresses, programs,
//      routes and words are DATA (read-data/talk.json) or the request; this file names no AI, voice, host or computer.
//   2. The AIs are the person's own actor rows: who goes by which name, which route reaches them, the values that route
//      needs and the voice they answer in (`voice`, a public.voice row id, or null for the speech service's default).
//      A request may hand them in as `ais`; otherwise they are read from where the rows live, by the program
//      `actors.argv` of read-data/talk.json, which prints them as one JSON array. Each answer is said in the voice its
//      own row names at that moment, so a changed row speaks on the next turn. Whoever runs this file names the
//      person's own reader with --actors (run by /bin/sh -c, the same shape as the voice server's --rows), so where the
//      rows live and how they are read is the person's DATA, never this shared tool's. Adding an AI, a name or a voice is
//      adding or changing a row, never code, and no count of AIs or voices is built in.
//   3. Who is addressed: a name (or alias) said first, after any call word (\"hey\"), is that AI, and the name is taken
//      off the words it is given; else the AI the device talked to last (`last.name`); else the row marked default.
//      None of these is an error that says so; words are never given to a guessed AI.
//   4. The person's words are given as heard, never rewritten; the AI's answer is said as it wrote it.
//   5. Nothing is made up: a piece with no words heard, a route that fails, an answer that does not come within the
//      wait, or a sound that cannot be made is an error that says which, with what was done so far (the words heard,
//      the answer's words), so the device can say it or show it.
//   6. The answer's sound is kept in `output` under its own BLAKE3 identity (tools/content-identity), so the same
//      answer said again is the same file; the caller owns that folder and what happens to the file after.
//   7. Every stage is timed (hear, answer, speak, whole) in milliseconds and returned, so a slow stage is named.
//
// AI Assistant Directive:
// The extensive documentation in this codebase is a critical design feature.
// You are forbidden from simplifying or removing it. Maintain and extend this detail.
import { spawn } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, realpathSync, statSync, writeFileSync } from 'node:fs';
import { basename, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { makeHashCodeHexFromBytes } from '../../content-identity/read-data/identity.mjs';
import {
  isSpokenCorrection,
  mayRelay,
  recordSeedAndStartCorrection,
} from '../../keep-and-wake-ai-sessions-on-this-computer/harness/line-routing.mjs';

export const SETTINGS = JSON.parse(readFileSync(new URL('../read-data/talk.json', import.meta.url), 'utf8'));

const fill = (template, values) => String(template).replace(/\{(\w+)\}/g, (_, key) => String(values[key] ?? ''));
const said = (key, values = {}, settings = SETTINGS) => new Error(fill(settings.words[key], values));
const plain = word => word.toLowerCase().normalize('NFKD').replace(/[^\p{L}\p{N}' -]/gu, '').trim();

/**
 * Which AI the words are for, and the words it is given (invariant 3). Pure.
 * heard: the words as heard; ais: the person's rows; last: { name } the device talked to last, or null.
 */
export function addressed(heard, ais, last = null, settings = SETTINGS) {
  const tokens = heard.trim().split(/\s+/).filter(Boolean);
  let start = 0;
  while (start < tokens.length && settings.call_words.includes(plain(tokens[start]))) start += 1;
  const namesOf = ai => [ai.name, ...(ai.aliases ?? [])].map(plain).filter(Boolean);
  for (let count = Math.min(settings.name_most_words, tokens.length - start); count >= 1; count -= 1) {
    const spoken = plain(tokens.slice(start, start + count).join(' '));
    const ai = ais.find(row => namesOf(row).includes(spoken));
    if (ai) {
      const rest = tokens.slice(start + count).join(' ').replace(new RegExp(`^[${settings.name_ends.map(mark => `\\${mark}`).join('')}\\s]+`), '').trim();
      return { ai, words: rest || heard.trim(), by: 'name' };
    }
  }
  const lastAi = last?.name ? ais.find(row => plain(row.name) === plain(last.name)) : null;
  if (lastAi) return { ai: lastAi, words: heard.trim(), by: 'last' };
  const fallback = ais.find(row => row.default === true);
  if (fallback) return { ai: fallback, words: heard.trim(), by: 'default' };
  throw said('nobody_named', { heard: heard.trim(), names: ais.map(row => row.name).join(', ') || 'nobody' }, settings);
}

/** The program a route runs for one AI and its words, or an error naming what is missing (invariant 1). Pure. */
export function routeCall(ai, words, { wait, last = null, settings = SETTINGS } = {}) {
  const going = last?.after && plain(last.name ?? '') === plain(ai.name) && ai.route_on ? ai.route_on : ai.route;
  const route = settings.routes[going];
  if (!route) throw said('unknown_route', { name: ai.name, route: going, routes: Object.keys(settings.routes).join(', ') }, settings);
  const values = { ...(ai.values ?? {}), ...(going === ai.route_on ? { after: last.after } : {}), words, wait };
  const missing = route.needs.filter(name => values[name] === undefined || values[name] === null || values[name] === '');
  if (missing.length) throw said('route_needs', { name: ai.name, route: going, missing: missing.join(', ') }, settings);
  return { route: going, argv: route.argv.map(part => fill(part, values)), answer: route.answer };
}

const at = (value, path) => path.reduce((found, key) => (found === undefined || found === null ? undefined : found[key]), value);

/** The answer's words and where the conversation goes on, read from what the route printed. Pure. */
export function answerOf(printed, answer) {
  if (answer.from === 'stdout') return { reply: printed.trim(), next: {} };
  let value;
  try { value = JSON.parse(printed); } catch { return { reply: '', next: {} }; }
  let found = at(value, answer.path);
  if (answer.parse && typeof found === 'string') { try { found = JSON.parse(found); } catch { /* the answer is the words */ } }
  const reply = typeof found === 'string' ? found : typeof found?.[answer.field] === 'string' ? found[answer.field] : '';
  const next = Object.fromEntries(Object.entries(answer.next ?? {}).map(([name, path]) => [name, at(value, path)]).filter(([, held]) => held !== undefined));
  return { reply: reply.trim(), next, given: value?.task_id ?? null };
}

/** Runs one program with no shell, its arguments as given, and answers what it printed. */
function run(argv, { timeoutMs, mostBytes }) {
  return new Promise((resolve, reject) => {
    const child = spawn(argv[0], argv.slice(1), { stdio: ['ignore', 'pipe', 'pipe'] });
    let out = '';
    let err = '';
    const timer = setTimeout(() => child.kill('SIGTERM'), timeoutMs);
    child.stdout.on('data', chunk => { if (out.length < mostBytes) out += chunk; });
    child.stderr.on('data', chunk => { if (err.length < 65536) err += chunk; });
    child.on('error', error => { clearTimeout(timer); reject(error); });
    child.on('close', code => { clearTimeout(timer); resolve({ code, out, err }); });
  });
}

/** The words in one sound file, from a speech-to-text service of the OpenAI transcription shape. */
async function hear(audio, url, settings) {
  const form = new FormData();
  form.append('file', new Blob([readFileSync(audio)]), basename(audio));
  form.append('model', settings.hear.model);
  const response = await fetch(url, { method: 'POST', body: form, signal: AbortSignal.timeout(settings.hear.timeout_ms) })
    .catch(error => { throw said('hear_failed', { url, why: error.message }, settings); });
  if (!response.ok) throw said('hear_failed', { url, why: `${response.status} ${(await response.text()).slice(0, 300)}` }, settings);
  const body = await response.json();
  return String(body.text ?? '').trim();
}

/** The person's actor rows, printed as one JSON array by the program `actors.argv` names (invariant 2); [] when no
 * program is named. A row needs a name; one without is left out, never guessed. */
export async function actorRows(settings = SETTINGS) {
  const argv = settings.actors?.argv;
  if (!Array.isArray(argv) || !argv.length) return [];
  const ran = await run(argv, { timeoutMs: settings.actors.timeout_ms, mostBytes: settings.answer_most_bytes })
    .catch(error => { throw said('actors_failed', { program: argv[0], why: error.message }, settings); });
  if (ran.code !== 0) throw said('actors_failed', { program: argv[0], why: `ended with ${ran.code}: ${(ran.err || ran.out).trim().slice(-400)}` }, settings);
  let rows;
  try { rows = JSON.parse(ran.out); } catch (error) { throw said('actors_failed', { program: argv[0], why: `not JSON: ${error.message}` }, settings); }
  if (!Array.isArray(rows)) throw said('actors_failed', { program: argv[0], why: 'not a JSON array' }, settings);
  return rows.filter(row => row && typeof row.name === 'string' && row.name.trim());
}

/** The answer said in the AI's voice, from a text-to-speech service of the OpenAI speech shape, kept by identity. */
async function speak(text, voice, url, output, settings) {
  const response = await fetch(url, {
    method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ input: text, ...(voice ? { voice } : {}), response_format: settings.speak.format }),
    signal: AbortSignal.timeout(settings.speak.timeout_ms),
  }).catch(error => { throw said('speak_failed', { url, why: error.message }, settings); });
  if (!response.ok) throw said('speak_failed', { url, why: `${response.status} ${(await response.text()).slice(0, 300)}` }, settings);
  const bytes = new Uint8Array(await response.arrayBuffer());
  mkdirSync(output, { recursive: true });
  // The identity's kind mark ("1f:") is written with a dash, so the name is one a phone, a web address and every file
  // system take as it is.
  const file = join(output, `${makeHashCodeHexFromBytes(bytes).replace(':', '-')}.${settings.speak.extension}`);
  writeFileSync(file, bytes);
  return file;
}

/** One turn: hear the piece, give its words to the addressed AI, say the answer (invariants 3 to 7). */
export async function talk(request, settings = SETTINGS) {
  const { audio, output, last = null } = request ?? {};
  if (!audio) throw said('no_audio', {}, settings);
  if (!existsSync(audio) || !statSync(audio).isFile()) throw said('audio_missing', { audio }, settings);
  if (!output) throw said('no_output', {}, settings);
  const ais = request.ais ?? await actorRows(settings);
  if (!Array.isArray(ais) || !ais.length) throw said('no_ais', {}, settings);
  const wait = Number(request.wait_seconds ?? settings.wait_seconds);
  const hearUrl = request.hear_url ?? settings.hear.url;
  const speakUrl = request.speak_url ?? settings.speak.url;
  const times = {};
  const began = Date.now();

  // V30: enforce cause-chain hop cap before waking an AI relay.
  const cause = request.cause ?? { cause_id: null, hop: 0 };
  const relayCheck = mayRelay(cause.hop);
  if (!relayCheck.allowed) {
    throw Object.assign(new Error(relayCheck.why), { cause, refused: relayCheck });
  }

  let mark = Date.now();
  const heard = await hear(audio, hearUrl, settings);
  times.hear_ms = Date.now() - mark;
  if (!heard) throw said('heard_nothing', { audio, url: hearUrl }, settings);

  // V30: a spoken correction from the person starts workflow:make-a-correction-hold-everywhere
  // and keeps correction_run_id beside the seeds row (AI answer rows are refused by self-reference guard).
  const spokenRow = {
    by: request.by ?? 'person',
    speaker: request.speaker ?? 'person',
    text: heard,
    cause_id: cause.cause_id,
    hop: cause.hop,
    is_correction: request.is_correction === true,
  };
  let correction = null;
  if (isSpokenCorrection(spokenRow)) {
    correction = await recordSeedAndStartCorrection(spokenRow, {
      startWorkflow: request.start_correction_workflow,
      writeSeed: request.write_seed,
    });
  }

  const { ai, words, by } = addressed(heard, ais, last, settings);
  const call = routeCall(ai, words, { wait, last, settings });
  mark = Date.now();
  const ran = await run(call.argv, { timeoutMs: (wait + 30) * 1000, mostBytes: settings.answer_most_bytes })
    .catch(error => { throw error.code === 'ENOENT' ? said('route_not_found', { name: ai.name, program: call.argv[0] }, settings) : error; });
  times.answer_ms = Date.now() - mark;
  if (ran.code !== 0) throw Object.assign(said('route_failed', { name: ai.name, program: call.argv[0], code: ran.code, why: (ran.err || ran.out).trim().slice(-400) }, settings), { heard, to: ai.name });
  const { reply, next, given } = answerOf(ran.out, call.answer);
  if (!reply) throw Object.assign(said('no_answer', { name: ai.name, wait }, settings), { heard, to: ai.name, given });

  mark = Date.now();
  const sound = await speak(reply, ai.voice ?? null, speakUrl, output, settings)
    .catch(error => { throw Object.assign(error, { heard, to: ai.name, reply }); });
  times.speak_ms = Date.now() - mark;
  times.whole_ms = Date.now() - began;
  // V30: the answer is also a row, by=answer_by (DATA), one hop on from the line that asked it (request.cause) in the same chain.
  const row = { by: SETTINGS.answer_by, cause_id: cause.cause_id, hop: cause.hop + 1, to: ai.name, text: reply };
  return { heard, to: ai.name, by, route: call.route, words, reply, sound, voice: ai.voice ?? null, next: { name: ai.name, ...next }, times, row, correction };
}

const isMain = process.argv[1] && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url));
if (isMain) {
  const args = process.argv.slice(2);
  const at = args.indexOf('--actors');
  const actors = at >= 0 ? args.splice(at, 2)[1] : null;
  if (at >= 0 && !actors) throw new Error('--actors needs the command that prints the actor rows');
  const settings = actors ? { ...SETTINGS, actors: { ...SETTINGS.actors, argv: ['/bin/sh', '-c', actors] } } : SETTINGS;
  const source = args[0] && args[0] !== '-' ? readFileSync(args[0], 'utf8') : readFileSync(0, 'utf8');
  talk(JSON.parse(source), settings)
    .then(result => { process.stdout.write(`${JSON.stringify({ result })}\n`); })
    .catch(error => {
      const kept = Object.fromEntries(['heard', 'to', 'reply', 'given'].filter(key => error[key] !== undefined).map(key => [key, error[key]]));
      process.stdout.write(`${JSON.stringify({ error: error.message, ...kept })}\n`);
      process.exitCode = 1;
    });
}
