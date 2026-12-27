// A game between two people who are both in a browser, through the page's friends (show/friends.mjs), with the real core
// and a made-up line between: asked, played, never a letter too many, and over for both. Needs the built core.
import test from 'node:test';
import assert from 'node:assert/strict';

const TICK = 40;
const NAMES = { a: 'Juno', b: 'Maya' };

/** Two pages of one engine. What one says to the other is carried by the test, in order. */
async function atTwo(does) {
  const [{ serve }, playwright] = await Promise.all([import('./film.mjs'), import('playwright')]);
  const door = await serve();
  try {
    for (const browser of ['chromium', 'webkit']) {
      const app = await playwright[browser].launch({ args: browser === 'chromium' ? ['--use-angle=metal', '--enable-gpu', '--ignore-gpu-blocklist', '--mute-audio'] : [] });
      try {
        const ends = {};
        for (const [id, other] of [['a', 'b'], ['b', 'a']]) {
          const tab = await app.newPage({ viewport: { width: 1440, height: 900 } });
          await tab.goto(`${door.at}show/gallery.html?row=-&seed=1`);
          await tab.evaluate(async ([other, name]) => {
            const { openFriends } = await import('./friends.mjs');
            window.__out = [];
            window.__said = [];
            const box = document.body.appendChild(Object.assign(document.createElement('div'), { id: 'room' }));
            box.style.cssText = 'position:fixed;inset:0';
            window.friends = await openFriends({ root: box, tell: (to, message, lane) => window.__out.push({ to, message, lane }), say: (words) => window.__said.push(words) });
            window.friends.people([{ id: other, name, key: `k${other}`, may: true }], true);
          }, [other, NAMES[other]]);
          ends[id] = { tab, id, other, sent: [] };
        }
        const carry = async () => {
          for (const end of Object.values(ends)) {
            const out = await end.tab.evaluate(() => window.__out.splice(0));
            end.sent.push(...out);
            for (const { to, message } of out) await ends[to].tab.evaluate(([from, message]) => window.friends.hear(from, message), [end.id, message]);
          }
        };
        const gone = async (ms) => { for (let at = 0; at < ms; at += TICK) { await ends.a.tab.waitForTimeout(TICK); await carry(); } };
        await does(ends, gone, browser);
      } finally { await app.close(); }
    }
  } finally { door.close(); }
}

const send = (end, game) => end.tab.evaluate(async ([game, to]) => {
  const data = await (await fetch('../built-stored-bytes/data.json')).json();
  window.friends.send(data.moments[game], [to]);
}, [game, end.other]);
const game = (end) => end.sent.filter((one) => one.message.say === 'game');
const card = (end) => end.tab.locator('.mf-panel[data-is=card]');
const stages = (end) => end.tab.locator('.mf-stage').count();

test('two browsers play: asked first, then pictures one way and a hand the other, and Escape ends it for both', { timeout: 240000 }, async () => {
  await atTwo(async ({ a, b }, gone, browser) => {
    await send(a, 'sea-pong');
    await gone(600);
    assert.equal(game(a).length + game(b).length, 0, `${browser}: nothing before a yes`);
    assert.match(await card(b).innerText(), /wants to play Sea pong/, browser);
    await card(b).getByRole('button', { name: 'Play', exact: true }).click();
    await gone(2500);
    assert.equal(await card(b).count(), 0, browser);
    assert.equal(await stages(a), 2, `${browser}: the game has a stage of its own`);
    assert.equal(await stages(b), 2, browser);
    await b.tab.mouse.move(400, 300);
    await b.tab.mouse.move(500, 600, { steps: 8 });
    await gone(800);
    assert.ok(game(a).length > 10 && game(a).some((one) => one.lane === 'cursor') && game(a).some((one) => one.lane === 'control'), `${browser}: ${game(a).length}`);
    assert.ok(game(b).some((one) => one.message.k === 'hand' && one.lane === 'cursor'), `${browser}: ${JSON.stringify(game(b).map((one) => one.message.k))}`);
    const longest = Math.max(...[...game(a), ...game(b)].map((one) => JSON.stringify(one.message).length));
    assert.ok(longest <= 15000, `${browser}: ${longest} bytes`);

    await b.tab.keyboard.press('Escape');
    await gone(1500);
    assert.ok(game(b).some((one) => one.message.k === 'bye'), `${browser}: ${JSON.stringify(game(b).map((one) => one.message.k))}`);
    assert.equal(await stages(b), 1, `${browser}: gone here`);
    await gone(3000);
    assert.equal(await stages(a), 1, `${browser}: and at the other end, which can't go on alone`);
  });
});

test('a letter goes into the game only after a press on one of its things, and never from a field', { timeout: 240000 }, async () => {
  await atTwo(async ({ a, b }, gone, browser) => {
    await send(a, 'draw-and-guess');
    await gone(600);
    await card(b).getByRole('button', { name: 'Play', exact: true }).click();
    await gone(3000);
    const keys = () => game(b).flatMap((one) => [one.message.key, ...(one.message.keys ?? [])]).filter(Boolean);
    await b.tab.keyboard.type('abc');
    await gone(500);
    assert.deepEqual(keys(), [], `${browser}: typed before a press into the game`);

    // The judge, at the bottom left. Things are painted, so the page itself has no part to look for.
    await b.tab.mouse.click(1440 * 0.055, 900 * 0.912);
    await b.tab.keyboard.type('d');
    await gone(500);
    assert.ok(keys().includes('d'), `${browser}: ${keys()}`);

    // A field of the page takes what is typed into it.
    await b.tab.evaluate(() => document.body.appendChild(Object.assign(document.createElement('input'), { id: 'chat' })).focus());
    const before = keys().length;
    await b.tab.locator('#chat').type('zzz');
    await gone(500);
    assert.equal(keys().length, before, `${browser}: ${keys()}`);

    // And a press beside the game takes the letters back.
    await b.tab.evaluate(() => document.querySelector('#chat').blur());
    await b.tab.mouse.click(720, 450);
    await b.tab.keyboard.type('q');
    await gone(500);
    assert.ok(!keys().includes('q'), `${browser}: ${keys()}`);
  });
});
