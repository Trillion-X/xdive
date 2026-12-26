// Maya's end of the games over two computers: a hidden, muted browser here, in the room that the app on the other computer
// opened. Records its own screen, fetches the other's pictures, lays both side by side by the clock, and says the numbers.
//   node test/game-two-macs.mjs <folder> <ssh host> [meeting folder there]
// With `-` for the host both are on this computer, one that nobody uses: the browser is seen, beside the app's screen, and
// the app's end films both.
import { execFileSync, spawn } from 'node:child_process';
import { mkdirSync, readdirSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { HANDS } from './game-hands.mjs';

const [folder, host, meet = '/tmp/world-game-meet'] = process.argv.slice(2);
const out = resolve(folder);
const games = (process.env.XDIVE_GAMES ?? 'sea-pong tug penalty-dock').split(' ');
const size = { width: 960, height: 600 };
const isHere = host === '-';
const [program, first] = isHere ? ['sh', ['-c']] : ['ssh', ['-o', 'BatchMode=yes', host]];
const ssh = (...words) => execFileSync(program, [...first, ...words], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] });
const wait = (ms) => new Promise((go) => setTimeout(go, ms));
mkdirSync(out, { recursive: true });

/** How far the other clock is ahead of this one, in milliseconds, from the quickest of five questions. */
function ahead() {
  const tries = Array.from({ length: 5 }, () => {
    const sent = Date.now();
    const there = Number(ssh('perl -MTime::HiRes=time -e "printf q(%.0f), time * 1000"'));
    return { round: Date.now() - sent, ahead: there - (sent + Date.now()) / 2 };
  });
  return tries.sort((a, b) => a.round - b.round)[0];
}

let link = '';
for (const end = Date.now() + 25 * 60_000; !link && Date.now() < end; await wait(3000)) {
  try { link = ssh(`cat ${meet}/link`).trim(); } catch { /* not there yet */ }
}
if (!link) throw new Error('The app on the other computer never wrote its link.');
const tunnel = isHere ? null : spawn('ssh', ['-N', '-o', 'BatchMode=yes', '-o', 'ExitOnForwardFailure=yes', '-L', '47831:127.0.0.1:47831', host], { stdio: 'ignore' });
const clock = isHere ? { ahead: 0, round: 0 } : ahead();
if (isHere) {
  const [left, top, width, height] = ssh(`cat ${meet}/desk`).trim().split(' ').map(Number);
  Object.assign(size, { left, top, width, height });
}
const playwright = await import('playwright');
const app = await playwright.chromium.launch({
  headless: !isHere,
  args: ['--use-angle=metal', '--enable-gpu', '--ignore-gpu-blocklist', '--mute-audio', ...(isHere ? [`--window-position=${size.left},${size.top}`, `--window-size=${size.width},${size.height}`] : [])],
});
const numbers = { clockAheadThereMs: Math.round(clock.ahead), clockQuestionRoundMs: clock.round, games: {} };
try {
  await wait(1500);
  const context = await app.newContext(isHere ? { viewport: null } : { viewport: size, recordVideo: { dir: join(out, 'maya'), size } });
  // What really goes over the line, sealed: the browser counts it for each of its channels.
  await context.addInitScript(() => {
    const Real = window.RTCPeerConnection;
    window.lines = [];
    window.RTCPeerConnection = class extends Real { constructor(...how) { super(...how); window.lines.push(this); } };
  });
  const born = Date.now();
  const tab = await context.newPage();
  await tab.goto(link);
  const card = tab.locator('.mf-panel[data-is=card]');
  const stages = () => tab.locator('.mf-stage').count();
  if (isHere) Object.assign(size, await tab.evaluate(() => ({ width: innerWidth, height: innerHeight })));
  const carried = () => tab.evaluate(async () => {
    const sum = { sent: 0, came: 0 };
    for (const line of window.lines) for (const one of (await line.getStats()).values()) if (one.type === 'data-channel') { sum.sent += one.bytesSent; sum.came += one.bytesReceived; }
    return sum;
  });
  const spans = {};
  for (const game of games) {
    await card.waitFor({ timeout: 400_000 });
    const before = await stages();
    await wait(1200);
    const yes = Date.now();
    await card.getByRole('button', { name: 'Play', exact: true }).click();
    await tab.waitForFunction((n) => document.querySelectorAll('.mf-stage').length > n && document.querySelectorAll('.mf-stage')[n].querySelector('canvas'), before, { timeout: 30_000 });
    const drawn = Date.now();
    let pressed = 0;
    let looked = { at: 0, ...await carried() };
    const most = { sent: 0, came: 0 };
    while ((await stages()) > before && Date.now() - yes < 170_000) {
      const t = Date.now() - yes;
      const does = HANDS[game].b(t);
      if (does.at) await tab.mouse.move(does.at[0] * size.width, does.at[1] * size.height);
      else if (t > 2500 && t - pressed >= does.every) {
        pressed = t;
        await tab.mouse.click(does.press[0] * size.width, does.press[1] * size.height);
      }
      if (t - looked.at >= 1000) {
        const now = { at: t, ...await carried() };
        for (const way of ['sent', 'came']) most[way] = Math.max(most[way], Math.round((now[way] - looked[way]) / (now.at - looked.at) * 1000));
        looked = now;
      }
      await wait(16);
    }
    spans[game] = { yes, till: Date.now() + 1500 };
    numbers.games[game] = { msFromYesToDrawnMaya: drawn - yes, seconds: Number(((Date.now() - yes) / 1000).toFixed(1)), endedByItself: (await stages()) <= before, bytesInMayasBusiestSecond: most };
  }
  const video = tab.video();
  await context.close();
  const whole = isHere ? null : await video.path();
  if (!isHere) execFileSync('scp', ['-q', '-r', '-o', 'BatchMode=yes', `${host}:${meet}/juno`, out]);
  for (const game of isHere ? [] : games) {
    // Juno's pictures, each shown until the next one, on this computer's clock.
    const shots = readdirSync(join(out, 'juno')).filter((name) => name.startsWith(`${game}-`)).map((name) => ({ name, at: Number(name.slice(game.length + 1, -4)) - clock.ahead })).sort((a, b) => a.at - b.at);
    if (!shots.length) continue;
    const list = join(out, `${game}.txt`);
    writeFileSync(list, shots.map((shot, n) => `file '${join(out, 'juno', shot.name)}'\nduration ${(((shots[n + 1]?.at ?? shot.at + 100) - shot.at) / 1000).toFixed(3)}\n`).join(''));
    const file = join(out, `${game}.mp4`);
    execFileSync('ffmpeg', ['-y', '-loglevel', 'error', '-f', 'concat', '-safe', '0', '-i', list, '-ss', ((shots[0].at - born) / 1000).toFixed(3), '-i', whole,
      '-filter_complex', `[0:v]scale=${size.width}:${size.height}:force_original_aspect_ratio=decrease,pad=${size.width + 8}:${size.height}:0:0:white,fps=30[l];[1:v]fps=30[r];[l][r]hstack=shortest=1`,
      '-pix_fmt', 'yuv420p', '-crf', '23', file]);
    numbers.games[game].file = file;
  }
} finally {
  await app.close();
  tunnel?.kill();
}
writeFileSync(join(out, 'numbers.json'), `${JSON.stringify(numbers, null, 2)}\n`);
console.log(JSON.stringify(numbers, null, 2));
