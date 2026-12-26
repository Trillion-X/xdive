// Build the pages first. The same build bundles sound.ts alone for the offline measurements.
import { after, before, describe, it } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';

const built = fileURLToPath(new URL('../show/built/', import.meta.url));
const folder = fileURLToPath(new URL('../show/screen-layer-host/sounds/', import.meta.url));
const names = JSON.parse(fs.readFileSync(path.join(folder, 'where-they-come-from.json'))).map((row) => row.name);
const takes = Object.fromEntries(names.map((name) => [name, fs.readFileSync(path.join(folder, name + '.mp3'))]));
const files = Object.fromEntries(names.map((name) => [name, 'data:audio/mpeg;base64,' + takes[name].toString('base64')]));
const chromium = [process.env.XDIVE_PLAYWRIGHT_FROM && path.resolve(process.env.XDIVE_PLAYWRIGHT_FROM), import.meta.url]
  .filter(Boolean).map((from) => {
    try { return createRequire(from)('playwright-core').chromium; } catch { return null; }
  }).find(Boolean);

it('packs small recordings, and says where each one comes from', () => {
  assert.deepEqual(fs.readdirSync(folder).filter((file) => file.endsWith('.mp3')).sort(), names.map((name) => name + '.mp3').sort());
  assert.ok(Object.values(takes).reduce((total, take) => total + take.length, 0) < 170000);
});

async function measure(files) {
  // K weighting at 48 kHz. Sum both channels in 400 ms blocks, 100 ms apart (BS.1770).
  const db = (power) => 10 * Math.log10(Math.max(1e-15, power));
  const mean = (a) => a.reduce((sum, v) => sum + v, 0) / a.length;
  function filter(samples, b0, b1, b2, a1, a2) {
    let v1 = 0, v2 = 0;
    return samples.map((x) => {
      const v = x - a1 * v1 - a2 * v2;
      const y = b0 * v + b1 * v1 + b2 * v2;
      v2 = v1;
      v1 = v;
      return y;
    });
  }
  function lufs(channels) {
    const power = new Float64Array(channels[0].length);
    for (const channel of channels) {
      const high = filter(channel, 1.53512486, -2.69169619, 1.19839281, -1.69065929, 0.73248077);
      const weighted = filter(high, 1, -2, 1, -1.99004745, 0.99007225);
      weighted.forEach((x, i) => { power[i] += x * x; });
    }
    const blocks = [];
    for (let i = 0; i + 19200 <= power.length; i += 4800) {
      const p = mean(power.subarray(i, i + 19200));
      if (db(p) - 0.691 > -70) blocks.push(p);
    }
    const gate = mean(blocks) / 10;
    return db(mean(blocks.filter((p) => p >= gate))) - 0.691;
  }

  async function line(speed, { paper = true, x = innerWidth / 2, seconds = 2, name = 'brush-753284-12020', fixed = true } = {}) {
    const ctx = new OfflineAudioContext(2, 48000 * (seconds + 0.25), 48000);
    const ear = new Sound.Ear(files, () => ctx);
    ear.setLoudness(1);
    const row = { rub: [name], touch: ['dry-brush-touch-1'] };
    await ear.ready(row);
    const random = Math.random;
    // Hold the recording, offset and hand steady when comparing speeds.
    if (fixed) Math.random = () => 0.5;
    ear.down(row, { x, y: 0, at: 0, paper });
    Math.random = random;
    const steps = Array.from({ length: seconds * 100 }, (_, i) => ctx.suspend((i + 1) / 100));
    const done = ctx.startRendering();
    for (const [i, stopped] of steps.entries()) {
      await stopped;
      const at = 1000 * ctx.currentTime;
      ear.move([{ x, y: at * speed, at }]);
      await ctx.resume();
    }
    const output = await done;
    const channels = [0, 1].map((i) => output.getChannelData(i));
    const [left, right] = channels.map((ch) => ch.subarray(0, seconds * 48000));
    const energy = (samples) => mean(samples.map((v) => v * v));
    const step = energy(left.map((v, i) => v - (left[i - 1] ?? 0)));
    const tail = channels.map((ch) => ch.subarray((seconds + 0.12) * 48000));
    return {
      loud: lufs([left, right]), bright: db(step / energy(left)), balance: db(energy(left) / energy(right)),
      onset: left.findIndex((v) => Math.abs(v) > 0.0002) / 48, still: db(Math.max(...tail.map(energy))), left,
    };
  }

  const quick = await line(3);
  const slow = await line(0.35);
  const bare = await line(3, { paper: false });
  const edge = await line(3, { x: 0 });
  const other = await line(3, { fixed: false });
  const again = await line(3, { fixed: false });
  const different = other.left.some((v, i) => v !== again.left[i]);
  // A steady hand hears steady paper, for ten seconds and over every seam. Real rubbing is many short strokes with gaps: one long
  // stroke of yours would sound like five.
  const [levels, sways] = [[], []];
  for (const name of Object.keys(files).filter((n) => /^(brush|hand|rubber)-/.test(n))) {
    const { left, loud } = await line(3, { name, seconds: 10 });
    const parts = [];
    for (let i = 12000; i + 2400 <= 480000; i += 600) parts.push(db(mean(left.subarray(i, i + 2400).map((v) => v * v))));
    parts.sort((a, b) => a - b);
    const middle = parts[parts.length >> 1];
    levels.push(loud);
    sways.push(parts[0] - middle, parts.at(-1) - middle);
  }
  return {
    levels, sways, quick: quick.loud, slow: slow.loud, bare: bare.loud, bright: quick.bright, dull: slow.bright, bareBright: bare.bright,
    balance: edge.balance, still: quick.still, onset: quick.onset, different,
  };
}

let browser;
const address = 'http://127.0.0.1:9/';

async function open(t, { loudness, sheet, broken, away } = {}) {
  const page = await browser.newPage({ viewport: { width: 1200, height: 800 }, reducedMotion: 'reduce' });
  const errors = [];
  page.on('pageerror', (e) => errors.push(e.message));
  t.after(async () => { await page.close(); assert.deepEqual(errors, []); });
  page.setDefaultTimeout(5000);
  await page.addInitScript(({ files, loudness, broken }) => {
    window.__xdiveInitialLoudness = loudness;
    window.WebSocket = class extends EventTarget { close() {} };
    window.opened = 0;
    window.recordings = Object.keys(files).length;
    window.played = [];
    window.decoded = new Map();
    const unpack = BaseAudioContext.prototype.decodeAudioData;
    BaseAudioContext.prototype.decodeAudioData = async function (bytes) {
      const address = 'data:audio/mpeg;base64,' + btoa(String.fromCharCode(...new Uint8Array(bytes)));
      const buffer = await unpack.call(this, bytes);
      window.decoded.set(buffer, Object.keys(files).find((key) => files[key] === address));
      return buffer;
    };
    window.AudioContext = class extends AudioContext {
      constructor(options) {
        if (broken) throw Error('No audio device');
        super(options);
        window.opened++;
        window.card = this;
      }
      createGain() {
        const gain = super.createGain();
        window.master ??= gain;
        const change = gain.gain.setTargetAtTime.bind(gain.gain);
        gain.gain.setTargetAtTime = (value, ...args) => {
          if (value > 0 && gain !== window.master) window.swelled = true;
          return change(value, ...args);
        };
        return gain;
      }
      createBufferSource() {
        const node = super.createBufferSource();
        const start = node.start.bind(node);
        const stop = node.stop.bind(node);
        const record = { stopped: false };
        node.start = (...args) => {
          // A loop has a new buffer. Match a piece of it beyond the crossfade.
          const at = Math.round(node.buffer.sampleRate * 0.3);
          const sample = node.buffer.getChannelData(0)[at];
          record.name = window.decoded.get(node.buffer) ?? [...window.decoded].find(([b]) =>
            b.getChannelData(0)[at + Math.round(node.buffer.sampleRate * 0.05)] === sample)?.[1];
          record.loop = node.loop;
          window.played.push(record);
          return start(...args);
        };
        node.stop = (...args) => { record.stopped = true; return stop(...args); };
        return node;
      }
    };
  }, { files, loudness, broken });
  await page.route(address + '**', (route) => {
    const name = new URL(route.request().url()).pathname.slice(1);
    if (name.startsWith('api/')) return route.fulfill({ json: { operations: [], items: [] } });
    return route.fulfill({ path: path.join(built, name) });
  });
  await page.goto(address + (sheet ? 'sheet.html' : `screen-layer-host.html?interactive=${away ? 0 : 1}`));
  if (sheet) assert.equal(await page.evaluate(() => window.opened), 0);
  if (sheet) await page.evaluate(() => window.xdiveSheet.show({ lines: document.createElement('canvas').toDataURL(), first: null }));
  else await page.waitForFunction(() => window.xdiveLayerBridge);
  if (loudness && !broken) await page.waitForFunction(() => window.decoded.size === window.recordings);
  return page;
}

async function stroke(page, end = 'lift') {
  await page.mouse.move(240, 200);
  await page.mouse.down();
  await page.mouse.move(540, 250, { steps: 4 });
  if (end === 'cancel') await page.evaluate(() => {
    const viewport = document.querySelector('[data-tool-mode]');
    viewport.dispatchEvent(new PointerEvent('pointercancel', { pointerId: 1 }));
  });
  if (end === 'away') await page.evaluate(() => window.xdiveLayerBridge.setInteractive(false));
  const beforeLift = await page.evaluate(() => window.played.at(-1)?.stopped);
  await page.mouse.up();
  return beforeLift;
}

describe('The brush can be heard', { skip: !chromium && 'set XDIVE_PLAYWRIGHT_FROM to a package.json that resolves playwright-core' }, () => {
  before(async () => { browser = await chromium.launch(); });
  after(() => browser?.close());

  it('follows the hand, and nothing but the hand makes it louder or quieter', async (t) => {
    const page = await browser.newPage();
    t.after(() => page.close());
    await page.addScriptTag({ path: fileURLToPath(new URL('../.scratch/sound.js', import.meta.url)) });
    const m = await page.evaluate(measure, files);
    const summary = Object.entries(m).map(([key, v]) =>
      key + ' ' + [v].flat().map((n) => typeof n === 'number' ? n.toFixed(2) : n).join('/')).join(', ');
    await t.test(summary, () => assert.ok(m.different));
    for (const level of m.levels) assert.ok(Math.abs(level + 32) < 2);
    assert.ok(m.quick - m.slow >= 6 && m.bright > m.dull);
    assert.ok(Math.abs(m.quick - m.bare - 6) < 2 && m.bright > m.bareBright);
    assert.ok(m.still < -70 && m.balance > 6);
    assert.ok(m.onset >= 0 && m.onset < 5);
    assert.ok(m.sways.every((sway) => Math.abs(sway) < 3));
  });

  it('draws without opening sound at zero, by default, or with a broken sound card', async (t) => {
    for (const options of [{}, { loudness: 0 }, { loudness: 1, broken: true }]) {
      const page = await open(t, options);
      await stroke(page);
      assert.equal(await page.evaluate(() => window.opened), 0);
      assert.equal(await page.locator('g[data-mark-ref]').count(), 1);
    }
  });

  it('opens no sound card before the pen is out', async (t) => {
    const page = await open(t, { loudness: 1, away: true });
    assert.equal(await page.evaluate(() => window.opened), 0);
    await page.evaluate(() => window.xdiveLayerBridge.setInteractive(true));
    assert.equal(await page.evaluate(() => window.opened), 1);
  });

  it('starts one touch and one rub, and ends the rub every way a line ends', async (t) => {
    const page = await open(t);
    await page.evaluate(() => window.xdiveLayerBridge.setLoudness(1));
    await page.waitForFunction(() => window.decoded.size === window.recordings);
    for (const end of ['lift', 'cancel', 'away']) {
      assert.equal(await stroke(page, end), end !== 'lift');
      const played = await page.evaluate(() => window.played.splice(0));
      assert.equal(played.length, 2);
      assert.match(played[0].name, /^dry-brush-touch-/);
      assert.match(played[1].name, /^brush-/);
      assert.ok(!played[0].loop && played[1].loop && played[1].stopped);
    }
  });

  it('hears a turn back between two frames without preparing anything under the pointer', async (t) => {
    const page = await open(t, { loudness: 1 });
    const result = await page.evaluate(() => {
      const target = document.querySelector('[data-tool-mode]');
      const point = (type, clientX) => new PointerEvent(type, { clientX, clientY: 201, pointerId: 42 });
      let prepared = 0;
      for (const [on, key] of [[AudioContext, 'createGain'], [AudioContext, 'createBufferSource'], [BaseAudioContext, 'decodeAudioData']]) {
        const work = on.prototype[key];
        on.prototype[key] = function (...args) { prepared++; return work.apply(this, args); };
      }
      target.dispatchEvent(point('pointerdown', 200));
      const move = point('pointermove', 200);
      move.getCoalescedEvents = () => [point('pointermove', 380), point('pointermove', 200)];
      target.dispatchEvent(move);
      target.dispatchEvent(point('pointerup', 200));
      return { prepared, sounded: window.swelled };
    });
    assert.deepEqual(result, { prepared: 0, sounded: true });
  });

  it('mutes and returns in the middle of one rub without a second touch', async (t) => {
    const page = await open(t, { loudness: 1 });
    await page.mouse.move(200, 210);
    await page.mouse.down();
    for (const level of [0, 0.7]) {
      await page.evaluate((loudness) => window.xdiveLayerBridge.setLoudness(loudness), level);
      await page.mouse.move(300 + level * 300, 215, { steps: 4 });
      await page.waitForFunction((expected) => Math.abs(window.master.gain.value - expected) < 0.001, level);
    }
    assert.equal(await page.evaluate(() => window.played.length), 2);
    await page.mouse.up();
  });

  it('stays closed if the pen was put away during a call', async (t) => {
    const page = await open(t, { loudness: 0 });
    await page.keyboard.press('Escape');
    await page.evaluate(() => window.xdiveLayerBridge.setLoudness(1));
    await page.waitForFunction(() => window.decoded.size === window.recordings);
    assert.equal(await page.evaluate(() => window.opened), 0);
  });

  it('hears a line begun during a call after an earlier line, without replaying the touch', async (t) => {
    const page = await open(t, { loudness: 1 });
    await stroke(page);
    await page.evaluate(() => {
      window.played.length = 0;
      window.xdiveLayerBridge.setLoudness(0);
    });
    await page.mouse.down();
    await page.mouse.move(600, 300);
    await page.evaluate(() => window.xdiveLayerBridge.setLoudness(1));
    await page.mouse.move(700, 330);
    await page.mouse.up();
    assert.deepEqual(await page.evaluate(() => window.played.map((p) => [p.loop, p.stopped])), [[true, true]]);
  });

  for (const end of ['pagehide', 'lostpointercapture', 'pointerdown', 'state']) {
    it('lets the next pen draw after ' + end + ' without a lift, and keeps the line unless the pen is put away', async (t) => {
      const page = await open(t, { loudness: 1 });
      const result = await page.evaluate((end) => {
        const target = document.querySelector('[data-tool-mode]');
        const point = (type, pointerId) => target.dispatchEvent(new PointerEvent(type, { clientX: 250, clientY: 200, pointerId }));
        point('pointerdown', 51);
        point('pointerdown', 52);
        point('pointercancel', 52);
        const before = window.played.at(-1).stopped;
        if (end === 'state') {
          window.xdiveLayerBridge.setState({ interactive: false });
          window.xdiveLayerBridge.setState({ interactive: true });
        } else if (end === 'pagehide') window.dispatchEvent(new Event(end));
        else point(end, 51);
        const first = window.played.filter((p) => p.loop)[0].stopped;
        const next = end === 'pointerdown' ? 51 : 52;
        if (next === 52) point('pointerdown', next);
        point('pointerup', next);
        return [before, first, window.played.filter((p) => p.loop && p.stopped).length, document.querySelectorAll('g[data-mark-ref]').length];
      }, end);
      assert.deepEqual(result, [false, true, 2, end === 'state' ? 1 : 2]);
    });
  }

  it('goes on with your line and its sound when another window comes to the front', async (t) => {
    const page = await open(t, { loudness: 1 });
    await page.mouse.move(200, 200);
    await page.mouse.down();
    await page.mouse.move(300, 220, { steps: 4 });
    await page.evaluate(() => window.dispatchEvent(new Event('blur')));
    assert.equal(await page.evaluate(() => window.played.at(-1).stopped), false);
    await page.mouse.move(700, 260, { steps: 8 });
    await page.mouse.up();
    const lines = page.locator('g[data-mark-ref]');
    assert.equal(await lines.count(), 1);
    assert.ok(await lines.first().evaluate((g) => g.getBBox().width) >= 490);
  });

  it('keeps a sheet rubbed away during a call quiet until it comes back', async (t) => {
    const page = await open(t, { loudness: 0, sheet: true });
    await page.mouse.click(200, 200);
    await page.keyboard.press('Enter');
    await page.evaluate(() => window.xdiveSheet.setLoudness(1));
    await page.waitForFunction(() => window.decoded.size === window.recordings);
    assert.equal(await page.evaluate(() => window.opened), 0);
    await page.evaluate(() => window.xdiveSheet.cover());
    assert.equal(await page.evaluate(() => window.opened), 1);
  });

  it('goes on rubbing a sheet free when another window comes to the front', async (t) => {
    const page = await open(t, { loudness: 1, sheet: true });
    await page.mouse.move(200, 200);
    await page.mouse.down();
    await page.evaluate(() => window.dispatchEvent(new Event('blur')));
    assert.equal(await page.evaluate(() => window.played.at(-1).stopped), false);
    await page.evaluate(() => window.dispatchEvent(new Event('pagehide')));
    assert.equal(await page.evaluate(() => window.played.at(-1).stopped), true);
  });

  it('wakes a device suspended in the middle of a line', async (t) => {
    const page = await open(t, { loudness: 1 });
    await page.mouse.move(200, 200);
    await page.mouse.down();
    await page.waitForFunction(() => window.card.state === 'running');
    await page.evaluate(() => window.card.suspend());
    await page.waitForFunction(() => window.card.state === 'suspended');
    await page.mouse.move(500, 220, { steps: 4 });
    await page.waitForFunction(() => window.card.state === 'running');
    await page.mouse.up();
  });

  it('leaves no loops or timers after ten thousand strokes and a rest', async (t) => {
    const page = await browser.newPage();
    t.after(() => page.close());
    await page.addScriptTag({ path: fileURLToPath(new URL('../.scratch/sound.js', import.meta.url)) });
    const result = await page.evaluate(async (files) => {
      const timers = new Map();
      let tick = 0, loops = 0, started = 0, made = 0, peak = 0;
      window.setTimeout = (call, delay) => {
        timers.set(++tick, { call, delay });
        peak = Math.max(peak, timers.size);
        return tick;
      };
      window.clearTimeout = (id) => timers.delete(id);
      const run = (until) => {
        for (const [id, { call, delay }] of timers) if (delay <= until && timers.delete(id)) call();
      };
      const param = { setTargetAtTime() {}, cancelScheduledValues() {} };
      const node = { connect(other) { return other; }, gain: param, frequency: param, pan: param, Q: param };
      window.AudioContext = class {
        currentTime = 0;
        state = 'running';
        createGain() { return node; }
        createBiquadFilter() { return node; }
        createStereoPanner() { return node; }
        createBufferSource() {
          made++;
          return { ...node, playbackRate: param, start() { if (this.loop) { loops++; started++; } }, stop() { loops--; } };
        }
        async suspend() { this.state = 'suspended'; }
        async resume() { this.state = 'running'; }
      };
      const card = new AudioContext();
      const ear = new Sound.Ear(files, () => card);
      const row = { rub: ['brush-753284-12020'], touch: ['dry-brush-touch-1'] };
      ear.setLoudness(1);
      await ear.ready(row);
      for (let n = 0; n < 10000; n++) {
        ear.down(row, { x: 0, y: 0 });
        ear.move([{ x: 40, y: 10, at: 20 }]);
        ear.lift();
        run(0);
      }
      run(3600000);
      return { started, loops, spare: made - started * 2, peak, left: timers.size, state: card.state };
    }, files);
    assert.deepEqual(result, { started: 10000, loops: 0, spare: 4, peak: 3, left: 0, state: 'suspended' });
  });

  it('draws again after the audio device closes', async (t) => {
    const page = await open(t, { loudness: 1 });
    await page.evaluate(() => window.card.close());
    await stroke(page);
    assert.equal(await page.locator('g[data-mark-ref]').count(), 1);
    assert.equal(await page.evaluate(() => window.card.state), 'running');
  });

  it('keeps drawing when a recording is unreadable', async (t) => {
    const page = await open(t, { loudness: 1 });
    await page.evaluate(() => window.xdiveLayerBridge.pushTool({
      id: 'tool:quiet', label: 'Quiet', body: { brush: { grain: 0.5 }, sound: { rub: ['data:audio/mpeg;base64,broken!'] } },
    }));
    await stroke(page);
    assert.equal(await page.locator('g[data-mark-ref]').count(), 1);
    assert.equal(await page.evaluate(() => window.played.length), 0);
  });

  it('gives the rubber its own sound and leaves the pen quiet', async (t) => {
    const page = await open(t, { loudness: 1 });
    for (const tool of ['draw', 'erase']) {
      await page.click('[data-testid="open-pens"]');
      await page.click(`[data-tool-id="tool:${tool}"]`);
      await page.click('[data-testid="open-pens"]');
      await stroke(page);
    }
    const played = await page.evaluate(() => window.played);
    assert.equal(played.length, 1);
    assert.match(played[0].name, /^rubber-/);
    assert.ok(played[0].stopped);
  });

  it('plays a brush row with a local recording and an audio address', async (t) => {
    const page = await open(t, { loudness: 1 });
    await page.evaluate((touch) => window.xdiveLayerBridge.pushTool({
      id: 'tool:custom', label: 'Custom', body: { brush: { grain: 0.5 }, sound: { rub: ['hand-331989'], touch: [touch] } },
    }), files['paper-goes-1']);
    await page.waitForFunction(() => window.decoded.size === window.recordings + 1);
    await stroke(page);
    assert.deepEqual(await page.evaluate(() => window.played.map((p) => p.name)), ['paper-goes-1', 'hand-331989']);
  });

  it('slides the sheet in, rubs it free and takes it away', async (t) => {
    const page = await open(t, { loudness: 1, sheet: true });
    const slide = await page.evaluate(() => {
      window.played.length = 0;
      window.xdiveSheet.cover();
      return window.played.splice(0);
    });
    assert.ok(slide.length === 1 && slide[0].name.startsWith('paper-slides-in-'), 'Cover played ' + JSON.stringify(slide));
    await stroke(page);
    await page.keyboard.press('Enter');
    const played = await page.evaluate(() => window.played);
    assert.ok(played.at(-1)?.name.startsWith('paper-goes-'), 'Slide off played ' + JSON.stringify(played));
    assert.ok(played.length > 1 && played.slice(0, -1).every((p) => p.name.startsWith('hand-') && p.stopped));
  });
});
