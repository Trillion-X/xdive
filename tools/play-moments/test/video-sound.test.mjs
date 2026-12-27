// A video is heard, and a part of it is a part: the real player in a hidden browser, with a made-up video whose picture
// says which frame it is and whose sound beeps at the start of every second. The core is a stand-in that says what the
// real one says (do-work/rust/tests/clips.rs holds that), so the player is measured on its own. Nothing is heard: what
// would reach the speaker is turned to nothing just before it.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, before, describe, test } from 'node:test';
import * as playwright from 'playwright';
import { serve } from './film.mjs';

const FPS = 30;
let made, door;

/** 30 seconds: the frame's number in twelve black and white blocks along the bottom, a beep at every full second. */
export function timedVideo(file) {
  execFileSync('ffmpeg', ['-v', 'error', '-y', '-f', 'lavfi', '-i', `testsrc2=s=640x360:r=${FPS}:d=30`,
    '-f', 'lavfi', '-i', `color=black:s=12x1:r=${FPS}:d=30,format=yuv420p,geq=lum='if(mod(floor(N/pow(2,X)),2),235,16)':cb=128:cr=128,scale=640:40:flags=neighbor`,
    '-f', 'lavfi', '-i', `aevalsrc='if(lt(mod(t,1),0.05),0.5*sin(2*PI*1000*t),0)':s=48000:d=30`,
    '-filter_complex', '[0][1]overlay=0:H-h[v]', '-map', '[v]', '-map', '2:a', '-c:v', 'libx264', '-preset', 'veryfast', '-pix_fmt', 'yuv420p', '-g', '60',
    '-c:a', 'aac', '-b:a', '160k', '-movflags', '+faststart', file]);
  execFileSync('ffmpeg', ['-v', 'error', '-y', '-i', file, '-vn', '-c:a', 'pcm_s16le', '-ar', '48000', file.replace(/\.mp4$/, '.wav')]);
}

before(async () => {
  made = mkdtempSync(join(tmpdir(), 'moments-video-'));
  timedVideo(join(made, 'timed.mp4'));
  door = await serve({ made });
});
after(() => {
  door?.close();
  rmSync(made, { recursive: true, force: true });
});

/** Before the page: nothing reaches the speaker, and what was started is written down. */
function quiet() {
  const connect = AudioNode.prototype.connect;
  AudioNode.prototype.connect = function (to, ...more) {
    if (to !== this.context.destination) return connect.call(this, to, ...more);
    const off = this.context.createGain();
    off.gain.value = 0;
    connect.call(off, to);
    connect.call(this, off, ...more);
    return to;
  };
  window.started = [];
  const { start, stop } = AudioBufferSourceNode.prototype;
  AudioBufferSourceNode.prototype.start = function (when, offset, duration) {
    window.started.push({ source: this, context: this.context, when: this.context.currentTime, offset, duration, ended: null });
    return start.call(this, when, offset, ...(duration === undefined ? [] : [duration]));
  };
  AudioBufferSourceNode.prototype.stop = function (when) {
    const one = window.started.find((other) => other.source === this);
    if (one) one.ended = when;
    return stop.call(this, when);
  };
}

/** The player with a core that shows the video and asks for its sound, as the real one does. */
async function play({ cut, speed = 1, long, core: own }) {
  const { openStage } = await import('/play-moments/show/stage.mjs');
  const { openSound } = await import('/play-moments/show/sound-in-a-page.mjs');
  const data = await (await fetch('/play-moments/built-stored-bytes/data.json')).json();
  data.videos = { timed: { words: 'Timed', takes: [{ file: '/made/timed.wav', ms: 30000 }] } };
  const speaker = openSound({ address: (command) => command.file });
  const show = { c: 'show', piece: 1, run: 1, thing: 'video:timed', kind: 'video', name: 'timed', at: [720, 450], size: [640, 360], front: 1, move: 'appear',
    with: { ...(cut && { cut }), ...(speed !== 1 && { speed }) }, moves: false, taps: false, keys: false, who: 'me', where: 'screen', for: long, seed: 1 };
  const sound = { c: 'sound', piece: 2, of: 1, run: 1, thing: 'video:timed', kind: 'video', name: 'timed', loud: 1, loop: false, speed, ...(cut && { cut }) };
  const core = {
    call: (asked) => (asked.do === 'open' ? { ok: true, stage: 1 } : asked.do === 'start' ? { ok: true, run: 1, out: [show, sound] }
      : asked.do === 'stop' ? { ok: true, out: [{ c: 'clear', run: 1 }, { c: 'ended', run: 1, why: 'stopped' }] } : { ok: true, out: [], next: 100 }),
    frame: () => new Float32Array(0),
  };
  const root = document.body.appendChild(Object.assign(document.createElement('div'), { style: 'position:fixed;inset:0' }));
  const stage = await openStage({ root, core, data, pieces: (kind) => (kind === 'video' ? '/made/timed.mp4' : null), host: speaker });
  window.stage = stage;
  /** For every picture that is shown: which frame it is, and where the sound is at that instant. */
  window.seen = [];
  const read = Object.assign(document.createElement('canvas'), { width: 12, height: 1 }).getContext('2d', { willReadFrequently: true });
  const watch = (video) => video.requestVideoFrameCallback((now, frame) => {
    const one = window.started.at(-1);
    if (one) {
      const clock = one.context.getOutputTimestamp();
      // The browser with no speaker may give no timestamp: then the context's own clock says it.
      const at = clock.contextTime > 0 ? clock.contextTime + (frame.expectedDisplayTime - clock.performanceTime) / 1000
        : one.context.currentTime + (frame.expectedDisplayTime - performance.now()) / 1000;
      read.drawImage(video, 0, video.videoHeight - 20, video.videoWidth, 1, 0, 0, 12, 1);
      const pixels = read.getImageData(0, 0, 12, 1).data;
      let number = 0;
      for (let bit = 0; bit < 12; bit += 1) if (pixels[bit * 4] > 127) number += 2 ** bit;
      window.seen.push({ time: frame.expectedDisplayTime, media: frame.mediaTime, number, sound: one.offset + (at - one.when) * speed });
    }
    watch(video);
  });
  new MutationObserver((changes, self) => {
    const video = root.querySelector('video');
    if (video) {
      window.video = video;
      window.jumps = 0;
      video.addEventListener('seeking', () => { window.jumps += 1; });
      watch(video);
      self.disconnect();
    }
  }).observe(root, { childList: true, subtree: true });
  stage.start({ id: 'one' });
}

/** How many pictures this computer shows of the same video with no player at all: what a slow one can't do is not our fault. */
async function alone() {
  const video = Object.assign(document.createElement('video'), { src: '/made/timed.mp4', muted: true, width: 640 });
  document.body.append(video);
  await new Promise((done) => { video.oncanplaythrough = done; });
  let pictures = 0;
  const count = () => video.requestVideoFrameCallback(() => { pictures += 1; count(); });
  count();
  await video.play();
  await new Promise((done) => { setTimeout(done, 3000); });
  video.remove();
  return pictures;
}

for (const browser of ['chromium', 'webkit']) {
  describe(`a video that is heard, in ${browser}`, () => {
    let app, tab, wrong, plain;
    before(async () => {
      app = await playwright[browser].launch();
      wrong = [];
      tab = await app.newPage({ viewport: { width: 1440, height: 900 } });
      tab.on('pageerror', (error) => wrong.push(String(error.stack ?? error).slice(0, 600)));
      tab.on('console', (line) => { if (['error', 'warning'].includes(line.type())) wrong.push(line.text().slice(0, 300)); });
      await tab.addInitScript(quiet);
      await tab.goto(`${door.at}test/blank.html`);
      plain = await tab.evaluate(alone);
      await tab.evaluate(play, { cut: [8000, 21000], long: 13000 });
    });
    after(() => app?.close());

    test('picture and sound start together and stay together for more than ten seconds', async () => {
      await tab.waitForTimeout(14_500);
      const seen = await tab.evaluate(() => window.seen);
      const did = await tab.evaluate(() => ({ jumps: window.jumps, missed: window.video.getVideoPlaybackQuality?.().droppedVideoFrames, at: window.video.currentTime }));
      console.log(`MEASURED ${browser}: ${seen.length} pictures of 390, ${did.jumps} jumps, ${did.missed} missed, stands at ${did.at}; `
        + `a plain video beside nothing: ${plain} pictures of 90 in three seconds`);
      const started = await tab.evaluate(() => window.started.map(({ offset, duration }) => ({ offset, duration })));
      assert.deepEqual(started, [{ offset: 8, duration: 13 }], 'the sound of the part, once');
      assert.ok(seen.length > 200, `${seen.length} pictures were seen. ${wrong.join(' | ')}`);
      // A frame is there from its own time for a thirtieth of a second, so the sound is that far ahead of it, give or take.
      const off = seen.map((one) => one.sound - (one.media + 0.5 / FPS));
      const after = (seconds) => off.filter((_, i) => seen[i].time - seen[0].time >= seconds * 1000);
      const most = (list) => Math.max(...list.map(Math.abs)) * 1000;
      const mean = (list) => (list.reduce((sum, one) => sum + one, 0) / list.length) * 1000;
      console.log(`MEASURED ${browser}: ${seen.length} pictures; off at most ${most(after(0.5)).toFixed(1)} ms after half a second, `
        + `${most(after(10)).toFixed(1)} ms after ten, mean ${mean(after(0.5)).toFixed(1)} ms; first ${(off[0] * 1000).toFixed(1)} ms; frames read ${seen[0].number} to ${seen.at(-1).number}`);
      assert.ok(Math.abs(seen[0].number - 8 * FPS) <= 1, `first frame ${seen[0].number}`);
      const last = seen.at(-1).number;
      assert.ok(last === 21 * FPS || last === 21 * FPS - 1, `last frame ${last}`);
      assert.ok(most(after(0.5)) < 40, `off ${most(after(0.5))} ms`);
      assert.ok(after(10).length > 20 && most(after(10)) < 40, `after ten seconds off ${most(after(10))} ms`);
    });

    test('a stop takes picture and sound at once', async () => {
      await tab.evaluate(play, { cut: [2000, 20000], long: 18000 });
      await tab.waitForFunction(() => window.started.length === 2);
      await tab.waitForTimeout(500);
      const gone = await tab.evaluate(() => {
        const at = performance.now();
        window.stage.stop();
        const one = window.started.at(-1);
        return { videos: document.querySelectorAll('video').length, ended: one.ended - one.context.currentTime, took: performance.now() - at };
      });
      assert.equal(gone.videos, 1, 'only the one of the test before, which has ended');
      assert.ok(gone.ended >= 0 && gone.ended < 0.035, `the sound stops in ${gone.ended * 1000} ms`);
      assert.ok(gone.took < 100, `the picture in ${gone.took} ms`);
    });
  });
}
