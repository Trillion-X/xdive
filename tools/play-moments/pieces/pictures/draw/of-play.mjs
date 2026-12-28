// Drum pads, a snake, a mole and a monster.
import { C, E, G, P, R, S, box, glint, heart, oval, poly, star, times, turn } from './kit.mjs';

/** A snake's head. `of` are its colours. Only one that plays alone has parts that move. */
function snakeHead(s, of, part = (own, does, x, y, ...inside) => inside.join('')) {
  const head = 'M100 10C138 10 156 30 166 62C184 76 190 98 180 118C168 142 146 146 134 162C122 180 78 180 66 162C54 146 32 142 20 118C10 98 16 76 34 62C44 30 62 10 100 10z';
  return [
    part('tongue', 'flick', 100, 172, S('M100 160V184M100 183Q94 192 84 194M100 183Q106 192 116 194', '#f0466a', 8)),
    s.solid(head, [of.light, of.base, of.dark], { rim: 24 }),
    // the same diamonds its body wears
    P(poly([[100, 22], [122, 46], [100, 72], [78, 46]], 12), s.lin([of.diamond, of.diamondDark], 0, 0, 1, 1)),
    P(poly([[100, 80], [112, 93], [100, 108], [88, 93]], 7), of.small),
    C(70, 24, 4, of.dots, 'opacity="0.5"'), C(130, 24, 4, of.dots, 'opacity="0.5"'), C(56, 40, 5, of.dots, 'opacity="0.5"'), C(144, 40, 5, of.dots, 'opacity="0.5"'),
    E(100, 146, 38, 26, s.rad([`${of.chin}@0.85`, `${of.chinDark}@0.25`, `${of.chinDark}@0`], 0.5, 0.4, 0.55)),
    part('eye-left', 'blink', 50, 90, s.eye(50, 90, 26, { look: [4, 4] })),
    part('eye-right', 'blink', 150, 90, s.eye(150, 90, 26, { look: [-4, 4] })),
    S('M26 68Q44 52 70 64M174 68Q156 52 130 64', of.brow, 7),
    E(87, 138, 4, 6, of.line, turn(24, 87, 138)), E(113, 138, 4, 6, of.line, turn(-24, 113, 138)),
    S('M68 152Q100 176 132 152', of.line, 5.5),
    E(48, 128, 12, 8, '#ff7f8c', 'opacity="0.65"'), E(152, 128, 12, 8, '#ff7f8c', 'opacity="0.65"'),
    s.shine(56, 46, 18, 12, 0.7, -40),
  ].join('');
}

const GREEN = { light: '#b6f36b', base: '#56bd37', dark: '#247328', diamond: '#f4ffb8', diamondDark: '#c9ea6a', small: '#d9f58a', dots: '#2f8a2c', chin: '#d8ff8c', chinDark: '#8fdc4a', brow: '#2f7a22', line: '#1f5a14' };
const FROZEN = { light: '#e6fbff', base: '#7fcdf5', dark: '#2f6fc4', diamond: '#ffffff', diamondDark: '#c9ecff', small: '#ffffff', dots: '#3f86d6', chin: '#ffffff', chinDark: '#bfe6ff', brow: '#2a5fae', line: '#1c4688' };

/** The three pads are one pad: only the colour and the mark change. */
function pad(s, [light, base, dark], mark) {
  return [
    s.solid(box(8, 24, 184, 168, 36), ['#6a6f96', '#444868', '#24263f'], { rim: 10 }),
    s.solid(box(8, 8, 184, 168, 36), ['#eef1fc', '#b9c0da', '#7b83a6'], { rim: 10 }),
    s.solid(box(22, 20, 156, 144, 26), [light, base, dark], { rim: 20 }),
    mark,
    C(164, 34, 4.5, '#d9ff6b'), C(162.6, 32.6, 1.6, '#ffffff'),
    s.shine(64, 38, 40, 10, 0.75, -10),
  ].join('');
}

export default {
  'kick-pad': { size: [200, 200], draw: (s) => pad(s, ['#c79bff', '#8b4fe6', '#53229e'], [
    C(100, 94, 52, '#3f1a80', 'opacity="0.55"'), C(100, 91, 52, s.rad(['#ffffff', '#eadcff', '#b998ee'], 0.4, 0.34, 0.75)),
    S(oval(100, 91, 39), '#8b4fe6', 6),
    // asleep until it is hit
    S('M79 86q7 7 14 0M107 86q7 7 14 0', '#53229e', 4.5), S('M91 104q9 8 18 0', '#53229e', 4.5), E(76, 100, 6, 4, '#ff8ab0'), E(124, 100, 6, 4, '#ff8ab0'),
  ].join('')) },

  'snare-pad': { size: [200, 200], draw: (s) => {
    const stick = (x1, y1, x2, y2) => S(`M${x1} ${y1 + 4}L${x2} ${y2 + 4}`, '#8a2f10', 13, 'opacity="0.45"') + S(`M${x1} ${y1}L${x2} ${y2}`, '#e3a55a', 13) + S(`M${x1 - 1} ${y1 - 3}L${x2 - 1} ${y2 - 3}`, '#ffe3b0', 4)
      + C(x2, y2, 11, s.rad(['#fff3d0', '#f0c077', '#b9772e']));
    return pad(s, ['#ffc46b', '#ff8a2b', '#c4510f'], [
      stick(56, 130, 140, 56), stick(144, 130, 60, 56),
      S('M62 122l8 -7M138 122l-8 -7', '#e2463f', 14),
      glint(100, 46, 14, '#fff6d0'), S('M84 40l-7 -8M116 40l7 -8', '#fff6d0', 4),
    ].join(''));
  } },

  'hat-pad': { size: [200, 200], draw: (s) => pad(s, ['#8ff0e4', '#1fbfb4', '#0d6f80'], [
    R(96, 62, 8, 82, 4, s.lin(['#f4f6ff', '#8890b0'], 0, 0, 1, 0)), S('M78 144L100 126L122 144', '#c9cee2', 6),
    E(100, 116, 62, 17, '#a8660a'), E(100, 110, 62, 17, s.lin(['#fff2a8', '#f5bb2d', '#c9810f'], 0, 0, 1, 1)),
    E(100, 98, 62, 17, '#a8660a'), E(100, 92, 62, 17, s.lin(['#fff7bd', '#ffc93a', '#cf860f'], 0, 0, 1, 1)),
    S(oval(100, 92, 42, 11), '#c98a12', 2, 'opacity="0.7"'), E(100, 87, 16, 8, s.rad(['#fff7bd', '#e8a41c'])), s.shine(72, 87, 26, 6, 0.9, -8),
    // a small bird sits where it is loudest
    C(132, 68, 15, s.rad(['#fff0a0', '#ffd23f', '#e59a12'])), P('M143 64l13 4 -12 6z', '#ff8a2b'), s.eye(136, 64, 5, { white: false }),
    E(127, 72, 9, 6, '#f5b21c', turn(20, 127, 72)), S('M128 82v7M138 82v7', '#c4510f', 3),
  ].join('')) },

  'snake-head': { size: [200, 200], shape: 'round', draw: (s) => snakeHead(s, GREEN, s.part) },

  // One plays in the other's ice.
  'two-snakes': { size: [300, 220], draw: (s) => [
    G('transform="translate(128 2) rotate(10 86 86) scale(0.86)"', snakeHead(s, FROZEN)),
    G('transform="translate(0 22) rotate(-10 97 97) scale(0.97)"', snakeHead(s, GREEN)),
  ].join('') },

  'snake-bead': { size: [200, 200], shape: 'round', draw(s) {
    return [
      s.ball(100, 100, 80, ['#b6f36b', '#56bd37', '#247328'], 80),
      P(poly([[100, 54], [136, 100], [100, 146], [64, 100]], 20), s.lin(['#f4ffb8', '#c9ea6a'], 0, 0, 1, 1)),
      P(poly([[100, 76], [118, 100], [100, 124], [82, 100]], 10), '#8fd446'),
      C(42, 100, 7, '#2f8a2c', 'opacity="0.55"'), C(158, 100, 7, '#2f8a2c', 'opacity="0.55"'), C(100, 37, 6, '#2f8a2c', 'opacity="0.55"'), C(100, 163, 6, '#2f8a2c', 'opacity="0.55"'),
      s.shine(64, 58, 28, 18, 0.85, -42), C(56, 50, 5.5, '#ffffff'),
    ].join('');
  } },

  // The painter puts the row's colour in place of this amber, so it is even and of middle brightness.
  ring: { size: [200, 200], shape: 'round', draw(s) {
    const band = `${oval(100, 100, 96)}${oval(100, 100, 76)}`;
    return [
      P(band, s.lin(['#ffd97a', '#f5a92c', '#d97f0c'], 0.2, 0, 0.8, 1), 'fill-rule="evenodd"'),
      S('M24 70A82 82 0 0 1 70 24', '#fff0b8', 8),
      // one small spark sits on it, waiting to be noticed
      glint(158, 42, 20, '#fff6cf'),
    ].join('');
  } },

  'mole': { size: [200, 190], middle: [100, 110], draw(s) {
    const body = 'M48 190V92C48 44 70 18 100 18S152 44 152 92V190z';
    return [
      hole.back(s),
      s.inside('M0 0H200V152Q150 178 100 176T0 152z',
        s.solid(body, ['#b59a92', '#7f6462', '#4a353c'], { rim: 24 }),
        E(100, 152, 34, 36, s.lin(['#d9bfb0', '#b8978a'], 0, 0, 0, 1)),
        S('M92 20q2 -12 8 -14M102 18q6 -9 13 -8', '#6a5054', 4),
        // thick glasses
        s.part('eyes', 'blink', 100, 68, C(76, 68, 7, '#1d1024'), C(124, 68, 7, '#1d1024'), C(73.5, 65.5, 2.4, '#fff'), C(121.5, 65.5, 2.4, '#fff')),
        C(76, 68, 21, '#cfeeff', 'opacity="0.35"'), C(124, 68, 21, '#cfeeff', 'opacity="0.35"'),
        S(oval(76, 68, 21), '#f2a81d', 6.5), S(oval(124, 68, 21), '#f2a81d', 6.5), S('M97 66q3 -5 6 0M55 66l-9 -5M145 66l9 -5', '#f2a81d', 5),
        S('M64 56q6 -7 16 -7M112 56q6 -7 16 -7', '#ffffff', 3.5, 'opacity="0.9"'),
        s.part('nose', 'twitch', 100, 96, E(100, 96, 17, 13, s.rad(['#ffc2cc', '#f77f96', '#c94a68'])), E(95, 91, 5, 3.5, '#ffffff', 'opacity="0.85"'), E(94, 99, 2.6, 2, '#8a2c48'), E(106, 99, 2.6, 2, '#8a2c48')),
        S('M80 100l-24 -4M80 106l-22 5M120 100l24 -4M120 106l22 5', '#e8d8d0', 2.2),
        S('M89 113q11 9 22 0', '#3a2028', 3.5), R(94, 116, 6, 8, 1.5, '#fff'), R(101, 116, 6, 8, 1.5, '#fff')),
      hole.front(s),
      // paws over the edge
      [[52, 158, -14], [148, 158, 14]].map(([x, y, a]) => G(turn(a, x, y), E(x, y, 20, 15, s.rad(['#ffc9bf', '#f29a90', '#c46a68'])), S(`M${x - 8} ${y + 3}v10M${x} ${y + 5}v11M${x + 8} ${y + 3}v10`, '#ffe3dc', 5))).join(''),
    ].join('');
  } },

  'mole-hole': { size: [200, 190], middle: [100, 160], draw(s) {
    return [hole.back(s), hole.front(s),
      // nobody home, only a note of where to dig next: a spade stuck in the heap
      G(turn(16, 168, 140), R(164, 104, 8, 44, 3, s.lin(['#e3a55a', '#a5662f'], 0, 0, 1, 0)), R(156, 100, 24, 9, 4, '#a5662f'),
        P('M157 144h22v12q-11 14 -22 0z', s.lin(['#f4f6ff', '#8890b0'], 0, 0, 1, 1))),
    ].join('');
  } },

  'toy-hammer': { size: [238, 232], middle: [113, 104], pivot: [171, 201], draw(s) {
    return G('transform="translate(19 12)"', G('transform="rotate(-38 100 105)"',
      // the handle
      s.solid(box(87, 88, 26, 126, 13), ['#ffe58a', '#ffbd2e', '#cf760f'], { rim: 9 }),
      times(3, (i) => S(`M90 ${168 + i * 12}q10 6 20 0`, '#c4700c', 4)),
      // the head, with bellows that squeak
      s.solid(box(44, 24, 112, 82, 12), ['#ff8d80', '#ee3b46', '#a50f2e'], { rim: 14, angle: [0, 0, 0, 1] }),
      times(4, (i) => S(`M${66 + i * 22} 28Q${72 + i * 22} 65 ${66 + i * 22} 102`, '#a50f2e', 6, 'opacity="0.7"') + S(`M${73 + i * 22} 30Q${79 + i * 22} 65 ${73 + i * 22} 100`, '#ffb0a8', 3.5, 'opacity="0.7"')),
      s.solid(box(20, 16, 34, 98, 16), ['#8fd8ff', '#2f9ae8', '#155a9e'], { rim: 10 }),
      s.solid(box(146, 16, 34, 98, 16), ['#8fd8ff', '#2f9ae8', '#155a9e'], { rim: 10 }),
      s.shine(33, 46, 7, 24, 0.95), s.shine(96, 37, 38, 7, 0.85),
      // it squeaked
      glint(188, 8, 15, '#ffd54a'), S('M186 34l14 4M170 6l4 -12', '#ffd54a', 5),
      P(star(100, 65, 17, 8), '#ffe58a', 'stroke="#ffe58a" stroke-width="4" stroke-linejoin="round"')));
  } },

  'clay-boss': { size: [210, 200], shape: 'round', middle: [105, 112], draw(s) {
    const body = 'M105 30C136 28 148 46 166 58C190 72 198 92 190 112C206 134 200 166 176 174C164 196 134 190 118 188C98 200 72 196 62 184C36 190 10 168 20 140C6 118 14 90 34 82C38 56 68 30 105 30z';
    const print = (x, y, deg) => G(`transform="rotate(${deg} ${x} ${y})" opacity="0.22"`, times(4, (i) => S(`M${x - 4 - i * 4} ${y}a${4 + i * 4} ${3 + i * 3} 0 0 1 ${8 + i * 8} 0`, '#4a1f78', 1.6)));
    const horn = (d) => s.solid(d, ['#fff6dc', '#f0d9a0', '#bd9452'], { rim: 6 });
    return [
      horn('M52 66Q28 44 38 14Q56 34 78 40z'), horn('M158 66Q182 44 172 14Q154 34 132 40z'),
      s.solid(body, ['#c9a2f5', '#9260d6', '#57309a'], { rim: 30 }),
      print(52, 130, -30), print(160, 152, 24), print(142, 58, 40),
      // small eyes under a heavy brow
      s.part('eyes', 'blink', 105, 94, s.eye(80, 96, 11), s.eye(130, 96, 11)),
      S('M58 74Q78 72 98 90M152 74Q132 72 112 90', '#4a2484', 11),
      P('M62 128Q105 118 148 128Q142 170 105 170T62 128z', '#3a1450'), E(105, 160, 24, 9, '#f0668a'),
      P('M76 126l8 18 11 -20z M115 123l9 17 10 -14z', '#fff6e4'), P('M92 169l8 -16 9 16z', '#fff6e4'),
      E(48, 124, 12, 8, '#ff7aa8', 'opacity="0.5"'), E(162, 124, 12, 8, '#ff7aa8', 'opacity="0.5"'),
      // somebody gave it a daisy and it kept it
      S('M112 34q2 -14 12 -20', '#4f9e44', 4), times(6, (i) => E(125 + 9 * Math.cos(i * 1.047), 13 + 9 * Math.sin(i * 1.047), 6.5, 4.5, '#ff9ecb', turn(i * 60, 125 + 9 * Math.cos(i * 1.047), 13 + 9 * Math.sin(i * 1.047)))), C(125, 13, 5.5, '#ffc422'),
      s.shine(66, 60, 26, 14, 0.55, -34),
    ].join('');
  } },
};

/** The mole and its hole are the same heap of earth, so one can take the other's place. */
var hole = {
  back: (s) => E(100, 160, 70, 22, s.lin(['#1f0f0a', '#4a2a1a'], 0, 0, 0, 1)),
  front: (s) => [
    s.solid('M30 154Q48 172 100 174T170 154Q196 164 192 176Q180 190 100 189T8 176Q4 164 30 154z', ['#c98a54', '#96572e', '#5e3016'], { rim: 9, angle: [0, 0, 0, 1] }),
    [[22, 172, 9], [46, 180, 7], [74, 178, 10], [118, 182, 8], [146, 176, 11], [176, 174, 8]].map(([x, y, r]) => E(x, y, r * 1.2, r * 0.8, s.rad(['#d99a62', '#8a4c26']))).join(''),
  ].join(''),
};
