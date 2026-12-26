#!/usr/bin/env node
// Makes pieces/pictures/emoji/ again from the packages named in read-data/pieces/emoji.json, and checks it.
//
//   node fetch-emoji.mjs            downloads, checks each package against its fingerprint, writes the files, checks them
//   node fetch-emoji.mjs --check    only checks the files that are there, without the network
//
// color.bin holds the drawings in blocks, each squeezed on its own, so showing one taco opens one small block.
// index.json says which block, and where in it.
import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { gunzipSync, gzipSync } from 'node:zlib';
import { key } from '../pieces/pictures/pictures.mjs';

const tool = dirname(dirname(fileURLToPath(import.meta.url)));
const out = join(tool, 'pieces/pictures/emoji');
const rows = JSON.parse(readFileSync(join(tool, 'read-data/pieces/emoji.json'), 'utf8')).rows;
const BLOCK = 96 * 1024;

async function unpack(row, into) {
  const short = row.package.split('/').pop();
  const answer = await fetch(`https://registry.npmjs.org/${row.package}/-/${short}-${row.version}.tgz`);
  if (!answer.ok) throw new Error(`${row.package}: the download answered ${answer.status}`);
  const bytes = Buffer.from(await answer.arrayBuffer());
  const got = `sha512-${createHash('sha512').update(bytes).digest('base64')}`;
  if (got !== row.integrity) throw new Error(`${row.package} ${row.version} is not the file we read: ${got}`);
  const folder = join(into, short);
  mkdirSync(folder, { recursive: true });
  writeFileSync(join(folder, 'package.tgz'), bytes);
  execFileSync('tar', ['-xzf', join(folder, 'package.tgz'), '-C', folder]);
  return join(folder, 'package');
}

async function make() {
  const box = mkdtempSync(join(tmpdir(), 'emoji-'));
  try {
    const read = (folder, file) => JSON.parse(readFileSync(join(folder, file), 'utf8'));
    const [color, names, three] = [await unpack(rows.color, box), await unpack(rows.names, box), await unpack(rows['3d'], box)];
    const drawings = read(color, 'icons.json');
    const chars = read(names, 'chars.json');
    rmSync(out, { recursive: true, force: true });
    mkdirSync(join(out, '3d'), { recursive: true });

    // Skin tones alone would take more room than everything else, so they are left to the computer's own emoji.
    const wanted = [];
    for (const [code, name] of Object.entries(chars)) {
      if (/1f3f[b-f]/.test(code)) continue;
      const drawing = drawings.icons[name] ?? drawings.icons[drawings.aliases?.[name]?.parent];
      if (drawing) wanted.push([key(code), name, drawing]);
    }
    // The list of names leaves out the drawings that are another one seen in a mirror, so the row names them.
    for (const [emoji, name] of Object.entries(rows.names.also)) {
      const alias = drawings.aliases[name];
      const whole = drawings.icons[alias.parent];
      wanted.push([key(emoji), name, { ...whole, body: alias.hFlip ? `<g transform="matrix(-1 0 0 1 ${whole.width ?? drawings.width ?? 32} 0)">${whole.body}</g>` : whole.body }]);
    }
    // Neighbours by name look alike (all the clocks, all the hearts), so they squeeze better side by side.
    wanted.sort((a, b) => a[1].localeCompare(b[1]) || a[0].localeCompare(b[0]));

    const index = { blocks: [], at: {}, three: [] };
    const squeezed = [];
    let block = '', offset = 0;
    const close = () => {
      if (!block) return;
      const bytes = gzipSync(block, { level: 9 });
      index.blocks.push([offset, bytes.length]);
      squeezed.push(bytes);
      offset += bytes.length;
      block = '';
    };
    const placed = new Map();
    for (const [code, name, drawing] of wanted) {
      if (!placed.has(name)) {
        const wide = drawing.width ?? drawings.width ?? 32, tall = drawing.height ?? drawings.height ?? 32;
        placed.set(name, [index.blocks.length, block.length, drawing.body.length, ...(wide === 32 && tall === 32 ? [] : [wide, tall])]);
        block += drawing.body;
        if (block.length >= BLOCK) close();
      }
      index.at[code] = placed.get(name);
    }
    close();

    const files = new Map(readdirSync(join(three, 'assets')).map((file) => [key(file.replace(/\.webp$/, '')), file]));
    const lost = [];
    for (const emoji of rows['3d'].emoji.split(' ')) {
      const code = key(emoji);
      if (!files.has(code)) { lost.push(emoji); continue; }
      writeFileSync(join(out, '3d', `${code}.webp`), readFileSync(join(three, 'assets', files.get(code))));
      index.three.push(code);
    }
    if (lost.length) throw new Error(`No 3D picture for ${lost.join(' ')}`);

    writeFileSync(join(out, 'color.bin'), Buffer.concat(squeezed));
    writeFileSync(join(out, 'index.json'), JSON.stringify(index));
    writeFileSync(join(out, 'LICENSE'), `Fluent Emoji, ${rows.color.from}\n\n${MIT('Microsoft Corporation')}\n\nThe 3D pictures are packed by LobeHub, ${rows['3d'].from}\n\n${MIT('2023 LobeHub')}\n`);
  } finally { rmSync(box, { recursive: true, force: true }); }
}

const MIT = (who) => `MIT License

Copyright (c) ${who}

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
documentation files (the "Software"), to deal in the Software without restriction, including without limitation the
rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit
persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the
Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE
WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.`;

/** Width and height of a WebP from its first bytes. */
function webpSize(bytes) {
  if (bytes.toString('ascii', 0, 4) !== 'RIFF' || bytes.toString('ascii', 8, 12) !== 'WEBP') return null;
  const kind = bytes.toString('ascii', 12, 16);
  if (kind === 'VP8X') return [bytes.readUIntLE(24, 3) + 1, bytes.readUIntLE(27, 3) + 1];
  if (kind === 'VP8L') { const bits = bytes.readUInt32LE(21); return [(bits & 0x3fff) + 1, ((bits >> 14) & 0x3fff) + 1]; }
  if (kind === 'VP8 ') return [bytes.readUInt16LE(26) & 0x3fff, bytes.readUInt16LE(28) & 0x3fff];
  return null;
}

function check() {
  const index = JSON.parse(readFileSync(join(out, 'index.json'), 'utf8'));
  const color = readFileSync(join(out, 'color.bin'));
  const blocks = index.blocks.map(([from, length]) => gunzipSync(color.subarray(from, from + length)).toString('utf8'));
  const wrong = [];
  for (const [code, [block, from, length]] of Object.entries(index.at)) {
    const body = blocks[block]?.slice(from, from + length);
    if (!body || body.length !== length || body[0] !== '<' || body.at(-1) !== '>' || /<script|<foreignObject|\son\w+=|href="(?!#)/i.test(body)) wrong.push(code);
  }
  for (const code of index.three) {
    const size = webpSize(readFileSync(join(out, '3d', `${code}.webp`)));
    // A few are a little taller than wide in the source.
    if (size?.[0] !== 256 || !(size[1] >= 256 && size[1] <= 272)) wrong.push(`3d ${code} ${size}`);
  }
  for (const emoji of rows['3d'].emoji.split(' ')) if (!index.three.includes(key(emoji))) wrong.push(`3d ${emoji} is in the row but not on disk`);
  const bytes = (folder) => readdirSync(folder, { withFileTypes: true }).reduce((sum, entry) =>
    sum + (entry.isDirectory() ? bytes(join(folder, entry.name)) : statSync(join(folder, entry.name)).size), 0);
  const total = bytes(out);
  if (total > rows.most.value) wrong.push(`${total} bytes is over ${rows.most.value}`);
  console.log(JSON.stringify({ drawings: Object.keys(index.at).length, blocks: blocks.length, color: color.length, three: index.three.length, total, wrong: wrong.slice(0, 20) }));
  return wrong.length === 0;
}

if (!process.argv.includes('--check')) await make();
process.exit(check() ? 0 : 1);
