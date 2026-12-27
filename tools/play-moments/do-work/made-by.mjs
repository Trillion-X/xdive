// Everybody whose songs, sounds, pictures and letters the moments use, as one text for whoever ships them. build.mjs writes it, from the
// same rows that play them, so nobody can be forgotten.
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const tool = fileURLToPath(new URL('..', import.meta.url));
const rows = (name) => JSON.parse(readFileSync(join(tool, 'read-data/pieces', `${name}.json`), 'utf8')).rows;
const by = (a, b) => a.localeCompare(b, 'en', { sensitivity: 'base' });

/** What was given to us, one line each: who, what for, where from. Our own work needs no thanks. */
function given(table) {
  const lines = new Map();
  for (const row of Object.values(table)) for (const take of row.takes) {
    if (!take.from.startsWith('https://')) continue;
    const who = take.made_by ?? row.made_by;
    const line = lines.get(who) ?? lines.set(who, { words: new Set(), from: new Set() }).get(who);
    line.words.add(row.words); line.from.add(take.from);
  }
  return [...lines].sort(([a], [b]) => by(a, b)).map(([who, { words, from }]) => `${who}: ${[...words].join('; ')}\n${[...from].map((one) => `  ${one}\n`).join('')}`).join('');
}

export function madeBy() {
  const emoji = Object.values(rows('emoji')).filter((row) => row.made_by);
  const fonts = readFileSync(join(tool, 'show/looks/fonts/SOURCES.md'), 'utf8').split('\n').filter((line) => line.startsWith('| `')).map((line) => line.split('|').map((cell) => cell.trim()));
  return `The moments

Every song and every sound was given away by the person who made it or played it (CC0 or public domain). Thank you:

SONGS

${given(rows('songs'))}
SOUNDS

${given(rows('sounds'))}
PICTURES

${[...new Set(emoji.map((row) => `${row.made_by}\n  ${row.from}\n`))].join('')}  License: MIT. Its text lies beside this one.
Every other picture is our own.

LETTERS

${fonts.map(([, , font, who, from]) => `${font}: ${who}\n  ${from.split(',')[0]}\n`).join('')}  License: SIL Open Font License 1.1. Their texts lie beside this one. Each file holds the Latin letters only.
`;
}
