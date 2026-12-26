#!/usr/bin/env node
// Writes every drawing as an SVG into pieces/pictures/ and fills in its row in read-data/pieces/pictures.json.
// The drawings live in the files beside this one: change them there and run this again.
//
//   node make.mjs
import { readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { sheet } from './kit.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const pictures = dirname(here);
const rowsFile = join(dirname(dirname(pictures)), 'read-data/pieces/pictures.json');
const table = JSON.parse(readFileSync(rowsFile, 'utf8'));
const frame = readFileSync(join(here, 'frame.svg'), 'utf8');
const n = (value) => Math.round(value * 1000) / 1000;

const drawn = {};
for (const file of readdirSync(here).filter((name) => name.startsWith('of-')).sort()) Object.assign(drawn, (await import(`./${file}`)).default);

const wrong = [];
const lines = [];
for (const [name, row] of Object.entries(table.rows)) {
  const one = drawn[name];
  if (!one) { wrong.push(`${name} has no drawing`); lines.push([name, row]); continue; }
  const [wide, tall] = one.size;
  const s = sheet(name);
  const body = one.draw(s);
  const times = 512 / Math.max(wide, tall);
  writeFileSync(join(pictures, `${name}.svg`), frame
    .replace(/width.*?viewBox="[^"]*"/, `width="${Math.round(wide * times)}" height="${Math.round(tall * times)}" viewBox="0 0 ${wide} ${tall}"`)
    .replace('<!--picture-->', () => `${s.defs.length ? `<defs>${s.defs.join('')}</defs>` : ''}${body}`));
  const share = ([x, y]) => [n(x / wide), n(y / tall)];
  lines.push([name, {
    words: row.words,
    ...(row.colours && { colours: row.colours }),
    // Which way it looks is said in the row, beside the words.
    looks: row.looks ?? 'front',
    // Emoji that this drawing is shown for, in place of the computer's own.
    ...(row.emoji && { emoji: row.emoji }),
    file: `pieces/pictures/${name}.svg`,
    shape: one.shape ?? 'box',
    wide_by_tall: n(wide / tall),
    middle: share(one.middle ?? [wide / 2, tall / 2]),
    ...(one.pivot && { pivot: share(one.pivot) }),
    ...(Object.keys(s.parts).length && { parts: Object.fromEntries(Object.entries(s.parts).map(([id, part]) => [id, { does: part.does, at: share(part.at) }])) }),
    licence: 'own work',
    made_by: 'play-moments, drawn by hand',
    from: 'pieces/pictures/draw',
    may_ship: true,
    may_pass_on: true,
  }]);
}
for (const name of Object.keys(drawn)) if (!table.rows[name]) wrong.push(`${name} is drawn but has no row`);
writeFileSync(rowsFile, `{"what": ${JSON.stringify(table.what)},\n "rows": {\n${lines.map(([name, row]) => `  ${JSON.stringify(name)}: ${JSON.stringify(row)}`).join(',\n')}\n }}\n`);
console.log(JSON.stringify({ drawn: Object.keys(drawn).length, rows: lines.length, wrong }));
