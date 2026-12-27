// The page an app loads, with a game on it: two of them, each another person's, with a made-up line between. What the
// app would hear is kept and passed on by the test. In the browser engine of Chrome and in the one the Mac apps use.
import test from 'node:test';
import assert from 'node:assert/strict';

const PEOPLE = ['Juno', 'Maya'];
const TICK = 33;

/** Two app pages of one engine, and a clock that moves both and carries what one says to the other. */
async function atTwo(does) {
  const [{ serve }, playwright] = await Promise.all([import('./film.mjs'), import('playwright')]);
  const door = await serve();
  try {
    for (const browser of ['chromium', 'webkit']) {
      const app = await playwright[browser].launch({ args: browser === 'chromium' ? ['--use-angle=metal', '--enable-gpu', '--ignore-gpu-blocklist'] : [] });
      try {
        const ends = {};
        for (const me of PEOPLE) {
          const tab = await app.newPage({ viewport: { width: 1440, height: 900 } });
          // As in an app: the page hands everything it says to the app and takes no keys of its own.
          await tab.addInitScript(() => { window.__said = []; window.chrome = { ...window.chrome, webview: { postMessage: (what) => window.__said.push(what) } }; });
          await tab.goto(`${door.at}show/moments.html?hand&me=${me}&seed=1`);
          await tab.waitForFunction(() => window.__said.some((one) => one.c === 'ready'));
          ends[me] = { tab, me, said: [] };
        }
        const gone = async (ms) => {
          for (let at = 0; at < ms; at += TICK) {
            for (const end of Object.values(ends)) {
              await end.tab.evaluate((ms) => window.moments.step(ms), TICK);
              const said = await end.tab.evaluate(() => window.__said.splice(0));
              end.said.push(...said);
              for (const { message, to } of said.filter((one) => one.c === 'send')) {
                for (const other of Object.values(ends)) {
                  if (other !== end && (!to || to === other.me)) await other.tab.evaluate(([message, from]) => window.moments.heard(message, from), [message, end.me]);
                }
              }
            }
          }
        };
        await does(ends, gone, browser);
      } finally { await app.close(); }
    }
  } finally { door.close(); }
}

const invite = (end, id, row = 'sea-pong') => end.tab.evaluate(([row, id, me, people]) => window.moments.game(row, { id, me, from: 'Juno', people }), [row, id, end.me, PEOPLE]);
const sent = (end, id) => end.said.filter((one) => one.c === 'send' && one.message.id === id).map((one) => one.message.k);
const ended = (end) => end.said.filter((one) => one.c === 'ended');

test('a game on the app’s page: its runs are its own, and what stops one stage leaves the other', { timeout: 240000 }, async () => {
  await atTwo(async (ends, gone, browser) => {
    const { Juno, Maya } = ends;
    const row = await Maya.tab.evaluate(async () => (await (await fetch('../built-stored-bytes/data.json')).json()).moments['sea-pong']);
    const runs = {};
    for (const end of [Juno, Maya]) runs[end.me] = await invite(end, 'g1', row);
    assert.ok(runs.Juno >= 1e5 && runs.Maya >= 1e5, `${browser}: ${JSON.stringify(runs)}`);
    await gone(2500);
    assert.ok(sent(Juno, 'g1').length > 10, `${browser}: the starter sends pictures: ${sent(Juno, 'g1').length}`);
    assert.ok(Maya.said.some((one) => one.c === 'wants' && one.pointer), `${browser}: the friend's page asks for the pointer`);

    // A moment of this page's own beside the game has a number below every game's.
    const own = await Maya.tab.evaluate(() => window.moments.play({ id: 'mine', name: 'Mine', words: 'Mine.', how: { again: 'again' }, do: [{ text: 'hello', for: 'stay', with: { look: 'subtitle' } }] }));
    assert.ok(own < 1e5, `${browser}: ${own}`);
    await gone(200);
    await Maya.tab.evaluate((own) => window.moments.stop(own), own);
    await gone(400);
    assert.deepEqual(ended(Maya).map((one) => one.run), [own], `${browser}: only its own run ended`);
    assert.ok(!sent(Maya, 'g1').includes('bye'), `${browser}: still in the game`);

    await Maya.tab.evaluate((run) => window.moments.stop(run), runs.Maya);
    await gone(600);
    assert.ok(sent(Maya, 'g1').includes('bye'), `${browser}: ${sent(Maya, 'g1')}`);
    assert.ok(ended(Maya).some((one) => one.run === runs.Maya && one.key === 'g1'), `${browser}: ${JSON.stringify(ended(Maya))}`);
  });
});

test('a game stopped while it is still being made leaves as soon as it is there', { timeout: 240000 }, async () => {
  await atTwo(async ({ Maya }, gone, browser) => {
    await Maya.tab.evaluate(() => { window.__run = window.moments.game('sea-pong', { id: 'g2', me: 'Maya', from: 'Juno', people: ['Juno', 'Maya'] }); window.moments.stop('g2'); });
    await Maya.tab.evaluate(() => window.__run);
    await gone(600);
    assert.ok(sent(Maya, 'g2').includes('bye'), `${browser}: ${sent(Maya, 'g2')}`);
    assert.ok(ended(Maya).some((one) => one.key === 'g2' && one.why === 'stopped'), `${browser}: ${JSON.stringify(ended(Maya))}`);
  });
});
