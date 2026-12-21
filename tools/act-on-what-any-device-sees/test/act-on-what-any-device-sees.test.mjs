// tool:act-on-what-any-device-sees: its rows name only model files kept by BLAKE3 and no person's device; gaze reads
// both eyes the same way across the picture; a stream switch picks the device whose own words were heard; and every
// program refuses a request with no device rows before anything starts.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const doWork = fileURLToPath(new URL('../do-work/', import.meta.url));
const settings = JSON.parse(readFileSync(new URL('../read-data/settings.json', import.meta.url), 'utf8'));
const rows = JSON.parse(readFileSync(new URL('../what-this-tool-does-and-how-to-run-it.json', import.meta.url), 'utf8')).records.map(r => r.payload);
const python = process.env.PYTHON ?? 'python3';
const has = spawnSync(python, ['-c', 'import cv2, numpy, blake3'], { encoding: 'utf8' }).status === 0;

test('every model file is named with its address and BLAKE3, and no command row names a person\'s device', () => {
  for (const model of Object.values(settings.gestures.models)) {
    assert.match(model.blake3, /^[0-9a-f]{64}$/);
    assert.match(model.url, /^https:\/\//);
  }
  for (const row of settings.steer.commands) assert.equal(row.device, undefined, 'a switch finds its device by the device row\'s own words');
  for (const row of rows) assert.ok(fs(row.invoke.run), row.id);
});
const fs = run => /do-work\/(classify|gestures|steer-a-stream|teach)\.py \{request_file\}$/.test(run);

test('gaze reads the two eyes across the picture the same way, so looking left is left for both', { skip: !has }, () => {
  const script = `import sys, json
sys.path.insert(0, ${JSON.stringify(doWork)})
from gestures import gaze_of
from common import SETTINGS
class P:
    def __init__(s, x, y): s.x, s.y = x, y
marks = SETTINGS["gestures"]["eye_points"]
def face(shift):
    f = {}
    for eye, (l, r) in {"left": (0.30, 0.40), "right": (0.60, 0.70)}.items():
        m = marks[eye]
        f[m["inner"]], f[m["outer"]] = (P(r, 0.5), P(l, 0.5)) if eye == "left" else (P(l, 0.5), P(r, 0.5))
        f[m["top"]], f[m["bottom"]] = P((l + r) / 2, 0.45), P((l + r) / 2, 0.55)
        f[m["iris"]] = P(l + (r - l) * shift, 0.5)
    return f
print(json.dumps([gaze_of(face(s), SETTINGS["gestures"])["across"] for s in (0.1, 0.5, 0.9)]))`;
  const done = spawnSync(python, ['-I', '-c', script], { encoding: 'utf8' });
  assert.equal(done.status, 0, done.stderr);
  assert.deepEqual(JSON.parse(done.stdout), ['left', 'centre', 'right']);
});

test('a hand holding a microphone does not hide the other hand\'s deliberate gesture', { skip: !has }, () => {
  assert.ok(settings.gestures.hands >= 2, 'both hands are watched (settings gestures.hands)');
  // The recognizer's answer for frame 141 s of the talking-to-camera recording (Dec 17 2026): the microphone hand None 0.91,
  // the raised hand Pointing_Up 0.78.
  const script = `import sys, json
sys.path.insert(0, ${JSON.stringify(doWork)})
from gestures import hand_to_read
from common import SETTINGS
class C:
    def __init__(s, n, v): s.category_name, s.score = n, v
deliberate = {row["gesture"]: row for row in SETTINGS["gestures"]["deliberate"]}
print(json.dumps([hand_to_read([[C("None", 0.91)], [C("Pointing_Up", 0.78)]], deliberate),
                  hand_to_read([[C("None", 0.91)], [C("Open_Palm", 0.6)]], deliberate)]))`;
  const done = spawnSync(python, ['-I', '-c', script], { encoding: 'utf8' });
  assert.equal(done.status, 0, done.stderr);
  assert.deepEqual(JSON.parse(done.stdout), [['Pointing_Up', 0.78, 1], ['None', 0.91, 0]]);
});

test('a request with no device rows is refused before any device or model starts', { skip: !has }, () => {
  for (const program of ['classify.py', 'gestures.py', 'steer-a-stream.py', 'teach.py']) {
    const done = spawnSync(python, ['-I', join(doWork, program), '-'], { input: JSON.stringify({ labels: ['a', 'b'] }), encoding: 'utf8', timeout: 60000 });
    assert.notEqual(done.status, 0, program);
    assert.match(done.stderr, /give the devices as rows/, program);
  }
});

test('teaching says the furthest cell with its place and the change it needs, in the settings\' words', { skip: !has }, () => {
  // A 6x6 target and a view equal to it except one dark cell at the bottom right: the step names that cell and "lighter".
  const program = `
import sys, json, numpy as np
sys.path.insert(0, ${JSON.stringify(doWork)})
from common import SETTINGS
import importlib.util
spec = importlib.util.spec_from_file_location('teach', ${JSON.stringify(join(doWork, 'teach.py'))})
teach = importlib.util.module_from_spec(spec); spec.loader.exec_module(teach)
s = SETTINGS['teach']
target = np.full((240, 240, 3), 200, np.uint8)
view = target.copy(); view[200:240, 200:240] = 20
want, seen = teach.lab_cells(target, s['grid']), teach.lab_cells(view, s['grid'])
gap = np.linalg.norm(want - seen, axis=2)
r, c = np.unravel_index(int(gap.argmax()), gap.shape)
print(json.dumps({'cell': [int(r), int(c)], 'step': teach.step_words(seen[r, c], want[r, c], r, c, s), 'same': teach.step_words(want[0, 0], want[0, 0], 0, 0, s)}))
`;
  const done = spawnSync(python, ['-I', '-c', program], { encoding: 'utf8', timeout: 60000 });
  assert.equal(done.status, 0, done.stderr);
  const said = JSON.parse(done.stdout);
  assert.deepEqual(said.cell, [5, 5]);
  assert.equal(said.step, settings.teach.words.step.replace('{place}', 'bottom right').replace('{change}', settings.teach.words.lighter));
  assert.equal(said.same, settings.teach.words.step.replace('{place}', 'top left').replace('{change}', settings.teach.words.matches));
});
