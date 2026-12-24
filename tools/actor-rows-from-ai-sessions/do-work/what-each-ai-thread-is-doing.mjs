// Says what each AI thread on this computer is doing now, read from the chat programs' own stores: its name, its state
// and its last words. A store is a row in read-data/chat-stores.json (or the caller's own rows): the file and the one
// question that gives the threads. Nothing here names a program, an AI or a person, and nothing is ever written: a store
// is opened read only, asked once and closed. The asking runs in a thread of its own, so a slow disk holds up nobody.

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { isMainThread, parentPort, Worker } from 'node:worker_threads';

export const CHAT_STORES = JSON.parse(fs.readFileSync(new URL('../read-data/chat-stores.json', import.meta.url), 'utf8')).stores;

const textOrNull = (v) => (typeof v === 'string' && v.trim() ? v.trim() : null);
const oneLine = (v, max) => { const s = textOrNull(v)?.replace(/\s+/g, ' ') ?? null; return s && s.length > max ? `${s.slice(0, max - 1).trimEnd()}…` : s; };

// One store: { rows } or { absent: true } or { error }. A store whose program closed cleanly has no side file (-wal), and a
// read-only open cannot make one: it is then read as it stands.
async function askOne(store, since) {
  if (!fs.existsSync(store.file)) return { absent: true };
  const { DatabaseSync } = await import('node:sqlite');
  const url = pathToFileURL(store.file);
  if (!fs.existsSync(`${store.file}-wal`)) url.search = 'immutable=1';
  let db = null;
  try {
    db = new DatabaseSync(url, { readOnly: true, timeout: 250 });
    return { rows: db.prepare(store.question).all({ since }).map((r) => ({ ...r })) };
  } catch (err) {
    return { error: String(err?.message || err).slice(0, 200) };
  } finally {
    db?.close();
  }
}

if (!isMainThread && parentPort) {
  parentPort.on('message', async ({ n, stores, since }) => {
    const answers = [];
    for (const store of stores) answers.push({ id: store.id, ...(await askOne(store, since)) });
    parentPort.postMessage({ n, answers });
  });
}

/**
 * Returns { read(), close() }. read() resolves with { threads, failed }:
 *   threads   [{ key, id, store, program, title, provider, state, since, said }]. key names the thread for ever, since is ms
 *   failed    [{ store, error }]: stores that are there and did not answer. One that is not on this computer is no failure
 * settings: stores (default the rows here), within_hours (default 24), timeout_ms (default 4000), home, now.
 */
export function createThreadReader({ stores = CHAT_STORES, within_hours: hours = 24, timeout_ms: timeoutMs = 4000, home = os.homedir(), now = Date.now } = {}) {
  if (!Array.isArray(stores)) throw new TypeError('stores must be a list');
  if (!(hours > 0)) throw new TypeError('within_hours must be above 0');
  const asked = stores.map((s) => ({
    id: String(s.id), name: String(s.name ?? s.id), file: s.file.startsWith('~/') ? path.join(home, s.file.slice(2)) : s.file,
    question: Array.isArray(s.question) ? s.question.join('\n') : String(s.question),
  }));
  let worker = null;
  let n = 0;
  const waiting = new Map();

  function open() {
    // The parent's own start options are not passed on: some of them a thread refuses.
    worker = new Worker(fileURLToPath(import.meta.url), { execArgv: ['--no-warnings'], env: {} });
    worker.unref();
    const lost = (err) => {
      worker = null;
      for (const done of waiting.values()) done({ error: String(err?.message || err || 'the reading thread ended') });
      waiting.clear();
    };
    worker.on('message', (m) => waiting.get(m.n)?.(m));
    worker.on('error', lost);
    worker.on('exit', () => { if (worker) lost('the reading thread ended'); });
  }

  async function read() {
    if (!worker) open();
    n += 1;
    const mine = n;
    const since = new Date(now() - hours * 3600_000).toISOString();
    let timer;
    const answer = await new Promise((resolve) => {
      timer = setTimeout(() => resolve({ error: `no answer within ${timeoutMs} ms` }), timeoutMs);
      timer.unref?.();
      waiting.set(mine, resolve);
      worker.postMessage({ n: mine, stores: asked, since });
    });
    clearTimeout(timer);
    waiting.delete(mine);
    if (answer.error) return { threads: [], failed: asked.map((s) => ({ store: s.id, error: answer.error })) };
    const threads = [];
    const failed = [];
    answer.answers.forEach((a, i) => {
      if (a.error) failed.push({ store: a.id, error: a.error });
      for (const r of a.rows ?? []) {
        const id = textOrNull(r.id);
        const title = oneLine(r.title, 120);
        const state = textOrNull(r.state);
        if (!id || !title || !state) continue; // a thread nobody can name is not shown
        const at = Date.parse(r.since);
        threads.push({
          key: `${a.id}:${id}`, id, store: a.id, program: asked[i].name, title, provider: textOrNull(r.provider), state,
          since: Number.isFinite(at) ? at : null, said: oneLine(r.said, 400),
        });
      }
    });
    return { threads, failed };
  }

  return {
    read,
    async close() {
      const w = worker;
      worker = null;
      await w?.terminate();
    },
  };
}
