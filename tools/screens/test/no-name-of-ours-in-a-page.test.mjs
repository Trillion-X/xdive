// tools/screens/test/no-name-of-ours-in-a-page.test.mjs
//
// Whoever uses xDive reads no name of the people who make it: not in a page, and not in what the app carries. The names
// stand here as hashes, so this file carries none either.
//
//   node --test tools/screens/test/

import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { extname, join, relative } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

const ROOT = fileURLToPath(new URL('../../../', import.meta.url));
/** The beginning of the SHA-256 of each name, in small letters and without spaces. */
const NAMES = new Set(['b95b21d5958a453f', 'f3fe5a51a2be8c6d', '63eb7f82be7f7951', 'f795ae1aac126fd8', 'cd1e5d17821f758b', '95175e23c3cbf2c2']);
const TEXT = new Set(['.css', '.html', '.js', '.json', '.md', '.mjs', '.ts', '.tsx']);

/** What people open: the `show` folder of every tool, and the resources of the app. */
function* pages() {
  const folders = ['tools', 'app/Sources'].flatMap((home) =>
    readdirSync(join(ROOT, home)).flatMap((name) => ['show', 'Resources', 'mac-look'].map((part) => join(ROOT, home, name, part))));
  for (const folder of folders.filter((one) => existsSync(one))) {
    for (const file of readdirSync(folder, { recursive: true })) {
      if (TEXT.has(extname(file)) && !file.split('/').includes('node_modules')) yield join(folder, file);
    }
  }
}

/** Its words in small letters. "ForSomebody" counts as one word and as two. */
function words(text) {
  const all = `${text} ${text.replace(/([a-z])([A-Z])/g, '$1 $2')}`.toLowerCase();
  return new Set(all.match(/[a-z]{3,}/g) ?? []);
}

const isOurs = (word) => NAMES.has(createHash('sha256').update(word).digest('hex').slice(0, 16));

test('no page and nothing in the app carries a name of ours', () => {
  const found = [], read = [...pages()];
  for (const file of read) {
    for (const word of words(readFileSync(file, 'utf8'))) if (isOurs(word)) found.push(`${relative(ROOT, file)}: ${word}`);
  }
  assert.ok(read.some((file) => file.endsWith('built/screen-layer-host.js')), 'the built page is among them');
  assert.deepEqual(found, []);
});
