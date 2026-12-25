// Opens the items Rust sealed (tests/data/room-e2ee-rust.json, written by the Rust test with
// XDIVE_WRITE_RUST_FIXTURE=1) with the browser's own decryptDataEnvelope() from do-work/e2ee_crypto.mjs.
// Run: node tests/check_rust_fixture.mjs

import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { decryptDataEnvelope } from '../../e2ee_crypto.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const fixture = JSON.parse(readFileSync(join(here, 'data', 'room-e2ee-rust.json'), 'utf8'));

let failures = 0;
for (const c of fixture.cases) {
  try {
    const { encrypted, envelope } = JSON.parse(c.wire);
    if (encrypted !== true || !envelope) throw new Error('not a sealed channel message');
    const plain = await decryptDataEnvelope({ rootKey: fixture.root_key, roomId: fixture.room_id, envelope, asJson: true });
    const same = JSON.stringify(plain) === JSON.stringify(c.plaintext);
    if (!same) throw new Error('decrypted to something other than what Rust sealed');
    console.log(`ok   ${c.name}`);
  } catch (err) {
    failures += 1;
    console.log(`FAIL ${c.name}: ${err.message}`);
  }
}
console.log(failures === 0 ? `all ${fixture.cases.length} opened in the browser's code` : `${failures} failed`);
process.exitCode = failures === 0 ? 0 : 1;
