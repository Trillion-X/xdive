// Only a cloned voice can add words of its own, so only a cloned voice's line is heard again before it plays. That check
// loads a hearing model after a pause: 4 to 13 s of silence before an answer in a plain voice (measured Dec 23 2026).
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const PORT = 18279;
const rows = [
  { id: 'plain', label: 'Plain', engine: 'kokoro', speaker: 'af_heart', agents: 'default' },
  { id: 'cloned', label: 'Cloned', engine: 'clone', reference: '/tmp/someone.wav', reference_text: 'Hello.', agents: 'offered' },
];
const STAND_IN = `
import { writeFileSync } from 'node:fs';
export const engineFor = row => ({ id: row.engine });
export const speakSettings = () => ({});
export const warmSpeaker = () => ({ ask: async () => ({}), close() {} });
const hearEnd = async () => { hearEnd.ran = true; return { cut: false }; };
export async function sayHere({ out }, { endsOn = hearEnd }) {
  hearEnd.ran = false;
  await endsOn({}, {});
  writeFileSync(out, hearEnd.ran ? 'heard again' : 'played at once');
  return { voice: { id: 'x' }, seconds: 1 };
}
`;

test('a plain voice plays at once, and a cloned voice is heard again first', async (t) => {
  const speech = mkdtempSync(path.join(os.tmpdir(), 'speech-'));
  writeFileSync(path.join(speech, 'speak.mjs'), STAND_IN);
  writeFileSync(path.join(speech, 'rows.json'), JSON.stringify(rows));
  const server = spawn(process.execPath, [new URL('../serve.mjs', import.meta.url).pathname, '--speech', speech,
    '--rows', `cat '${path.join(speech, 'rows.json')}'`, '--port', String(PORT), '--playback', 'mute'],
  { env: { ...process.env, HOME: speech }, stdio: ['ignore', 'ignore', 'inherit'] });
  t.after(() => { server.kill(); rmSync(speech, { recursive: true, force: true }); });

  const line = async (voice) => {
    const answer = await fetch(`http://127.0.0.1:${PORT}/v1/audio/speech`, { method: 'POST', body: JSON.stringify({ input: 'Hello.', voice }) });
    return answer.text();
  };
  for (let i = 0; i < 50 && !(await fetch(`http://127.0.0.1:${PORT}/v1/audio/voices`).catch(() => null))?.ok; i += 1) {
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  assert.equal(await line('plain'), 'played at once');
  assert.equal(await line('cloned'), 'heard again');
});
