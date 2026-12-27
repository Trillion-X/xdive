#!/usr/bin/env node
// Makes built-stored-bytes/: the core as WebAssembly, and all rows of read-data in one file.
//
//   node do-work/build.mjs [data]       data: only the rows, which takes no time
import { execFileSync } from 'node:child_process';
import { copyFileSync, existsSync, mkdirSync, readdirSync, readFileSync, renameSync, statSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { madeBy } from './made-by.mjs';
import { joinPacks } from './moments.mjs';

const tool = fileURLToPath(new URL('..', import.meta.url));
const built = join(tool, 'built-stored-bytes');
const rows = join(tool, 'read-data');
const only = process.argv[2];
mkdirSync(built, { recursive: true });

/** Written beside and then moved, so nobody ever reads half a file. */
function put(name, bytes, folder = built) {
  writeFileSync(join(folder, `${name}.new`), bytes);
  renameSync(join(folder, `${name}.new`), join(folder, name));
  return `${name}: ${statSync(join(folder, name)).size} bytes`;
}

/** Every table by the name of its file, only its rows. The rows of all packs together are the table `moments`. */
export function joinData() {
  const data = {};
  const read = (folder) => existsSync(folder) ? readdirSync(folder).filter((name) => name.endsWith('.json')).sort()
    .map((name) => [name.slice(0, -5), JSON.parse(readFileSync(join(folder, name), 'utf8'))]) : [];
  for (const [name, file] of [...read(rows), ...read(join(rows, 'pieces'))]) data[name] = file.rows;
  return { ...data, ...joinPacks(Object.fromEntries(read(join(rows, 'packs')))) };
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  console.log(put('data.json', JSON.stringify(joinData())));
  console.log(put('made-by.txt', madeBy(), join(tool, 'pieces')));
  if (only !== 'data') {
    const rust = join(tool, 'do-work/rust');
    // Messages of the libraries inside name the file they come from. Nobody needs to know whose computer that was.
    const env = { ...process.env, RUSTFLAGS: `${process.env.RUSTFLAGS ?? ''} --remap-path-prefix=${homedir()}=/src`.trim() };
    execFileSync('cargo', ['build', '--release', '--lib', '--target', 'wasm32-unknown-unknown'], { cwd: rust, env, stdio: ['ignore', 'inherit', 'inherit'] });
    const target = process.env.CARGO_TARGET_DIR ?? join(rust, 'target');
    copyFileSync(join(target, 'wasm32-unknown-unknown/release/play_moments.wasm'), join(built, 'play_moments.wasm.copy'));
    renameSync(join(built, 'play_moments.wasm.copy'), join(built, 'play_moments.wasm'));
    console.log(`play_moments.wasm: ${statSync(join(built, 'play_moments.wasm')).size} bytes`);
    // The player joins here: show/ in one file, so an app loads two files and nothing else.
  }
}
