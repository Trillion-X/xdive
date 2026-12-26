// What only a real page can show. In the browser engine of Chrome and in the one the Mac apps use.
import test from 'node:test';
import assert from 'node:assert/strict';

const still = { play: 'live:screen-still', with: { size: 1, place: 'middle' }, for: 1500, leave: 'shatter' };

/** Does something in a page of each engine: the gallery, with nothing playing. */
async function inEach(does) {
  const [{ serve }, playwright] = await Promise.all([import('./film.mjs'), import('playwright')]);
  const door = await serve();
  try {
    for (const browser of ['chromium', 'webkit']) {
      const app = await playwright[browser].launch({ args: browser === 'chromium' ? ['--use-angle=metal', '--enable-gpu', '--ignore-gpu-blocklist'] : [] });
      try {
        await does(await app.newPage({ viewport: { width: 1440, height: 900 }, deviceScaleFactor: 2 }), browser, `${door.at}show/gallery.html?row=-&seed=1`);
      } finally { await app.close(); }
    }
  } finally { door.close(); }
}
const pass = (tab, ms) => tab.evaluate(async (ms) => { for (let at = 0; at < ms; at += 16) await window.player.step(16); }, ms);

// A moment that freezes the screen is only believed if nobody sees it happen: the picture that lies over the screen has to be
// the screen, point for point.
test('the frozen screen cannot be told from the real one, and stays sharp while it breaks', async (t) => {
  await inEach(async (tab, browser, page) => {
    const screen = async () => `data:image/png;base64,${(await tab.screenshot({ style: '#stage { visibility: hidden }' })).toString('base64')}`;
    await tab.exposeFunction('stillOfDesk', screen);
    await tab.goto(page);
    await tab.evaluate(() => window.ready);
    const real = await screen();
    await tab.evaluate((still) => window.player.start({ id: 'one', name: 'One', words: 'One.', how: { again: 'again' }, do: [still] }, { seed: 1, test: true }), still);
    await pass(tab, 100);
    const shown = `data:image/png;base64,${(await tab.screenshot()).toString('base64')}`;
    const { most, drawn } = await tab.evaluate(async (both) => {
      const [a, b] = await Promise.all(both.map(async (src) => {
        const image = Object.assign(new Image(), { src });
        await image.decode();
        const pen = Object.assign(document.createElement('canvas'), { width: image.width, height: image.height }).getContext('2d');
        pen.drawImage(image, 0, 0);
        return pen.getImageData(0, 0, image.width, image.height).data;
      }));
      return { most: a.reduce((most, value, i) => Math.max(most, Math.abs(value - b[i])), 0), drawn: document.querySelector('#stage canvas').width };
    }, [real, shown]);
    t.diagnostic(`${browser}: at most ${most} of 255 apart, drawn ${drawn} points wide`);
    assert.equal(drawn, 2880, `${browser}: as fine as the glass`);
    assert.ok(most <= 3, `${browser}: ${most} of 255 apart somewhere`);
    await pass(tab, 1900);
    const broken = await tab.evaluate(() => document.querySelector('#stage canvas').width);
    assert.ok(broken >= 2160, `${browser}: ${broken} points wide while it breaks`);
  });
});

test('typed words come letter by letter, line after line, and no line ever jumps', async () => {
  await inEach(async (tab, browser, page) => {
    await tab.goto(page);
    await tab.evaluate(() => window.ready);
    const words = 'Nobody had told me the comma was load-bearing 👩‍🚀';
    await tab.evaluate((words) => window.player.start({ id: 'one', name: 'One', words: 'One.', how: { again: 'again' }, do: [{ text: words, move: 'type', for: 3000, with: { look: 'subtitle', size: 0.3, place: 'middle' } }] }, { seed: 1, test: true }), words);
    const seen = [];
    for (let at = 0; at < 1300; at += 100) {
      await pass(tab, 100);
      seen.push(await tab.evaluate(() => {
        const text = document.querySelector('#stage .pm-text'), rest = text.querySelector('span');
        return { here: rest ? text.firstChild.textContent : text.textContent, all: text.textContent, box: [text.offsetWidth, text.offsetHeight], cut: getComputedStyle(text.closest('.pm-look')).clipPath };
      }));
    }
    const here = seen.map((one) => one.here);
    assert.ok(here.every((text) => words.startsWith(text)) && here.every((text, i) => !i || text.length >= here[i - 1].length), `${browser}: ${JSON.stringify(here)}`);
    assert.ok(new Set(here).size > 7 && here.at(-1) === words, `${browser}: ${JSON.stringify(here)}`);
    assert.ok(seen.every((one) => one.all === words && one.cut === 'none' && `${one.box}` === `${seen[0].box}`), `${browser}: ${JSON.stringify(seen)}`);
    assert.ok(seen[0].box[1] > 60, 'it is more than one line');
  });
});

test('letters cut from magazines are laid down one by one, and a screen that types by itself is never wiped', async () => {
  await inEach(async (tab, browser, page) => {
    await tab.goto(page);
    await tab.evaluate(() => window.ready);
    const step = (look, place) => ({ text: 'Guess who?', move: 'type', for: 3000, with: { look, size: 0.3, place } });
    await tab.evaluate((steps) => window.player.start({ id: 'one', name: 'One', words: 'One.', how: { again: 'again' }, do: steps }, { seed: 1, test: true }), [step('letters', 'left'), step('arcade', 'right')]);
    const seen = [];
    for (let at = 0; at < 900; at += 60) {
      await pass(tab, 60);
      seen.push(await tab.evaluate(() => ({
        laid: [...document.querySelectorAll('.pm-scrap')].filter((scrap) => getComputedStyle(scrap).visibility === 'visible').length,
        cuts: [...document.querySelectorAll('#stage .pm-look')].map((look) => getComputedStyle(look).clipPath),
      })));
    }
    const laid = seen.map((one) => one.laid);
    assert.ok(laid.every((many, i) => !i || many >= laid[i - 1]) && new Set(laid).size > 4 && laid.at(-1) === 9, `${browser}: ${laid}`);
    assert.ok(seen.every((one) => one.cuts.length === 2 && one.cuts.every((cut) => cut === 'none')), `${browser}: ${JSON.stringify(seen.map((one) => one.cuts))}`);
  });
});
