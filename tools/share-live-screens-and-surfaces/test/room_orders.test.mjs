import assert from 'node:assert/strict';
import { test } from 'node:test';
import { deferred, event, peer, settle, snapshot, viewer } from './room_connections.test.mjs';

// Three real viewer event loops. The simulated signal server can lose an offer
// even after reporting delivery. Only a description applied by the receiving
// peer changes its observed tracks. A sender's own track list is not proof.
const outbound = ['local offer', 'sign offer', 'prove offer', 'offer post', 'verify answer', 'check answer', 'remote answer', 'flush ice'];
const boundaries = [...outbound, 'relay', 'verify offer', 'check offer', 'remote offer', 'local answer', 'sign answer', 'prove answer', 'answer post', 'snapshot read'];
const interruptions = ['departure', 'replacement', 'stream loss', 'snapshot', 'repeat', 'acl', 'collision', 'lost answer', 'removal', 'room closed'];

const combinations = boundaries.length * interruptions.length * 2;

async function call(seed, coverage, scenario) {
  let state = seed, version = 0, serial = 0;
  function pick(list) {
    state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
    return list[Math.floor(state / 4294967296 * list.length)];
  }
  const room = new Map(), history = [], trace = [];
  const active = () => [...room.values()];
  const roster = () => active().map(p => p.self);
  const send = (p, name, data) => p.streams.at(-1).send(event(name, data));
  const open = p => p.pcs.filter(pc => pc.connectionState !== 'closed');
  let lose, interrupt, dropAnswer;
  const signatures = new Map();
  function pause(page, remote, stage) {
    if (interrupt?.page !== page || interrupt.stage !== stage || interrupt.remote.session_id !== remote?.session_id) return;
    const { gate } = interrupt;
    interrupt = null;
    trace.push('pause ' + stage + ' at ' + page.self.actor_id);
    return gate.promise;
  }
  async function join(id, { clock, hidden, beforeAnnounce } = {}) {
    const old = room.get(id);
    if (old) {
      history.push(old.self);
      send(old, 'room.revoked', {});
      await settle();
      room.delete(id);
    }
    const self = { ...peer(id, id + ++version), joined_at: clock ?? version };
    trace.push('join ' + self.session_id);
    const page = viewer({
      self, peers: roster(), keyed: true,
      async sign({ direction, toActor }) {
        await pause(page, room.get(toActor)?.self, 'sign ' + direction);
        const sig = 'sig-' + ++serial;
        signatures.set(sig, { direction, toActor });
        return { sdp_sig: sig };
      },
      async proof(_key, _room, sig) {
        const { direction, toActor } = signatures.get(sig);
        await pause(page, room.get(toActor)?.self, 'prove ' + direction);
        return {};
      },
      async verify({ fromActor, direction, expectOfferSig, offerSig }) {
        await pause(page, room.get(fromActor)?.self, 'verify ' + direction);
        if (direction === 'answer' && expectOfferSig !== offerSig) throw new Error('obsolete answer');
        return { kind: 'p2p' };
      },
      async checkProof({ message }) {
        await pause(page, room.get(message.from_actor)?.self, 'check ' + message.sdp.type);
      },
      describe: (_, tracks) => JSON.stringify({ self, tracks }),
      onIceAdd(_candidate, pc) { return pause(page, pc.source, 'flush ice'); },
      onLocalDesc(pc) {
        const type = pc.signalingState === 'have-remote-offer' ? 'local answer' : 'local offer';
        return pause(page, pc.source, type);
      },
      async onRemoteDesc(desc, pc) {
        const remote = JSON.parse(desc.sdp);
        // ICE can connect while the browser is applying the first answer.
        if (desc.type === 'answer') pc.connectionState = 'connected';
        await pause(page, remote.self, 'remote ' + desc.type);
        if (pc.connectionState === 'closed') return;
        pc.source = remote.self;
        pc.received = remote.tracks;
        pc.connectionState = 'connected';
      },
      async onPost(kind, body) {
        if (kind === 'snapshot') {
          await pause(page, interrupt?.remote, 'snapshot read');
          const value = snapshot(...roster());
          return { ok: true, json: async () => ({ snapshot: value }) };
        }
        if (!['offer', 'answer'].includes(kind)) return;
        const dest = room.get(body.to_actor);
        await pause(page, dest?.self, kind + ' post');
        if (kind === 'answer' && dropAnswer === dest) {
          trace.push('lost answer from ' + id);
          dropAnswer = null;
          return;
        }
        if (!dest || dest.offline || room.get(body.to_actor) !== dest || room.get(id) !== page) return;
        if (kind === 'offer' && lose === dest) {
          trace.push('lost ' + id + ' to ' + dest.self.actor_id);
          lose = undefined;
          return;
        }
        send(dest, 'webrtc.' + kind, { ...body, from_actor: id, from_session: self.session_id });
      },
    });
    page.tracks = [];
    room.set(id, page);
    await settle();
    send(page, 'room.snapshot', snapshot(...roster()));
    beforeAnnounce?.(self);
    for (const other of active()) if (other !== page && other !== hidden) send(other, 'peer.joined', { peer: self });
  }
  async function flush() {
    for (let tick = 0; tick < 12; tick++) {
      await settle();
      let work = false;
      for (const page of active()) {
        for (const pc of open(page)) {
          if (!pc.needed || pc.signalingState !== 'stable') continue;
          pc.needed = false;
          pc.onnegotiationneeded();
          work = true;
        }
      }
      if (!work) return;
    }
    assert.fail('negotiation failed to settle');
  }
  async function leave(page) {
    const id = page.self.actor_id;
    trace.push('leave ' + id);
    room.delete(id);
    send(page, 'room.revoked', {});
    for (const other of active()) send(other, 'peer.left', page.self);
    await settle();
    for (const other of active()) for (const pc of open(other)) if (pc.source?.actor_id === id) {
      pc.connectionState = 'disconnected';
      pc.onconnectionstatechange();
    }
  }
  async function add(page) {
    const mic = !page.tracks.includes('microphone') && (page.tracks.length || pick([true, false]));
    trace.push((mic ? 'mic ' : 'share ') + page.self.actor_id);
    page.tracks.push(...(mic ? ['microphone'] : ['picture', 'tab']));
    await page.element(mic ? 'btnVoiceDesktop' : 'btnShareSurface').onclick();
    if (!mic) page.runTimer(undefined);
    await flush();
  }
  async function outage(page, source) {
    trace.push('stream down ' + page.self.actor_id);
    page.streams.at(-1).eof();
    lose = page;
    await add(source);
    lose = undefined;
    for (const other of active()) if (other !== page) send(other, 'peer.left', page.self);
    await settle();
    if (pick([true, false])) while (source.hasTimer(6000)) source.runTimer(6000);
    page.runTimer(Math.min(250 * 2 ** (page.streams.length - 1), 4000));
    await settle();
    send(page, 'room.snapshot', snapshot(...roster()));
    for (const other of active()) if (other !== page) send(other, 'peer.joined', { peer: page.self });
  }
  // Interrupt one real exchange between two randomly chosen pages. The third
  // also negotiates the new tracks and must remain connected throughout.
  async function interruptExchange() {
    const source = pick(active());
    const slot = scenario;
    const stage = boundaries[slot % boundaries.length];
    const initialIce = stage === 'flush ice';
    const target = initialIce ? null : pick(active().filter(p => p !== source));
    const reason = interruptions[Math.floor(slot / boundaries.length) % interruptions.length];
    const early = slot >= boundaries.length * interruptions.length;
    const page = outbound.includes(stage) ? source : target;
    const gate = deferred();
    if (initialIce) await startWithTrack(page, stage, gate);
    const other = initialIce ? room.get('c') : page === source ? target : source;
    if (!initialIce) interrupt = { stage, page, remote: other.self, gate };
    if (stage === 'relay') {
      page.expireCredentials();
      page.setCredentials(async () => {
        await pause(page, other.self, 'relay');
        return { ok: true, json: async () => ({ ice_servers: [], ttl_seconds: 600 }) };
      });
    }
    if (stage === 'snapshot read') {
      send(page, 'peer.joined', { peer: { ...other.self, session_id: 'older', joined_at: -1 } });
    }
    if (!initialIce) await add(source);
    assert.equal(interrupt, null, stage + ' was never reached');
    trace.push(reason + ' ' + (reason === 'stream loss' ? page : other).self.actor_id + (early ? ' retry before release' : ''));
    coverage.add([stage, reason, early].join('/'));
    if (reason === 'room closed') {
      for (const member of active()) send(member, 'room.revoked', {});
      await settle();
      gate.resolve();
      await flush();
      for (const member of active()) assert.equal(open(member).length, 0);
      room.clear();
      return;
    } else if (reason === 'removal') {
      room.delete(other.self.actor_id);
      send(other, 'room.revoked', {});
      for (const member of active()) send(member, 'acl.updated', { actor_id: other.self.actor_id, revoked: true });
    } else if (reason === 'replacement') {
      await join(other.self.actor_id);
    } else if (reason === 'departure') {
      send(page, 'peer.left', other.self);
    } else if (reason === 'acl') {
      send(page, 'acl.updated', { actor_id: other.self.actor_id, acl_mode: 'view' });
    } else if (reason === 'snapshot') {
      send(page, 'room.snapshot', snapshot(...roster()));
    } else if (reason === 'repeat') {
      send(page, 'peer.joined', { peer: other.self });
    } else if (reason === 'collision') {
      await add(target ?? other);
    } else if (reason === 'lost answer') {
      // Lose one answer in a concurrent exchange even if the paused one
      // has already reached its last step.
      dropAnswer = active().find(p => p !== source && p !== target);
      await add(dropAnswer);
      assert.ok(!dropAnswer, 'an answer must actually be lost');
    } else {
      page.offline = true;
      page.streams.at(-1).eof();
      for (const p of active()) if (p !== page) send(p, 'peer.left', page.self);
    }
    await flush();
    if (!early) {
      gate.resolve();
      await flush();
    }
    if (reason === 'departure') {
      send(page, 'peer.joined', { peer: other.self });
    } else if (reason === 'stream loss') {
      page.runTimer(250);
      await settle();
      page.offline = false;
      send(page, 'room.snapshot', snapshot(...roster()));
      for (const p of active()) if (p !== page) send(p, 'peer.joined', { peer: page.self });
    }
    await flush();
    // Sometimes the retry itself arrives before the interrupted operation finishes.
    if (early) {
      await retries();
      gate.resolve();
      await flush();
    }
    for (let i = 0; i < 3; i++) await retries();
  }
  // Start with a track that cannot be sent until the connection kind is
  // agreed. The initial answer has work to do even after signaling is stable.
  async function firstAnswer() {
    const page = pick(active());
    const gate = deferred();
    await startWithTrack(page, pick(['remote answer', 'flush ice']), gate);
    const remote = room.get('c').self;
    const viaSnapshot = pick([true, false]);
    trace.push('initial answer interrupted by ' + (viaSnapshot ? 'snapshot' : 'departure'));
    if (viaSnapshot) send(page, 'room.snapshot', snapshot(...roster().filter(p => p !== remote)));
    else send(page, 'peer.left', remote);
    await settle();
    gate.resolve();
    await flush();
    send(page, 'peer.joined', { peer: remote });
    await flush();
    await retries();
  }

  async function startWithTrack(page, stage, gate) {
    await add(page);
    await join('c', { beforeAnnounce(remote) {
      interrupt = { stage, page, remote, gate };
      if (stage === 'flush ice') send(page, 'peer.joined', { peer: remote });
      if (stage === 'flush ice') send(page, 'webrtc.ice', {
        from_actor: 'c', from_session: remote.session_id, candidate: { candidate: 'early' },
      });
    } });
    await flush();
    assert.equal(interrupt, null, 'first answer did not pause');
  }

  async function backwardsClock() {
    const page = pick([room.get('a'), room.get('b')]);
    const old = room.get('c').self;
    const gate = deferred();
    const reason = pick(['acl', 'departure', 'repeat', 'third visit']);
    trace.push('clock moved back during ' + reason);
    await join('c', { clock: -1, beforeAnnounce(remote) {
      interrupt = { page, remote, stage: 'snapshot read', gate };
    } });
    await flush();
    assert.equal(interrupt, null, 'clock change did not request the live roster');
    if (reason === 'acl') send(page, 'acl.updated', { actor_id: 'c', acl_mode: 'view' });
    if (reason === 'departure') send(page, 'peer.left', old);
    if (reason === 'repeat') send(page, 'peer.joined', { peer: old });
    if (reason === 'third visit') await join('c', { clock: -2, hidden: page });
    await settle();
    gate.resolve();
    await flush();
    await retries();
  }
  async function retries() {
    for (const p of active()) for (const delay of [300, 1500, 6000]) {
      if (p.hasTimer(delay)) p.runTimer(delay);
    }
    await flush();
  }
  async function reorderEvents() {
    for (let i = 0; i < 6; i++) {
      const page = pick(active());
      const source = pick(active().filter(p => p !== page && p.tracks.length < 3));
      const op = pick(['reload', 'leave', 'track', 'loss', 'loss', 'snapshot', 'repeat']);
      if (op === 'leave' && room.size > 2) await leave(page);
      else if (op === 'reload') await join(pick(['a', 'b', 'c']));
      else if (op === 'loss' && source) await outage(page, source);
      else if (op === 'track' && source) await add(source);
      else if (op === 'snapshot' && history.length) {
        const old = pick(history);
        trace.push('snapshot ' + old.session_id + ' at ' + page.self.actor_id);
        send(page, 'room.snapshot', snapshot(...roster().map(p => p.actor_id === old.actor_id && p !== page.self ? old : p)));
      } else if (source) send(page, 'peer.joined', { peer: source.self });
      await flush();
      await retries();
    }
  }
  try {
    const initial = scenario === 'initial answer' || boundaries[scenario % boundaries.length] === 'flush ice';
    const ids = initial ? ['a', 'b'] : ['a', 'b', 'c'];
    while (ids.length) {
      await join(ids.splice(pick(ids.map((_, i) => i)), 1)[0]);
      await flush();
    }
    if (scenario === 'initial answer') await firstAnswer();
    else if (scenario === 'clock') await backwardsClock();
    else if (coverage) await interruptExchange();
    else await reorderEvents();
    for (const p of active()) {
      for (const pc of open(p)) {
        assert.equal(pc.signalingState, 'stable', p.self.actor_id + ' with ' + pc.source?.actor_id + ' still ' + pc.signalingState);
      }
      const expected = active().filter(other => other !== p).map(other => [other.self.session_id, other.tracks.sort()]).sort();
      const actual = open(p).map(pc => [pc.source?.session_id, pc.received?.sort()]).sort();
      if (JSON.stringify(actual) !== JSON.stringify(expected)) {
        assert.fail(p.self.actor_id + ' received ' + JSON.stringify(actual) + ', expected ' + JSON.stringify(expected));
      }
    }
  } catch (err) {
    throw new Error('seed ' + seed + ' (' + trace.join(', ') + '): ' + err.message);
  }
}

test('three pages converge after reordered room events and lost offers', async t => {
  const failures = [];
  const runs = Number(process.env.XDIVE_ROOM_ORDERS || 2000);
  for (let i = 0; i < runs; i++) {
    try { await call((0x4150b9 + Math.imul(i, 2654435761)) >>> 0); }
    catch (err) { failures.push(err.message); }
  }
  t.diagnostic(runs + ' orders, ' + failures.length + ' failures');
  assert.equal(failures.length, 0, [...new Set([
    failures.find(f => f.includes('snapshot ') && !f.includes('lost ')),
    failures.find(f => f.includes('lost ') && !f.includes('snapshot ')),
    ...failures.slice(0, 6),
  ])].filter(Boolean).join('\n'));
});

test('three pages converge when room events interrupt negotiation', async t => {
  const coverage = new Set(), failures = [];
  const runs = Number(process.env.XDIVE_ROOM_ORDERS || 2000);
  for (let i = 0; i < runs; i++) {
    try { await call((0xb6143 + Math.imul(i, 2654435761)) >>> 0, coverage, (i * 73) % combinations); }
    catch (err) { failures.push(err.message); }
  }
  t.diagnostic(runs + ' interruptions across ' + coverage.size + ' combinations, ' + failures.length + ' failures');
  if (runs >= combinations) assert.equal(coverage.size, combinations);
  assert.equal(failures.length, 0, [...new Set([failures.find(f => f.includes('pause remote offer') && f.includes('departure')), ...failures.slice(0, 8)])].filter(Boolean).join('\n'));
});

for (const scenario of ['initial answer', 'clock']) {
  test('three pages recover after an interrupted ' + scenario, async t => {
    const failures = [];
    const runs = Number(process.env.XDIVE_ROOM_RACES || 128);
    for (let i = 0; i < runs; i++) {
      try { await call((0x57101 + Math.imul(i, 2654435761)) >>> 0, null, scenario); }
      catch (err) { failures.push(err.message); }
    }
    t.diagnostic(runs + ' ' + scenario + ' interruptions, ' + failures.length + ' failures');
    assert.equal(failures.length, 0, failures.slice(0, 6).join('\n'));
  });
}
