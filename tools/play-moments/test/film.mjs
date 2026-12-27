#!/usr/bin/env node
// Films a page frame by frame in a hidden browser, so anybody can look at what they made without using the person's
// screen. The page has no clock of its own: it puts `ready` (a promise) and `step(ms)` on the window.
//
//   node film.mjs 'show/gallery.html?row=cha-ching' [--ms 4000] [--every 50] [--sheet 12] [--size 1440x900]
//                 [--out folder] [--video] [--browser webkit] [--do '[{"at":500,"run":"stage.stop()"}]']
//
// Writes sheet.png (the frames side by side), the frames, and film.mp4 with --video. Prints one line of JSON.
//
// A moment: `node film.mjs 'show/moments.html?film=cha-ching' --video --size 1920x1080` films it as the Mac does, as
// long as it lasts at 30 pictures a second, with its sounds under it. `--own` is the folder of `own/…` files.
import { createServer } from 'node:http';
import { execFileSync } from 'node:child_process';
import { mkdirSync, readFileSync, rmSync } from 'node:fs';
import { dirname, extname, join, normalize, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import * as playwright from 'playwright';

const tool = dirname(dirname(fileURLToPath(import.meta.url)));
const tools = dirname(tool);
const KINDS = { '.html': 'text/html', '.mjs': 'text/javascript', '.js': 'text/javascript', '.css': 'text/css', '.json': 'application/json',
  '.wasm': 'application/wasm', '.svg': 'image/svg+xml', '.png': 'image/png', '.webp': 'image/webp', '.jpg': 'image/jpeg', '.gif': 'image/gif',
  '.wav': 'audio/wav', '.mp3': 'audio/mpeg', '.m4a': 'audio/mp4', '.woff2': 'font/woff2', '.glsl': 'text/plain', '.mp4': 'video/mp4' };

/** The tools folder on a port only this computer can reach. `made`: a folder with files a test made, under `/made/`. */
export async function serve({ made } = {}) {
  const server = createServer((request, response) => {
    const path = normalize(decodeURIComponent(new URL(request.url, 'http://here').pathname));
    try {
      const bytes = readFileSync(made && path.startsWith('/made/') ? join(made, path.slice(6)) : join(tools, path));
      const type = KINDS[extname(path)] ?? 'application/octet-stream';
      // A browser goes to a place in a video only when it may ask for a part of the file.
      const [, from, to] = /^bytes=(\d+)-(\d*)$/.exec(request.headers.range ?? '') ?? [];
      if (from === undefined || Number(from) >= bytes.length) return response.writeHead(200, { 'content-type': type, 'accept-ranges': 'bytes' }).end(bytes);
      const end = to ? Math.min(Number(to), bytes.length - 1) : bytes.length - 1;
      response.writeHead(206, { 'content-type': type, 'accept-ranges': 'bytes', 'content-range': `bytes ${from}-${end}/${bytes.length}` }).end(bytes.subarray(Number(from), end + 1));
    } catch { response.writeHead(404).end(); }
  });
  await new Promise((done) => server.listen(0, '127.0.0.1', done));
  return { at: `http://127.0.0.1:${server.address().port}/play-moments/`, close: () => server.close() };
}

/**
 * The sounds of a film, laid where the player's list says (see show/film.mjs): start in the file, loop, speed,
 * loudness, and the fade of one that is cut off. Gives ffmpeg's inputs and filter for the track `[a]`.
 */
export function soundtrack(sounds, { ms, ceiling, own }) {
  const rate = 48000;
  const at = (milliseconds) => Math.round((milliseconds * rate) / 1000);
  const file = ({ file, kind }) => (own && file.startsWith('own/') ? join(own, file.slice(4)) : join(tool, file.includes('/') ? file : `pieces/${kind}s/${file}`));
  const tracks = sounds.map((one, i) => {
    const long = one.until - one.at;
    return `[${i + 1}:a]${[
      // One channel goes to both ears as loud as it is, as the player has it; ffmpeg's own way makes it quieter.
      `aresample=${rate}`, 'aformat=sample_fmts=fltp', 'pan=stereo|FL=FC+FL|FR=FC+FR', `atrim=start_sample=${at(one.from)}`, 'asetpts=PTS-STARTPTS',
      ...(one.loop ? [...(one.round ? [`atrim=end_sample=${at(one.round)}`] : []), `aloop=loop=-1:size=${one.round ? at(one.round) : 2 ** 31 - 1}`] : []),
      `atrim=end_sample=${at(long * one.speed)}`,
      ...(one.speed === 1 ? [] : [`asetrate=${Math.round(rate * one.speed)}`, `aresample=${rate}`]),
      `volume=${one.loud}`,
      ...(one.fade ? [`afade=t=out:st=${Math.max(0, long - one.fade) / 1000}:d=${one.fade / 1000}`] : []),
      `adelay=delays=${at(one.at)}S:all=1`,
    ].join(',')}[s${i}]`;
  });
  const mix = `${sounds.map((_, i) => `[s${i}]`).join('')}amix=inputs=${sounds.length}:normalize=0:dropout_transition=0,`
    + `alimiter=limit=${ceiling}:level=false:latency=true,apad,atrim=end_sample=${at(ms)}[a]`;
  return { inputs: sounds.flatMap((one) => ['-i', file(one)]), filter: [...tracks, mix].join(';') };
}

export async function film(page, { ms, every, sheet = 12, size = [1440, 900], out, video = false, browser = 'chromium', doing = [], own } = {}) {
  out = resolve(out ?? join('/tmp/moments/films', page.replace(/[^a-z0-9]+/gi, '-').replace(/^-|-$/g, '').slice(-80)));
  rmSync(out, { recursive: true, force: true });
  mkdirSync(join(out, 'frames'), { recursive: true });
  const [door, app] = await Promise.all([serve(), playwright[browser].launch({ args: browser === 'chromium' ? ['--use-angle=metal', '--enable-gpu', '--ignore-gpu-blocklist'] : [] })]);
  const wrong = [];
  try {
    const tab = await app.newPage({ viewport: { width: size[0], height: size[1] } });
    tab.on('pageerror', (error) => wrong.push(String(error.stack ?? error).slice(0, 600)));
    tab.on('console', (line) => { if (line.type() === 'error') wrong.push(line.text().slice(0, 600)); });
    tab.on('response', (answer) => { if (answer.status() >= 400 && !answer.url().endsWith('/favicon.ico')) wrong.push(`${answer.status()} ${answer.url()}`); });
    // What a moment that lets the screen stand still gets: the page as it is, without the moment.
    await tab.exposeFunction('stillOfDesk', async () => `data:image/png;base64,${(await tab.screenshot({ style: '#stage { visibility: hidden }' })).toString('base64')}`);
    await tab.goto(door.at + page);
    // A moment's page makes its `ready` only once its rows are there.
    if (page.includes('film=')) await tab.waitForFunction(() => window.ready);
    await tab.evaluate(() => window.ready);
    const moment = await tab.evaluate(() => window.momentFilm?.ms ?? null);
    every ??= moment === null ? 50 : 1000 / 30;
    ms ??= moment ?? 4000;
    const frames = Math.max(1, Math.round(ms / every));
    const todo = [...doing].sort((a, b) => a.at - b.at);
    for (let frame = 0; frame <= frames; frame += 1) {
      while (todo.length && todo[0].at <= frame * every) await tab.evaluate(todo.shift().run);
      if (frame) await tab.evaluate((step) => window.step(step), every);
      await tab.screenshot({ path: join(out, 'frames', `${String(frame).padStart(4, '0')}.png`), omitBackground: page.includes('ground=clear') });
    }
    const said = await tab.evaluate(() => window.said ?? null);
    const each = Math.max(1, Math.floor((frames + 1) / sheet));
    const across = Math.min(4, sheet);
    const ffmpeg = (...args) => execFileSync('ffmpeg', ['-v', 'error', '-y', '-framerate', String(1000 / every), '-i', join(out, 'frames', '%04d.png'), ...args]);
    ffmpeg('-vf', `select='not(mod(n\\,${each}))',scale=${Math.round(1920 / across)}:-1,tile=${across}x${Math.ceil(sheet / across)}:padding=4`, '-frames:v', '1', '-update', '1', join(out, 'sheet.png'));
    if (video) {
      const heard = said?.sounds?.length ? soundtrack(said.sounds, { ms: said.ms, ceiling: said.ceiling, own }) : null;
      // In the colors screens expect of a video, and said so in the file, or players guess.
      const picture = 'scale=trunc(iw/2)*2:trunc(ih/2)*2:out_color_matrix=bt709:out_range=tv';
      const coded = ['-c:v', 'libx264', '-crf', '20', '-pix_fmt', 'yuv420p', '-colorspace', 'bt709', '-color_primaries', 'bt709', '-color_trc', 'bt709'];
      if (heard) ffmpeg(...heard.inputs, '-filter_complex', `[0:v]${picture}[v];${heard.filter}`, '-map', '[v]', '-map', '[a]', ...coded, '-c:a', 'aac', '-b:a', '192k', join(out, 'film.mp4'));
      else ffmpeg(...coded, '-vf', picture, join(out, 'film.mp4'));
    }
    return { page, frames: frames + 1, sheet: join(out, 'sheet.png'), ...(video && { film: join(out, 'film.mp4') }), said, wrong };
  } finally { await app.close(); door.close(); }
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const { values, positionals } = parseArgs({ allowPositionals: true, options: { ms: { type: 'string' }, every: { type: 'string' }, sheet: { type: 'string' },
    size: { type: 'string' }, out: { type: 'string' }, video: { type: 'boolean' }, browser: { type: 'string' }, do: { type: 'string' }, own: { type: 'string' } } });
  if (!positionals[0]) { console.error('Which page? node film.mjs show/gallery.html?row=cha-ching'); process.exit(2); }
  const number = (name) => (values[name] === undefined ? undefined : Number(values[name]));
  const answer = await film(positionals[0], { ms: number('ms'), every: number('every'), sheet: number('sheet'), size: values.size?.split('x').map(Number),
    out: values.out, video: values.video, browser: values.browser, doing: values.do ? JSON.parse(values.do) : undefined, own: values.own });
  console.log(JSON.stringify(answer));
  process.exit(answer.wrong.length ? 1 : 0);
}
