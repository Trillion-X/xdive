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
async function open({ screen, service = emptyService(), query = '', interactive = true, deviceScaleFactor = 1 } = {}) {
  const context = await browser.newContext({ viewport: SCREEN, deviceScaleFactor });
  const page = await context.newPage();
  page.setDefaultTimeout(5000);
  const broken = [];
  page.on('pageerror', (error) => broken.push(error.message));
  if (screen) await page.addInitScript((here) => {
    window.__xdiveScreen = here;
    window.told = [];
    window.webkit = { messageHandlers: { xdiveLayer: { postMessage: (what) => window.told.push(what) } } };
  }, screen);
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
    if (pathname.startsWith('/shown/')) return route.fulfill({ contentType: 'text/html', body: service.shown });
    if (pathname.startsWith('/api/')) {
      if (service.away > 0) {
        service.away -= 1;
        return route.abort();
      }
      const body = route.request().postDataJSON();
      service.posts.push([pathname, body]);
      const status = service.statuses?.shift() ?? 200;
      if (status >= 400) return route.fulfill({ status });
      if (pathname === '/api/marks') service.ops.push(body);
      return route.fulfill({ json: { ok: true } });
    }
    const file = path.join(BUILT, pathname.slice(1).replace('assets/', ''));
    return route.fulfill({ path: pathname !== '/' && fs.existsSync(file) ? file : path.join(BUILT, 'screen-layer-host.html') });
  });
  await page.goto(`${ADDRESS}screen-layer-host.html?interactive=${Number(interactive)}${query}`);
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
    /** Waits until there's paint around this spot, or until there's none. */
    paint: (x, y, isThere = true) => page.waitForFunction(([x, y, isThere]) => {
      const canvas = document.querySelector('.sl-ink canvas');
      const box = canvas.getBoundingClientRect();
      if (!canvas.width) return !isThere;
      const scale = canvas.width / box.width;
      const dots = canvas.getContext('2d').getImageData((x - box.left - 4) * scale, (y - box.top - 4) * scale, 8 * scale, 8 * scale).data;
      const painted = dots.filter((dot, at) => at % 4 === 3 && dot > 60).length / (dots.length / 4);
      return isThere ? painted > 0.2 : painted < 0.05;  // a quick stroke is dry, and a busy computer makes it quick
    }, [x, y, isThere]),
    colour: (name) => page.click(`[data-style-id="style:paint:${name}"]`),
    /** What the page told the app, of one kind. */
    told: (type) => page.evaluate((type) => window.told.filter((one) => one.type === type).map((one) => one.payload), type),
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

async function inApp(service, { interactive = true, deviceScaleFactor = 1 } = {}) {
  const whole = [0, 0, SCREEN.width, SCREEN.height];
  const panel = await open({ screen: { here: whole, main: true, all: [whole] }, service, interactive, deviceScaleFactor });
  await panel.state(() => window.xdiveLayerBridge.setReceiver({ id: 'juno', name: 'Juno', face: '' }));
  return panel;
}

async function give(panel) {
  const before = (await panel.told('drawing:give')).length;
  await panel.press('give-drawing');
  await panel.page.waitForFunction((before) => window.told.filter((one) => one.type === 'drawing:give').length > before, before);
  return (await panel.told('drawing:give')).at(-1);
}

/** The picture is cropped to the drawing. Ask about the same places as on the screen. */
function paintedIn(panel, { picture, place }, ...spots) {
  return panel.page.evaluate(async ({ picture, place, spots }) => {
    const image = new Image();
    image.src = picture;
    await image.decode();
    const canvas = Object.assign(document.createElement('canvas'), { width: image.width, height: image.height });
    const draw = canvas.getContext('2d');
    draw.drawImage(image, 0, 0);
    const across = image.width / place.width;
    const down = image.height / place.height;
    return spots.map(([x, y, width = 8, height = 8]) => {
      const dots = draw.getImageData((x - place.x) * across, (y - place.y) * down, width * across, height * down).data;
      return dots.some((value, at) => at % 4 !== 3 && value < 220);
    });
  }, { picture, place, spots });
}

// Keep enough time for each page to load even on a busy machine.
describe('Drawing on your screen', { concurrency: 4, skip: !chromium && 'set XDIVE_PLAYWRIGHT_FROM to a package.json that resolves playwright-core' }, () => {
  before(async () => {
    browser = await chromium.launch();
  });
  after(() => browser?.close());

  const question = (data = {}) => ({
    id: 'ask', kind: 'decision', made_by: 'mcp_rust_01_23', title: 'Which drink?',
    x: 80, y: 60, width: 360, height: 270, data: { choices: ['Tea', 'Coffee'], ...data },
  });

  it('takes one press on a waiting question with the pen away, and frees the place when answered', async () => {
    const panel = await inApp(emptyService({ items: [question(), note('other', 500, 60)] }));
    const places = () => panel.told('decision:places');
    const tea = panel.page.locator('[data-decision-choice="Tea"]');
    await tea.waitFor();
    await panel.state(() => window.xdiveLayerBridge.setInteractive(false));
    assert.deepEqual((await places()).at(-1), { cards: [{ id: 'ask', x: 80, y: 60, width: 360, height: 270 }] });
    const controls = panel.page.locator(card('ask')).locator('.sl-improve-bar:visible, .sl-item-resize:visible, .sl-item-actions:visible');
    assert.equal(await controls.count(), 0);
    await tea.click();
    assert.deepEqual(await panel.told('decision:respond'), [{ item_id: 'ask', choice_id: 'Tea', modality: 'click' }]);
    await panel.state(() => {
      const decision = { item_id: 'ask', status: 'Tea', chosen_id: 'Tea' };
      window.sockets[0].dispatchEvent(new MessageEvent('message', { data: JSON.stringify({ type: 'decision:resolved', decision }) }));
    });
    assert.deepEqual((await places()).at(-1), { cards: [] });
    await panel.page.locator('.sl-a2ui-decision.is-resolved').waitFor();
    assert.equal(await panel.count('[data-decision-choice]:visible'), 0);
    assert.equal(await panel.state(() => window.xdiveLayerBridge.getInteractive()), false);
    await panel.state(() => window.xdiveLayerBridge.setInteractive(true));
    assert.ok(await panel.page.locator(card('ask', '.sl-improve-bar')).isVisible());
    await panel.close();
  });

  it('reports only waiting decisions, in the points of this page, when they move, hide or go', async () => {
    const here = [-1200, -800, 1200, 800];
    const panel = await open({ screen: { here, main: false, all: [here, [0, 0, 1200, 800]] } });
    const places = () => panel.told('decision:places');
    await panel.page.evaluate((items) => {
      window.xdiveLayerBridge.setInteractive(false);
      window.xdiveLayerBridge.setState({ items, decisions: [{ item_id: 'answered', chosen_id: 'Tea', status: 'Tea' }] });
    }, [
      { ...question(), x: -1100, y: -720 },
      { ...question(), x: -650, y: -720, id: 'answered' },
      { ...question({ status: 'dismissed' }), x: -650, y: -400, id: 'done' },
      { ...question(), x: -1100, y: -400, kind: 'screen', id: 'screen' },
      { ...question(), id: 'elsewhere' },
      { ...question({ choices: [{ id: 'tea', label: 'Tea', disabled: true }] }), x: -350, y: -400, id: 'disabled' },
    ]);
    await panel.page.locator(card('ask', '[data-decision-choice="Coffee"]')).waitFor();
    assert.deepEqual(await places(), [{ cards: [{ id: 'ask', x: 100, y: 80, width: 360, height: 270 }] }]);
    await panel.state(() => {
      const page = window.xdiveLayerBridge;
      page.moveItem('ask', -1000, -700);
      page.resizeItem('ask', 320, 280);
      page.setSingleFocus({ itemId: 'screen' });
    });
    assert.deepEqual((await places()).slice(1), [
      { cards: [{ id: 'ask', x: 200, y: 100, width: 360, height: 270 }] },
      { cards: [{ id: 'ask', x: 200, y: 100, width: 320, height: 280 }] },
      { cards: [] },
    ]);
    await panel.state(() => window.xdiveLayerBridge.setSingleFocus({ enabled: false }));
    await panel.page.locator(card('ask', '[data-decision-choice="Coffee"]')).waitFor();
    assert.equal((await places()).at(-1).cards.length, 1);
    await panel.state(() => window.xdiveLayerBridge.removeItem('ask'));
    assert.deepEqual((await places()).at(-1), { cards: [] });
    await panel.close();
  });

  it('a question you can hardly see, or cannot answer from here, never holds your pointer', async () => {
    const whole = [0, 0, SCREEN.width, SCREEN.height];
    const panel = await open({ screen: { here: whole, main: true, all: [whole] } });
    const at = async (change, opacity = 1) => {
      await panel.page.evaluate(([item, seen]) => {
        window.xdiveLayerBridge.setInteractive(false);
        window.xdiveLayerBridge.setState({ layers: [{ path: '/workspace/default', name: 'Default', visible: true, locked: false, opacity: seen }], items: [item] });
      }, [{ ...question(), layer_path: '/workspace/default', ...change }, opacity]);
      await panel.page.locator(card('ask', '[data-decision-choice="Coffee"]')).waitFor({ state: 'attached' });
      return (await panel.told('decision:places')).at(-1)?.cards.length ?? 0;
    };
    assert.equal(await at({}), 1);
    assert.equal(await at({ x: -3000, y: 0, width: 5000, height: 3000 }), 0, 'over the whole screen, its answers beside it');
    assert.equal(await at({ x: 0, y: 0, width: 5000, height: 3000 }), 1, 'just as big, and you can answer it');
    assert.equal(await at({}, 0.2), 0, 'as good as invisible');
    // The slider of a layer changes what you see in place.
    const fade = (opacity) => panel.page.evaluate((seen) => window.xdiveLayerBridge.setLayerOpacity('/workspace/default', seen), opacity);
    const held = async () => (await panel.told('decision:places')).at(-1).cards.length;
    await fade(1);
    await panel.page.waitForFunction(() => window.told.filter((one) => one.type === 'decision:places').at(-1).payload.cards.length === 1);
    await fade(0.2);
    assert.equal(await held(), 0, 'faded away');
    assert.equal(await at({ crop: { x: 0, y: 0, width: 1, height: 0.2 } }), 1);
    const button = panel.page.locator(card('ask', '[data-decision-choice="Coffee"]')), box = await button.boundingBox();
    const isHit = () => button.evaluate((el, [x, y]) => el.contains(document.elementFromPoint(x, y)), [box.x + box.width / 2, box.y + box.height / 2]);
    assert.ok(await isHit(), 'what crops a picture never hides an answer');
    // The page grows smaller, and the answers are beside it.
    await panel.page.setViewportSize({ width: SCREEN.width, height: 80 });
    await panel.page.waitForFunction(() => window.told.filter((one) => one.type === 'decision:places').at(-1).payload.cards.length === 0);
    await panel.close();
  });

  it('a waiting question lies above the other cards while the pen is away', async () => {
    const cover = note('cover', 60, 40, { width: 500, height: 400, z_index: 900 });
    const panel = await inApp(emptyService({ items: [question(), cover] }), { interactive: false });
    const tea = panel.page.locator(card('ask', '[data-decision-choice="Tea"]'));
    await tea.waitFor();
    const isAbove = () => panel.page.evaluate(() => {
      const [ask, over] = ['ask', 'cover'].map((id) => Number(getComputedStyle(document.querySelector(`.sl-item-card[data-item-id="${id}"]`)).zIndex) || 0);
      return ask > over;
    });
    assert.ok(await isAbove());
    await tea.click();
    assert.equal((await panel.told('decision:respond')).length, 1);
    await panel.state(() => window.xdiveLayerBridge.setInteractive(true));
    assert.ok(!await isAbove(), 'with the pen out everything lies where you put it');
    await panel.close();
  });

  it('a question holds your pointer only while somebody takes the answer', async () => {
    const panel = await inApp(emptyService({ items: [question()] }), { interactive: false });
    const held = async () => (await panel.told('decision:places')).at(-1)?.cards.length;
    await panel.page.locator(card('ask', '[data-decision-choice="Tea"]')).waitFor();
    assert.equal(await held(), 1);
    await panel.state(() => window.sockets[0].dispatchEvent(new Event('close')));
    assert.equal(await held(), 0, 'the service is away');
    await panel.page.waitForFunction(() => window.sockets.length === 2);
    await panel.state(() => window.sockets[1].dispatchEvent(new Event('open')));
    assert.equal(await held(), 1, 'and back');
    // The app says that the answer is taken, also when the service's own word doesn't get here.
    await panel.state(() => window.xdiveLayerBridge.answered({ item_id: 'ask', status: 'Tea', chosen_id: 'Tea' }));
    assert.equal(await held(), 0);
    await panel.page.locator('.sl-a2ui-decision.is-resolved').waitFor();
    await panel.close();
  });

  it('names the maker on both lines as soon as the app knows, with the pen away', async () => {
    const item = question({ worker_id: 'worker_123', made_by: 'mcp_rust_01234_56789' });
    const panel = await inApp(emptyService({ items: [item] }), { interactive: false });
    const lines = async () => [
      await panel.page.locator(card('ask', '.sl-item-meta')).innerText(),
      await panel.page.locator(card('ask', '.sl-a2ui-decision-subtitle')).innerText(),
    ];
    assert.deepEqual(await lines(), ['Which drink?', 'Needs you']);
    const maker = { id: 'helper', name: 'Helper', isYou: false, makers: [item.made_by], face: '', shown: true };
    await panel.page.evaluate((who) => window.xdiveLayerBridge.setMakers({ others: true, by: {}, people: [who] }), maker);
    assert.deepEqual(await lines(), ['Which drink?\nHelper', 'Helper · Needs you']);
    await panel.page.evaluate((id) => window.xdiveLayerBridge.setMakers({ others: true, by: {}, names: { [id]: 'Guide' } }), item.made_by);
    assert.deepEqual(await lines(), ['Which drink?\nGuide', 'Guide · Needs you']);
    await panel.state(() => window.xdiveLayerBridge.setMakers({ others: true, by: {}, people: [] }));
    assert.deepEqual(await lines(), ['Which drink?', 'Needs you']);
    assert.equal((await panel.told('decision:places')).length, 1, 'the question stayed in its place');
    await panel.close();
  });

  it('keeps a waiting question\'s answers in sight and clickable at any size, text length or choice count', async () => {
    const inspect = (panel) => panel.page.evaluate(() => {
      const cardEl = document.querySelector('.sl-item-card[data-item-id="ask"]');
      const bodyEl = cardEl.querySelector('.sl-a2ui-body');
      const choicesEl = cardEl.querySelector('.sl-a2ui-decision-choices');
      const button = cardEl.querySelector('[data-decision-choice]');
      const card = cardEl.getBoundingClientRect().toJSON();
      const body = bodyEl.getBoundingClientRect().toJSON();
      const choices = choicesEl.getBoundingClientRect().toJSON();
      const btn = button.getBoundingClientRect().toJSON();
      const hit = document.elementFromPoint(btn.left + btn.width / 2, btn.top + btn.height / 2);
      return {
        card, body, choices, btn,
        hitIsButton: Boolean(hit && (hit === button || button.contains(hit))),
        choicesScrolls: choicesEl.scrollHeight > choicesEl.clientHeight,
        about: cardEl.querySelector('.sl-a2ui-decision-about').getBoundingClientRect().toJSON(),
      };
    });
    const assertReachable = ({ card, btn, hitIsButton }, label) => {
      assert.ok(btn.left >= card.left && btn.right <= card.right && btn.top >= card.top && btn.bottom <= card.bottom, `${label}: button lies inside the card`);
      assert.ok(btn.left >= 0 && btn.right <= SCREEN.width && btn.top >= 0 && btn.bottom <= SCREEN.height, `${label}: button lies inside the page`);
      assert.ok(hitIsButton, `${label}: elementFromPoint at the button middle hits the button`);
    };

    // 1. A tiny 160x160 question grows to at least 280x200 and reports its drawn size.
    {
      const tiny = { ...question({ summary: 'Tea or coffee?' }), width: 160, height: 160 };
      const panel = await inApp(emptyService({ items: [tiny, note('small-note', 500, 60, { width: 160, height: 160 })] }), { interactive: false });
      await panel.page.locator(card('ask', '[data-decision-choice="Tea"]')).waitFor();
      const seen = await inspect(panel);
      assert.ok(seen.card.width >= 280 && seen.card.height >= 200, `drawn at ${seen.card.width}x${seen.card.height}`);
      assert.deepEqual((await panel.told('decision:places')).at(-1), {
        cards: [{ id: 'ask', x: seen.card.x, y: seen.card.y, width: seen.card.width, height: seen.card.height }],
      });
      assertReachable(seen, '160x160');
      await panel.page.mouse.click(seen.btn.left + seen.btn.width / 2, seen.btn.top + seen.btn.height / 2);
      assert.deepEqual(await panel.told('decision:respond'), [{ item_id: 'ask', choice_id: 'Tea', modality: 'click' }]);
      // Other kinds keep their given size.
      const noteBox = await panel.page.locator(card('small-note')).boundingBox();
      assert.deepEqual([Math.round(noteBox.width), Math.round(noteBox.height)], [160, 160]);
      // Answered questions are no longer forced to the waiting minimum.
      await panel.state(() => {
        const decision = { item_id: 'ask', status: 'Tea', chosen_id: 'Tea' };
        window.sockets[0].dispatchEvent(new MessageEvent('message', { data: JSON.stringify({ type: 'decision:resolved', decision }) }));
      });
      await panel.page.locator('.sl-a2ui-decision.is-resolved').waitFor();
      const resolvedBox = await panel.page.locator(card('ask')).boundingBox();
      assert.deepEqual([Math.round(resolvedBox.width), Math.round(resolvedBox.height)], [160, 160]);
      await panel.close();
    }

    // 2. A long text scrolls above the answers, never behind them.
    {
      const summary = 'This question has many details that scroll above its answers. '.repeat(40);
      const longOne = { ...question({ summary }), width: 360, height: 240 };
      const panel = await inApp(emptyService({ items: [longOne] }), { interactive: false });
      await panel.page.locator(card('ask', '[data-decision-choice="Tea"]')).waitFor();
      for (const label of ['before scroll', 'after scroll']) {
        const seen = await inspect(panel);
        assertReachable(seen, `long text ${label}`);
        assert.ok(seen.about.bottom <= seen.choices.top, `${label}: the text ends at ${seen.about.bottom}, the answers begin at ${seen.choices.top}`);
        assert.ok(!seen.choicesScrolls && seen.choices.bottom <= seen.body.bottom, `${label}: every answer is whole`);
        if (label === 'after scroll') break;
        await panel.page.mouse.move(seen.about.left + 40, seen.about.bottom - 20);
        await panel.page.mouse.wheel(0, 120);
        await panel.page.waitForFunction(() => document.querySelector('.sl-a2ui-decision-about').scrollTop > 60);
      }
      await panel.close();
    }

    // 3. Many answers take all the room the text leaves free, and scroll there. With a long text too, both have their half.
    {
      const choices = Array.from({ length: 20 }, (_, i) => `Option ${i + 1}`);
      for (const [summary, share] of [['Pick one of these.', 0.5], ['Pick one of these options. '.repeat(40), 0.38]]) {
        const many = { ...question({ summary, choices }), width: 360, height: 240 };
        const panel = await inApp(emptyService({ items: [many] }), { interactive: false });
        await panel.page.locator(card('ask', '[data-decision-choice="Option 1"]')).waitFor();
        const seen = await inspect(panel);
        assertReachable(seen, '20 answers');
        assert.ok(seen.choicesScrolls && seen.about.bottom <= seen.choices.top);
        assert.ok(seen.choices.height >= seen.body.height * share, `the answers have ${seen.choices.height} of ${seen.body.height}`);
        assert.ok(seen.body.bottom - seen.choices.bottom <= 13, 'nothing is left empty below them');
        await panel.page.mouse.move(seen.btn.left + 20, seen.btn.top + 10);
        await panel.page.mouse.wheel(0, 2000);
        await panel.page.waitForFunction(() => {
          const last = document.querySelector('[data-decision-choice="Option 20"]').getBoundingClientRect(), row = document.querySelector('.sl-a2ui-decision-choices').getBoundingClientRect();
          return last.bottom <= row.bottom;
        });
        await panel.close();
      }
    }

    // 4. Resizing a waiting question by hand while drawing starts from its drawn size and updates reported places.
    {
      const tiny = { ...question({ summary: 'Tea or coffee?' }), width: 160, height: 160 };
      const panel = await inApp(emptyService({ items: [tiny] }), { interactive: true });
      await panel.page.locator(card('ask', '[data-decision-choice="Tea"]')).waitFor();
      const corner = await panel.page.locator(card('ask', '.sl-item-resize')).boundingBox();
      await panel.stroke([corner.x + 5, corner.y + 5], [corner.x + 45, corner.y + 35]);
      const resized = await panel.page.locator(card('ask')).boundingBox();
      assert.deepEqual([Math.round(resized.width), Math.round(resized.height)], [320, 230]);
      assert.deepEqual((await panel.told('decision:places')).at(-1), {
        cards: [{ id: 'ask', x: 80, y: 60, width: 320, height: 230 }],
      });
      await panel.close();
    }
  });

  it('takes a line back and puts it there again', async () => {
    const panel = await open();
    await panel.take('draw');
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

  it('paints with a brush, and keeps how your hand went', async () => {
    const panel = await open();
    await panel.stroke([100, 100], [300, 100]);
    await panel.paint(200, 100);
    await panel.paint(200, 140, false);
    const [{ body }] = panel.service.ops;
    assert.ok(body.brush.grain > 0, 'the brush goes with the line, so it looks the same everywhere');
    const { points } = body.coordinate_sets[0];
    assert.ok(points.length > 4 && points.every((point, at) => at === 0 || point.at >= points[at - 1].at), 'and when it was where');

    await panel.press('mark-undo');
    await panel.paint(200, 100, false);
    await panel.keys('Meta+Shift+z');
    await panel.paint(200, 100);
    await panel.close();
  });

  it('a hand that hesitates leaves no edge in the line', async () => {
    const { follow, readBrush } = await import('../show/screen-layer-host/brush.ts');
    // Quick, then for a moment almost still, then quick again.
    const hand = [[0, 0], [60, 12], [120, 24], [134, 150], [194, 162], [254, 174]].map(([x, at]) => ({ x, y: 0, at }));
    const { dabs } = follow(hand, 22, readBrush({}), 'lifted');
    const inside = dabs.filter(({ way }) => way > 25 && way < 225);
    const jumps = inside.slice(1).map(({ touch, way }, at) => Math.abs(touch - inside[at].touch) / (way - inside[at].way));
    assert.ok(Math.max(...jumps) < 1 / 80, 'light to firm takes a few widths of the brush');
    assert.ok(Math.max(...inside.map(({ touch }) => touch)) - Math.min(...inside.map(({ touch }) => touch)) > 0.1, 'but it does get firmer');
  });

  it('lines that come all at once each stand in their own place', async () => {
    const first = await open();
    const { ops } = first.service;
    for (const [at, y] of [100, 200, 300].entries()) {
      const isKept = first.page.waitForResponse((answer) => answer.url().endsWith('/api/marks') && ops.length > at);
      await first.stroke([100, y], [300, y]);
      await isKept;
    }
    await first.close();
    const panel = await open({ service: emptyService({ ops }) });
    for (const y of [100, 200, 300]) await panel.paint(200, y);
    for (const y of [150, 250, 350]) await panel.paint(200, y, false);
    await panel.close();
  });

  it('rubs paint away only where you rub, and one step brings it back', async () => {
    const panel = await open();
    await panel.stroke([100, 100], [500, 100]);
    await panel.paint(300, 100);
    await panel.take('erase');
    await panel.stroke([300, 60], [300, 140]);
    await panel.paint(300, 100, false);
    await panel.paint(140, 100);
    await panel.paint(460, 100);
    await panel.keys('Meta+z');
    await panel.paint(300, 100);
    await panel.close();
  });

  it('goes on with one finger when a second one comes', async () => {
    const panel = await open();
    await panel.state(() => {
      const viewport = document.querySelector('.sl-viewport');
      const finger = (type, pointerId, clientX, clientY) => viewport.dispatchEvent(new PointerEvent(type, {
        pointerId, clientX, clientY, pointerType: 'touch', isPrimary: pointerId === 1, button: type === 'pointermove' ? -1 : 0, buttons: type === 'pointerup' ? 0 : 1, bubbles: true, cancelable: true,
      }));
      finger('pointerdown', 1, 100, 100);
      finger('pointermove', 1, 200, 100);
      finger('pointerdown', 2, 600, 600);
      finger('pointermove', 2, 700, 700);
      finger('pointermove', 1, 300, 100);
      finger('pointerup', 2, 700, 700);
      finger('pointerup', 1, 300, 100);
    });
    assert.equal(await panel.lines(), 1);
    const ys = panel.service.ops[0].body.coordinate_sets[0].points.map((point) => point.values[1]);
    assert.ok(ys.every((y) => y === 100), 'and the line stays where the first one draws');
    await panel.close();
  });

  it('each pen keeps its colour and its width, also when you come back', async () => {
    const panel = await open();
    const hand = () => panel.state(() => {
      const { selectedToolId, selectedStyleId, strokeWidth } = window.xdiveLayerBridge.getState();
      return [selectedToolId, selectedStyleId, strokeWidth];
    });
    await panel.colour('leaf');
    await panel.keys(']');
    const brush = await hand();
    assert.deepEqual(brush.slice(0, 2), ['tool:brush', 'style:paint:leaf']);
    await panel.take('draw');
    await panel.colour('brick');
    const pen = await hand();
    assert.ok(pen[2] < brush[2], 'a pen is thinner than a brush');
    await panel.take('brush');
    assert.deepEqual(await hand(), brush);
    await panel.page.reload();
    await panel.page.waitForFunction(() => window.xdiveLayerBridge);
    assert.deepEqual(await hand(), brush);
    await panel.close();
  });

  it('a sheet slides in under what you just drew, then a white one, then they lie aside with it', async () => {
    const panel = await open();
    await panel.stroke([200, 200], [400, 200]);
    const sheets = async (count) => {
      await panel.press('paper-button');
      assert.equal(await panel.page.locator(byId('paper-button')).getAttribute('data-sheets'), String(count));
      return panel.page.locator(byId('paper')).isVisible();
    };
    assert.ok(await sheets(1));
    await panel.stroke([200, 300], [400, 300]);
    assert.ok(await sheets(2));
    for (const y of [200, 300]) await panel.paint(300, y);
    assert.ok(!(await sheets(0)));
    for (const y of [200, 300]) await panel.paint(300, y, false);
    assert.ok(await sheets(1));
    for (const y of [200, 300]) await panel.paint(300, y);

    await panel.keys('Escape');
    await panel.paint(300, 200, false);
    assert.ok(!(await panel.page.locator(byId('paper')).isVisible()), 'while you work it is out of your way');
    await panel.close();
  });

  it('the bar and the sheet stand beside the Dock, on whatever side it is', async () => {
    const panel = await open();
    // The sheet slides in, so it's measured once it lies still.
    const at = () => panel.page.evaluate(async () => {
      const both = ['mark-toolbar', 'paper'].map((id) => document.querySelector(`[data-testid="${id}"]`));
      await Promise.allSettled(both.flatMap((one) => one.getAnimations()).map((move) => move.finished));
      return both.map((one) => one.getBoundingClientRect().toJSON());
    });
    await panel.page.evaluate(() => window.xdiveLayerBridge.setTaken([24, 0, 90, 0]));
    await panel.press('paper-button');
    const [bar, sheet] = await at();
    assert.ok(bar.bottom <= SCREEN.height - 90, `the bar ends at ${bar.bottom}`);
    assert.ok(sheet.bottom < bar.top && sheet.top > 24, `the sheet goes from ${sheet.top} to ${sheet.bottom}`);
    for (let i = 0; i < 2; i += 1) await panel.press('paper-button');
    await panel.page.evaluate(() => window.xdiveLayerBridge.setTaken([24, 0, 0, 200]));
    await panel.press('paper-button');
    assert.ok((await at())[1].left > 200);
    await panel.close();
  });

  it('nobody can mark the paper like text, in the app either', () => {
    // WebKit only knows its own name for this. Without it the whole sheet turned blue under the first stroke, and no other browser showed it.
    for (const file of ['screen-layer-host.css', 'sheet.html']) {
      const css = fs.readFileSync(path.join(BUILT, file), 'utf8');
      const [ours, webkit] = [/(?<!-)user-select:\s*\w+/g, /-webkit-user-select:\s*\w+/g].map((name) => css.match(name) ?? []);
      assert.ok(ours.length > 0, file);
      assert.deepEqual(webkit.map((one) => one.replace('-webkit-', '')), ours, file);
    }
  });

  it('gives a drawing away once: its picture, its words, and where it is', async () => {
    const whole = [0, 0, SCREEN.width, SCREEN.height];
    const panel = await open({ screen: { here: whole, main: true, all: [whole] } });
    assert.equal(await panel.page.locator(byId('give-drawing')).count(), 0, 'nothing to give yet');
    await panel.state(() => window.xdiveLayerBridge.setReceiver({ id: 'juno', name: 'Juno', face: '' }));
    await panel.stroke([200, 200], [400, 200]);
    await panel.take('text');
    await panel.page.mouse.click(200, 300);
    await panel.page.keyboard.type('open');
    await panel.press('give-drawing');
    await panel.page.waitForFunction(() => window.told.some((one) => one.type === 'drawing:give'));
    assert.deepEqual((await panel.told('drawing:new')).map((one) => one.isNew), [true, false]);
    const [{ id, place, paper, picture, clear, words }] = await panel.told('drawing:give');
    assert.match(id, /^drawing:[a-z0-9]{8}$/);
    assert.deepEqual([paper, words], [false, ['open']]);
    assert.ok(place.x > 150 && place.x < 200 && place.y > 150 && place.y < 200 && place.width > 200, 'as big as what was drawn');
    const corner = (link) => panel.page.evaluate(async (link) => {
      const image = new Image();
      image.src = link;
      await image.decode();
      const canvas = Object.assign(document.createElement('canvas'), { width: image.width, height: image.height });
      const draw = canvas.getContext('2d');
      draw.drawImage(image, 0, 0);
      return [...draw.getImageData(0, 0, 1, 1).data];
    }, link);
    assert.deepEqual([await corner(picture), (await corner(clear))[3]], [[255, 255, 255, 255], 0], 'once on white, once on nothing');

    await panel.page.evaluate((id) => window.xdiveLayerBridge.given(id, { id: 'juno', name: 'Juno', face: '' }), id);
    assert.equal(await panel.page.textContent(byId('give-drawing')), 'Sent to Juno');
    assert.equal(await panel.state(() => window.xdiveLayerBridge.getState().items[0].data.to_actor_id), 'juno');
    await panel.take('brush');
    await panel.stroke([500, 200], [700, 200]);
    assert.equal(await panel.page.textContent(byId('give-drawing')), 'Send to Juno', 'you drew on, so there is something new');
    const next = await panel.state(() => window.xdiveLayerBridge.drawing());
    assert.ok(next.id !== id && next.place.x > 450, 'and only that');
    await panel.close();
  });

  it('gives one dot per point to draw back on and a sharper copy to cut from', async () => {
    for (const deviceScaleFactor of [1, 2]) {
      const panel = await inApp(undefined, { deviceScaleFactor });
      await panel.stroke([150, 200], [650, 400]);
      const { picture, clear, place } = await give(panel);
      const sizes = await panel.page.evaluate((links) => Promise.all(links.map(async (link) => {
        const image = new Image();
        image.src = link;
        await image.decode();
        return [image.naturalWidth, image.naturalHeight];
      })), [picture, clear]);
      const size = (scale) => [Math.round(place.width * scale), Math.round(place.height * scale)];
      assert.deepEqual(sizes, [size(1), size(2)], `screen scale ${deviceScaleFactor}`);
      await panel.close();
    }
  });

  it('leaves the words you hid out of both the picture and the words it gives away', async () => {
    const panel = await inApp();
    await panel.take('text');
    await panel.page.mouse.click(300, 270);
    await panel.page.keyboard.type('private');
    await panel.keys('Enter');
    await panel.take('brush');
    // Keep the words inside the picture even when the line alone decides its size.
    await panel.stroke([200, 200], [200, 400], [600, 400]);
    const labels = panel.page.locator('g[data-mark-ref] text');
    assert.deepEqual(await labels.allTextContents(), ['private']);
    await panel.state(() => window.xdiveLayerBridge.setFilters({ kind: 'tool:brush' }));
    assert.equal(await labels.count(), 0);
    await panel.paint(400, 400);
    const drawing = await give(panel);
    const [label, line] = await paintedIn(panel, drawing, [290, 260, 200, 70], [396, 396]);
    assert.deepEqual({ words: drawing.words, label, line }, { words: [], label: false, line: true }, 'only the brush line goes');
    await panel.close();
  });

  it('an old rub across the screen leaves a small drawing small', async () => {
    const panel = await inApp();
    // A rub that misses all the paint leaves no trace to test.
    await panel.stroke([450, 400], [750, 400]);
    await panel.take('erase');
    const saved = panel.page.waitForResponse((answer) => answer.url().endsWith('/api/marks') && answer.request().postDataJSON().body.rubs);
    await panel.stroke([40, 60], [600, 400], [1160, 740]);
    await saved;
    await panel.press('toolbar-done');
    await panel.state(() => window.xdiveLayerBridge.setInteractive(true));
    await panel.take('brush');
    await panel.stroke([550, 400], [650, 400]);
    await panel.paint(600, 400);
    const { place } = await give(panel);
    assert.ok(place.width >= 100 && place.width < 200 && place.height < 100, `a short line took ${place.width} by ${place.height}`);
    await panel.close();
  });

  it('changes the page underneath only when you can see it', async () => {
    const old = { id: 'page:previous', kind: 'page', title: 'Old', made_by: 'juno', x: 108, y: 48, width: 984, height: 664, data: { url: '/shown/old/', version: 1 } };
    const changes = (panel, id) => panel.page.waitForFunction(() => window.xdiveLayerBridge.unsaved().length === 0)
      .then(() => panel.service.posts.findLast(([url, body]) => url === '/api/items' && body.action === 'put' && body.item.id === id)[1].item.data.page);
    for (const sheets of [1, 2]) {
      for (const isApp of [false, true]) {
        const service = emptyService({ items: [old] });
        const panel = isApp ? await inApp(service) : await open({ service });
        if (isApp) await panel.page.waitForFunction(() => window.told.some((one) => one.type === 'page:there'));
        else await panel.page.waitForSelector(byId('page-frame'));
        for (let n = 0; n < sheets; n += 1) await panel.press('paper-button');
        await panel.stroke([200, 200], [400, 200]);
        const { id, paper } = await panel.state(() => window.xdiveLayerBridge.drawing());
        assert.equal(paper, sheets === 2);
        const isSeen = !paper && !isApp;
        assert.equal(await changes(panel, id), isSeen ? old.id : undefined, paper ? 'white paper starts a new page' : isApp ? 'another window may hide it' : 'the old page shows through');
        if (isApp && !paper) {
          await panel.page.evaluate(([id, page]) => window.xdiveLayerBridge.drawnOn(id, page), [id, old.id]);
          await panel.page.evaluate((id) => window.xdiveLayerBridge.given(id, { id: 'juno', name: 'Juno', face: '' }), id);
          assert.equal(await changes(panel, id), old.id, 'the app looked, and you can see it');
        }
        await panel.close();
      }
    }
  });

  it('gives the same drawing again when nobody took it the first time', async () => {
    const panel = await inApp();
    await panel.take('text');
    await panel.page.mouse.click(200, 200);
    await panel.page.keyboard.type('earlier');
    await panel.press('toolbar-done');
    await panel.state(() => window.xdiveLayerBridge.setInteractive(true));
    await panel.take('brush');
    await panel.stroke([600, 400], [800, 400]);
    await panel.page.clock.install();
    const { id, place, words } = await give(panel);
    assert.deepEqual(words, []);
    assert.ok(place.x > 550 && await panel.page.isDisabled(byId('give-drawing')));
    await panel.page.clock.fastForward(20_001);
    const again = await give(panel);
    assert.deepEqual([again.id, again.place, again.words], [id, place, []], 'a second press gives only the same line');
    await panel.page.clock.fastForward(20_001);
    await panel.press('toolbar-done');
    await panel.state(() => window.xdiveLayerBridge.setInteractive(true));
    const later = await give(panel);
    assert.deepEqual([later.id, later.place, later.words], [id, place, []], 'also when the pen was away in between');
    await panel.close();
  });

  it('what you rubbed out stays rubbed out in every picture of it', async () => {
    const panel = await inApp();
    await panel.stroke([200, 200], [500, 200]);
    await panel.press('toolbar-done');
    await panel.state(() => window.xdiveLayerBridge.setInteractive(true));
    await panel.stroke([200, 300], [500, 300]);
    await panel.take('erase');
    await panel.stroke([350, 150], [350, 350]);
    for (let n = 0; n < 3; n += 1) await panel.press('paper-button');
    await panel.paint(250, 300, false);
    await panel.paint(350, 200, false);
    const loose = await give(panel);
    assert.deepEqual(await paintedIn(panel, loose, [246, 196], [346, 196]), [true, false], 'the line that lay there without a sheet');
    await panel.page.evaluate((id) => window.xdiveLayerBridge.given(id, { id: 'juno', name: 'Juno', face: '' }), loose.id);
    await panel.press('paper-button');
    await panel.paint(250, 300);
    await panel.paint(350, 300, false);
    const onPaper = await give(panel);
    assert.deepEqual(await paintedIn(panel, onPaper, [246, 296], [346, 296]), [true, false], 'and the one the sheet took along');
    await panel.close();
  });

  it('what a quick hand rubs out is gone, in the picture and when everything is painted again', async () => {
    const panel = await inApp();
    await panel.stroke([200, 300], [600, 300]);
    await panel.paint(400, 300);
    await panel.take('erase');
    await panel.page.mouse.move(400, 200);
    await panel.page.mouse.down();
    await panel.page.mouse.move(400, 304);
    await panel.page.mouse.up();
    assert.deepEqual(await paintedIn(panel, await give(panel), [246, 296], [396, 296]), [true, false], 'the picture');
    await panel.page.setViewportSize({ width: 1100, height: 700 });
    await panel.page.waitForFunction(() => {
      const canvas = document.querySelector('.sl-ink canvas');
      const box = canvas.getBoundingClientRect();
      const scale = canvas.width / box.width;
      if (box.width !== 1100 || !scale) return false;
      const most = (x) => Math.max(...canvas.getContext('2d').getImageData(x * scale, 296 * scale, 8 * scale, 8 * scale).data.filter((_, at) => at % 4 === 3));
      return most(246) > 60 && most(396) === 0;
    });
    await panel.close();
  });

  it('what nobody took the second time stays yours when the page for the first time comes', async () => {
    const panel = await inApp();
    await panel.press('paper-button');
    await panel.stroke([200, 200], [500, 200]);
    const { id, place } = await give(panel);
    await panel.page.evaluate((id) => window.xdiveLayerBridge.given(id, { id: 'juno', name: 'Juno', face: '' }), id);
    await panel.stroke([200, 350], [500, 350]);
    assert.equal((await give(panel)).id, id, 'still the same sheet');
    await panel.page.evaluate((id) => window.xdiveLayerBridge.notGiven(id), id);
    assert.ok(await panel.page.isEnabled(byId('give-drawing')), 'you can give it once more');
    const item = { id: id.replace('drawing:', 'page:'), kind: 'page', title: 'New', made_by: 'juno', ...place, data: { url: '/shown/new/', version: 1, answers: [id] } };
    await panel.page.evaluate((item) => window.xdiveLayerBridge.putItem(item, true), item);
    const { sheet } = (await panel.told('page:there')).at(-1);
    const dark = await panel.page.evaluate(async ({ lines, place, spots }) => {
      const image = Object.assign(new Image(), { src: lines });
      await image.decode();
      const draw = Object.assign(document.createElement('canvas'), { width: image.width, height: image.height }).getContext('2d');
      draw.drawImage(image, 0, 0);
      return spots.map(([x, y]) => draw.getImageData((x - place.x) * image.width / place.width, (y - place.y) * image.height / place.height, 6, 6).data.some((dot) => dot > 0));
    }, { lines: sheet.lines, place, spots: [[346, 197], [346, 347]] });
    assert.deepEqual(dark, [true, false], 'over the page lies what it was made from');
    await panel.page.evaluate((id) => window.xdiveLayerBridge.stands(id, 1), item.id);
    await panel.paint(350, 200, false);
    await panel.paint(350, 350);
    const next = await give(panel);
    assert.ok(next.id !== id && next.place.y > 300, 'the second line goes as a drawing of its own');
    await panel.close();
  });

  it('a page takes only the drawings away that it answers', async () => {
    const old = { id: 'page:previous', kind: 'page', title: 'Old', made_by: 'juno', x: 100, y: 100, width: 800, height: 500 };
    const panel = await inApp(emptyService({ items: [{ ...old, data: { url: '/shown/old/', version: 1, answers: [] } }] }));
    const ids = [];
    for (const y of [200, 350]) {
      await panel.stroke([200, y], [500, y]);
      const { id } = await give(panel);
      await panel.page.evaluate(([id, page]) => {
        window.xdiveLayerBridge.drawnOn(id, page);
        window.xdiveLayerBridge.given(id, { id: 'juno', name: 'Juno', face: '' });
      }, [id, old.id]);
      ids.push(id);
    }
    for (const [version, answers, second] of [[2, ids.slice(0, 1), true], [3, ids, false], [2, ids.slice(0, 1), true]]) {
      await panel.page.evaluate((item) => window.xdiveLayerBridge.putItem(item, true), { ...old, data: { url: `/shown/old/?${version}`, version, answers } });
      await panel.page.evaluate(([id, version]) => window.xdiveLayerBridge.stands(id, version), [old.id, version]);
      await panel.paint(350, 200, false);
      await panel.paint(350, 350, second);
    }
    await panel.page.evaluate((id) => window.xdiveLayerBridge.stands(id, 0), old.id);
    await panel.paint(350, 200);
    await panel.close();
  });

  it('what you add while the page is being made stays under your pen', async () => {
    for (const more of [false, true]) {
      const panel = await inApp();
      await panel.press('paper-button');
      await panel.stroke([200, 200], [500, 200]);
      const { id, place } = await give(panel);
      await panel.page.evaluate((id) => window.xdiveLayerBridge.given(id, { id: 'juno', name: 'Juno', face: '' }), id);
      if (more) {
        await panel.stroke([200, 350], [500, 350]);
        await panel.paint(350, 350);
      }
      const item = { id: id.replace('drawing:', 'page:'), kind: 'page', title: 'New', made_by: 'juno', ...place, data: { url: '/shown/new/', version: 1, answers: [id] } };
      await panel.page.evaluate((item) => window.sockets[0].dispatchEvent(new MessageEvent('message', { data: JSON.stringify({ type: 'item:put', item }) })), item);
      await panel.page.waitForFunction((id) => window.told.some((one) => one.type === 'page:there' && one.payload.id === id), item.id);
      assert.ok(await panel.page.isVisible(byId('paper')), 'your sheet lies there until the page stands in its window');
      await panel.page.evaluate((id) => window.xdiveLayerBridge.stands(id, 1), item.id);
      assert.ok(!await panel.page.isVisible(byId('paper')), 'it went with the page');
      await panel.paint(350, 200, false);
      await panel.paint(350, 350, more);
      assert.equal(await panel.page.isVisible(byId('give-drawing')) && await panel.page.isEnabled(byId('give-drawing')), more);
      if (more) {
        const next = await give(panel);
        assert.ok(next.id !== id && !next.paper && next.place.y > 300 && next.place.height < 100, 'only the new line goes, as a drawing of its own');
      }
      await panel.close();
    }
  });

  it('a line that begins beside the sheet and runs onto it is on it', async () => {
    const panel = await inApp();
    await panel.press('paper-button');
    await panel.stroke([40, 300], [400, 300]);
    await panel.paint(80, 300);
    await panel.paint(300, 300);
    await panel.take('erase');
    await panel.stroke([40, 420], [300, 420], [300, 200]);
    await panel.paint(300, 300, false);
    const drawing = await give(panel);
    assert.deepEqual(await paintedIn(panel, drawing, [200, 296], [296, 296]), [true, false], 'the sheet has the line, and what was rubbed out of it is gone');
    await panel.close();
  });

  it('keeps the gap in a line when paper slides under it', async () => {
    const panel = await inApp();
    await panel.stroke([200, 300], [800, 300]);
    await panel.paint(500, 300);
    await panel.take('erase');
    await panel.stroke([500, 240], [500, 360]);
    await panel.paint(500, 300, false);
    await panel.press('paper-button');
    await panel.page.locator(byId('paper')).evaluate((paper) => Promise.all(paper.getAnimations().map((move) => move.finished)));
    await panel.paint(300, 300);
    const screen = await panel.state(() => {
      const canvas = document.querySelector('.sl-ink canvas');
      const box = canvas.getBoundingClientRect();
      const scale = canvas.width / box.width;
      return [300, 500, 700].map((x) => {
        const dots = canvas.getContext('2d').getImageData((x - box.left - 4) * scale, (300 - box.top - 4) * scale, 8 * scale, 8 * scale).data;
        return dots.some((dot, at) => at % 4 === 3 && dot > 60);
      });
    });
    const picture = await paintedIn(panel, await give(panel), [296, 296], [496, 296], [696, 296]);
    const split = [true, false, true];
    assert.deepEqual({ screen, picture }, { screen: split, picture: split }, 'the gap stays on the sheet and in the picture');
    await panel.close();
  });

  it('leaves no hole when you put the eraser away in the middle of a rub', async () => {
    const panel = await open();
    await panel.stroke([100, 200], [500, 200]);
    await panel.paint(300, 200);
    await panel.take('erase');
    await panel.page.mouse.move(300, 200);
    await panel.page.mouse.down();
    await panel.page.mouse.move(300, 260, { steps: 4 });
    await panel.paint(300, 200, false);
    await panel.keys('Escape');
    await panel.page.mouse.up();
    await panel.state(() => window.xdiveLayerBridge.setInteractive(true));
    await assert.doesNotReject(panel.paint(300, 200), 'Escape brings the paint back');
    await panel.close();
  });

  it('shows 2,000 brush lines again quickly after you gave them away', async () => {
    const ops = Array.from({ length: 2000 }, (_, n) => {
      const x = 50 + n % 50 * 22;
      const y = 50 + Math.floor(n / 50) * 16;
      return {
        id: `line:${n}`, sequence: n + 1, tool_ref: 'tool:brush', made_by: 'actor:human', layer_path: '/workspace/default',
        target: { address: 'screen:primary' }, created_at: '2026-12-22T16:36:10Z',
        body: { brush: {}, style: { stroke_width: 8 }, coordinate_sets: [{ points: [{ values: [x, y] }, { values: [x + 16, y] }] }], effects: {} },
      };
    });
    const drawing = { id: 'drawing:manymany', kind: 'drawing', made_by: 'actor:human', x: 40, y: 40, width: 1120, height: 660,
      data: { paper: 0, given_at: '2026-12-22T16:37:10Z', refs: ops.map((op) => op.id) } };
    const panel = await inApp(emptyService({ ops, items: [drawing] }));
    await panel.page.waitForFunction(() => document.querySelectorAll('g[data-mark-ref]').length === 2000);
    const times = await panel.state(() => Array.from({ length: 5 }, () => {
      const start = performance.now();
      window.xdiveLayerBridge.setFilters({});
      return performance.now() - start;
    }));
    const middle = times.sort((a, b) => a - b)[2];
    assert.ok(middle < 150, `showing 2,000 lines took ${middle.toFixed(1)} ms in the middle of five tries`);
    await panel.close();
  });

  it('rubs right under the pointer after a partly open sheet gets taller', async () => {
    const page = await browser.newPage({ viewport: SCREEN });
    await page.setContent(fs.readFileSync(path.join(BUILT, 'sheet.html'), 'utf8'));
    await page.evaluate(() => window.xdiveSheet.show({ lines: document.createElement('canvas').toDataURL(), first: null }));
    const openAt = (x, y) => page.locator('.sheet canvas').evaluate((canvas, [x, y]) => {
      const box = canvas.getBoundingClientRect();
      const left = (x - box.left) * canvas.width / box.width;
      const top = (y - box.top) * canvas.height / box.height;
      const dots = canvas.getContext('2d').getImageData(left - 4, top - 4, 8, 8).data;
      return dots.filter((dot, at) => at % 4 === 3 && dot < 120).length > 32;
    }, [x, y]);
    await page.mouse.click(200, 150);
    assert.ok(await openAt(200, 150), 'the first rub opens the sheet');
    await page.setViewportSize({ ...SCREEN, height: SCREEN.height * 1.5 });
    await page.waitForFunction(() => document.querySelector('.sheet').clientHeight === 1200);
    await page.mouse.click(700, 680);
    assert.deepEqual([await openAt(700, 680), await openAt(700, 1020)], [true, false], 'open under the pointer, closed farther down');
    await page.close();
  });

  it('the page that comes back lies under your sheet, and you rub it free', async () => {
    const shown = '<!doctype html><body style="margin:0;background:#c33"><button onclick="this.textContent=\'pressed\'">Press</button><script>heard = []; addEventListener("message", (e) => heard.push(e.data.open));</script>';
    const panel = await open({ service: emptyService({ shown }) });
    await panel.press('paper-button');
    await panel.press('paper-button');
    await panel.stroke([200, 200], [600, 200]);
    const drawing = await panel.state(async () => {
      const { id } = await window.xdiveLayerBridge.drawing();
      return window.xdiveLayerBridge.getState().items.find((item) => item.id === id);
    });
    const { x, y, width, height } = drawing;
    const page = (version) => ({ id: drawing.id.replace('drawing', 'page'), kind: 'page', title: 'Page', made_by: 'juno', x, y, width, height, data: { url: `/shown/a/?${version}`, answers: [drawing.id], version } });
    const put = (item) => panel.page.evaluate((item) => window.xdiveLayerBridge.putItem(item, true), item);
    await put(page(1));
    await panel.page.waitForSelector('.sl-page.is-covered');
    await panel.page.waitForFunction(() => !window.xdiveLayerBridge.getInteractive(), undefined, { timeout: 2000 });
    const inside = () => panel.page.frames().find((frame) => frame.url().includes('/shown/'));
    const heard = () => inside().evaluate(() => window.heard);
    await panel.page.waitForTimeout(100);
    assert.ok((await heard()).every((open) => open === 0), 'silent as long as nobody rubs');

    for (let rub = 0; rub < 14 && await panel.count('.sl-page.is-covered'); rub += 1) {
      const at = y + 40 + rub * 50;
      await panel.stroke([x + 10, at], [x + width - 10, at]);
      await panel.page.waitForTimeout(40);
      if (rub === 0) assert.ok((await heard()).at(-1) > 0.02);
      if (rub > 5) await panel.page.waitForTimeout(500);
    }
    assert.equal(await panel.count('.sl-page.is-covered'), 0);
    await inside().waitForFunction(() => window.heard.at(-1) === 1);
    const all = await heard();
    assert.deepEqual(all.filter((open, at) => open < all[at - 1]), [], 'louder with every rub, never quieter');
    await inside().click('button');
    assert.equal(await inside().textContent('button'), 'pressed');

    await panel.page.hover('.sl-page');
    await panel.press('cover-again');
    assert.equal(await panel.count('.sl-page.is-covered'), 1);
    await panel.keys('Enter');
    await panel.page.waitForFunction(() => !document.querySelector('.sl-page.is-covered'));

    await put(page(2));
    await panel.page.waitForFunction(() => document.querySelector('.sl-page iframe').src.endsWith('?2'));
    assert.equal(await panel.count('.sl-page.is-covered'), 0, 'the next version changes the page, and nothing covers it');
    await panel.close();
  });

  it('in the app a page is a window: the page says when it comes and when it goes', async () => {
    const whole = [0, 0, SCREEN.width, SCREEN.height];
    const old = { id: 'page:old', kind: 'page', title: 'Old', made_by: 'juno', x: 10, y: 10, width: 300, height: 200, data: { url: '/shown/b/', version: 3 } };
    const panel = await open({ screen: { here: whole, main: true, all: [whole] }, service: emptyService({ items: [old] }) });
    await panel.page.waitForFunction(() => window.told.some((one) => one.type === 'page:there'));
    const first = () => panel.told('page:there').then(([{ id, isNew, sheet }]) => [id, isNew, sheet]);
    assert.deepEqual(await first(), ['page:old', true, null], 'it came while xDive was away');
    await panel.page.evaluate((id) => window.xdiveLayerBridge.stands(id, 3), old.id);
    await panel.page.reload();
    await panel.page.waitForFunction(() => window.told.some((one) => one.type === 'page:there'));
    assert.deepEqual(await first(), ['page:old', false, null], 'now this Mac has seen it');
    assert.equal(await panel.count('.sl-page'), 0, 'nothing of it stands on the layer');

    await panel.stroke([200, 200], [600, 200]);
    const { id, place } = await panel.state(() => window.xdiveLayerBridge.drawing());
    const page = { id: id.replace('drawing', 'page'), kind: 'page', title: 'New', made_by: 'juno', ...place, data: { url: '/shown/a/', answers: [id], version: 1, source: 'a.html' } };
    await panel.page.evaluate((page) => window.xdiveLayerBridge.putItem(page, true), page);
    const there = (await panel.told('page:there')).at(-1);
    assert.deepEqual([there.id, there.isNew, there.source, there.x], [page.id, true, 'a.html', place.x]);
    assert.ok(there.sheet.lines.startsWith('data:image/png') && there.sheet.first.touches.length > 1);
    assert.ok(there.sheet.first.touches.every(({ x, y }) => x >= 0 && x <= 1 && y >= 0 && y <= 1), 'your first line, in shares of the page');
    await panel.page.waitForTimeout(100);
    await panel.paint(400, 200);
    await panel.page.evaluate((id) => window.xdiveLayerBridge.stands(id, 1), page.id);
    await panel.paint(400, 200, false);

    await panel.page.evaluate((id) => window.xdiveLayerBridge.moveItem(id, 50, 60), page.id);
    assert.equal((await panel.told('page:there')).length, 2, 'a window that was moved is not told where it stands');
    await panel.page.evaluate((id) => window.xdiveLayerBridge.removeItem(id), page.id);
    assert.deepEqual(await panel.told('page:gone'), [{ id: page.id }]);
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

  it('retries temporary errors in order and lets the next line past a permanent refusal', async () => {
    const panel = await open({ service: emptyService({ statuses: [503, 408, 429, 200, 422] }) });
    for (const y of [100, 200, 300]) await panel.stroke([100, y], [300, y]);
    await panel.page.waitForFunction(() => window.xdiveLayerBridge.unsaved().length === 0);
    const height = (op) => op.body.coordinate_sets[0].points[0].values[1];
    assert.deepEqual(panel.service.posts.map(([, op]) => height(op)), [100, 100, 100, 100, 200, 300]);
    assert.deepEqual(panel.service.ops.map(height), [100, 300]);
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
