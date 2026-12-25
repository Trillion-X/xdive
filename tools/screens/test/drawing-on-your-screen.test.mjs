// tools/screens/test/drawing-on-your-screen.test.mjs
//
// Draws, erases, moves, clears and takes back like a person, with a real pointer in a real browser, against a pretended
// service that can be away for a while. It opens the built page, so build it first
// (do-work/build-screen-layer-host.mjs).
//
// Chromium is driven through playwright-core: set XDIVE_PLAYWRIGHT_FROM to a package.json that can resolve it. Without
// it these tests are skipped.

import { after, before, describe, it } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';

const BUILT = fileURLToPath(new URL('../show/built/', import.meta.url));
const ADDRESS = 'http://127.0.0.1:9/';
const SCREEN = { width: 1200, height: 800 };

const chromium = [process.env.XDIVE_PLAYWRIGHT_FROM && path.resolve(process.env.XDIVE_PLAYWRIGHT_FROM), import.meta.url]
  .filter(Boolean)
  .map((from) => {
    try {
      return createRequire(from)('playwright-core').chromium;
    } catch {
      return null;
    }
  })
  .find(Boolean);

const byId = (id) => `[data-testid="${id}"]`;
const card = (id, more = '') => `.sl-item-card[data-item-id="${id}"] ${more}`.trim();
const note = (id, x, y, also = {}) => ({ id, kind: 'note', made_by: 'Kai', x, y, width: 220, height: 120, data: { text: id }, ...also });

let browser;

/** What the pretended service keeps. `away`: how many requests it doesn't answer. */
const emptyService = (also = {}) => ({ ops: [], items: [], posts: [], away: 0, ...also });

/** The drawing page of one screen, opened as the app opens it. */
async function open({ screen, service = emptyService(), query = '' } = {}) {
  const context = await browser.newContext({ viewport: SCREEN });
  const page = await context.newPage();
  page.setDefaultTimeout(5000);
  const broken = [];
  page.on('pageerror', (error) => broken.push(error.message));
  if (screen) await page.addInitScript((here) => { window.__xdiveScreen = here; }, screen);
  await page.addInitScript(() => {
    window.sockets = [];
    window.sentToSocket = [];
    window.WebSocket = class extends EventTarget {
      constructor() {
        super();
        this.readyState = 1;
        window.sockets.push(this);
      }
      send(text) {
        window.sentToSocket.push(text);
      }
      close() {}
    };
    window.WebSocket.OPEN = 1;
  });
  await page.route(`${ADDRESS}**`, async (route) => {
    const { pathname } = new URL(route.request().url());
    if (pathname === '/api/state') return route.fulfill({ json: { operations: service.ops, items: service.items } });
    if (pathname.startsWith('/api/')) {
      if (service.away > 0) {
        service.away -= 1;
        return route.abort();
      }
      const body = route.request().postDataJSON();
      service.posts.push([pathname, body]);
      if (pathname === '/api/marks') service.ops.push(body);
      return route.fulfill({ json: { ok: true } });
    }
    const file = path.join(BUILT, pathname.slice(1).replace('assets/', ''));
    return route.fulfill({ path: pathname !== '/' && fs.existsSync(file) ? file : path.join(BUILT, 'screen-layer-host.html') });
  });
  await page.goto(`${ADDRESS}screen-layer-host.html?interactive=1${query}`);
  await page.waitForFunction(() => window.xdiveLayerBridge);

  const panel = {
    page,
    service,
    press: (id) => page.click(byId(id)),
    keys: async (...all) => {
      for (const key of all) await page.keyboard.press(key);
    },
    count: (what) => page.locator(what).count(),
    lines: () => page.locator('g[data-mark-ref]').count(),
    state: (read) => page.evaluate(read),
    async cards() {
      const all = await page.evaluate(() => [...document.querySelectorAll('.sl-item-card')].map(({ dataset, style }) =>
        [dataset.itemId, ...[style.left, style.top, style.width].map((size) => Math.round(parseFloat(size)))]));
      return Object.fromEntries(all.map(([id, ...place]) => [id, place]));
    },
    async stroke(from, ...points) {
      await page.mouse.move(...from);
      await page.mouse.down();
      for (const point of points) await page.mouse.move(...point, { steps: 4 });
      await page.mouse.up();
    },
    async take(tool) {
      await panel.press('open-pens');
      await page.click(`[data-tool-id="tool:${tool}"]`);
      await panel.press('open-pens');
    },
    /** The service says what it has, as it does when the page connects again. */
    hear: (state) => page.evaluate((words) => window.sockets[0].dispatchEvent(new MessageEvent('message', { data: words })), JSON.stringify({ type: 'state', state })),
    async close() {
      await context.close();
      assert.deepEqual(broken, [], 'the page broke');
    },
  };
  return panel;
}

describe('Drawing on your screen', { concurrency: true, skip: !chromium && 'set XDIVE_PLAYWRIGHT_FROM to a package.json that resolves playwright-core' }, () => {
  before(async () => {
    browser = await chromium.launch();
  });
  after(() => browser?.close());

  it('takes a line back and puts it there again', async () => {
    const panel = await open();
    await panel.stroke([100, 100], [300, 100]);
    await panel.stroke([100, 200], [300, 200]);
    assert.equal(await panel.lines(), 2);
    await panel.press('mark-undo');
    assert.equal(await panel.lines(), 1);
    await panel.keys('Meta+z');
    assert.equal(await panel.lines(), 0);
    assert.ok(await panel.page.isDisabled(byId('mark-undo')), 'nothing left to take back');
    await panel.keys('Meta+Shift+z', 'Meta+Shift+z');
    assert.equal(await panel.lines(), 2);

    await panel.take('erase');
    await panel.stroke([200, 90], [200, 110]);
    assert.equal(await panel.lines(), 1);
    await panel.keys('Meta+z');
    assert.equal(await panel.lines(), 2);

    await panel.take('select-move');
    const start = () => panel.state(() => document.querySelector('g[data-mark-ref] path').getAttribute('d').split(' ').slice(0, 3).join(' '));
    const was = await start();
    await panel.stroke([200, 100], [260, 150]);
    assert.notEqual(await start(), was);
    await panel.keys('Meta+z');
    assert.equal(await start(), was);

    const { ops } = panel.service;
    assert.equal(new Set(ops.map((op) => op.id)).size, ops.length, 'each is kept once');
    assert.ok(ops.every((op, at) => at === 0 || op.sequence > ops[at - 1].sequence), 'and in order');
    assert.deepEqual(await panel.state(() => window.sentToSocket), [], 'the socket is not told a second time');
    await panel.close();
  });

  it('takes everything off, and all of it comes back', async () => {
    const panel = await open();
    await panel.page.evaluate((notes) => {
      for (const one of notes) window.xdiveLayerBridge.putItem(one);
      window.xdiveLayerBridge.linkItems('first', 'second', 'then');
    }, [note('first', 500, 300), note('second', 800, 300)]);
    await panel.stroke([100, 100], [300, 100]);
    const there = async () => [await panel.lines(), Object.keys(await panel.cards()).length, await panel.state(() => window.xdiveLayerBridge.getState().links.length)];
    await panel.press('mark-clear');
    assert.deepEqual(await there(), [0, 0, 0]);
    assert.ok(await panel.page.isDisabled(byId('mark-clear')));
    await panel.press('mark-undo');
    assert.deepEqual(await there(), [1, 2, 1]);
    await panel.close();
  });

  it('moves, resizes, talks about and removes a card', async () => {
    const panel = await open();
    await panel.page.evaluate((one) => window.xdiveLayerBridge.putItem(one), note('first', 500, 300));
    const place = async () => (await panel.cards()).first;
    await panel.stroke([560, 316], [660, 366]);
    assert.deepEqual(await place(), [600, 350, 220]);
    await panel.keys('Meta+z');
    assert.deepEqual(await place(), [500, 300, 220]);

    const corner = await panel.page.locator(card('first', '.sl-item-resize')).boundingBox();
    await panel.stroke([corner.x + 5, corner.y + 5], [corner.x + 65, corner.y + 45]);
    assert.deepEqual(await place(), [500, 300, 280]);
    await panel.keys('Meta+z');
    assert.deepEqual(await place(), [500, 300, 220]);

    await panel.stroke([520, 380], [640, 390]);
    assert.deepEqual([await panel.lines(), await place()], [1, [500, 300, 220]], 'a line drawn over a card leaves the card alone');

    await panel.page.hover(card('first'));
    await panel.page.click(card('first', byId('item-more')));
    await panel.press('item-comments-toggle');
    await panel.page.fill(byId('item-comment-input'), 'nice');
    await panel.keys('Enter');
    assert.deepEqual(await panel.page.locator('.sl-item-comment-row').allTextContents(), ['Younice']);
    await panel.page.click(card('first', byId('item-more')));
    assert.equal(await panel.count('.sl-item-more'), 0);

    await panel.page.hover(card('first'));
    await panel.page.click(card('first', byId('item-close')));
    assert.equal(await place(), undefined);
    await panel.keys('Meta+z');
    assert.deepEqual(await place(), [500, 300, 220]);
    await panel.close();
  });

  it('an AI that clears takes only its own things', async () => {
    const panel = await open();
    await panel.stroke([100, 100], [300, 100]);
    await panel.state(() => {
      for (const made_by of ['Kai', 'Juno']) window.xdiveLayerBridge.pushOperation({ op: 'add', kind: 'circle', center: [900, 600], radius: 30, made_by });
    });
    assert.equal(await panel.lines(), 3);
    await panel.state(() => window.xdiveLayerBridge.pushOperation({ op: 'clear', made_by: 'Kai' }));
    assert.deepEqual(await panel.state(() => window.xdiveLayerBridge.whose().filter((thing) => thing.kind === 'mark').map((thing) => thing.by).sort()), ['Juno', 'actor:human']);
    await panel.close();
  });

  it('never throws written words away', async () => {
    const panel = await open();
    await panel.take('text');
    const write = async (y, words) => {
      await panel.page.mouse.click(200, y);
      await panel.page.keyboard.type(words);
    };
    await write(200, 'one');
    await write(300, 'two');
    await panel.keys('Escape');
    await write(400, 'three');
    await panel.press('toolbar-done');
    assert.deepEqual(await panel.page.locator('g[data-mark-ref] text').allTextContents(), ['one', 'two', 'three']);
    await panel.close();
  });

  it('keeps your lines while the service is away, and when it comes back with an old list', async () => {
    const panel = await open({ service: emptyService({ away: 3 }) });
    await panel.stroke([100, 100], [300, 100]);
    await panel.stroke([100, 200], [300, 200]);
    await panel.hear({ operations: [], items: [] });
    assert.equal(await panel.lines(), 2);
    await panel.page.waitForFunction(() => window.xdiveLayerBridge.unsaved().length === 0);
    assert.deepEqual(panel.service.ops.map((op) => op.body.coordinate_sets[0].points[0].values[1]), [100, 200], 'saved once each, in order');
    await panel.hear({ operations: [], items: [] });
    assert.equal(await panel.lines(), 0, 'from then on the service is right');
    await panel.close();
  });

  it('hands over what was drawn before there was a service', async () => {
    const early = await open({ query: '&offline=1' });
    await early.stroke([100, 100], [300, 100]);
    await early.stroke([100, 200], [300, 200]);
    await early.press('mark-undo');
    await early.page.evaluate((one) => window.xdiveLayerBridge.putItem(one), note('first', 500, 300, { made_by: 'actor:human' }));
    assert.deepEqual(early.service.posts, []);

    const late = await open();
    await late.page.evaluate((made) => window.xdiveLayerBridge.save(made), await early.state(() => window.xdiveLayerBridge.unsaved()));
    await late.page.waitForFunction(() => window.xdiveLayerBridge.unsaved().length === 0);
    assert.deepEqual([await late.lines(), Object.keys(await late.cards())], [1, ['first']]);
    assert.equal(new Set(late.service.ops.map((op) => op.id)).size, 3);
    assert.equal(late.service.ops.length, 3);
    await early.close();
    await late.close();
  });

  it('goes on with what is there when it opens again', async () => {
    const line = (sequence, y) => ({
      id: `old${sequence}`, sequence, tool_ref: 'tool:draw', made_by: 'actor:human', layer_path: '/workspace/default',
      target: { address: 'screen:primary' }, created_at: `2026-12-22T16:36:${sequence}0Z`,
      body: { coordinate_sets: [{ points: [{ values: [100, y] }, { values: [300, y] }] }], effects: {} },
    });
    const panel = await open({ service: emptyService({ ops: [line(1, 100), line(3, 200), line(5, 300)] }) });
    await panel.page.waitForFunction(() => document.querySelectorAll('g[data-mark-ref]').length === 3);
    await panel.stroke([100, 400], [300, 400]);
    await panel.press('mark-clear');
    assert.equal(await panel.lines(), 0);
    assert.deepEqual(panel.service.ops.map((op) => op.sequence), [1, 3, 5, 6, 7]);
    await panel.press('mark-undo');
    assert.equal(await panel.lines(), 4);
    await panel.press('mark-undo');
    assert.equal(await panel.lines(), 3);
    await panel.press('mark-undo');
    assert.equal(await panel.lines(), 2, 'then the newest from before');
    await panel.close();
  });

  it('shows a line on the screen it was drawn on, and brings it along when that screen goes', async () => {
    const [left, right] = [[0, 0, 1200, 800], [1200, 0, 1200, 800]];
    const all = [left, right];
    const service = emptyService();
    const ink = (panel, side) => panel.page.evaluate((side) => [...document.querySelectorAll('g[data-mark-ref]')].map((mark) => Math.round(mark.getBoundingClientRect()[side])), side);
    const saved = (count) => async () => {
      while (service.ops.length < count) await new Promise((soon) => setTimeout(soon, 20));
    };

    const onTheRight = await open({ screen: { here: right, main: false, all }, service });
    await onTheRight.stroke([100, 100], [300, 100]);
    await onTheRight.stroke([100, 200], [300, 200]);
    await saved(2)();
    assert.deepEqual(service.ops.map((op) => op.body.coordinate_sets[0].points[0].values), [[1300, 100], [1300, 200]], 'in points all screens share');

    const onTheLeft = await open({ screen: { here: left, main: true, all }, service });
    await onTheLeft.page.waitForFunction(() => document.querySelectorAll('g[data-mark-ref]').length === 2);
    assert.ok((await ink(onTheLeft, 'left')).every((x) => x > SCREEN.width), 'not here');
    assert.ok(await onTheLeft.page.isDisabled(byId('mark-clear')), 'so this bin leaves them');

    const alone = await open({ screen: { here: left, main: true, all: [left] }, service });
    await alone.page.waitForFunction(() => document.querySelectorAll('g[data-mark-ref]').length === 2);
    assert.ok((await ink(alone, 'right')).every((x) => x > 1000 && x <= SCREEN.width + 4), 'at the edge where the other screen was');
    await alone.take('select-move');
    await alone.stroke([1100, 100], [800, 300]);
    assert.ok(Math.abs((await ink(alone, 'left'))[0] - 699) < 6, 'and it goes where you move it');
    for (const panel of [onTheRight, onTheLeft, alone]) await panel.close();
  });

  it('the bar goes with your hand and stands at an edge', async () => {
    const panel = await open();
    const bar = () => panel.page.locator('.sl-toolbar-pill').boundingBox();
    const stands = () => panel.state(() => window.xdiveLayerBridge.getState().toolbarDock);
    const byItsEnd = async (to) => {
      const { x, y, width } = await bar();
      await panel.stroke([x + width - 20, y + 20], to);
    };
    await byItsEnd([500, 300]);
    assert.equal(await stands(), 'floating');
    assert.ok(await panel.state(() => window.xdiveLayerBridge.getInteractive()), 'letting go over Done is not a press on it');
    await byItsEnd([5, 300]);
    assert.equal(await stands(), 'left');

    await panel.press('open-pens');
    const pens = await panel.page.locator('.sl-panel').boundingBox();
    assert.ok(pens.x >= 8 && pens.y >= 8 && pens.x + pens.width <= SCREEN.width - 8 && pens.y + pens.height <= SCREEN.height - 8, 'all of the panel is on the screen');
    await panel.stroke([600, 100], [800, 100]);
    assert.deepEqual([await panel.count('.sl-panel'), await panel.lines()], [0, 1], 'drawing closes it, and draws');
    await panel.close();
  });

  it('zooms only when you ask, and leaves drawing without losing anything', async () => {
    const whole = [0, 0, SCREEN.width, SCREEN.height];
    const panel = await open({ screen: { here: whole, main: true, all: [whole] } });
    const view = () => panel.state(() => window.xdiveLayerBridge.getCamera());
    const isDrawing = () => panel.state(() => window.xdiveLayerBridge.getInteractive());
    await panel.stroke([100, 100], [300, 100]);
    await panel.page.mouse.wheel(0, 300);
    assert.equal((await view()).pan_y, 0, 'a scroll leaves the line on its thing');
    await panel.press('open-more');
    await panel.page.click('[aria-label="Bigger"]');
    assert.ok((await view()).zoom > 1);
    await panel.press('back-to-normal');
    assert.equal((await view()).zoom, 1);
    assert.match(await panel.state(() => getComputedStyle(document.querySelector('.sl-viewport')).cursor), /data:image\/png/, 'the pointer is the pen');

    await panel.keys('Escape');
    assert.deepEqual([await panel.lines(), await isDrawing()], [1, false]);
    await panel.state(() => window.xdiveLayerBridge.setInteractive(true));
    await panel.press('toolbar-done');
    assert.deepEqual([await panel.lines(), await isDrawing()], [1, false]);
    await panel.close();
  });

  it('puts a sticker in the middle', async () => {
    const panel = await open();
    await panel.press('open-stickers');
    await panel.page.click('[data-sticker-tab="y2k-chrome-3d"]');
    await panel.page.locator('.sl-sticker-tile').first().click();
    assert.deepEqual([await panel.count('.sl-item-card'), await panel.count('.sl-panel')], [1, 0]);
    await panel.keys('Meta+z');
    assert.equal(await panel.count('.sl-item-card'), 0);
    await panel.close();
  });

  it('shows faces only when there is somebody to choose', async () => {
    const panel = await open();
    const you = { id: 'actor:me', name: 'You', isYou: true, face: '', shown: true, makers: ['actor:human'] };
    const juno = { id: 'juno', name: 'Juno', isYou: false, face: '', shown: true, makers: ['Juno'] };
    const faces = async (...people) => {
      await panel.page.evaluate((people) => window.xdiveLayerBridge.setMakers({ others: true, by: {}, people }), people);
      return panel.page.locator(byId('only-person')).evaluateAll((all) => all.map((face) => face.title));
    };
    assert.deepEqual(await faces(you), []);
    assert.deepEqual(await faces(you, juno), ['You', 'Juno']);
    assert.deepEqual(await faces({ ...you, shown: false }), ['You'], 'so you can show yourself again');
    await panel.close();
  });

  it('has layers for who wants them: fade, only one, all, and two made one', async () => {
    const panel = await open();
    await panel.page.evaluate((one) => {
      const bridge = window.xdiveLayerBridge;
      bridge.setLayers([['/a', 'Plan'], ['/b', 'Ideas'], ['/c', 'Old', false]].map(([layer, name, visible = true]) => ({ path: layer, name, made_by: 'actor:human', visible, opacity: visible ? 1 : 0 })));
      bridge.pushOperation({ id: 'line', kind: 'line', points: [[40, 90], [180, 90]], layer_path: '/b', made_by: 'Kai' });
      bridge.putItem({ ...one, layer_path: '/b' });
    }, note('first', 300, 300));
    const on = (id, layer) => panel.page.locator(`${byId(id)}[data-layer-path="${layer}"]`);
    const state = () => panel.state(() => window.xdiveLayerBridge.getState());
    await panel.press('open-more');
    await panel.press('open-layers');

    await on('layer-opacity-slider', '/b').fill('40');
    assert.deepEqual(await panel.state(() => [document.querySelector('.sl-item-card').style.opacity, document.querySelector('g[data-layer-path="/b"]').getAttribute('opacity')]), ['0.4', '0.4']);

    await on('layer-solo-btn', '/a').click();
    assert.equal((await state()).soloLayerPath, '/a');
    await panel.press('layers-view-all');
    assert.equal((await state()).soloLayerPath, null);
    assert.ok((await state()).layers.every((layer) => layer.visible && layer.opacity > 0));

    for (const layer of ['/a', '/b']) await on('layer-select-checkbox', layer).check();
    await panel.press('layers-merge-selected');
    const { layers, items, operations } = await state();
    assert.deepEqual(layers.map((layer) => layer.path), ['/a', '/c']);
    assert.deepEqual([items[0].layer_path, items[0].made_by], ['/a', 'Kai'], 'whose it is stays');
    assert.deepEqual([operations[0].layerPath, operations[0].madeBy], ['/a', 'Kai']);
    await panel.close();
  });

  it('keeps what is there under a name and plays it back', async () => {
    const panel = await open();
    for (const y of [100, 200]) await panel.stroke([100, y], [300, y]);
    await panel.press('open-more');
    await panel.press('open-replay');
    await panel.page.fill(byId('session-name-input'), 'Sprint review');
    await panel.press('session-save-btn');
    assert.match((await panel.page.locator(byId('session-replay-select')).allTextContents()).join(), /^Sprint review/);
    await panel.page.locator(byId('session-replay-scrubber')).fill('50');
    assert.equal(await panel.lines(), 1, 'half way, the first line');
    await panel.press('session-replay-select');
    assert.equal(await panel.lines(), 2);
    await panel.press('session-replay-live');
    assert.equal(await panel.count(byId('session-replay-live')), 0);
    await panel.stroke([600, 100], [800, 100]);
    assert.equal(await panel.lines(), 3, 'and you draw on');
    await panel.close();
  });
});
