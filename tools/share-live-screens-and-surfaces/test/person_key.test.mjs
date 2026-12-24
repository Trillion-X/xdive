import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import test from 'node:test';

import { b64UrlToBytes, bytesToB64Url, deriveRoomKeys, generateE2eeRootKey, newConnectionId, signSdpMessage } from '../do-work/e2ee_crypto.mjs';
import * as person from '../do-work/person_key.mjs';

const SDP = `v=0\r\na=fingerprint:sha-256 ${Array(32).fill('AB').join(':')}\r\n`;

test('page code cannot read the key, and the shapes match what the Mac and the server use', async () => {
  const key = await person.newPersonKey();
  assert.equal(key.privateKey.extractable, false);
  for (const form of ['pkcs8', 'jwk']) await assert.rejects(crypto.subtle.exportKey(form, key.privateKey));
  assert.equal(b64UrlToBytes(key.publicKey).length, 65);
  assert.equal(key.fingerprint, crypto.createHash('sha256').update(b64UrlToBytes(key.publicKey)).digest('base64url'));
  assert.equal(key.fingerprint.length, 43);
  assert.equal(b64UrlToBytes(await person.signAsPerson(key, 'x', ['y'])).length, 64);
});

test('a guest with a good link cannot answer as the host', async () => {
  const [host, guest] = [await person.newPersonKey(), await person.newPersonKey()];
  const keys = await deriveRoomKeys(generateE2eeRootKey(), 'room-1');
  // Every guest has the link, so a guest can make this signature under the host's name.
  const { sdp_sig } = await signSdpMessage({
    keys, direction: 'offer', fromActor: 'host', toActor: 'friend', kind: 'p2p', connId: newConnectionId(), sdp: SDP,
  });
  const forged = await person.signConnection(guest, 'room-1', sdp_sig);
  assert.equal(await person.isPersonInLink(guest.publicKey, host.fingerprint), false, 'their own key is not the one in the link');
  assert.equal(await person.connectionSignedBy(host.publicKey, 'room-1', sdp_sig, forged), false, "the host's key did not sign it");

  const real = await person.signConnection(host, 'room-1', sdp_sig);
  assert.equal(await person.isPersonInLink(host.publicKey, host.fingerprint), true);
  assert.equal(await person.connectionSignedBy(host.publicKey, 'room-1', sdp_sig, real), true);
});

test('whoever answers as the host must prove it when the link names the host; anyone else may leave it out', async () => {
  const [host, guest] = [await person.newPersonKey(), await person.newPersonKey()];
  const check = (from, proof, hostFingerprint = host.fingerprint) => person.checkConnectionProof({
    roomId: 'room-1', hostId: 'ana', hostFingerprint, message: { from_actor: from, sdp_sig: 'sig-1', ...proof },
  });
  const by = (key, sdpSig = 'sig-1') => person.connectionProof(key, 'room-1', sdpSig);
  const refused = (code) => ({ name: 'E2eeSecurityError', code });

  assert.equal(await check('ana', await by(host)), host.fingerprint);
  assert.equal(await check('maya', await by(guest)), guest.fingerprint);
  assert.equal(await check('maya', {}), null, 'an older app or page');
  assert.equal(await check('ana', {}, ''), null, 'an older link names nobody');

  await assert.rejects(check('ana', await by(guest)), refused('HOST_NOT_PROVED'));
  await assert.rejects(check('ana', {}), refused('HOST_NOT_PROVED'), 'a server that drops the proof gains nothing');
  await assert.rejects(check('ana', { ...await by(guest), person_key: host.publicKey }), refused('PERSON_SIGNATURE_WRONG'));
  await assert.rejects(check('ana', await by(host, 'sig-0')), refused('PERSON_SIGNATURE_WRONG'), 'a proof from another connection');
  for (const half of [{ person_key: guest.publicKey }, { person_sig: (await by(guest)).person_sig }]) {
    await assert.rejects(check('maya', half), refused('PERSON_SIGNATURE_WRONG'));
  }
  assert.deepEqual(await person.connectionProof(null, 'room-1', 'sig-1'), {}, 'a browser that cannot make a key');
});

test('a signature is good for one room, one connection and one purpose', async () => {
  const key = await person.newPersonKey();
  const signature = await person.signConnection(key, 'room-1', 'sig-1');
  assert.equal(await person.connectionSignedBy(key.publicKey, 'room-2', 'sig-1', signature), false);
  assert.equal(await person.connectionSignedBy(key.publicKey, 'room-1', 'sig-2', signature), false);
  assert.equal(await person.personSigned(key.publicKey, 'members', ['room-1', 'sig-1'], signature), false);
  // Moving text from one field to the next is a different statement.
  const joined = await person.signAsPerson(key, 'a', ['bc', 'd']);
  assert.equal(await person.personSigned(key.publicKey, 'a', ['b', 'cd'], joined), false);
});

test('bad input is a no, never an error', async () => {
  const key = await person.newPersonKey();
  const signature = await person.signConnection(key, 'room-1', 'sig-1');
  const offCurve = b64UrlToBytes(key.publicKey);
  offCurve[64] ^= 1;
  for (const bad of [undefined, null, '', '!!', 'AAAA', 7, bytesToB64Url(offCurve), key.publicKey.slice(0, 80)]) {
    assert.equal(await person.connectionSignedBy(bad, 'room-1', 'sig-1', signature), false);
    assert.equal(await person.connectionSignedBy(key.publicKey, 'room-1', 'sig-1', bad), false);
    assert.equal(await person.isPersonInLink(bad, key.fingerprint), false);
    assert.equal(await person.isPersonInLink(key.publicKey, bad), false);
  }
  const der = crypto.randomBytes(70).toString('base64url');
  assert.equal(await person.connectionSignedBy(key.publicKey, 'room-1', 'sig-1', der), false);
});

test('the page and the Mac read each other', async () => {
  // One signed by each, both with names and signs that languages like to write differently.
  const made = JSON.parse(await readFile(new URL('./fixtures/person-signatures.json', import.meta.url), 'utf8'));
  assert.deepEqual(made.map((one) => one.made_by), ['page', 'mac']);
  for (const one of made) {
    assert.equal(await person.personSigned(one.public_key, one.purpose, one.about, one.signature), true, one.made_by);
    assert.equal(await person.isPersonInLink(one.public_key, one.fingerprint), true, one.made_by);
  }
});

test('one lasting key for each host, and two hosts see two different people', async () => {
  const kept = new Map();
  const store = { keepFirst: async (id, fresh) => kept.get(id) ?? (kept.set(id, fresh), fresh) };
  const first = await person.myKeyFor('host-a', store);
  const again = await person.myKeyFor('host-a', store);
  const other = await person.myKeyFor('host-b', store);
  assert.equal(again.publicKey, first.publicKey);
  assert.notEqual(other.publicKey, first.publicKey);
  assert.equal(first.kept, true);
  // A browser that keeps nothing still gets the person in, for this visit.
  const visit = await person.myKeyFor('host-a', { keepFirst: async () => { throw new Error('no storage'); } });
  assert.equal(visit.kept, false);
  assert.equal(await person.connectionSignedBy(visit.publicKey, 'r', 's', await person.signConnection(visit, 'r', 's')), true);
});

test('real browsers keep the key, and two tabs opened together agree on one', async (t) => {
  let browsers;
  try {
    browsers = createRequire(process.env.XDIVE_PLAYWRIGHT_FROM || import.meta.url)('playwright-core');
  } catch {
    return t.skip('playwright-core not found: set XDIVE_PLAYWRIGHT_FROM');
  }
  const { chromium, webkit } = browsers;
  const here = new URL('../do-work/', import.meta.url);
  for (const engine of [chromium, webkit]) {
    await t.test(engine.name(), async () => {
      const browser = await engine.launch({ headless: true });
      try {
        const context = await browser.newContext();
        await context.route('https://relay.xdive.test/**', async (route) => {
          const file = new URL(route.request().url()).pathname.slice(1);
          if (!/^[a-z0-9_]+\.mjs$/.test(file)) return route.fulfill({ contentType: 'text/html', body: '<!doctype html>' });
          return route.fulfill({ contentType: 'text/javascript', body: await readFile(new URL(file, here), 'utf8') });
        });
        const use = async (page) => page.evaluate(async () => {
          const keys = await import('/person_key.mjs');
          const mine = await keys.myKeyFor('host-a');
          return { publicKey: mine.publicKey, kept: mine.kept, readable: mine.privateKey.extractable, signature: await keys.signConnection(mine, 'room-1', 'sig-1') };
        });
        const tabs = [await context.newPage(), await context.newPage()];
        for (const tab of tabs) await tab.goto('https://relay.xdive.test/');
        const [one, two] = await Promise.all(tabs.map(use));
        assert.deepEqual([one.kept, one.readable], [true, false]);
        assert.equal(two.publicKey, one.publicKey);
        await tabs[0].reload();
        const later = await use(tabs[0]);
        assert.equal(later.publicKey, one.publicKey);
        assert.equal(await person.connectionSignedBy(one.publicKey, 'room-1', 'sig-1', later.signature), true, 'Node agrees with the browser');
      } finally {
        await browser.close();
      }
    });
  }
});
