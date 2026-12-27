// What a flat picture knows about its own shape, worked out once for each picture: how far every point is from the edge,
// which way the edge lies, how round it would be if it were blown up like a balloon, how far along the edge you are
// (so stitches can walk around it), and how far the next drawn line is.
//
// Everything is in shares of the picture's longest side, the middle of the picture is 0,0.

export const SIDE = 256;
export const PAD = 0.25;                     // room around the picture, so an edge can grow past it
const REGION = 1 + PAD * 2;
const CELL = REGION / SIDE;

export function shapeOf(paint) {
  const canvas = Object.assign(document.createElement('canvas'), { width: SIDE, height: SIDE });
  const pen = canvas.getContext('2d', { willReadFrequently: true });
  pen.imageSmoothingQuality = 'high';
  paint(pen, SIDE / 2, SIDE / 2, SIDE / REGION);
  const pixels = pen.getImageData(0, 0, SIDE, SIDE).data;
  const count = SIDE * SIDE;
  const alpha = new Float32Array(count);
  let most = 0;
  for (let i = 0; i < count; i += 1) { alpha[i] = pixels[i * 4 + 3] / 255; most = Math.max(most, alpha[i]); }
  const body = bodyOf(alpha, most);
  const level = Math.max(0.02, most * 0.5);
  const edge = outline(soften(body, 1), level);
  const near = nearestSegment(edge);
  const inside = body.map((value) => (value > level ? 1 : 0));
  const round = balloon(body.map((value) => Math.min(1, value / (level * 2))));
  const { lines, relief } = drawingInside(pixels, alpha, near.distance);

  const out = new Float32Array(count * 12);
  for (let i = 0; i < count; i += 1) {
    const sign = inside[i] ? 1 : -1;
    out[i * 4] = near.distance[i] * CELL * sign;
    out[i * 4 + 1] = near.outX[i];
    out[i * 4 + 2] = near.outY[i];
    out[i * 4 + 3] = round.high[i] * CELL;
    const second = (count + i) * 4;
    out[second] = round.leanX[i];
    out[second + 1] = round.leanY[i];
    out[second + 2] = relief.x[i];
    out[second + 3] = relief.y[i];
    const third = (count * 2 + i) * 4;
    const angle = near.along[i] * Math.PI * 2;
    out[third] = Math.cos(angle);
    out[third + 1] = Math.sin(angle);
    out[third + 2] = near.loop[i] * CELL;
    out[third + 3] = lines[i] * CELL;
  }
  return out;
}

/**
 * What of a picture is the thing itself. For most things that is what is at least half there. A body of glass is thinner
 * than that and still ends sharply: all of it counts, or the glass would have a hole where it is thinnest, and its edge is
 * where it is half as strong as right beside it. A glow or a soft shadow fades out, and stays outside.
 */
export function bodyOf(alpha, most) {
  const little = Math.max(0.02, most * 0.1), nothing = little * 0.2;
  const least = (at, far) => Math.min(alpha[at - far], alpha[at + far], alpha[at - SIDE * far], alpha[at + SIDE * far]);
  let all = 0, thin = 0, rim = 0, sharp = 0;
  for (let y = 2; y < SIDE - 2; y += 1) for (let x = 2; x < SIDE - 2; x += 1) {
    const at = y * SIDE + x;
    if (alpha[at] <= little) continue;
    all += 1;
    if (least(at, 1) <= little) { rim += 1; if (least(at, 2) < nothing) sharp += 1; }
    else if (least(at, 2) > little && alpha[at] <= most * 0.5) thin += 1;
  }
  if (thin <= all * 0.05 || sharp <= rim * 0.9) return alpha;
  const open = around(alpha, Math.min), strong = around(alpha, Math.max);
  return alpha.map((value, i) => (open[i] > little ? most : most * Math.min(1, value / Math.max(strong[i], little * 2))));
}

/** The least or the most within two points of every point. */
function around(values, pick) {
  for (const step of [1, SIDE]) {
    const from = values;
    values = from.map((value, i) => pick(value, from[i - step] ?? 0, from[i + step] ?? 0, from[i - step * 2] ?? 0, from[i + step * 2] ?? 0));
  }
  return values;
}

/** Whether a picture covers all of its box, as a photo or the screen does. */
export function covers(source) {
  const side = 32, pen = Object.assign(document.createElement('canvas'), { width: side, height: side }).getContext('2d', { willReadFrequently: true });
  pen.drawImage(source, 0, 0, side, side);
  return pen.getImageData(0, 0, side, side).data.every((value, i) => i % 4 < 3 || value > 250);
}

/** The outline as short straight pieces, joined into loops, so distances are smooth and have no steps. */
function outline(alpha, level) {
  const from = [], to = [], at = [];
  const cross = (a, b) => (level - a) / (b - a);
  const startsAt = new Map();
  for (let y = 0; y < SIDE - 1; y += 1) {
    for (let x = 0; x < SIDE - 1; x += 1) {
      const a = alpha[y * SIDE + x], b = alpha[y * SIDE + x + 1], c = alpha[(y + 1) * SIDE + x + 1], d = alpha[(y + 1) * SIDE + x];
      const kind = (a > level ? 1 : 0) | (b > level ? 2 : 0) | (c > level ? 4 : 0) | (d > level ? 8 : 0);
      if (kind === 0 || kind === 15) continue;
      const top = [y * SIDE + x, x + cross(a, b), y], bottom = [(y + 1) * SIDE + x, x + cross(d, c), y + 1];
      const left = [SIDE * SIDE + y * SIDE + x, x, y + cross(a, d)], right = [SIDE * SIDE + y * SIDE + x + 1, x + 1, y + cross(b, c)];
      const pieces = { 1: [[top, left]], 2: [[right, top]], 3: [[right, left]], 4: [[bottom, right]], 5: [[top, right], [bottom, left]], 6: [[bottom, top]],
        7: [[bottom, left]], 8: [[left, bottom]], 9: [[top, bottom]], 10: [[left, top], [right, bottom]], 11: [[right, bottom]], 12: [[left, right]],
        13: [[top, right]], 14: [[left, top]] }[kind];
      for (const [p, q] of pieces) { startsAt.set(p[0], from.length); from.push(p); to.push(q); at.push([x, y]); }
    }
  }
  const count = from.length;
  const piece = { count, ax: new Float32Array(count), ay: new Float32Array(count), bx: new Float32Array(count), by: new Float32Array(count),
    start: new Float32Array(count), long: new Float32Array(count), loop: new Float32Array(count), at,
    anx: new Float32Array(count), any: new Float32Array(count), bnx: new Float32Array(count), bny: new Float32Array(count) };
  const seen = new Uint8Array(count);
  for (let first = 0; first < count; first += 1) {
    if (seen[first]) continue;
    const loop = [];
    for (let i = first; i !== undefined && !seen[i]; i = startsAt.get(to[i][0])) { seen[i] = 1; loop.push(i); }
    const points = steady(loop.map((i) => [from[i][1], from[i][2]]));
    let length = 0;
    loop.forEach((i, k) => {
      [piece.ax[i], piece.ay[i]] = points[k]; [piece.bx[i], piece.by[i]] = points[(k + 1) % points.length];
      piece.long[i] = Math.hypot(piece.bx[i] - piece.ax[i], piece.by[i] - piece.ay[i]);
      piece.start[i] = length; length += piece.long[i];
    });
    // which way is out, at both ends of every piece, evened out over its neighbours
    const many = points.length, reach = Math.min(3, many >> 2);
    const out = points.map((_, k) => {
      const [ax, ay] = points[(k + many - reach - 1) % many], [bx, by] = points[(k + reach) % many], far = Math.hypot(bx - ax, by - ay) || 1;
      return [(by - ay) / far, (ax - bx) / far];
    });
    loop.forEach((i, k) => { piece.loop[i] = length; [piece.anx[i], piece.any[i]] = out[k]; [piece.bnx[i], piece.bny[i]] = out[(k + 1) % many]; });
  }
  return piece;
}

/** Takes the small steps out of a loop without making it smaller: in a little, then out a little. */
function steady(points) {
  const many = points.length;
  if (many < 12) return points;
  for (const by of [0.6, -0.63, 0.6, -0.63, 0.6, -0.63]) {
    points = points.map(([x, y], i) => {
      const [px, py] = points[(i + many - 1) % many], [nx, ny] = points[(i + 1) % many];
      return [x + ((px + nx) / 2 - x) * by, y + ((py + ny) / 2 - y) * by];
    });
  }
  return points;
}

/** For every point the closest piece of the outline. Four sweeps hand the answer from neighbour to neighbour. */
function nearestSegment(edge) {
  const count = SIDE * SIDE;
  const best = new Int32Array(count).fill(-1);
  const distance = new Float32Array(count).fill(1e9);
  const { ax, ay, bx, by } = edge;
  /** Where on a piece the nearest point is, from 0 to 1. */
  const share = (i, x, y) => {
    const dx = bx[i] - ax[i], dy = by[i] - ay[i], t = ((x - ax[i]) * dx + (y - ay[i]) * dy) / (dx * dx + dy * dy || 1);
    return t < 0 ? 0 : t > 1 ? 1 : t;
  };
  const far2 = (i, x, y) => {
    const t = share(i, x, y), gx = x - ax[i] - (bx[i] - ax[i]) * t, gy = y - ay[i] - (by[i] - ay[i]) * t;
    return gx * gx + gy * gy;
  };
  for (let i = 0; i < edge.count; i += 1) for (let k = 0; k < 4; k += 1) {
    const x = edge.at[i][0] + (k & 1), y = edge.at[i][1] + (k >> 1), cell = y * SIDE + x, d = far2(i, x, y);
    if (d < distance[cell]) { distance[cell] = d; best[cell] = i; }
  }
  sweep(best, distance, far2);

  const outX = new Float32Array(count), outY = new Float32Array(count), along = new Float32Array(count), loop = new Float32Array(count);
  for (let cell = 0; cell < count; cell += 1) {
    const i = best[cell];
    if (i < 0) continue;
    const x = cell % SIDE, y = (cell / SIDE) | 0;
    // Close to the edge its own direction is steadier, further away the way to the nearest point is.
    const t = share(i, x, y), nx = edge.anx[i] + (edge.bnx[i] - edge.anx[i]) * t, ny = edge.any[i] + (edge.bny[i] - edge.any[i]) * t;
    let gx = x - ax[i] - (bx[i] - ax[i]) * t, gy = y - ay[i] - (by[i] - ay[i]) * t;
    const far = Math.sqrt(distance[cell]), side = gx * nx + gy * ny < 0 ? -1 : 1, trust = Math.min(1, Math.max(0, (far - 1.5) / 3));
    gx = nx + ((gx * side) / (far || 1) - nx) * trust; gy = ny + ((gy * side) / (far || 1) - ny) * trust;
    outX[cell] = gx; outY[cell] = gy;
    along[cell] = (edge.start[i] + edge.long[i] * t) / (edge.loop[i] || 1);
    loop[cell] = edge.loop[i];
    distance[cell] = far;
  }
  return { distance, outX: soften(outX, 2), outY: soften(outY, 2), along, loop };
}

/** Hands the nearest thing on from neighbour to neighbour: down the page and up again, twice. */
function sweep(best, distance, far2) {
  const last = SIDE * SIDE - 1;
  for (const way of [1, -1, 1, -1]) {
    const near = [-way, -SIDE * way, (-SIDE - 1) * way, (-SIDE + 1) * way];
    for (let step = 0; step <= last; step += 1) {
      const cell = way > 0 ? step : last - step, x = cell % SIDE, y = (cell / SIDE) | 0;
      for (let k = 0; k < 4; k += 1) {
        const other = cell + near[k];
        if (other < 0 || other > last) continue;
        const found = best[other];
        if (found < 0 || found === best[cell]) continue;
        const d = far2(found, x, y);
        if (d < distance[cell]) { distance[cell] = d; best[cell] = found; }
      }
    }
  }
}

/** A skin held at the edge and blown up from below. A disc becomes exactly half a ball. From coarse to fine, so it is quick. */
function balloon(cover) {
  const levels = [{ side: SIDE, cover }];
  while (levels[0].side > 8) {
    const { side, cover: fine } = levels[0], half = side / 2, coarse = new Float32Array(half * half);
    for (let y = 0; y < half; y += 1) for (let x = 0; x < half; x += 1) {
      const i = y * 2 * side + x * 2;
      coarse[y * half + x] = (fine[i] + fine[i + 1] + fine[i + side] + fine[i + side + 1]) / 4;
    }
    levels.unshift({ side: half, cover: coarse });
  }
  let skin = null;
  for (const { side, cover: here } of levels) {
    const next = new Float32Array(side * side);
    if (skin) for (let y = 0; y < side; y += 1) for (let x = 0; x < side; x += 1) next[y * side + x] = skin[(y >> 1) * (side / 2) + (x >> 1)];
    const lift = (SIDE / side) ** 2;
    const turns = side === SIDE ? 10 : 28;
    for (let turn = 0; turn < turns; turn += 1) for (let y = 1; y < side - 1; y += 1) for (let x = 1; x < side - 1; x += 1) {
      const i = y * side + x;
      if (here[i] === 0) { next[i] = 0; continue; }
      const wanted = here[i] * ((next[i - 1] + next[i + 1] + next[i - side] + next[i + side]) / 4 + lift);
      next[i] += (wanted - next[i]) * (turn < turns - 4 ? 1.5 : 1);
      if (next[i] < 0) next[i] = 0;
    }
    skin = next;
  }
  const high = skin.map(Math.sqrt);
  const smooth = soften(high, 2);
  const leanX = new Float32Array(SIDE * SIDE), leanY = new Float32Array(SIDE * SIDE);
  for (let y = 1; y < SIDE - 1; y += 1) for (let x = 1; x < SIDE - 1; x += 1) {
    const i = y * SIDE + x;
    const gx = (smooth[i - 1] - smooth[i + 1]) / 2, gy = (smooth[i - SIDE] - smooth[i + SIDE]) / 2;
    const long = Math.sqrt(1 + gx * gx + gy * gy);
    leanX[i] = gx / long; leanY[i] = gy / long;
  }
  return { high, leanX: soften(leanX, 1), leanY: soften(leanY, 1) };
}

/**
 * What is drawn inside the outline. `lines`: how far the next line is, where one colour meets another.
 * `relief`: the slope if light parts stood out and dark ones lay deep, as on a coin.
 */
function drawingInside(pixels, alpha, fromEdge) {
  const count = SIDE * SIDE;
  const weight = soften(alpha, 1);
  const plates = [0, 1, 2].map((c) => {
    const plate = new Float32Array(count);
    for (let i = 0; i < count; i += 1) plate[i] = (pixels[i * 4 + c] / 255) * alpha[i];
    const soft = soften(plate, 1);
    for (let i = 0; i < count; i += 1) soft[i] /= weight[i] || 1;
    return soft;
  });
  const gx = new Float32Array(count), gy = new Float32Array(count), strong = new Float32Array(count);
  for (let y = 1; y < SIDE - 1; y += 1) for (let x = 1; x < SIDE - 1; x += 1) {
    const i = y * SIDE + x;
    if (alpha[i] < 0.9 || fromEdge[i] < 3) continue;
    for (const plate of plates) {
      const dx = plate[i + 1] - plate[i - 1], dy = plate[i + SIDE] - plate[i - SIDE], long = Math.sqrt(dx * dx + dy * dy);
      if (long > strong[i]) { strong[i] = long; gx[i] = dx / long; gy[i] = dy / long; }
    }
  }
  const kept = new Uint8Array(count), queue = [];
  const crest = (i) => {
    const ox = Math.round(gx[i]), oy = Math.round(gy[i]);
    return strong[i] >= strong[i + oy * SIDE + ox] && strong[i] > strong[i - oy * SIDE - ox];
  };
  for (let i = SIDE; i < count - SIDE; i += 1) if (strong[i] > 0.2 && crest(i)) { kept[i] = 1; queue.push(i); }
  while (queue.length) {
    const i = queue.pop();
    for (const o of [-1, 1, -SIDE, SIDE, -SIDE - 1, -SIDE + 1, SIDE - 1, SIDE + 1]) if (!kept[i + o] && strong[i + o] > 0.08 && crest(i + o)) { kept[i + o] = 1; queue.push(i + o); }
  }
  const best = new Int32Array(count).fill(-1), distance = new Float32Array(count).fill(SIDE * SIDE);
  for (let i = 0; i < count; i += 1) if (kept[i]) { best[i] = i; distance[i] = 0; }
  sweep(best, distance, (point, x, y) => { const dx = x - (point % SIDE), dy = y - ((point / SIDE) | 0); return dx * dx + dy * dy; });
  for (let i = 0; i < count; i += 1) distance[i] = Math.sqrt(distance[i]);
  const high = new Float32Array(count), wide = soften(weight, 3);
  for (let i = 0; i < count; i += 1) high[i] = plates[0][i] * 0.3 + plates[1][i] * 0.55 + plates[2][i] * 0.15;
  const deep = soften(high.map((h, i) => h * weight[i]), 3).map((h, i) => (wide[i] > 0.05 ? h / wide[i] : high[i]));
  const x = new Float32Array(count), y = new Float32Array(count);
  for (let i = SIDE + 1; i < count - SIDE - 1; i += 1) {
    if (alpha[i] < 0.5) continue;
    x[i] = (high[i - 1] - high[i + 1]) * 1.5 + (deep[i - 1] - deep[i + 1]) * 3;
    y[i] = (high[i - SIDE] - high[i + SIDE]) * 1.5 + (deep[i - SIDE] - deep[i + SIDE]) * 3;
  }
  return { lines: soften(distance, 2), relief: { x: soften(x, 1), y: soften(y, 1) } };
}

const between = new Float32Array(SIDE * SIDE);
function soften(from, times) {
  const now = new Float32Array(from), last = SIDE * SIDE - 1;
  for (let round = 0; round < times; round += 1) {
    for (let i = 1; i < last; i += 1) between[i] = (now[i - 1] + now[i] * 2 + now[i + 1]) / 4;
    for (let i = SIDE; i < last - SIDE; i += 1) now[i] = (between[i - SIDE] + between[i] * 2 + between[i + SIDE]) / 4;
  }
  return now;
}
