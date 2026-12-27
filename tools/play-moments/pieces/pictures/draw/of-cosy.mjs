// Soft things, candles and locks.
import { C, E, G, P, R, S, box, glint, heart, oval, poly, star, times, turn } from './kit.mjs';

/** A candle, burning or just blown out: the wax is the same in both. */
function candle(s, lit) {
  const wax = box(26, 74, 38, 118, 9);
  return [
    s.solid(wax, ['#ffffff', '#f4f0ff', '#bfb4e0'], { rim: 11, angle: [0, 0, 1, 0] }),
    s.inside(wax, times(6, (i) => S(`M20 ${96 + i * 24}L70 ${72 + i * 24}`, i % 2 ? '#35b6f0' : '#ff5ca8', 10)), R(26, 74, 11, 120, 0, '#ffffff', 'opacity="0.3"'), R(52, 74, 14, 120, 0, '#4a2a80', 'opacity="0.18"')),
    // drips
    P('M26 80Q28 72 45 72T64 80V90Q60 96 57 90V84Q52 82 50 86V104Q45 112 41 104V86Q36 82 34 86V94Q30 100 27 94z', s.lin(['#ffffff', '#ded6f4'], 0, 0, 1, 1)),
    E(45, 78, 15, 4.5, '#cfc4ea'),
    S(lit ? 'M45 78Q44 68 46 62' : 'M45 78Q44 68 49 63', '#3a2430', 4),
    lit ? s.part('flame', 'flicker', 45, 62,
      E(45, 40, 34, 40, s.rad(['#ffd23f@0.55', '#ffd23f@0'], 0.5, 0.5, 0.5)),
      P('M45 4C52 22 66 30 66 48C66 62 57 69 45 69S24 62 24 48C24 30 40 22 45 4z', s.lin(['#ff7a1f', '#ffb52e', '#ffe35a'], 0, 0, 0, 1)),
      P('M45 28C50 40 56 45 56 54C56 62 51 66 45 66S34 62 34 54C34 45 40 40 45 28z', '#fff6c4'),
      // the flame is having a lovely time
      C(40, 53, 2.6, '#8a3a08'), C(50, 53, 2.6, '#8a3a08'), S('M40 59q5 4.5 10 0', '#8a3a08', 2.2))
      : G('', C(49, 63, 3.4, '#ff6a2a'),
        s.part('smoke', 'drift', 49, 58, S('M49 58C40 46 58 40 50 28S42 16 52 6', '#b9bcd4', 6, 'opacity="0.75"'), C(54, 8, 6, '#cfd2e6', 'opacity="0.7"'), C(44, 3, 3.4, '#cfd2e6', 'opacity="0.6"'))),
  ].join('');
}

/** The padlock and the same one open: the body is one drawing, only the shackle and the face change. */
function padlock(s, open) {
  const gold = ['#ffe98a', '#f7b82c', '#b9700b'];
  const arch = 'M46 112V68C46 24 124 24 124 68V112';
  return [
    s.part('shackle', 'lift', 124, open ? 102 : 126, G(open ? 'transform="translate(0 -24) rotate(28 124 96)"' : '',
      S(arch, '#6a7294', 24), S(arch, s.lin(['#ffffff', '#c3cae0', '#7d88a8'], 40, 30, 130, 110, true), 19), S('M43 110V68C43 40 66 32 84 32', '#ffffff', 5, 'opacity="0.85"'))),
    s.solid(box(22, 92, 126, 104, 28), gold, { rim: 17 }),
    S('M36 108H134', '#fff3b0', 4, 'opacity="0.8"'),
    times(2, (i) => C(38 + i * 94, 180, 5, s.rad(['#fff3b0', '#c9810f']))),
    open ? [s.eye(66, 128, 9, { white: false }), S('M96 128q8 -8 16 0', '#6a3c04', 5)].join('')
      : S('M58 128q8 8 16 0M96 128q8 8 16 0', '#6a3c04', 5),
    E(52, 144, 8, 5, '#ff7a3a', 'opacity="0.55"'), E(118, 144, 8, 5, '#ff7a3a', 'opacity="0.55"'),
    // the keyhole is its mouth
    P(open ? 'M85 142a13 13 0 0 1 7 24l5 17H73l5 -17a13 13 0 0 1 7 -24z' : 'M85 144a11 11 0 0 1 6 20l4 16H75l4 -16a11 11 0 0 1 6 -20z', s.lin(['#4a2604', '#8a5206'], 0, 0, 0, 1)),
    s.shine(50, 108, 22, 9, 0.85, -20),
  ].join('');
}

export default {
  blanket: { size: [230, 180], middle: [115, 112], draw(s) {
    const under = 'M16 120Q14 104 34 104H200Q220 106 218 126V148Q216 168 192 168H40Q16 166 16 146z';
    const top = 'M24 74Q26 58 48 58Q120 48 192 58Q212 60 210 80L214 108Q214 124 192 124Q120 112 40 126Q18 128 20 108z';
    const checks = [
      times(7, (i) => R(10 + i * 34, 30, 14, 150, 0, '#ffffff', 'opacity="0.26"')),
      times(5, (i) => R(0, 68 + i * 26, 240, 11, 0, '#ffd23f', 'opacity="0.6"')),
    ].join('');
    return [
      // the fold: the same blanket lies twice
      s.solid(under, ['#ff8f80', '#d63b58', '#941a42'], { rim: 14 }), s.inside(under, checks, R(0, 100, 240, 22, 0, '#5a0a2a', 'opacity="0.35"')),
      s.solid(top, ['#ffa796', '#ee4f63', '#ac2049'], { rim: 16 }), s.inside(top, checks),
      // the round edge of the fold, showing the soft side
      s.solid('M18 130Q30 120 42 134T40 164Q22 168 17 150z', ['#fff6e4', '#f0ddb8', '#c9a878'], { rim: 6 }),
      S('M24 140q10 -2 10 10t-8 8', '#c9a878', 3),
      times(12, (i) => S(`M${46 + i * 14} 165l-2 12`, '#ffe6b0', 5)),
      // a cat has decided this is its blanket now
      s.part('tail', 'wave', 168, 62, S('M164 66C196 72 204 94 178 98', '#f29a3c', 14), S('M189 80l8 -4M188 92l7 5', '#c2661d', 4)),
      s.solid('M78 72C76 34 110 24 138 30C168 36 182 56 176 72Q126 88 78 72z', ['#ffc978', '#f29a3c', '#c2661d'], { rim: 12 }),
      S('M128 32q6 10 2 20M146 36q8 9 4 20M162 46q6 8 2 16', '#c2661d', 5),
      P('M52 50L50 20L72 36Q82 32 94 36L114 20L112 52z', s.lin(['#ffc978', '#f29a3c'], 0, 0, 1, 1)), P('M55 40l-1 -12 11 9z M108 40l1 -12 -11 9z', '#ff9ab0'),
      s.ball(82, 58, 32, ['#ffd291', '#f7a445', '#c96c20'], 25),
      S('M64 56q7 6 14 0M88 56q7 6 14 0', '#5a2a10', 4), P('M79 64h8l-4 5z', '#d2556a'), S('M83 69q-4 6 -9 2M83 69q4 6 9 2', '#7a3a18', 2),
      S('M60 64l-14 -2M60 69l-13 4M106 64l14 -2M106 69l13 4', '#fff0d8', 1.6),
      E(64, 80, 10, 6, '#ffd8a0'), E(102, 80, 10, 6, '#ffd8a0'),
    ].join('');
  } },

  'pillow-fort': { size: [250, 190], middle: [125, 118], draw(s) {
    // a pillow: pinched corners and a soft belly, so two stacked read as two pillows
    const pillow = (x, y, w, h, colours, deg = 0) => G(deg ? turn(deg, x + w / 2, y + h / 2) : '',
      s.solid(`M${x} ${y}Q${x + w / 2} ${y + h * 0.16} ${x + w} ${y}Q${x + w - w * 0.1} ${y + h / 2} ${x + w} ${y + h}Q${x + w / 2} ${y + h - h * 0.14} ${x} ${y + h}Q${x + w * 0.1} ${y + h / 2} ${x} ${y}z`, colours, { rim: 14 }),
      S(`M${x + 9} ${y + 9}Q${x + w / 2} ${y + h * 0.26} ${x + w - 9} ${y + 9}`, '#ffffff', 2.6, 'stroke-dasharray="5 6" opacity="0.7"'));
    const blue = ['#cdeaff', '#7ab8f0', '#3a6cb8'], sun = ['#fff0a8', '#ffc23a', '#c9760c'], mint = ['#cdfbe4', '#56d3a4', '#1d8a68'], lilac = ['#eadcff', '#b58cf0', '#6f47b4'];
    const mouth = 'M72 184V112Q74 86 125 86T178 112V184z';
    const roof = 'M8 72Q22 58 46 58Q88 50 125 36Q162 50 204 58Q228 58 242 72Q246 90 230 88Q218 104 204 88Q192 102 178 88Q164 102 150 88Q138 102 125 88Q112 102 100 88Q86 102 72 88Q58 104 46 88Q32 104 20 88Q4 90 8 72z';
    return [
      S('M125 46V10', '#8d5222', 5), P('M128 11Q146 12 162 22Q146 26 128 34z', s.lin(['#ffe35a', '#f2a81d'], 0, 0, 0, 1)), P(heart(140, 22, 10), '#ee3b46'),
      P(mouth, s.lin(['#1c0f30', '#3d2350'], 0, 0, 0, 1)),
      s.part('eyes', 'blink', 125, 142, E(111, 142, 8, 10, '#ffffff'), E(139, 142, 8, 10, '#ffffff'), C(113, 144, 5, '#1d1024'), C(137, 144, 5, '#1d1024'), C(111, 141, 1.8, '#fff'), C(135, 141, 1.8, '#fff')),
      pillow(14, 130, 66, 58, blue, -3), pillow(20, 76, 60, 60, lilac, 5),
      pillow(170, 130, 66, 58, sun, 3), pillow(170, 76, 60, 60, mint, -5),
      // the blanket roof
      s.solid(roof, ['#ff9ac8', '#f2549f', '#ae1c6a'], { rim: 12 }),
      s.inside(roof, [[34, 76], [66, 68], [100, 62], [142, 64], [184, 70], [216, 78], [86, 82], [124, 76], [166, 82]].map(([x, y]) => P(star(x, y, 7, 3.2), '#ffe58a')).join('')),
      // fairy lights
      S('M76 100Q98 124 125 104Q152 124 174 100', '#4a3560', 2),
      [[83, 108, '#ffd23f'], [96, 113, '#5ee0b0'], [110, 111, '#ff6a6a'], [140, 111, '#6ac8ff'], [154, 113, '#ffd23f'], [167, 108, '#5ee0b0']].map(([x, y, c]) => C(x, y, 9, c, 'opacity="0.3"') + C(x, y, 4.6, c) + C(x - 1.4, y - 1.4, 1.6, '#fff')).join(''),
      // a sock left at the door
      P('M186 168h11v10q0 8 -8 8h-12q-4 -8 4 -10l5 -2z', '#ffffff'), S('M187 172h9', '#ee3b46', 3),
    ].join('');
  } },

  candle: { size: [90, 200], middle: [45, 128], draw: (s) => candle(s, true) },
  'candle-out': { size: [90, 200], middle: [45, 128], draw: (s) => candle(s, false) },

  padlock: { size: [170, 232], middle: [85, 164], draw: (s) => G('transform="translate(0 30)"', padlock(s, false)) },
  'padlock-open': { size: [170, 232], middle: [85, 164], draw: (s) => G('transform="translate(0 30)"', padlock(s, true)) },

  'two-lock-box': { size: [230, 180], middle: [115, 108], draw(s) {
    const wood = ['#e3a062', '#ab6330', '#6a3416'];
    const steel = ['#eef1fc', '#a9b1ce', '#646c90'];
    const lock = (x) => [
      S(`M${x - 12} 112V100C${x - 12} 82 ${x + 12} 82 ${x + 12} 100V112`, '#6a7294', 9), S(`M${x - 12} 112V100C${x - 12} 82 ${x + 12} 82 ${x + 12} 100V112`, '#eef1fc', 5),
      s.solid(box(x - 21, 106, 42, 36, 10), ['#ffe98a', '#f7b82c', '#b9700b'], { rim: 7 }),
      C(x, 120, 5.5, '#5a3004'), P(`M${x - 2.5} 122h5l2.5 11h-10z`, '#5a3004'),
    ].join('');
    return [
      s.solid(box(16, 92, 198, 80, 14), wood, { rim: 14 }),
      s.solid('M16 94V64C16 20 60 12 115 12S214 20 214 64V94z', wood, { rim: 18 }),
      S('M24 46H206M20 122H210M20 148H210', '#5a2a10', 3, 'opacity="0.5"'),
      s.solid(box(34, 17, 20, 155, 4), steel, { rim: 5 }), s.solid(box(176, 17, 20, 155, 4), steel, { rim: 5 }),
      // a coin that got away
      E(64, 89, 11, 9, '#c9810f'), E(63, 87, 10, 8, s.rad(['#fff3a0', '#f7b82c'])),
      // the lid is not quite shut: something is looking out
      P('M58 88Q115 74 172 88V96H58z', '#1c0c14'),
      s.part('eyes', 'blink', 115, 87, C(108, 87, 6, '#ffffff'), C(122, 87, 6, '#ffffff'), C(109.5, 87.5, 3, '#1d1024'), C(120.5, 87.5, 3, '#1d1024')),
      R(12, 94, 206, 12, 5, s.lin(steel, 0, 0, 0, 1)),
      times(2, (i) => [28, 58, 86, 158].map((y) => C(44 + i * 142, y, 3.6, '#59607f') + C(43 + i * 142, y - 1, 1.4, '#ffffff')).join('')),
      lock(86), lock(144),
      s.shine(78, 30, 40, 9, 0.7, -8),
    ].join('');
  } },
};
