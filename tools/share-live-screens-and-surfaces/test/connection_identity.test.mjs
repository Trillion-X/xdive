// tools/share-live-screens-and-surfaces/test/connection_identity.test.mjs
//
// Who a direct call is with (R2). Each offer and answer is signed over the room, both actors, the
// direction, the connection kind, a random connection id, the offer being answered and the exact SDP
// text. A connection skips our frame lock only when both sides say "p2p" and our own code opened it so.

import { test } from 'node:test';
import assert from 'node:assert/strict';

import {
  CONNECTION_KINDS,
  E2eeSecurityError,
  SdpOfferLedger,
  deriveRoomKeys,
  generateE2eeRootKey,
  newConnectionId,
  offerConnectionAction,
  sframeNeeded,
  signSdpMessage,
  verifySdpMessage,
} from '../do-work/e2ee_crypto.mjs';

const ROOM = 'room-r2-identity';
const ROOT = generateE2eeRootKey();
const FP = 'AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99';
const SDP = [
  'v=0',
  'o=- 4611731400430051336 2 IN IP4 127.0.0.1',
  's=-',
  't=0 0',
  `a=fingerprint:sha-256 ${FP}`,
  'a=setup:actpass',
  'm=video 9 UDP/TLS/RTP/SAVPF 96',
  'a=rtpmap:96 VP9/90000',
  '',
].join('\r\n');

async function keys(room = ROOM) {
  return deriveRoomKeys(ROOT, room);
}

// A complete, valid offer from ana to ben on connection c-1.
function offer(over = {}) {
  return { direction: 'offer', fromActor: 'ana', toActor: 'ben', kind: 'p2p', connId: 'c-1', offerSig: null, sdp: SDP, ...over };
}

async function signed(k, over = {}) {
  const args = offer(over);
  const { sdp_sig } = await signSdpMessage({ keys: k, ...args });
  return { ...args, sdpSig: sdp_sig };
}

async function expectRefused(promise, code, label) {
  await assert.rejects(
    () => promise,
    (err) => err instanceof E2eeSecurityError && err.code === code,
    label,
  );
}

test('the old signature is gone from the module, and only the new connection kinds exist', async () => {
  const mod = await import('../do-work/e2ee_crypto.mjs');
  assert.equal(mod.signSdpOfferOrAnswer, undefined, 'old signer removed');
  assert.equal(mod.verifySdpOfferOrAnswer, undefined, 'old verifier removed');
  assert.deepEqual([...CONNECTION_KINDS], ['p2p', 'forwarded']);
});

test('a valid offer and a valid answer verify, unchanged', async () => {
  const k = await keys();
  const o = await signed(k);
  const verified = await verifySdpMessage({ keys: k, ...o, selfActor: 'ben', expectOfferSig: null });
  assert.equal(verified.verified, true);
  assert.equal(verified.kind, 'p2p');

  const answer = await signed(k, { direction: 'answer', fromActor: 'ben', toActor: 'ana', offerSig: o.sdpSig });
  const ok = await verifySdpMessage({ keys: k, ...answer, selfActor: 'ana', expectOfferSig: o.sdpSig });
  assert.equal(ok.verified, true);
});

test('a fingerprint line in odd capitals or spacing is refused, although Firefox accepts it', async () => {
  const k = await keys();
  const odd = [
    `a=fingerprint:SHA-256 ${FP}`,
    `a=fingerprint:sha-256 ${FP.toLowerCase()}`,
    `A=fingerprint:sha-256 ${FP}`,
    `a=Fingerprint:sha-256 ${FP}`,
    `a=fingerprint:sha-256  ${FP}`,
    `a = fingerprint:sha-256 ${FP}`,
    ` a=fingerprint:sha-256 ${FP}`,
  ];
  for (const line of odd) {
    const sdp = SDP.replace('a=setup:actpass', `${line}\r\na=setup:actpass`);
    await expectRefused(signSdpMessage({ keys: k, ...offer({ sdp }) }), 'SDP_FINGERPRINT_MALFORMED', `signing refuses: ${line}`);
  }
  // A relay that adds such a line to a correctly signed offer is refused before the signature is checked.
  const valid = await signed(k);
  const tampered = SDP.replace('a=setup:actpass', `a=fingerprint:SHA-256 ${FP}\r\na=setup:actpass`);
  await expectRefused(
    verifySdpMessage({ keys: k, ...valid, sdp: tampered, selfActor: 'ben', expectOfferSig: null }),
    'SDP_FINGERPRINT_MALFORMED',
    'verifying refuses an odd line',
  );
});

test('every signed field is covered: changing any one of them is refused', async () => {
  const k = await keys();
  const base = await signed(k);
  const check = (label, over, code = 'SDP_SIGNATURE_MISMATCH') =>
    expectRefused(
      verifySdpMessage({ keys: k, ...base, selfActor: 'ben', expectOfferSig: null, ...over }),
      code,
      label,
    );

  await check('direction (an offer presented as an answer)', { direction: 'answer', expectOfferSig: null });
  await check('room id', { keys: await keys('room-other') });
  await check('from actor', { fromActor: 'cy' });
  await check('to actor', { toActor: 'dee', selfActor: 'dee' });
  await check('connection kind', { kind: 'forwarded' });
  await check('connection id', { connId: 'c-2' });
  await check('setup role', { sdp: SDP.replace('a=setup:actpass', 'a=setup:active') });
  await check('codec', { sdp: SDP.replace('VP9/90000', 'VP8/90000') });
  await check('media line', { sdp: SDP.replace('m=video', 'm=audio') });
  await check('any other byte of the SDP', { sdp: SDP.replace('o=- 4611731400430051336', 'o=- 4611731400430051337') });
});

test('a forwarded connection relabelled as p2p is refused, and the other way round', async () => {
  const k = await keys();
  const forwarded = await signed(k, { kind: 'forwarded' });
  await expectRefused(
    verifySdpMessage({ keys: k, ...forwarded, kind: 'p2p', selfActor: 'ben', expectOfferSig: null }),
    'SDP_SIGNATURE_MISMATCH',
    'forwarded relabelled p2p',
  );
  const direct = await signed(k);
  await expectRefused(
    verifySdpMessage({ keys: k, ...direct, kind: 'forwarded', selfActor: 'ben', expectOfferSig: null }),
    'SDP_SIGNATURE_MISMATCH',
    'p2p relabelled forwarded',
  );
});

test('an unknown connection kind is refused when signing and when verifying', async () => {
  const k = await keys();
  await expectRefused(signSdpMessage({ keys: k, ...offer({ kind: 'relay' }) }), 'SDP_KIND_UNKNOWN', 'signing');
  const o = await signed(k);
  await expectRefused(
    verifySdpMessage({ keys: k, ...o, kind: 'relay', selfActor: 'ben', expectOfferSig: null }),
    'SDP_KIND_UNKNOWN',
    'verifying',
  );
});

test('an offer reflected back to the person who sent it is refused, and so is one sent to someone else', async () => {
  const k = await keys();
  const mine = await signed(k, { fromActor: 'ben', toActor: 'ana' });
  await expectRefused(
    verifySdpMessage({ keys: k, ...mine, selfActor: 'ben', expectOfferSig: null }),
    'SDP_REFLECTED',
    'reflected',
  );
  const notMine = await signed(k, { fromActor: 'ana', toActor: 'cy' });
  await expectRefused(
    verifySdpMessage({ keys: k, ...notMine, selfActor: 'ben', expectOfferSig: null }),
    'SDP_NOT_FOR_ME',
    'sent to cy',
  );
});

test('an answer to a different offer is refused, and an answer must name the offer it answers', async () => {
  const k = await keys();
  const first = await signed(k);
  const second = await signed(k, { sdp: SDP.replace('VP9', 'VP8') });
  const answer = await signed(k, { direction: 'answer', fromActor: 'ben', toActor: 'ana', offerSig: first.sdpSig });
  await expectRefused(
    verifySdpMessage({ keys: k, ...answer, selfActor: 'ana', expectOfferSig: second.sdpSig }),
    'SDP_ANSWER_TO_OTHER_OFFER',
    'answer to the other offer',
  );
  await expectRefused(
    signSdpMessage({ keys: k, ...offer({ direction: 'answer', fromActor: 'ben', toActor: 'ana', offerSig: null }) }),
    'SDP_ANSWER_WITHOUT_OFFER',
    'answer names no offer',
  );
});

test('an offer that was never answered is not stuck: sent again after it was ignored, it is processed', async () => {
  const k = await keys();
  const o = await signed(k);
  const ledger = new SdpOfferLedger();
  assert.equal(ledger.admitOffer(o.connId, o.sdpSig), 'process');
  ledger.abandonOffer(o.connId, o.sdpSig); // ignored as a collision, or failed while applying
  assert.equal(ledger.answerFor(o.connId, o.sdpSig), null, 'nothing was answered');
  assert.equal(ledger.admitOffer(o.connId, o.sdpSig), 'process', 'the same offer, sent again, is processed');
  ledger.abandonOffer(o.connId, o.sdpSig);
  assert.equal(ledger.admitOffer(o.connId, o.sdpSig), 'process', 'and again after a second failure');
});

test('a collision, then the polite side sends the very same SDP again: the offer is processed once it can be', async () => {
  const k = await keys();
  const o = await signed(k);
  const ledger = new SdpOfferLedger();
  // The impolite side is making its own offer, so it ignores this one.
  assert.equal(ledger.admitOffer(o.connId, o.sdpSig), 'process');
  ledger.abandonOffer(o.connId, o.sdpSig);
  // The polite side re-sends the same SDP, which has the same signature.
  assert.equal(ledger.admitOffer(o.connId, o.sdpSig), 'process');
  ledger.finishOffer(o.connId, o.sdpSig, { answer: 'A1' });
  assert.equal(ledger.admitOffer(o.connId, o.sdpSig), 'resend', 'after the answer, the same offer gets the same answer back');
  assert.deepEqual(ledger.answerFor(o.connId, o.sdpSig), { answer: 'A1' });
});

test('an offer being answered right now is ignored when it comes again', async () => {
  const k = await keys();
  const o = await signed(k);
  const ledger = new SdpOfferLedger();
  assert.equal(ledger.admitOffer(o.connId, o.sdpSig), 'process');
  assert.equal(ledger.admitOffer(o.connId, o.sdpSig), 'busy');
  ledger.finishOffer(o.connId, o.sdpSig, { answer: 'A1' });
  assert.equal(ledger.admitOffer(o.connId, o.sdpSig), 'resend');
});

test('an older offer stays refused, whether it was answered or superseded before its answer', async () => {
  const k = await keys();
  const a = await signed(k);
  const b = await signed(k, { sdp: SDP.replace('VP9', 'VP8') });
  const c = await signed(k, { sdp: SDP.replace('VP9', 'H264') });
  const ledger = new SdpOfferLedger();
  assert.equal(ledger.admitOffer(a.connId, a.sdpSig), 'process');
  ledger.finishOffer(a.connId, a.sdpSig, { answer: 'A1' });
  assert.equal(ledger.admitOffer(b.connId, b.sdpSig), 'process', 'a renegotiation offer is processed');
  ledger.abandonOffer(b.connId, b.sdpSig);
  assert.throws(
    () => ledger.admitOffer(a.connId, a.sdpSig),
    (err) => err instanceof E2eeSecurityError && err.code === 'SDP_OFFER_REPLAYED',
    'an answered older offer is refused',
  );
  assert.equal(ledger.admitOffer(c.connId, c.sdpSig), 'process');
  assert.throws(
    () => ledger.admitOffer(b.connId, b.sdpSig),
    (err) => err instanceof E2eeSecurityError && err.code === 'SDP_OFFER_REPLAYED',
    'an offer superseded before its answer is refused',
  );
});

test('a closed connection takes no offer', async () => {
  const k = await keys();
  const a = await signed(k);
  const ledger = new SdpOfferLedger();
  ledger.admitOffer(a.connId, a.sdpSig);
  ledger.closeConnection(a.connId);
  assert.throws(
    () => ledger.admitOffer(a.connId, 'anything'),
    (err) => err instanceof E2eeSecurityError && err.code === 'SDP_CONNECTION_CLOSED',
  );
});

test('an offer from an earlier page session cannot end a working connection to the same person', () => {
  // Same session, a connection id we do not know, and the connection we have is connected: keep ours.
  assert.equal(offerConnectionAction({ current: { connId: 'c-1', session: 's-1' }, sessionId: 's-1', connId: 'c-old', connected: true }), 'refuse');
  // The same connection: use it.
  assert.equal(offerConnectionAction({ current: { connId: 'c-1', session: 's-1' }, sessionId: 's-1', connId: 'c-1', connected: true }), 'use');
  // A new session on the other side: the old connection is replaced.
  assert.equal(offerConnectionAction({ current: { connId: 'c-1', session: 's-1' }, sessionId: 's-2', connId: 'c-2', connected: true }), 'replace');
  // The same session, but our connection is not connected any more: replace it.
  assert.equal(offerConnectionAction({ current: { connId: 'c-1', session: 's-1' }, sessionId: 's-1', connId: 'c-2', connected: false }), 'replace');
  // Nothing before: open one.
  assert.equal(offerConnectionAction({ current: null, sessionId: 's-1', connId: 'c-1', connected: false }), 'open');
});

test('a connection id is random for each connection', () => {
  const ids = new Set(Array.from({ length: 50 }, () => newConnectionId()));
  assert.equal(ids.size, 50);
  for (const id of ids) assert.match(id, /^[A-Za-z0-9_-]{20,}$/);
});

test('a missing signature is refused', async () => {
  const k = await keys();
  const o = await signed(k);
  await expectRefused(
    verifySdpMessage({ keys: k, ...o, sdpSig: '', selfActor: 'ben', expectOfferSig: null }),
    'SDP_SIGNATURE_MISSING',
    'no signature',
  );
});

test('the frame lock is skipped only when our side and the other side both say p2p', () => {
  assert.equal(sframeNeeded('p2p', 'p2p'), false);
  assert.equal(sframeNeeded('p2p', 'forwarded'), true, 'the other side claims a server passes video');
  assert.equal(sframeNeeded('forwarded', 'p2p'), true, 'our side is forwarded');
  assert.equal(sframeNeeded('forwarded', 'forwarded'), true);
});
