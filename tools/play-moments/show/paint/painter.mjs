// The painter: draws flat pictures as things made of something, in a light, by a hand.
// Neighbours of one material and one style are drawn in one call. Materials, styles and lights are rows of numbers (read-data/).
//
//   const painter = await openPainter(canvas, { materials, styles, lights, seed, wash, film });
//                                                      // film: waits for its programs, so two films are the same
//   painter.picture(name, imageOrCanvasOrBitmap);      // once for each picture. Its shape is worked out here
//   painter.has(name);  painter.forget(name);
//   painter.light(name, ms);                           // the light changes softly
//   const next = painter.draw(things, time);           // far to near. → ms until it would look different, null: never
//   painter.calm(true);                                // nothing boils, burns or flickers
//   painter.size(wide, tall, density);  painter.close();
//
// a thing: { picture, x, y, wide, tall, turn, bend: {wide, tall}, see, blur, glow, depth, material, style, colour,
//            speed: [x, y] in points a second, seed, born, shape: {name, cut, seed}, part: [[x, y], …] }
// `part` is an outline in shares of the thing's box: only that part of it is there, and its broken edge is an edge.

import { covers, SIDE as SHAPE_SIDE, PAD, shapeOf } from './field.mjs';
import { MATERIAL, STYLE, SHAPES, GRAINS, pack, rgb, words as anyNumbers, wordsFor } from './numbers.mjs';

const EACH = 32;                                   // numbers for one thing
const SIDES = [512, 1024, 3456];                    // sides of the sizes a picture is kept in: small, large, and as large as the glass (at most this)
const PAGE = 508 / 512;                             // how much of its square a picture fills. A page fills it: one point of it is one of the glass
const CORNERS = 2048;                              // of all broken things in one picture
const MOST_WORK = 16e6;                            // drawn points on the glass in one picture before it is drawn coarser
const TRAIL_FROM = 120;                            // points a second before anything trails behind

export async function openPainter(canvas, { materials, styles, lights, seed = 1, wash = true, film = false }) {
  const rowsOf = (table) => table.rows ?? table;
  const tables = { material: rowsOf(materials), style: rowsOf(styles), light: rowsOf(lights) };
  const read = async (file) => (await fetch(new URL(file, import.meta.url))).text();
  const [common, things, thingsPlace, around, grain, washing] = await Promise.all(['common.glsl', 'things.glsl', 'things-place.glsl', 'around.glsl', 'grain.glsl', 'wash.glsl'].map(read));
  const gl = canvas.getContext('webgl2', { alpha: true, premultipliedAlpha: true, antialias: false, depth: false, stencil: false });
  if (!gl) throw new Error('This screen has no WebGL2, so pictures can only be shown flat.');

  const pictures = new Map();
  const state = { wide: 1, tall: 1, density: 1, wanted: 1, calm: false, lightFrom: null, lightTo: null, lightNow: null, lightMs: 0, lightAt: null, dirty: true, easySince: null, pictures: 0, time: 0 };
  const index = (table) => new Map(Object.keys(table).map((name, i) => [name, i + 1]));
  const materialAt = index(tables.material), styleAt = index(tables.style), shapeAt = index(SHAPES);
  const PLAIN_STYLE = tables.style.smooth ?? {};
  let store = null, numbers = new Float32Array(EACH * 64), parts = new Float32Array(CORNERS * 4);

  const whole = `#version 300 es
out vec2 uv;
void main() { uv = vec2(gl_VertexID & 1, gl_VertexID >> 1); gl_Position = vec4(uv * 2.0 - 1.0, 0.0, 1.0); }`;

  /** Starts a program. `ready` tells when it can be used without the screen waiting for it. */
  const together = gl.getExtension('KHR_parallel_shader_compile');
  function program(place, colour) {
    const made = start(place, colour);
    return finish(made);
  }
  function start(place, colour) {
    const made = gl.createProgram();
    for (const [kind, text] of [[gl.VERTEX_SHADER, place], [gl.FRAGMENT_SHADER, colour]]) {
      const shader = gl.createShader(kind);
      gl.shaderSource(shader, text);
      gl.compileShader(shader);
      gl.attachShader(made, shader);
      gl.deleteShader(shader);
      made[kind] = shader;
    }
    gl.linkProgram(made);
    return made;
  }
  function finish(made) {
    if (!gl.getProgramParameter(made, gl.LINK_STATUS) && !gl.isContextLost()) {
      throw new Error(`The painter's shader does not fit: ${gl.getProgramInfoLog(made)} ${gl.getShaderInfoLog(made[gl.VERTEX_SHADER]) ?? ''} ${gl.getShaderInfoLog(made[gl.FRAGMENT_SHADER]) ?? ''}`);
    }
    const at = {};
    for (let i = 0; i < gl.getProgramParameter(made, gl.ACTIVE_UNIFORMS); i += 1) {
      const { name } = gl.getActiveUniform(made, i);
      at[name.replace('[0]', '')] = gl.getUniformLocation(made, name);
    }
    return { made, at };
  }

  /** Everything that lives on the graphics card. Made at the start, and again if the card forgets it. */
  function furnish() {
    gl.getExtension('EXT_color_buffer_float') ?? gl.getExtension('EXT_color_buffer_half_float');
    gl.getExtension('OES_texture_float_linear');
    const head = heads;
    const list = anyNumbers();
    store = {
      things: program(`${head}${list.place}${common}${thingsPlace}`, `${head}${list.colour}${common}${things}`),
      around: program(whole, `${head}${common}${around}`),
      grain: program(whole, `${head}${common}${grain}`),
      wash: program(whole, `${head}${common}${washing}`),
      frame: gl.createFramebuffer(), second: gl.createFramebuffer(),
      nothing: gl.createVertexArray(), all: gl.createVertexArray(), numbers: gl.createBuffer(), room: 0,
      colours: [makeArray(gl.RGBA8, SIDES[0], 8, true), makeArray(gl.RGBA8, SIDES[1], 1, true), null], none: makeArray(gl.RGBA8, 1, 1, false),
      shapes: makeArray(gl.RGBA16F, SHAPE_SIDE, 24, false),
      free: [[], [], []], used: [0, 0, 0], shapesUsed: 0, shapesFree: [],
      parts: gl.createTexture(),
      own: new Map(), starting: null, rows: { material: [{}, ...Object.values(tables.material)], style: [PLAIN_STYLE, ...Object.values(tables.style)] },
    };
    gl.bindTexture(gl.TEXTURE_2D, store.parts);
    gl.texStorage2D(gl.TEXTURE_2D, 1, gl.RGBA32F, CORNERS, 1);
    still(gl.TEXTURE_2D, gl.NEAREST);
    store.materials = numberTable(store.rows.material, MATERIAL);
    store.styles = numberTable(store.rows.style, STYLE);
    store.cuts = numberTable([{}, ...Object.values(SHAPES)], Object.keys(Object.values(SHAPES)[0]));
    gl.bindVertexArray(store.all);
    gl.bindBuffer(gl.ARRAY_BUFFER, store.numbers);
    for (let i = 0; i < EACH / 4; i += 1) {
      gl.enableVertexAttribArray(i);
      gl.vertexAttribPointer(i, 4, gl.FLOAT, false, EACH * 4, i * 16);
      gl.vertexAttribDivisor(i, 1);
    }
    gl.bindVertexArray(null);
    makeGrains();
    store.world = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, store.world);
    gl.texStorage2D(gl.TEXTURE_2D, 6, gl.RGBA16F, 256, 256);
    still(gl.TEXTURE_2D, gl.LINEAR, gl.LINEAR_MIPMAP_LINEAR);
    state.dirty = true;
  }

  /** One material drawn by one hand, with its numbers written in. Until it is ready the program for everything draws it. */
  const heads = `#version 300 es\nprecision highp float;\nprecision highp int;\nprecision highp sampler2D;\nprecision highp sampler2DArray;\n`;
  function programFor(key) {
    let own = store.own.get(key);
    if (!own) {
      if (store.starting && !film) return store.things;
      const [material, style, how] = key.split(' ').map(Number);
      const list = wordsFor(store.rows.material[material], store.rows.style[style], { cut: how & 1, part: how & 2, plain: !(how & 4) });
      own = { made: start(`${heads}${list.place}${common}${thingsPlace}`, `${heads}${list.colour}${common}${things}`), since: 0 };
      store.own.set(key, own);
      store.starting = own;
    }
    if (own.at) return own;
    own.since += 1;
    if (!film && (together ? !gl.getProgramParameter(own.made, together.COMPLETION_STATUS_KHR) : own.since < 3)) return store.things;
    Object.assign(own, finish(own.made));
    if (store.starting === own) store.starting = null;
    return own;
  }

  function still(kind, near, far = near, edge = gl.CLAMP_TO_EDGE) {
    gl.texParameteri(kind, gl.TEXTURE_MAG_FILTER, near);
    gl.texParameteri(kind, gl.TEXTURE_MIN_FILTER, far);
    gl.texParameteri(kind, gl.TEXTURE_WRAP_S, edge);
    gl.texParameteri(kind, gl.TEXTURE_WRAP_T, edge);
  }
  function numberTable(rows, names) {
    const wide = Math.ceil(names.length / 4), made = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, made);
    gl.texStorage2D(gl.TEXTURE_2D, 1, gl.RGBA32F, wide, rows.length);
    gl.texSubImage2D(gl.TEXTURE_2D, 0, 0, 0, wide, rows.length, gl.RGBA, gl.FLOAT, pack(rows, names));
    still(gl.TEXTURE_2D, gl.NEAREST);
    return made;
  }
  function makeArray(format, side, layers, mips) {
    const texture = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D_ARRAY, texture);
    gl.texStorage3D(gl.TEXTURE_2D_ARRAY, mips ? Math.floor(Math.log2(side)) + 1 : 1, format, side, side, layers);
    still(gl.TEXTURE_2D_ARRAY, gl.LINEAR, mips ? gl.LINEAR_MIPMAP_LINEAR : gl.LINEAR);
    return { texture, format, side, layers, mips, stale: mips };
  }
  /** Twice the room, and what was there is carried over on the card itself. */
  function grow(old) {
    const next = makeArray(old.format, old.side, old.layers * 2, old.mips);
    gl.bindFramebuffer(gl.READ_FRAMEBUFFER, store.frame);
    for (let layer = 0; layer < old.layers; layer += 1) {
      gl.framebufferTextureLayer(gl.READ_FRAMEBUFFER, gl.COLOR_ATTACHMENT0, old.texture, 0, layer);
      gl.copyTexSubImage3D(gl.TEXTURE_2D_ARRAY, 0, 0, 0, layer, 0, 0, old.side, old.side);
    }
    gl.bindFramebuffer(gl.READ_FRAMEBUFFER, null);
    gl.deleteTexture(old.texture);
    return next;
  }

  /** Paper, wool, wood and the rest: drawn once by a shader, kept as small tiles that repeat. */
  function makeGrains() {
    const side = 512, layers = GRAINS.length;
    const rough = makeArray(gl.RGBA16F, side, layers, false), done = makeArray(gl.RGBA8, side, layers, true);
    gl.disable(gl.BLEND);
    gl.useProgram(store.grain.made);
    gl.bindVertexArray(store.nothing);
    gl.bindFramebuffer(gl.FRAMEBUFFER, store.frame);
    gl.viewport(0, 0, side, side);
    gl.activeTexture(gl.TEXTURE0);
    gl.uniform1i(store.grain.at.rough, 0);
    gl.uniform1f(store.grain.at.seed, seed % 97);
    for (const [turn, to] of [[0, rough], [1, done]]) {
      gl.bindTexture(gl.TEXTURE_2D_ARRAY, turn ? rough.texture : null);
      if (turn) still(gl.TEXTURE_2D_ARRAY, gl.LINEAR, gl.LINEAR, gl.REPEAT);
      gl.uniform1i(store.grain.at.turn, turn);
      for (let layer = 0; layer < layers; layer += 1) {
        gl.framebufferTextureLayer(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, to.texture, 0, layer);
        gl.uniform1i(store.grain.at.which, layer);
        gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
      }
    }
    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
    gl.bindTexture(gl.TEXTURE_2D_ARRAY, done.texture);
    still(gl.TEXTURE_2D_ARRAY, gl.LINEAR, gl.LINEAR_MIPMAP_LINEAR, gl.REPEAT);
    const sharp = gl.getExtension('EXT_texture_filter_anisotropic');
    if (sharp) gl.texParameterf(gl.TEXTURE_2D_ARRAY, sharp.TEXTURE_MAX_ANISOTROPY_EXT, 4);
    gl.generateMipmap(gl.TEXTURE_2D_ARRAY);
    gl.deleteTexture(rough.texture);
    store.grains = done;
  }

  // ---- pictures ----

  const sizeOf = (source) => [source.naturalWidth || source.videoWidth || source.width || 1, source.naturalHeight || source.videoHeight || source.height || 1];
  const board = document.createElement('canvas');

  /** `whole`: it is shown about as large as the screen. If it has that much detail it is kept that large, which takes up to 64 MB. */
  function picture(name, source, { whole = false } = {}) {
    const [wide, tall] = sizeOf(source);
    const longest = Math.max(wide, tall), box = [wide / longest, tall / longest];
    const large = whole && longest > SIDES[1] * 1.25 ? 2 : longest > SIDES[0] * 1.25 ? 1 : 0;
    const old = pictures.get(name);
    if (old && old.large !== large) forget(name);
    const kept = pictures.get(name) ?? { large };
    pictures.set(name, kept);
    Object.assign(kept, { source, box, whole, page: large === 2 && covers(source) });
    if (gl.isContextLost()) return;
    store.colours[large] ??= makeArray(gl.RGBA8, Math.min(SIDES[2], Math.max(SIDES[1], Math.round(Math.max(state.wide, state.tall) * state.wanted))), 1, true);
    if (kept.layer === undefined) {
      kept.layer = store.free[large].pop() ?? store.used[large]++;
      kept.shape = store.shapesFree.pop() ?? store.shapesUsed++;
      if (kept.layer >= store.colours[large].layers) store.colours[large] = grow(store.colours[large]);
      if ((kept.shape + 1) * 3 > store.shapes.layers) store.shapes = grow(store.shapes);
    }
    const paint = (pen, x, y, scale) => pen.drawImage(source, x - box[0] * scale / 2, y - box[1] * scale / 2, box[0] * scale, box[1] * scale);
    const to = store.colours[large], { side } = to;
    board.width = board.height = side;
    const pen = board.getContext('2d');
    pen.imageSmoothingQuality = 'high';
    paint(pen, side / 2, side / 2, kept.page ? side : side * PAGE);
    gl.bindTexture(gl.TEXTURE_2D_ARRAY, to.texture);
    gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, true);
    gl.texSubImage3D(gl.TEXTURE_2D_ARRAY, 0, 0, 0, kept.layer, side, side, 1, gl.RGBA, gl.UNSIGNED_BYTE, board);
    gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false);
    if (large === 2) board.width = board.height = 1;
    to.stale = true;
    gl.bindTexture(gl.TEXTURE_2D_ARRAY, store.shapes.texture);
    gl.texSubImage3D(gl.TEXTURE_2D_ARRAY, 0, 0, 0, kept.shape * 3, SHAPE_SIDE, SHAPE_SIDE, 3, gl.RGBA, gl.FLOAT, shapeOf(paint));
  }
  function forget(name) {
    const old = pictures.get(name);
    if (!old) return;
    pictures.delete(name);
    if (!store || old.layer === undefined) return;
    store.free[old.large].push(old.layer);
    store.shapesFree.push(old.shape);
    // The largest size is only there while somebody needs it.
    if (old.large < 2 || store.free[2].length < store.used[2]) return;
    gl.deleteTexture(store.colours[2].texture);
    [store.colours[2], store.free[2], store.used[2]] = [null, [], 0];
  }

  // ---- light ----

  function readLight(name) {
    const row = tables.light[name] ?? tables.light['as-is'] ?? {};
    const out = {};
    for (const [key, value] of Object.entries(row)) {
      if (key === 'words') continue;
      out[key] = typeof value === 'string' ? rgb(value) : Array.isArray(value) ? value.map(rgb) : value;
    }
    return out;
  }
  const blend = (a, b, t) => (Array.isArray(a) ? a.map((x, i) => x + (b[i] - x) * t) : a + (b - a) * t);
  function between(a, b, t) {
    const out = { ...b };
    for (const key of Object.keys(b)) {
      if (key === 'turns' || a[key] === undefined) continue;
      if (key.endsWith('angle')) { const way = ((b[key] - a[key] + 540) % 360) - 180; out[key] = a[key] + way * t; } else out[key] = blend(a[key], b[key], t);
    }
    return out;
  }
  function light(name, ms = 0) {
    state.lightFrom = state.lightNow ?? readLight(name);
    state.lightTo = readLight(name);
    state.lightMs = ms;
    state.lightAt = null;
    state.dirty = true;
  }
  /** The light right now: on its way to the next one, taking turns, or moving a little like a candle. */
  function lightAt(time) {
    state.lightAt ??= time;
    const t = state.lightMs > 0 ? Math.min(1, Math.max(0, (time - state.lightAt) / state.lightMs)) : 1;
    const now = t < 1 ? between(state.lightFrom, state.lightTo, t * t * (3 - 2 * t)) : { ...state.lightTo };
    if (t < 1) state.dirty = true;
    state.lightNow = { ...now };
    const seconds = state.calm ? 0 : time / 1000;
    if (now.turns?.length) {
      const at = seconds / (now.turn_s || 3), step = Math.floor(at), part = at - step, soft = part * part * (3 - 2 * part), many = now.turns.length;
      const pick = (of) => blend(now.turns[(step + of) % many], now.turns[(step + of + 1) % many], soft);
      Object.assign(now, { colour: pick(0), second_colour: pick(1), wash_colour: pick(0), wash_low: pick(1) });
    }
    if (now.flicker) {
      const wave = Math.sin(seconds * 5.1) * 0.5 + Math.sin(seconds * 8.7 + 1.3) * 0.3 + Math.sin(seconds * 2.3 + 0.7) * 0.4;
      now.strong *= 1 + wave * now.flicker;
      now.wash *= 1 + wave * now.flicker;
      now.angle += wave * now.flicker * 30;
    }
    if (!state.calm && (now.flicker || now.turns?.length)) state.dirty = true;
    return now;
  }
  const toward = (angle, height) => {
    const [a, h] = [(angle * Math.PI) / 180, (height * Math.PI) / 180];
    return [Math.sin(a) * Math.cos(h), -Math.cos(a) * Math.cos(h), Math.sin(h)];
  };
  function tellLight(at, now) {
    const times = (colour, by) => (colour ?? [1, 1, 1]).map((c) => c * by);
    gl.uniform3fv(at.mainFrom, toward(now.angle ?? -35, now.height ?? 50));
    gl.uniform3fv(at.mainColour, times(now.colour, now.strong ?? 1));
    gl.uniform3fv(at.secondFrom, toward(now.second_angle ?? 130, now.second_height ?? 20));
    gl.uniform3fv(at.secondColour, times(now.second_colour, now.second_strong ?? 0.3));
    gl.uniform3fv(at.sky, times(now.sky, now.around ?? 1));
    gl.uniform3fv(at.ground, times(now.ground, now.around ?? 1));
  }
  /** What shiny things mirror. Six pictures of the same surroundings, from sharp to soft. */
  function paintAround(now) {
    if (!state.dirty) return;
    state.dirty = false;
    gl.disable(gl.BLEND);
    gl.useProgram(store.around.made);
    tellLight(store.around.at, now);
    gl.bindVertexArray(store.nothing);
    gl.bindFramebuffer(gl.FRAMEBUFFER, store.second);
    for (let level = 0; level < 6; level += 1) {
      gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, store.world, level);
      gl.viewport(0, 0, 256 >> level, 256 >> level);
      gl.uniform1f(store.around.at.soft, level / 5);
      gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
    }
    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
  }

  // ---- drawing ----

  const chance = (a, b) => { const x = Math.sin(a * 127.1 + b * 311.7) * 43758.5453; return x - Math.floor(x); };

  function put(thing, seconds, lists, back, ghost, late = 0) {
    const kept = pictures.get(thing.picture);
    if (!kept || kept.layer === undefined || !(thing.see ?? 1) || !(thing.wide > 0) || !(thing.tall > 0)) return;
    if ((lists.count + 1) * EACH > numbers.length) { const more = new Float32Array(numbers.length * 2); more.set(numbers); numbers = more; }
    const style = tables.style[thing.style] ?? PLAIN_STYLE;
    const made = thing.material ?? style.material;          // a style may bring its own stuff: claymation is clay
    const hz = style.pose_hz || 0;
    const pose = hz ? Math.floor(seconds * hz + 0.001) : 0;
    const held = hz ? pose / hz : seconds;
    const own = Number(thing.seed) || 0;
    const speed = thing.speed ?? [0, 0], fast = Math.hypot(speed[0], speed[1]);

    const size = Math.max(thing.wide / kept.box[0], thing.tall / kept.box[1]);
    const shake = state.calm ? 0 : 1;
    const jump = (n) => (chance(own + n * 7.3, pose) - 0.5) * 2 * shake;
    const x = thing.x + back[0] + (style.shake || 0) * jump(1), y = thing.y + back[1] + (style.shake || 0) * jump(2);
    const turn = (((thing.turn || 0) + (style.shake_turn || 0) * jump(3)) * Math.PI) / 180;
    const bendWide = thing.bend?.wide ?? 1, bendTall = thing.bend?.tall ?? 1;
    const c = Math.cos(turn), s = Math.sin(turn);
    const sx = (thing.wide / kept.box[0]) * bendWide || 1e-3, sy = (thing.tall / kept.box[1]) * bendTall || 1e-3;
    let a = c * sx, b = s * sx, d = -s * sy, e = c * sy;
    // Long along the way it moves and thin across it, the same amount of stuff in total.
    const pull = 1 + ((style.squash || 1) - 1) * Math.min(1, fast / (style.squash_at || 1800));
    if (pull > 1.001 && fast > 1) {
      const [ux, uy] = [speed[0] / fast, speed[1] / fast], along = pull, across = 1 / pull;
      const xx = ux * ux * along + uy * uy * across, xy = ux * uy * (along - across), yy = uy * uy * along + ux * ux * across;
      [a, b, d, e] = [xx * a + xy * b, xy * a + yy * b, xx * d + xy * e, xy * d + yy * e];
    }
    let from = 0, corners = 0, covered = kept.box[0] * kept.box[1];
    if (thing.part?.length > 2) {
      from = lists.corners; corners = thing.part.length;
      if (from + corners > CORNERS) return;
      const across = thing.part.map(([px]) => px), down = thing.part.map(([, py]) => py);
      covered *= (Math.max(...across) - Math.min(...across)) * (Math.max(...down) - Math.min(...down));
      thing.part.forEach(([px, py], i) => {
        const [qx, qy] = thing.part[(i + 1) % corners];
        parts.set([(px - 0.5) * kept.box[0], (py - 0.5) * kept.box[1], (qx - 0.5) * kept.box[0], (qy - 0.5) * kept.box[1]], (from + i) * 4);
      });
      lists.corners += corners;
    }
    const flicker = 1 + (style.flicker || 0) * jump(4) * 0.5;
    const time = state.calm ? 0 : held % 600;
    numbers.set([
      a, b, d, e,
      x, y, kept.layer + (kept.large + (kept.page ? 1 : 0)) * 4096, (thing.see ?? 1) * ghost,
      materialAt.get(made) ?? 0, styleAt.get(thing.style) ?? 0, time, state.calm ? 0 : pose % 997,
      typeof thing.colour === 'string' ? parseInt(thing.colour.slice(1), 16) : -1, own % 1000, kept.shape * 3, size,
      Math.min(1, (thing.blur || 0) + late * (style.trail_blur || 0)), thing.glow || 0, thing.depth || 0, shapeAt.get(thing.shape?.name) ?? 0,
      thing.shape?.cut ?? 0, (thing.shape?.seed ?? own) % 1000, from, corners,
      speed[0], speed[1], kept.box[0] / 2, kept.box[1] / 2,
      (1 - Math.min(1, Math.abs(bendWide))) * 1.3, (1 - Math.min(1, Math.abs(bendTall))) * 1.3, turn, flicker,
    ], lists.count * EACH);
    const key = `${materialAt.get(made) ?? 0} ${styleAt.get(thing.style) ?? 0} ${(thing.shape?.cut > 0.0005 && shapeAt.has(thing.shape.name) ? 1 : 0) + (corners ? 2 : 0) + lists.special}`;
    const last = lists.runs.at(-1);
    if (last?.key === key) last.many += 1; else lists.runs.push({ key, from: lists.count, many: 1 });
    lists.count += 1;

    const material = tables.material[made];
    // With its shadow. What lies beside the glass is never painted.
    lists.work += Math.min(state.wide * state.tall, size * size * covered * Math.abs(bendWide * bendTall) * 2.6);
    if (!state.calm) {
      const own_hz = Math.max(hz && (style.shake || style.boil || style.flicker || material?.boil) ? hz : 0, material?.flow || material?.wobble ? hz || 60 : 0);
      if (own_hz) lists.next = Math.min(lists.next, 1000 / own_hz);
    }
  }

  /** Coarser at once when there is too much to draw, fine again only after a quiet second. */
  function settle(work, time) {
    const load = work * state.wanted * state.wanted;
    const fits = load < MOST_WORK ? state.wanted : Math.max(Math.min(1, state.wanted), Math.sqrt(MOST_WORK / work));
    const step = fits === state.wanted ? fits : Math.max(0.25, Math.floor(fits * 4) / 4);
    if (step < state.density) { state.easySince = null; resize(step); return; }
    if (step === state.density) { state.easySince = null; return; }
    state.easySince ??= time;
    if (time - state.easySince > 1000) { state.easySince = null; resize(step); }
  }
  function resize(density) {
    state.density = density;
    canvas.width = Math.max(1, Math.round(state.wide * density));
    canvas.height = Math.max(1, Math.round(state.tall * density));
  }

  const lists = { count: 0, corners: 0, work: 0, next: Infinity, special: 0, runs: [] };
  const HERE = [0, 0];
  function draw(list, time) {
    if (gl.isContextLost() || !store) return null;
    if (!state.lightTo) light('as-is');
    const special = [state.lightFrom, state.lightTo].some((row) => row?.ripples || row?.shadow_fades) ? 4 : 0;
    Object.assign(lists, { count: 0, corners: 0, work: 0, next: Infinity, special });
    lists.runs.length = 0;
    state.pictures += 1;
    const seconds = time / 1000;
    for (const thing of list) {
      const style = tables.style[thing.style] ?? PLAIN_STYLE;
      const speed = thing.speed ?? HERE;
      if (style.trail && !state.calm && Math.hypot(speed[0], speed[1]) > TRAIL_FROM) {
        for (let k = style.trail; k > 0; k -= 1) {
          const late = ((style.trail_ms || 80) * k) / style.trail / 1000;
          put(thing, seconds, lists, [-speed[0] * late, -speed[1] * late], (style.trail_see || 0.4) * (1 - k / (style.trail + 1)), k / style.trail);
        }
      }
      put(thing, seconds, lists, HERE, 1);
    }
    settle(lists.work, time);
    state.time = time;
    const now = lightAt(time);
    paintAround(now);

    for (const colours of store.colours) if (colours?.stale) { gl.bindTexture(gl.TEXTURE_2D_ARRAY, colours.texture); gl.generateMipmap(gl.TEXTURE_2D_ARRAY); colours.stale = false; }
    gl.viewport(0, 0, canvas.width, canvas.height);
    gl.clearColor(0, 0, 0, 0);
    gl.clear(gl.COLOR_BUFFER_BIT);
    gl.enable(gl.BLEND);
    gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA);

    if (wash && now.wash > 0.001) {
      const { made, at } = store.wash;
      gl.useProgram(made);
      gl.bindVertexArray(store.nothing);
      gl.uniform3fv(at.high, now.wash_colour ?? [1, 1, 1]);
      gl.uniform3fv(at.low, now.wash_low ?? now.wash_colour ?? [1, 1, 1]);
      gl.uniform1f(at.amount, now.wash);
      gl.uniform3fv(at.from, toward(now.angle ?? 0, 0));
      gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
    }
    if (lists.count) {
      gl.bindVertexArray(store.all);
      gl.bindBuffer(gl.ARRAY_BUFFER, store.numbers);
      if (numbers.byteLength > store.room) { gl.bufferData(gl.ARRAY_BUFFER, numbers.byteLength, gl.DYNAMIC_DRAW); store.room = numbers.byteLength; }
      gl.bufferSubData(gl.ARRAY_BUFFER, 0, numbers.subarray(0, lists.count * EACH));
      SLOTS.forEach(([, kind, of], i) => { gl.activeTexture(gl.TEXTURE1 + i); gl.bindTexture(kind, of()); });
      if (lists.corners) { gl.bindTexture(gl.TEXTURE_2D, store.parts); gl.texSubImage2D(gl.TEXTURE_2D, 0, 0, 0, lists.corners, 1, gl.RGBA, gl.FLOAT, parts); }
      gl.activeTexture(gl.TEXTURE0);
      let using = null, waiting = false;
      for (const run of lists.runs) {
        const wanted = programFor(run.key);
        waiting ||= wanted === store.things;
        if (wanted !== using) { using = wanted; gl.useProgram(using.made); if (using.told !== state.pictures) { using.told = state.pictures; tellAll(using.at, now); } }
        from(run.from);
        gl.drawArraysInstanced(gl.TRIANGLE_STRIP, 0, 4, run.many);
      }
      from(0);
      if (waiting) lists.next = Math.min(lists.next, 33);
    }
    gl.bindVertexArray(null);
    if (state.dirty) lists.next = Math.min(lists.next, state.lightMs > 0 && time - state.lightAt < state.lightMs ? 16 : 33);
    return Number.isFinite(lists.next) ? lists.next : null;
  }

  const SLOTS = [
    ['small', gl.TEXTURE_2D_ARRAY, () => store.colours[0].texture], ['large', gl.TEXTURE_2D_ARRAY, () => store.colours[1].texture],
    ['largest', gl.TEXTURE_2D_ARRAY, () => (store.colours[2] ?? store.none).texture],
    ['shapes', gl.TEXTURE_2D_ARRAY, () => store.shapes.texture], ['grains', gl.TEXTURE_2D_ARRAY, () => store.grains.texture],
    ['world', gl.TEXTURE_2D, () => store.world], ['materials', gl.TEXTURE_2D, () => store.materials], ['styles', gl.TEXTURE_2D, () => store.styles],
    ['cuts', gl.TEXTURE_2D, () => store.cuts], ['parts', gl.TEXTURE_2D, () => store.parts],
  ];
  function tellAll(at, now) {
    SLOTS.forEach(([name], i) => { if (at[name]) gl.uniform1i(at[name], i + 1); });
    tellLight(at, now);
    gl.uniform2f(at.stage, state.wide, state.tall);
    gl.uniform1f(at.density, state.density);
    gl.uniform1f(at.tint, now.tint ?? 0);
    gl.uniform3fv(at.shadowColour, now.shadow_colour ?? [0, 0, 0]);
    gl.uniform3f(at.shadowHow, now.shadow ?? 0.3, now.shadow_long ?? 1, now.shadow_soft ?? 1);
    gl.uniform1f(at.shadowFades, now.shadow_fades ?? 0);
    gl.uniform2f(at.net, now.ripples ?? 0, state.calm ? 0 : (state.time / 1000) % 600);
  }
  /** Where in the list of numbers the next call begins. */
  function from(first) {
    for (let i = 0; i < EACH / 4; i += 1) gl.vertexAttribPointer(i, 4, gl.FLOAT, false, EACH * 4, first * EACH * 4 + i * 16);
  }

  function size(wide, tall, density = 1) {
    Object.assign(state, { wide, tall, wanted: Math.min(2, Math.max(0.25, density)) });
    canvas.style.width = `${wide}px`;
    canvas.style.height = `${tall}px`;
    resize(state.wanted);
  }

  const lost = (event) => { event.preventDefault(); store = null; };
  const back = () => {
    furnish();
    for (const [name, kept] of [...pictures]) { pictures.delete(name); picture(name, kept.source, kept); }
  };
  canvas.addEventListener('webglcontextlost', lost);
  canvas.addEventListener('webglcontextrestored', back);
  function close() {
    canvas.removeEventListener('webglcontextlost', lost);
    canvas.removeEventListener('webglcontextrestored', back);
    pictures.clear();
    store = null;
    gl.getExtension('WEBGL_lose_context')?.loseContext();
  }

  furnish();
  light('as-is');
  return { picture, forget, has: (name) => pictures.has(name), light, draw, size, calm: (on) => { state.calm = Boolean(on); state.dirty = true; }, close, gl };
}
