// Nothing on the stage flashes more than twice in a second, whatever a row says: limits.json promises it to whoever
// could have a seizure from it. The stage is pictured as a coarse grid, and each frame is asked about before it is
// let through. All moments count together, because it is one picture that is looked at. The player lays on the grid
// what each thing looks like where it rests: its own motion is ours and is no flash, and a thing that squashes or
// drops in would otherwise look like one at its edges.
//
// The measure is WCAG 2.3.1 (w3.org/WAI/WCAG22/Understanding/three-flashes-or-below-threshold): a flash is brightness
// (relative luminance) going a tenth of its range or more one way and back, the darker side under 0.8; a red one goes
// to and from a saturated red, R/(R+G+B) of 0.8 or more; and it counts over a quarter of any ten degrees of sight,
// which is about a third of the screen each way. Those are the standard's own numbers, as test/flashes.mjs counts
// them. Our one margin is how many: two flashes, where it allows three, because something may flash under us.
//
// What lies behind the stage is not ours to know, so everything is worked out twice: over black and over white.

export const ACROSS = 48;
const CHANGE = 0.1;
const BRIGHT = 0.8;
const SECOND = 1000;
/** How close together two places must change to be seen as one flash. */
const AT_ONCE = 200;
const FIELD = 1 / 3;
const PART = 0.25;

const LINEAR = Float32Array.from({ length: 256 }, (_, i) => (i <= 10 ? i / 255 / 12.92 : ((i / 255 + 0.055) / 1.055) ** 2.4));
const linear = (value) => LINEAR[Math.round(value * 255)];
const saturated = (r, g, b) => r >= 0.05 && r >= 0.8 * (r + g + b);

/** Is this `#rrggbb` a saturated red? */
export function isRed(colour) {
  const n = /^#[0-9a-f]{6}$/i.test(colour ?? '') ? parseInt(colour.slice(1), 16) : 0;
  return saturated(LINEAR[(n >> 16) & 255], LINEAR[(n >> 8) & 255], LINEAR[n & 255]);
}

/** Of the pixels of a picture that are there, what share is saturated red? Its mean alone would miss a shaded one. */
export function redShare(pixels) {
  let [red, filled] = [0, 0];
  for (let i = 0; i < pixels.length; i += 4) {
    filled += pixels[i + 3];
    if (saturated(LINEAR[pixels[i]], LINEAR[pixels[i + 1]], LINEAR[pixels[i + 2]])) red += pixels[i + 3];
  }
  return filled ? red / filled : 0;
}

/**
 * A grid `across` by `down`. For each frame: `clear()`, then lay what is shown on it from back to front (`canvas`,
 * `box`), then `flashes(now)` says whether showing it would be one flash too many, and `commit(now)` that it was shown.
 */
export function openGrid(across, down, { flashes = 2, red = 1, field = FIELD } = {}) {
  const cells = across * down;
  const size = [Math.max(1, Math.round(across * field)), Math.max(1, Math.round(down * field))];
  const enough = Math.max(1, Math.floor(size[0] * size[1] * PART));
  // Watched in each cell: brightness over black and over white, saturated red over black and over white. A flash is
  // two changes, so this many changes a second are allowed; a red thing may come once more, and stay.
  const watched = [2 * flashes, 2 * flashes, 2 * red + 1, 2 * red + 1].map((most, number) => ({
    most, start: number === 1 ? 1 : 0, at: new Float32Array(cells), way: new Int8Array(cells), times: new Float64Array(cells * most),
    next: new Uint8Array(cells), value: new Float32Array(cells), flip: new Int8Array(cells), full: new Uint8Array(cells),
  }));
  const behind = [new Float32Array(cells * 3), new Float32Array(cells * 3)];
  const changed = new Uint8Array(cells);
  const past = new Float64Array(cells);      // when a cell last went past what it may
  const sums = new Int32Array((across + 1) * (down + 1));
  const bad = new Uint8Array(cells);
  let flipped = -Infinity;

  function reset() {
    for (const one of watched) {
      one.at.fill(one.start);
      one.way.fill(0);
      one.times.fill(-Infinity);
      one.next.fill(0);
    }
    past.fill(-Infinity);
    flipped = -Infinity;
    clear();
  }

  function clear() {
    behind[0].fill(0);
    behind[1].fill(1);
    changed.fill(0);
  }

  function lay(picture, cell, r, g, b, share) {
    const under = behind[picture];
    const i = cell * 3;
    under[i] += (r - under[i]) * share;
    under[i + 1] += (g - under[i + 1]) * share;
    under[i + 2] += (b - under[i + 2]) * share;
  }

  /** A canvas, as `across` by `down` pixels of red, green, blue and alpha. */
  function canvas(pixels) {
    for (let cell = 0; pixels && cell < cells; cell += 1) {
      const share = pixels[cell * 4 + 3] / 255;
      if (!share) continue;
      for (let picture = 0; picture < 2; picture += 1) lay(picture, cell, pixels[cell * 4] / 255, pixels[cell * 4 + 1] / 255, pixels[cell * 4 + 2] / 255, share);
    }
  }

  /**
   * A thing: a picture, a card, words. `tone` is how light it is, 0 to 1; left out it can't be known (a card, words),
   * so over black it is taken for white and over white for black. `anew`: what is in it was just changed. In cells.
   */
  function box(left, top, wide, tall, see, { tone, red: isItRed = false, anew = false } = {}) {
    const [overBlack, overWhite] = isItRed ? [[1, 0, 0], [1, 0, 0]] : tone === undefined ? [[1, 1, 1], [0, 0, 0]] : [[tone, tone, tone], [tone, tone, tone]];
    for (let y = Math.max(0, Math.floor(top)); y < Math.min(down, Math.ceil(top + tall)); y += 1) {
      for (let x = Math.max(0, Math.floor(left)); x < Math.min(across, Math.ceil(left + wide)); x += 1) {
        const covered = (Math.min(x + 1, left + wide) - Math.max(x, left)) * (Math.min(y + 1, top + tall) - Math.max(y, top));
        const share = covered * see;
        if (share <= 0) continue;
        const cell = y * across + x;
        lay(0, cell, ...overBlack, share);
        lay(1, cell, ...overWhite, share);
        if (anew && covered >= 0.5) changed[cell] = 1;
      }
    }
  }

  /**
   * There and back once, where nobody was looking: a thing's first motion, known for one only when it is asked for
   * again. `most` and `least` are corners in cells: what it covered at all, and what it never left.
   */
  function owe(most, least, now) {
    const inside = ([left, top, right, bottom], x, y) => x >= left && x < right && y >= top && y < bottom;
    for (let cell = 0; cell < cells; cell += 1) {
      const [x, y] = [(cell % across) + 0.5, Math.floor(cell / across) + 0.5];
      if (!inside(most, x, y) || inside(least, x, y)) continue;
      for (const one of watched.slice(0, 2)) {
        for (let change = 0; change < 2; change += 1) {
          one.times[cell * one.most + one.next[cell]] = now;
          one.next[cell] = (one.next[cell] + 1) % one.most;
        }
      }
      flipped = now;
    }
  }

  /** The most cells that are bad inside any one field of sight. */
  function worst() {
    const wide = across + 1;
    for (let y = 0; y < down; y += 1) {
      let row = 0;
      for (let x = 0; x < across; x += 1) {
        row += bad[y * across + x];
        sums[(y + 1) * wide + x + 1] = sums[y * wide + x + 1] + row;
      }
    }
    let most = 0;
    for (let y = 0; y + size[1] <= down; y += 1) {
      for (let x = 0; x + size[0] <= across; x += 1) {
        const [top, low] = [y * wide + x, (y + size[1]) * wide + x];
        most = Math.max(most, sums[low + size[0]] - sums[low] - sums[top + size[0]] + sums[top]);
      }
    }
    return most;
  }

  function judge(now) {
    for (let cell = 0; cell < cells; cell += 1) {
      for (let picture = 0; picture < 2; picture += 1) {
        const i = cell * 3;
        const [r, g, b] = [linear(behind[picture][i]), linear(behind[picture][i + 1]), linear(behind[picture][i + 2])];
        watched[picture].value[cell] = 0.2126 * r + 0.7152 * g + 0.0722 * b;
        watched[picture + 2].value[cell] = saturated(r, g, b) ? 1 : 0;
      }
    }
    watched.forEach((one, number) => {
      for (let cell = 0; cell < cells; cell += 1) {
        const [value, at, way] = [one.value[cell], one.at[cell], one.way[cell]];
        const far = value - at;
        let flip = 0;
        if (Math.abs(far) >= CHANGE && Math.sign(far) !== way && Math.min(value, at) < BRIGHT) flip = Math.sign(far);
        // New words or a new colour on something large is a change nobody here can measure, so it counts as one.
        if (changed[cell] && number < 2 && !flip) flip = way > 0 ? -1 : 1;
        one.flip[cell] = flip;
        one.full[cell] = flip && one.times[cell * one.most + one.next[cell]] > now - (SECOND - 1) ? 1 : 0; // a second to the frame is a second ago
      }
    });
  }

  /** Would showing what was laid down be a flash too many? */
  function flashing(now) {
    judge(now);
    const [black, white, redBlack, redWhite] = watched;
    let any = 0;
    for (let cell = 0; cell < cells; cell += 1) {
      const over = black.full[cell] | white.full[cell];
      any |= over;
      bad[cell] = over || past[cell] > now - AT_ONCE ? 1 : 0;
    }
    if (any && worst() >= enough) return true;
    // Red only where it changes in the same frame over a large place: a red thing that drifts past does not.
    for (let cell = 0; cell < cells; cell += 1) bad[cell] = redBlack.full[cell] | redWhite.full[cell];
    return worst() >= enough;
  }

  function commit(now) {
    for (const [number, one] of watched.entries()) {
      for (let cell = 0; cell < cells; cell += 1) {
        const flip = one.flip[cell];
        if (flip) {
          one.times[cell * one.most + one.next[cell]] = now;
          one.next[cell] = (one.next[cell] + 1) % one.most;
          one.way[cell] = flip;
          one.at[cell] = one.value[cell];
          flipped = now;
          if (number < 2 && one.full[cell]) past[cell] = now;
          // Judged once: showing the same again changes nothing.
          one.flip[cell] = 0;
        } else if (one.way[cell] * (one.value[cell] - one.at[cell]) > 0) one.at[cell] = one.value[cell];
      }
    }
    changed.fill(0);
  }

  /** Nothing has changed for a second and nothing is there: there is nothing to remember. */
  const quiet = (now) => now - flipped > SECOND && watched.every((one) => one.value.every((value) => Math.abs(value - one.start) < CHANGE));

  reset();
  /** The whole stage was just changed, in a way nobody here can measure: its light. */
  const everywhere = () => changed.fill(1);

  return { across, down, clear, canvas, box, owe, everywhere, flashing, commit, quiet, reset };
}
