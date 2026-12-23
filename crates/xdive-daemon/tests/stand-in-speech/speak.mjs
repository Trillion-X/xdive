// Stand-in for tool:generate-speech. voice-local-server/serve.mjs loads it with --speech <this folder>.
// It writes real speech to the file asked for with macOS `say -o` (a file, never the speakers).
import { execFileSync } from 'node:child_process';
import { statSync } from 'node:fs';

const VOICE = process.env.STAND_IN_VOICE || 'Daniel';
export const speakSettings = () => ({ native_speed: { supported: false } });
export const engineFor = row => ({ id: row?.engine ?? 'kokoro' });
export const warmSpeaker = () => ({ ask: async () => ({}), close() {} });
export async function sayHere({ text, voice, out }) {
  const started = Date.now();
  execFileSync('/usr/bin/say', ['-v', VOICE, '-o', out, '--data-format=LEI16@24000', '--', text]);
  return { voice: { id: voice }, seconds: (statSync(out).size - 44) / 48000, took_seconds: (Date.now() - started) / 1000 };
}
