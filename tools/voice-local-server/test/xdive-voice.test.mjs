// The voice inside xdive.app, run without sound on its own port. Needs the built program and an installed voice:
//   XDIVE_VOICE_PROGRAM=<xdive-voice> XDIVE_VOICE_MODELS=<folder> node --test tools/voice-local-server/test/xdive-voice.test.mjs
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import http from 'node:http';

const { XDIVE_VOICE_PROGRAM: program, XDIVE_VOICE_MODELS: models } = process.env;
const skip = program && models ? false : 'set XDIVE_VOICE_PROGRAM and XDIVE_VOICE_MODELS';
const PORT = 18179;
const LINE = 'The first line has quite a few words in it, so it takes a while to say. And then it goes on a little longer.';
let voice;
let ended;

function ask(method, path, body, headers = {}) {
  return new Promise((resolve, reject) => {
    const request = http.request({ host: '127.0.0.1', port: PORT, method, path, headers }, (response) => {
      const parts = [];
      response.on('data', (part) => parts.push(part));
      response.on('end', () => resolve({ status: response.statusCode, data: Buffer.concat(parts) }));
    });
    request.on('error', reject);
    request.end(body ? JSON.stringify(body) : undefined);
  });
}
const post = (path, body, headers) => ask('POST', path, body, headers);
const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

before(async () => {
  if (skip) return;
  // The registry address goes nowhere: an installed voice needs no internet.
  voice = spawn(program, ['serve', '--models', models, '--port', String(PORT)], {
    env: { HOME: process.env.HOME, XDIVE_VOICE_PLAYBACK: 'mute', XDIVE_VOICE_REST_SECONDS: '2', REGISTRY_URL: 'http://127.0.0.1:9' },
    stdio: ['pipe', 'inherit', 'inherit'],
  });
  ended = new Promise((resolve) => voice.on('exit', resolve));
  for (let i = 0; i < 150; i += 1) {
    if (await ask('GET', '/health').catch(() => null)) return;
    await wait(200);
  }
  assert.fail('it did not start');
});
after(() => voice?.kill());

test('it offers the voices the registry names, the default first', { skip }, async () => {
  const { voices } = JSON.parse((await ask('GET', '/v1/audio/voices')).data);
  assert.equal(voices.length, 28);
  assert.deepEqual(voices[0], { id: 'record:voice:kokoro-af_heart', name: 'Heart (US woman)', engine: 'kokoro', paid: false, default: true, sex: 'female' });
  assert.equal(voices.find((v) => v.id.endsWith('bm_george')).name, 'George (UK man)');
});

test('speech is a wav file, and an unknown voice or an empty line is refused', { skip }, async () => {
  const wav = await post('/v1/audio/speech', { input: 'Hello there.', voice: 'record:voice:kokoro-am_adam' });
  assert.equal(wav.data.subarray(0, 4).toString(), 'RIFF');
  assert.ok(wav.data.length > 24_000, 'at least half a second');
  assert.equal((await post('/v1/audio/speech', { input: 'Hello.', voice: 'clive' })).status, 400);
  assert.equal((await post('/v1/audio/say', { input: ' ' })).status, 400);
});

test('say answers when the line has been heard, and lines keep their order', { skip }, async () => {
  const wav = await post('/v1/audio/speech', { input: LINE });
  const long = (wav.data.length - 44) / 48;
  const start = Date.now();
  const heard = [];
  const first = post('/v1/audio/say', { input: LINE, volume: 0.5 }).then((r) => { heard.push('first'); return r; });
  await wait(50);
  const second = post('/v1/audio/say', { input: 'Second.' }).then(() => heard.push('second'));
  const receipt = JSON.parse((await first).data);
  assert.equal(receipt.voice, 'record:voice:kokoro-af_heart');
  assert.equal(receipt.stopped, false);
  assert.equal(receipt.backend, 'mute');
  assert.equal(receipt.audible, false);
  assert.equal(receipt.rendered_frames, 0);
  assert.ok(receipt.expected_frames > 0);
  const took = Date.now() - start;
  assert.ok(took > long && took < long + 4000, `${took} ms for a line of ${long} ms`);
  await second;
  assert.deepEqual(heard, ['first', 'second']);
});

test('a line that was made ready begins at once, while the one before it is still being made too', { skip }, async () => {
  const LINES = ['It is the deep drum, and nothing else comes close to it.', 'By far the best one we have.'];
  const spoken = async (line) => ((await post('/v1/audio/speech', { input: line })).data.length - 44) / 48;
  const lasts = [await spoken(LINES[0]), await spoken(LINES[1])];
  const start = Date.now();
  const first = post('/v1/audio/say', { input: LINES[0] });
  await wait(20);
  assert.deepEqual(JSON.parse((await post('/v1/audio/ready', { input: LINES[1] })).data), { ok: true });
  assert.ok(Date.now() - start < 200, 'nobody waits until it is made');
  await first;
  const second = Date.now();
  await post('/v1/audio/say', { input: LINES[1] });
  const gap = Date.now() - second - lasts[1];
  console.log(`the first took ${Math.round(second - start - lasts[0])} ms to begin, the next one ${Math.round(gap)} ms`);
  assert.ok(gap < 60, `${gap} ms`);
  assert.equal((await post('/v1/audio/ready', { input: ' ' })).status, 400);
  // They went on talking, so what it was to say first is never said. Its new answer doesn't wait until that is made.
  const begins = async (old) => {
    const line = `By far, and that is ${old.length ? 'the second' : 'the first'} time I say so.`;
    const lasts = await spoken(line);
    for (const input of [...old, line]) await post('/v1/audio/ready', { input });
    const asked = Date.now();
    await post('/v1/audio/say', { input: line });
    return Date.now() - asked - lasts;
  };
  const alone = await begins([]);
  const behind = await begins([`${LINE} One.`, `${LINE} Two.`, `${LINE} Three.`]);
  console.log(`made ready just before: ${Math.round(alone)} ms to begin, and ${Math.round(behind)} ms behind three lines nobody hears`);
  assert.ok(behind < alone + 700, `${behind} ms`);
});

test('stop ends the line and the ones waiting, and the next line still speaks', { skip }, async () => {
  const lines = [post('/v1/audio/say', { input: LINE }), wait(50).then(() => post('/v1/audio/say', { input: LINE }))];
  await wait(1500);
  const start = Date.now();
  assert.equal((await post('/v1/audio/stop', { fade_out_ms: 55 })).status, 200);
  for (const line of lines) assert.equal(JSON.parse((await line).data).stopped, true);
  assert.ok(Date.now() - start < 1000, 'both end at once');
  assert.equal(JSON.parse((await post('/v1/audio/say', { input: 'Hello.' })).data).stopped, false);
});

test('a web page cannot make it speak', { skip }, async () => {
  assert.equal((await post('/v1/audio/say', { input: 'Hi.' }, { origin: 'https://example.com' })).status, 403);
  assert.equal((await ask('GET', '/v1/audio/voices', null, { host: 'example.com:18179' })).status, 403);
});

test('it lets go of its memory when nobody asks, and speaks again when somebody does', { skip }, async () => {
  const megabytes = () => Number(execFileSync('ps', ['-o', 'rss=', '-p', String(voice.pid)])) / 1024;
  await post('/v1/audio/speech', { input: LINE });
  const busy = megabytes();
  await wait(4000);
  const resting = megabytes();
  console.log(`memory: ${Math.round(busy)} MB busy, ${Math.round(resting)} MB at rest`);
  assert.ok(resting < busy / 2, 'at least half is given back');
  const start = Date.now();
  assert.equal((await post('/v1/audio/speech', { input: 'Hello.' })).status, 200);
  assert.ok(Date.now() - start < 4000, `awake again in ${Date.now() - start} ms`);
});

test('it ends when the service that started it ends', { skip }, async () => {
  voice.stdin.end();
  assert.equal(await Promise.race([ended, wait(3000).then(() => 'still running')]), 0);
});
