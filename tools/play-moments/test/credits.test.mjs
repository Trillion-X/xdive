import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { madeBy } from '../do-work/made-by.mjs';

const tool = fileURLToPath(new URL('..', import.meta.url));
test('a data build writes the credits from scratch and the app includes both emoji notices', () => {
  const copy = mkdtempSync(join(tool, '.credits-'));
  try {
    for (const path of ['do-work/build.mjs', 'do-work/moments.mjs', 'do-work/made-by.mjs', 'read-data', 'show/looks/fonts/SOURCES.md']) {
      cpSync(join(tool, path), join(copy, path), { recursive: true });
    }
    mkdirSync(join(copy, 'pieces'));
    execFileSync(process.execPath, ['do-work/build.mjs', 'data'], { cwd: copy });
    assert.equal(readFileSync(join(copy, 'pieces/made-by.txt'), 'utf8'), madeBy());
    const licence = readFileSync(join(tool, 'pieces/pictures/emoji/LICENSE'), 'utf8');
    assert.match(licence, /Copyright .*Microsoft Corporation/);
    assert.match(licence, /Copyright .*LobeHub/);
    const packageApp = readFileSync(join(tool, '../../scripts/build_dmg.sh'), 'utf8');
    assert.ok(packageApp.includes('pieces/pictures/emoji/LICENSE" "$MOMENTS/LICENSE-fluent-emoji.txt"'));
  } finally {
    rmSync(copy, { recursive: true, force: true });
  }
});
