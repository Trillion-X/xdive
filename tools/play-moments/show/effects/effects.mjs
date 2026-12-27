// Effects are pictures that cover a place on a see-through canvas. A row of effects.json names a shader file and says
// its numbers, so this code knows no effect by its name and a new row needs no new code.
//
//   const effects = await openEffects(gl, { effects: data.effects });
//   effects.size(wide, tall, density);                 // the stage, in points. Left out: read from the canvas
//   effects.draw([item], time);                        // clears its canvas, then paints far to near. [] leaves it empty
//   effects.wipe(item, from, to);                      // → how much of it is wiped, 0 to 1. On the instance that draws it
//
// item: { name, piece, box: [left, top, wide, tall], at: [x, y], age, for, many, speed, colour, seed,
//         pointer: [x, y], down, see, calm, with: { …the row's own settings } }
// Points are the stage's. `age` and `for` are milliseconds. `for` left out or not a number means it stays; to make
// a staying effect leave, give it `for = age + rows[name].out` and it goes the way its row says.

const WHOLE = 'uv = vec2(gl_VertexID & 1, gl_VertexID >> 1); gl_Position = vec4(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, 0.0, 1.0);';

const PLACE = `#version 300 es
uniform vec2 box;
out vec2 spot;
void main() { vec2 uv; ${WHOLE} spot = uv * box; }`;

const HEAD = `#version 300 es
precision highp float;
precision highp int;
uniform vec2 box;        // the place, in points
uniform vec2 point;      // what it is about, from the place's top left
uniform vec2 pointer;    // the pointer, from the place's top left
uniform float held;      // 1 when there is a pointer
uniform float age;       // seconds since it started
uniform float t;         // seconds of motion: age at the row's speed
uniform float life;      // 0 to 1 of its whole time, 0 when it stays
uniform float span;      // seconds of its whole time, 0 when it stays
uniform float enter;     // 0 to 1 while it comes in
uniform float leave;     // 0 to 1 while it goes
uniform float many;
uniform float speed;
uniform float seed;
uniform float pixel;     // the size of one drawn pixel, in points
uniform vec3 colour;
uniform sampler2D memoryMap; // what was wiped, or the lines that were drawn
uniform vec2 drawn;          // when the first and the last of those lines were drawn, in seconds
`;

const TAIL = `
in vec2 spot;
out vec4 result;
uniform float see;
void main() {
  vec4 c = effect(spot);
  float a = clamp(c.a, 0.0, 1.0);
  vec3 p = max(c.rgb, 0.0) * a;
  // a grain of one step keeps long soft slopes from showing bands
  float grain = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715)))) - 0.5;
  if (a > 0.0) { a = clamp(a + grain / 255.0, 0.0, 1.0); p += grain / 255.0 * a; }
  result = clamp(vec4(p, a), 0.0, 1.0) * see;
}`;

const COPY_PLACE = `#version 300 es
out vec2 uv;
void main() { ${WHOLE} }`;

const COPY = `#version 300 es
precision highp float;
uniform sampler2D drawn;
uniform vec2 part;
uniform vec2 texel;
in vec2 uv;
out vec4 result;
void main() {
  vec2 from = vec2(uv.x * part.x, (1.0 - uv.y) * part.y);
  result = texture(drawn, clamp(from, texel * 0.5, part - texel * 0.5));
}`;

const clamp = (x, least, most) => Math.min(most, Math.max(least, x));
const rgb = (hex) => { const n = parseInt(String(hex).replace('#', ''), 16) || 0; return [(n >> 16 & 255) / 255, (n >> 8 & 255) / 255, (n & 255) / 255]; };
const number = (x, otherwise) => (Number.isFinite(Number(x)) && x !== null && x !== '' ? Number(x) : otherwise);

export async function openEffects(gl, { effects }) {
  const rows = effects.rows ?? effects;
  const read = async (file) => { const answer = await fetch(new URL(file, import.meta.url)); return answer.ok ? answer.text() : null; };
  const common = await read('common.glsl');
  const sources = {};
  await Promise.all(Object.entries(rows).map(async ([name, row]) => { if (row.file) sources[name] = await read(row.file); }));

  const made = new Map();     // name → program, or null when it would not build
  const memories = new Map(); // one item → what is wiped of it, or what was drawn on it
  const numbers = new Map();  // one item → its numbers as they are now, on their way to what is asked
  let stage = null;
  let before = null;          // the time of the last draw, for what grows back
  let copy = null;
  let target = null;
  const empty = gl.createVertexArray();

  const blank = texture(1, 1, new Uint8Array(1));

  function texture(wide, tall, bytes) {
    const it = gl.createTexture();
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, it);
    gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1);
    gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, false);
    gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.R8, wide, tall, 0, gl.RED, gl.UNSIGNED_BYTE, bytes);
    for (const [key, value] of [[gl.TEXTURE_MIN_FILTER, gl.LINEAR], [gl.TEXTURE_MAG_FILTER, gl.LINEAR],
      [gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE], [gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE]]) gl.texParameteri(gl.TEXTURE_2D, key, value);
    return it;
  }

  function build(vertex, fragment, name) {
    const program = gl.createProgram();
    for (const [kind, source] of [[gl.VERTEX_SHADER, vertex], [gl.FRAGMENT_SHADER, fragment]]) {
      const shader = gl.createShader(kind);
      gl.shaderSource(shader, source);
      gl.compileShader(shader);
      if (!gl.getShaderParameter(shader, gl.COMPILE_STATUS)) console.error(`effect ${name}: ${gl.getShaderInfoLog(shader)}`);
      gl.attachShader(program, shader);
      gl.deleteShader(shader);
    }
    gl.linkProgram(program);
    if (!gl.getProgramParameter(program, gl.LINK_STATUS)) { console.error(`effect ${name}: ${gl.getProgramInfoLog(program)}`); return null; }
    const where = new Map();
    return { program, at: (key) => { if (!where.has(key)) where.set(key, gl.getUniformLocation(program, key)); return where.get(key); } };
  }

  function programOf(name) {
    if (!made.has(name)) {
      const own = Object.keys(rows[name]?.settings ?? {}).map((key) => `uniform float ${key};\n`).join('');
      made.set(name, sources[name] ? build(PLACE, `${HEAD}${own}#line 1 1\n${common}\n#line 1 2\n${sources[name]}\n${TAIL}`, name) : null);
    }
    return made.get(name);
  }

  function stageOf() {
    if (stage) return stage;
    const wide = gl.canvas.clientWidth || gl.drawingBufferWidth;
    const tall = gl.canvas.clientHeight || gl.drawingBufferHeight;
    return { wide, tall, density: gl.drawingBufferWidth / wide };
  }

  const boxOf = (item) => item.box ?? [0, 0, stageOf().wide, stageOf().tall];
  const keyOf = (item) => item.piece ?? item.key ?? `${item.name}:${item.seed ?? 0}`;

  function memoryOf(item) {
    const key = keyOf(item);
    let memory = memories.get(key);
    if (!memory) {
      const [, , wide, tall] = boxOf(item);
      const cell = Math.max(6, wide / 320, tall / 320);
      const across = Math.max(2, Math.ceil(wide / cell));
      const down = Math.max(2, Math.ceil(tall / cell));
      memory = { across, down, how: new Float32Array(across * down), bytes: new Uint8Array(across * down), dirty: false, map: null };
      memory.map = texture(across, down, memory.bytes);
      memories.set(key, memory);
    }
    return memory;
  }

  function wipe(item, from, to = from) {
    const row = rows[item.name];
    if (!row?.wipes) return 0;
    const [left, top, wide, tall] = boxOf(item);
    const memory = memoryOf(item);
    const brush = row.wipes.brush;
    const sx = memory.across / wide;
    const sy = memory.down / tall;
    const [ax, ay, bx, by] = [from[0] - left, from[1] - top, to[0] - left, to[1] - top];
    const [dx, dy] = [bx - ax, by - ay];
    const long = dx * dx + dy * dy;
    for (let j = Math.max(0, Math.floor((Math.min(ay, by) - brush) * sy)); j <= Math.min(memory.down - 1, Math.ceil((Math.max(ay, by) + brush) * sy)); j += 1) {
      for (let i = Math.max(0, Math.floor((Math.min(ax, bx) - brush) * sx)); i <= Math.min(memory.across - 1, Math.ceil((Math.max(ax, bx) + brush) * sx)); i += 1) {
        const px = (i + 0.5) / sx - ax;
        const py = (j + 0.5) / sy - ay;
        const along = long ? clamp((px * dx + py * dy) / long, 0, 1) : 0;
        const far = Math.hypot(px - dx * along, py - dy * along) / brush;
        const how = clamp((1 - far) / 0.35, 0, 1);
        const k = j * memory.across + i;
        if (how > memory.how[k]) { memory.how[k] = how; memory.dirty = true; }
      }
    }
    return share(memory);
  }

  const share = (memory) => memory.how.reduce((sum, v) => sum + v, 0) / memory.how.length;

  // A row with `traces` keeps the line the pointer draws: for each spot of a grid, how far to the nearest stroke (in
  // points) and when that stroke came by. From those two a shader can make any brush.
  const FAR = 400;

  function paper(item) {
    const key = keyOf(item);
    let memory = memories.get(key);
    if (!memory) {
      const [, , wide, tall] = boxOf(item);
      const cell = Math.max(2.5, wide / 700, tall / 700);
      const across = Math.max(2, Math.ceil(wide / cell));
      const down = Math.max(2, Math.ceil(tall / cell));
      const how = new Float32Array(across * down * 4);
      for (let k = 0; k < how.length; k += 4) { how[k] = FAR; how[k + 1] = -100; }
      memory = { across, down, how, map: gl.createTexture(), last: null, first: null, latest: 0, dirty: [0, 0, across, down] };
      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(gl.TEXTURE_2D, memory.map);
      gl.texStorage2D(gl.TEXTURE_2D, 1, gl.RGBA16F, across, down);
      for (const [name, value] of [[gl.TEXTURE_MIN_FILTER, gl.LINEAR], [gl.TEXTURE_MAG_FILTER, gl.LINEAR],
        [gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE], [gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE]]) gl.texParameteri(gl.TEXTURE_2D, name, value);
      memories.set(key, memory);
    }
    return memory;
  }

  function stroke(memory, box, from, to, thick) {
    const sx = memory.across / box[2];
    const sy = memory.down / box[3];
    const radius = thick / 2;
    const reach = Math.min(FAR, radius * 7 + 3 / sx);      // far enough for the glow round a line of light
    const [ax, ay] = from.at;
    const [dx, dy] = [to.at[0] - ax, to.at[1] - ay];
    const long = dx * dx + dy * dy;
    const left = Math.max(0, Math.floor((Math.min(ax, ax + dx) - reach) * sx));
    const right = Math.min(memory.across, Math.ceil((Math.max(ax, ax + dx) + reach) * sx));
    const top = Math.max(0, Math.floor((Math.min(ay, ay + dy) - reach) * sy));
    const bottom = Math.min(memory.down, Math.ceil((Math.max(ay, ay + dy) + reach) * sy));
    if (left >= right || top >= bottom) return;
    for (let j = top; j < bottom; j += 1) {
      for (let i = left; i < right; i += 1) {
        const px = (i + 0.5) / sx - ax;
        const py = (j + 0.5) / sy - ay;
        const along = long ? clamp((px * dx + py * dy) / long, 0, 1) : 0;
        const far = Math.hypot(px - dx * along, py - dy * along);
        if (far >= reach) continue;
        const k = (j * memory.across + i) * 4;
        // new paint lies on top: where the brush covers, the spot takes its time
        if (far < memory.how[k] || far <= radius + 1 / sx) {
          memory.how[k] = Math.min(far, memory.how[k]);
          memory.how[k + 1] = from.time + (to.time - from.time) * along;
        }
      }
    }
    memory.first ??= from.time;
    memory.latest = to.time;
    const d = memory.dirty;
    memory.dirty = d ? [Math.min(d[0], left), Math.min(d[1], top), Math.max(d[2], right), Math.max(d[3], bottom)] : [left, top, right, bottom];
  }

  // The pen is down while the pointer is held, or always when the row's `always` says so.
  function draws(item, own, going) {
    const memory = paper(item);
    const box = boxOf(item);
    const at = item.pointer && [item.pointer[0] - box[0], item.pointer[1] - box[1]];
    const on = at && !going && (item.down || own.always >= 0.5) && at[0] >= 0 && at[1] >= 0 && at[0] <= box[2] && at[1] <= box[3];
    if (on) {
      const now = { at, time: Math.max(0, number(item.age, 0)) / 1000 };
      stroke(memory, box, memory.last ?? now, now, own.width ?? 12);
      memory.last = now;
    } else memory.last = null;
    if (memory.dirty) {
      const [left, top, right, bottom] = memory.dirty;
      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(gl.TEXTURE_2D, memory.map);
      gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, false);
      gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false);
      gl.pixelStorei(gl.UNPACK_ROW_LENGTH, memory.across);
      gl.pixelStorei(gl.UNPACK_SKIP_PIXELS, left);
      gl.pixelStorei(gl.UNPACK_SKIP_ROWS, top);
      gl.texSubImage2D(gl.TEXTURE_2D, 0, left, top, right - left, bottom - top, gl.RGBA, gl.FLOAT, memory.how);
      for (const name of [gl.UNPACK_ROW_LENGTH, gl.UNPACK_SKIP_PIXELS, gl.UNPACK_SKIP_ROWS]) gl.pixelStorei(name, 0);
      memory.dirty = null;
    }
    return memory;
  }

  function remember(item, row, passed) {
    const memory = memories.get(keyOf(item));
    if (!memory) return blank;
    const back = row.wipes?.back;
    if (back && passed > 0) {
      for (let k = 0; k < memory.how.length; k += 1) {
        if (memory.how[k] > 0) { memory.how[k] = Math.max(0, memory.how[k] - passed / back); memory.dirty = true; }
      }
    }
    if (memory.dirty) {
      for (let k = 0; k < memory.how.length; k += 1) memory.bytes[k] = Math.round(memory.how[k] * 255);
      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(gl.TEXTURE_2D, memory.map);
      gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1);
      gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, false);
      gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false);
      gl.texSubImage2D(gl.TEXTURE_2D, 0, 0, 0, memory.across, memory.down, gl.RED, gl.UNSIGNED_BYTE, memory.bytes);
      memory.dirty = false;
    }
    return memory.map;
  }

  // Soft effects are drawn small into one shared picture that only ever grows, then laid over the place.
  function room(wide, tall) {
    if (target && target.wide >= wide && target.tall >= tall) return target;
    const size = [Math.max(wide, target?.wide ?? 0), Math.max(tall, target?.tall ?? 0)];
    if (target) { gl.deleteTexture(target.map); gl.deleteFramebuffer(target.frame); }
    const map = gl.createTexture();
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, map);
    gl.texStorage2D(gl.TEXTURE_2D, 1, gl.RGBA8, size[0], size[1]);
    for (const [key, value] of [[gl.TEXTURE_MIN_FILTER, gl.LINEAR], [gl.TEXTURE_MAG_FILTER, gl.LINEAR],
      [gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE], [gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE]]) gl.texParameteri(gl.TEXTURE_2D, key, value);
    const frame = gl.createFramebuffer();
    gl.bindFramebuffer(gl.FRAMEBUFFER, frame);
    gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, map, 0);
    target = { wide: size[0], tall: size[1], map, frame };
    return target;
  }

  // How far in or out it is, and what is shown to people who want no motion: its still picture, faded in and out.
  function clock(item, row) {
    const age = Math.max(0, number(item.age, 0));
    const whole = number(item.for, 0);
    const coming = whole ? Math.min(row.in ?? 0, whole * 0.4) : row.in ?? 0;
    const going = whole ? Math.min(row.out ?? 0, whole * 0.5) : row.out ?? 0;
    const pace = number(item.speed, 1);
    // what a person draws is not motion of ours: it keeps its own clock
    if (item.calm && !row.traces) {
      const still = row.still ?? row.ms / 2;
      const fade = clamp(age / 400, 0, 1) * (whole ? clamp((whole - age) / 400, 0, 1) : 1);
      return { age: still, motion: still, life: whole ? still / Math.max(whole, still * 2) : 0, span: whole ? Math.max(whole, still * 2) : 0, enter: 1, leave: 0, fade };
    }
    return { age, motion: age * pace, life: whole ? clamp(age / whole, 0, 1) : 0, span: whole,
      enter: coming ? clamp(age / coming, 0, 1) : 1,
      leave: whole && going ? clamp((age - (whole - going)) / going, 0, 1) : 0,
      fade: whole && age >= whole ? 0 : 1 };
  }

  // A number that is changed while the effect runs gets there in a quarter of a second or so, not in a jump.
  function toward(held, key, wanted, passed, calm) {
    const was = held[key];
    return (held[key] = was === undefined || calm ? wanted : was + (wanted - was) * (1 - Math.exp(-passed / 220)));
  }

  // The row's own numbers, and `level`: how far the effect goes, 0 to 1. A row says which of its numbers that is,
  // from where to where. A row that says nothing comes less strongly instead.
  function numbersOf(item, row, passed) {
    let held = numbers.get(keyOf(item));
    if (!held) numbers.set(keyOf(item), held = {});
    // a material may set some of the row's numbers, and the step's own words win over it
    const asked = { ...row.materials?.[item.with?.material], ...item.with };
    const level = number(asked.level, null);
    const own = {};
    for (const [key, rule] of Object.entries(row.settings ?? {})) {
      // a word of a list is told to the shader as its place in the list, and never eased
      if (rule.choices) { own[key] = Math.max(0, rule.choices.indexOf(asked[key] ?? rule.start)); continue; }
      let wanted = number(asked[key], number(rule.start, 0));
      if (level !== null && row.level?.of === key) wanted = row.level.from + clamp(level, 0, 1) * (row.level.to - row.level.from);
      own[key] = toward(held, key, clamp(wanted, rule.least, rule.most), passed, item.calm);
    }
    const plain = level !== null && !row.level && !row.settings?.level;
    return { own, strength: toward(held, ' see', plain ? clamp(level, 0, 1) : 1, passed, item.calm) };
  }

  function draw(list, time) {
    const passed = before === null ? 0 : Math.max(0, time - before);
    before = time;
    const here = new Set(list.map(keyOf));
    for (const [key, memory] of memories) if (!here.has(key)) { gl.deleteTexture(memory.map); memories.delete(key); }
    for (const key of numbers.keys()) if (!here.has(key)) numbers.delete(key);
    const screen = gl.getParameter(gl.FRAMEBUFFER_BINDING);
    const view = gl.getParameter(gl.VIEWPORT);
    const whole = stageOf();
    gl.bindVertexArray(empty);
    for (const flag of [gl.DEPTH_TEST, gl.STENCIL_TEST, gl.CULL_FACE, gl.SCISSOR_TEST]) gl.disable(flag);
    gl.blendEquation(gl.FUNC_ADD);
    gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
    gl.colorMask(true, true, true, true);
    gl.clearColor(0, 0, 0, 0);
    gl.clear(gl.COLOR_BUFFER_BIT);
    if (!list.length) before = null;

    for (const item of list) {
      const row = rows[item.name];
      const program = row && programOf(item.name);
      if (!program) continue;
      const now = clock(item, row);
      const { own, strength } = numbersOf(item, row, passed);
      const see = clamp(number(item.see, 1), 0, 1) * now.fade * strength;
      if (see <= 0) continue;
      const [left, top, wide, tall] = boxOf(item);
      if (wide <= 0 || tall <= 0) continue;
      const scale = row.scale ?? 1;
      const small = scale < 1;
      const w = Math.max(1, Math.round(wide * whole.density * scale));
      const h = Math.max(1, Math.round(tall * whole.density * scale));
      const onScreen = [Math.round(left * whole.density), Math.round(gl.drawingBufferHeight - (top + tall) * whole.density),
        Math.round(wide * whole.density), Math.round(tall * whole.density)];
      const line = row.traces ? draws(item, own, now.leave > 0) : null;
      const map = line ? line.map : remember(item, row, passed);

      if (small) {
        const aside = room(w, h);
        gl.bindFramebuffer(gl.FRAMEBUFFER, aside.frame);
        gl.disable(gl.BLEND);
        gl.viewport(0, 0, w, h);
      } else {
        gl.bindFramebuffer(gl.FRAMEBUFFER, screen);
        gl.enable(gl.BLEND);
        gl.viewport(...onScreen);
      }

      const at = item.at ?? [left + wide / 2, top + tall / 2];
      const finger = item.pointer;
      gl.useProgram(program.program);
      gl.uniform2f(program.at('box'), wide, tall);
      gl.uniform2f(program.at('point'), at[0] - left, at[1] - top);
      gl.uniform2f(program.at('pointer'), finger ? finger[0] - left : -1e5, finger ? finger[1] - top : -1e5);
      gl.uniform1f(program.at('held'), finger ? 1 : 0);
      gl.uniform1f(program.at('age'), now.age / 1000);
      gl.uniform1f(program.at('t'), now.motion / 1000);
      gl.uniform1f(program.at('life'), now.life);
      gl.uniform1f(program.at('span'), now.span / 1000);
      gl.uniform1f(program.at('enter'), now.enter);
      gl.uniform1f(program.at('leave'), now.leave);
      gl.uniform1f(program.at('many'), Math.max(1, number(item.many, 1)));
      gl.uniform1f(program.at('speed'), number(item.speed, 1));
      gl.uniform1f(program.at('seed'), Math.abs(Math.floor(number(item.seed, 1))) % 100003);
      gl.uniform1f(program.at('pixel'), wide / w);
      gl.uniform3f(program.at('colour'), ...rgb(item.colour ?? row.colour ?? '#ffffff'));
      gl.uniform1f(program.at('see'), see);
      for (const [key, value] of Object.entries(own)) gl.uniform1f(program.at(key), value);
      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(gl.TEXTURE_2D, map);
      gl.uniform1i(program.at('memoryMap'), 0);
      gl.uniform2f(program.at('drawn'), line?.first ?? 0, line?.latest ?? 0);
      gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);

      if (small) {
        copy ??= build(COPY_PLACE, COPY, 'copy');
        gl.bindFramebuffer(gl.FRAMEBUFFER, screen);
        gl.enable(gl.BLEND);
        gl.viewport(...onScreen);
        gl.useProgram(copy.program);
        gl.bindTexture(gl.TEXTURE_2D, target.map);
        gl.uniform1i(copy.at('drawn'), 0);
        gl.uniform2f(copy.at('part'), w / target.wide, h / target.tall);
        gl.uniform2f(copy.at('texel'), 1 / target.wide, 1 / target.tall);
        gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
      }
    }
    gl.bindVertexArray(null);
    gl.bindFramebuffer(gl.FRAMEBUFFER, screen);
    gl.viewport(...view);
  }

  return {
    rows,
    draw,
    wipe,
    size(wide, tall, density) { stage = { wide, tall, density }; },
    close() {
      for (const it of made.values()) if (it) gl.deleteProgram(it.program);
      for (const memory of memories.values()) gl.deleteTexture(memory.map);
      if (target) { gl.deleteTexture(target.map); gl.deleteFramebuffer(target.frame); }
      if (copy) gl.deleteProgram(copy.program);
      gl.deleteTexture(blank);
      gl.deleteVertexArray(empty);
      made.clear();
      memories.clear();
      numbers.clear();
    },
  };
}
