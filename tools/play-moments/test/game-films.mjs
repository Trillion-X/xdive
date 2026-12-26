// Films of a game from the click to its end: two hidden browsers on the friends' page, what one says carried to the other
// after a made-up wait. Each screen is recorded and the two are laid side by side. Needs the built core and ffmpeg.
//   node test/game-films.mjs <folder> [sea-pong tug penalty-dock]
import { execFileSync } from 'node:child_process';
import { mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { serve } from './film.mjs';
import { HANDS } from './game-hands.mjs';

const [folder, ...asked] = process.argv.slice(2);
const out = resolve(folder ?? 'game-films');
const games = asked.length ? asked : ['sea-pong', 'tug', 'penalty-dock'];
const size = { width: 960, height: 600 };
const LATE = 30;
const MOST = 150_000;
const NAMES = { a: 'Juno', b: 'Maya' };

const playwright = await import('playwright');
const door = await serve();
mkdirSync(out, { recursive: true });
const numbers = {};
const app = await playwright.chromium.launch({ args: ['--use-angle=metal', '--enable-gpu', '--ignore-gpu-blocklist', '--mute-audio'] });
try {
  for (const game of games) numbers[game] = await film(game);
} finally {
  await app.close();
  door.close();
}
writeFileSync(join(out, 'numbers.json'), `${JSON.stringify(numbers, null, 2)}\n`);
console.log(JSON.stringify(numbers, null, 2));

async function film(game) {
  const ends = {};
  const sent = [];
  for (const [id, other] of [['a', 'b'], ['b', 'a']]) {
    const raw = join(out, `raw-${game}-${id}`);
    rmSync(raw, { recursive: true, force: true });
    const context = await app.newContext({ viewport: size, recordVideo: { dir: raw, size } });
    const born = performance.now();
    const tab = await context.newPage();
    const end = (ends[id] = { id, other, context, tab, born, queue: Promise.resolve() });
    await tab.exposeFunction('carried', (message, lane) => {
      const at = performance.now();
      sent.push({ from: id, at, lane, k: message.k ?? message.say, bytes: Buffer.byteLength(JSON.stringify(message)) });
      end.queue = end.queue.then(async () => {
        await new Promise((go) => setTimeout(go, Math.max(0, at + LATE - performance.now())));
        await ends[other].tab.evaluate(([from, said]) => window.friends.hear(from, said), [id, message]).catch(() => {});
      });
    });
    await tab.goto(`${door.at}show/gallery.html?row=-&seed=1`);
    await tab.evaluate(async ([other, name, theirs]) => {
      const { openFriends } = await import('./friends.mjs');
      document.body.replaceChildren();
      document.body.style.cssText = 'margin:0;background:#16202c';
      const box = document.body.appendChild(document.createElement('div'));
      box.style.cssText = 'position:fixed;inset:0';
      const tag = document.body.appendChild(Object.assign(document.createElement('div'), { textContent: `${name}’s screen` }));
      tag.style.cssText = 'position:fixed;left:10px;bottom:8px;z-index:9999;font:14px system-ui;color:#9fb2c8;pointer-events:none';
      window.friends = await openFriends({ root: box, tell: (to, message, lane) => window.carried(message, lane), say: () => {} });
      window.friends.people([{ id: other, name: theirs, key: `k${other}`, may: true }], true);
      // The moment the game's own stage has something to draw on.
      new MutationObserver((_, watch) => {
        if (document.querySelectorAll('.mf-stage').length < 2 || !box.querySelector('.mf-stage ~ .mf-stage canvas, .mf-stage + .mf-stage canvas')) return;
        watch.disconnect();
        requestAnimationFrame(() => { window.drawn = performance.timeOrigin + performance.now(); });
      }).observe(box, { childList: true, subtree: true });
    }, [other, NAMES[id], NAMES[other]]);
    end.cpu = await context.newCDPSession(tab);
    await end.cpu.send('Performance.enable');
  }
  const { a, b } = ends;
  const busy = async (end) => (await end.cpu.send('Performance.getMetrics')).metrics.find((one) => one.name === 'TaskDuration').value;

  await a.tab.evaluate(async ([game, to]) => {
    const data = await (await fetch('../built-stored-bytes/data.json')).json();
    window.friends.send(data.moments[game], [to]);
  }, [game, 'b']);
  const card = b.tab.locator('.mf-panel[data-is=card]');
  await card.waitFor({ timeout: 10000 });
  await b.tab.waitForTimeout(1200);
  const yes = Date.now();
  await card.getByRole('button', { name: 'Play', exact: true }).click();
  await Promise.all([a, b].map((end) => end.tab.waitForFunction(() => window.drawn, null, { timeout: 20000 })));
  const first = Object.fromEntries(await Promise.all(Object.entries(ends).map(async ([id, end]) => [NAMES[id], Math.round((await end.tab.evaluate(() => window.drawn)) - yes)])));

  const began = performance.now();
  const before = await Promise.all([a, b].map(busy));
  const pressed = { a: 0, b: 0 };
  const stages = (end) => end.tab.locator('.mf-stage').count();
  let over = false;
  const hand = async (id) => {
    const end = ends[id];
    while (!over && performance.now() - began < MOST) {
      const t = performance.now() - began;
      const does = HANDS[game][id](t);
      if (does.at) await end.tab.mouse.move(does.at[0] * size.width, does.at[1] * size.height);
      else if (t > 2500 && t - pressed[id] >= does.every) {
        pressed[id] = t;
        await end.tab.mouse.click(does.press[0] * size.width, does.press[1] * size.height);
      }
      await end.tab.waitForTimeout(16);
    }
  };
  const watch = (async () => {
    while (performance.now() - began < MOST && (await stages(a)) > 1) await a.tab.waitForTimeout(100);
    over = true;
  })();
  await Promise.all([hand('a'), hand('b'), watch]);
  const lasted = (performance.now() - began) / 1000;
  const after = await Promise.all([a, b].map(busy));
  const ended = (await stages(a)) === 1;
  await a.tab.waitForTimeout(1500);

  const seconds = {};
  for (const one of sent) {
    const key = `${NAMES[one.from]} ${Math.floor((one.at - began) / 1000)}`;
    seconds[key] = (seconds[key] ?? 0) + one.bytes;
  }
  const most = (name) => Math.max(0, ...Object.entries(seconds).filter(([key]) => key.startsWith(`${name} `)).map(([, bytes]) => bytes));
  const videos = {};
  for (const end of [a, b]) {
    const video = end.tab.video();
    await end.context.close();
    videos[end.id] = await video.path();
  }
  // Both recordings from the same moment: the older one loses its beginning.
  const start = Math.max(a.born, b.born);
  const skip = (end) => ((start - end.born) / 1000).toFixed(3);
  const file = join(out, `${game}.mp4`);
  execFileSync('ffmpeg', ['-y', '-loglevel', 'error', '-ss', skip(a), '-i', videos.a, '-ss', skip(b), '-i', videos.b,
    '-filter_complex', '[0:v]fps=30,pad=iw+8:ih:0:0:white[l];[1:v]fps=30[r];[l][r]hstack=shortest=1', '-pix_fmt', 'yuv420p', '-crf', '23', file]);
  for (const id of ['a', 'b']) rmSync(join(out, `raw-${game}-${id}`), { recursive: true, force: true });
  return {
    file,
    endedByItself: ended,
    seconds: Number(lasted.toFixed(1)),
    msFromYesToDrawn: first,
    madeUpWaitOneWayMs: LATE,
    bytesInBusiestSecond: { Juno: most('Juno'), Maya: most('Maya') },
    longestMessageBytes: Math.max(...sent.map((one) => one.bytes)),
    processorShareOfOneCorePercent: { Juno: Math.round(((after[0] - before[0]) / lasted) * 100), Maya: Math.round(((after[1] - before[1]) / lasted) * 100) },
  };
}
