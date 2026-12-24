// A made-up chat store with the tables the question reads: every state, the words, who is left out, and a store that is
// missing, broken, busy or closed cleanly. Nothing of a real chat program is read.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { CHAT_STORES, createThreadReader } from '../do-work/what-each-ai-thread-is-doing.mjs';

const NOW = Date.UTC(2026, 0, 5, 12);
const ago = (minutes) => new Date(NOW - minutes * 60_000).toISOString();
const [T3] = CHAT_STORES;

function store(t, { wal = true } = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'chat-store-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const file = path.join(dir, 'store.sqlite');
  const db = new DatabaseSync(file);
  if (wal) db.exec('PRAGMA journal_mode=WAL');
  db.exec(`
    CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, title TEXT, default_provider TEXT, updated_at TEXT, archived_at TEXT, deleted_at TEXT, payload_json TEXT);
    CREATE TABLE orchestration_v2_projection_runs (run_id TEXT PRIMARY KEY, thread_id TEXT, ordinal INTEGER, status TEXT, requested_at TEXT, completed_at TEXT);
    CREATE TABLE orchestration_v2_projection_runtime_requests (thread_id TEXT, status TEXT);
    CREATE TABLE orchestration_v2_projection_messages (message_id TEXT PRIMARY KEY, thread_id TEXT, role TEXT, streaming INTEGER, created_at TEXT, payload_json TEXT);`);
  let n = 0;
  const w = {
    file, dir, db,
    thread(id, { title = id, provider = 'made-up', updated = ago(1), archived = null, visited = null, lineage = null } = {}) {
      db.prepare('INSERT OR REPLACE INTO orchestration_v2_projection_threads VALUES (?,?,?,?,?,NULL,?)').run(id, title, provider, updated, archived, JSON.stringify({ lastVisitedAt: visited, lineage }));
    },
    run(thread, status, from, to) { n += 1; db.prepare('INSERT INTO orchestration_v2_projection_runs VALUES (?,?,?,?,?,?)').run(`r${n}`, thread, n, status, from, to); },
    says(thread, text, at, { role = 'assistant', streaming = 0 } = {}) { n += 1; db.prepare('INSERT INTO orchestration_v2_projection_messages VALUES (?,?,?,?,?,?)').run(`m${n}`, thread, role, streaming, at, JSON.stringify({ text })); },
    asks(thread, status) { db.prepare('INSERT INTO orchestration_v2_projection_runtime_requests VALUES (?,?)').run(thread, status); },
  };
  return w;
}
const reader = (t, file, more = {}) => { const r = createThreadReader({ stores: [{ ...T3, file }], now: () => NOW, ...more }); t.after(() => r.close()); return r; };
const states = (threads) => Object.fromEntries(threads.map((x) => [x.id, x.state]));

test('each thread says its name, its state and its last words', async (t) => {
  const s = store(t);
  s.thread('busy', { title: '  Fix the\n boat ', provider: 'made-up-ai' }); s.run('busy', 'completed', ago(50), ago(40)); s.run('busy', 'running', ago(5), null);
  s.says('busy', 'Old words', ago(41)); s.says('busy', 'Looking  at\nthe hull', ago(4)); s.says('busy', 'half a sen', ago(1), { streaming: 1 }); s.says('busy', 'and now?', ago(1), { role: 'user' });
  s.thread('done'); s.run('done', 'completed', ago(20), ago(10)); s.says('done', 'It floats.', ago(10));
  s.thread('seen', { visited: ago(5) }); s.run('seen', 'completed', ago(20), ago(10));
  s.thread('stopped'); s.run('stopped', 'cancelled', ago(20), ago(10));
  s.thread('broken'); s.run('broken', 'failed', ago(20), ago(10));
  s.thread('asks'); s.run('asks', 'running', ago(20), null); s.asks('asks', 'pending');
  s.thread('asked-before'); s.run('asked-before', 'running', ago(20), null); s.asks('asked-before', 'resolved');
  s.thread('next-in-line'); s.run('next-in-line', 'completed', ago(20), ago(10)); s.run('next-in-line', 'queued', ago(1), null);
  const { threads, failed } = await reader(t, s.file).read();
  assert.deepEqual(failed, []);
  assert.deepEqual(states(threads), { busy: 'working', done: 'finished', seen: 'idle', stopped: 'idle', broken: 'failed', asks: 'needs-you', 'asked-before': 'working', 'next-in-line': 'finished' });
  const busy = threads.find((x) => x.id === 'busy');
  assert.deepEqual(busy, { key: 't3-code:busy', id: 'busy', store: 't3-code', program: 'T3 Code', title: 'Fix the boat', provider: 'made-up-ai', state: 'working', since: NOW - 5 * 60_000, said: 'Looking at the hull' });
});

test('an old, archived or helper thread is not listed, and a thread without a name is not shown', async (t) => {
  const s = store(t);
  s.thread('old', { updated: ago(26 * 60) }); s.run('old', 'completed', ago(27 * 60), ago(26 * 60));
  s.thread('touched', { updated: ago(3) }); s.run('touched', 'completed', ago(80 * 60), ago(79 * 60)); // renamed today, finished days ago
  s.thread('long', { updated: ago(3) }); s.run('long', 'running', ago(80 * 60), null); // still working since days
  s.thread('away', { archived: ago(5) }); s.run('away', 'completed', ago(20), ago(10));
  s.thread('helper', { lineage: { relationshipToParent: 'subagent' } }); s.run('helper', 'running', ago(20), null);
  s.thread('nameless', { title: '  ' }); s.run('nameless', 'running', ago(20), null);
  s.thread('new'); // nothing was ever asked in it
  assert.deepEqual(states((await reader(t, s.file).read()).threads), { long: 'working' });
});

test('a change is seen on the next read, and the reader writes nothing', async (t) => {
  const s = store(t);
  s.thread('one'); s.run('one', 'running', ago(5), null);
  const r = reader(t, s.file);
  assert.deepEqual(states((await r.read()).threads), { one: 'working' });
  s.db.exec(`UPDATE orchestration_v2_projection_runs SET status='completed', completed_at='${ago(1)}'`);
  assert.deepEqual(states((await r.read()).threads), { one: 'finished' });
  s.db.close();
  for (const side of ['-wal', '-shm']) fs.rmSync(s.file + side, { force: true });
  const before = fs.readFileSync(s.file);
  assert.deepEqual(states((await r.read()).threads), { one: 'finished' }, 'the program closed cleanly and left no side file');
  assert.deepEqual(fs.readdirSync(s.dir), ['store.sqlite']);
  assert.ok(before.equals(fs.readFileSync(s.file)));
});

test('not on this computer is no failure; broken, foreign or silent is one, and the others still count', async (t) => {
  const s = store(t);
  s.thread('one'); s.run('one', 'running', ago(5), null);
  const broken = path.join(s.dir, 'broken.sqlite');
  fs.writeFileSync(broken, 'this is no database, only words and more words');
  const foreign = path.join(s.dir, 'foreign.sqlite');
  new DatabaseSync(foreign).exec('CREATE TABLE other (x)');
  const r = createThreadReader({ now: () => NOW, stores: [{ ...T3, id: 'gone', file: path.join(s.dir, 'never') }, { ...T3, id: 'broken', file: broken }, { ...T3, id: 'foreign', file: foreign }, { ...T3, id: 'good', file: s.file }] });
  t.after(() => r.close());
  const { threads, failed } = await r.read();
  assert.deepEqual(threads.map((x) => x.key), ['good:one']);
  assert.deepEqual(failed.map((f) => f.store), ['broken', 'foreign']);
  const slow = reader(t, s.file, { timeout_ms: 1 });
  const first = await slow.read();
  assert.ok(first.failed.length === 0 || /no answer within/.test(first.failed[0].error));
  assert.throws(() => createThreadReader({ stores: 'x' }), /list/);
  assert.throws(() => createThreadReader({ within_hours: 0 }), /above 0/);
});
