// The things of a show.
import { C, E, G, P, R, S, box, glint, heart, oval, poly, star, times, turn } from './kit.mjs';

const GOLD = ['#fff2a0', '#fbc02d', '#b9730c'];

export default {
  'film-frame': { size: [220, 176], draw(s) {
    const view = box(20, 36, 180, 104, 8);
    return [
      R(0, 4, 220, 168, 6, s.lin(['#4a4266', '#2a2342', '#171228'], 0, 0, 0.3, 1)),
      times(8, (i) => R(7 + i * 27, 12, 16, 14, 3.5, '#f4f2fc') + R(7 + i * 27, 150, 16, 14, 3.5, '#f4f2fc')),
      P(view, s.lin(['#5a3a9a', '#e8607a', '#ffc066'], 0, 0, 0, 1)),
      s.inside(view,
        C(146, 110, 26, '#fff0a8'), C(146, 110, 38, '#fff0a8', 'opacity="0.25"'),
        P('M20 118Q56 86 96 116T200 104V142H20z', '#8a3a6a'), P('M20 132Q70 106 124 130T200 126V142H20z', '#4a1e52'),
        // a balloon drifting through the shot
        G('', E(72, 70, 19, 22, s.rad(['#ffb0a0', '#f2433c', '#a81230'])), S('M65 88l4 12M79 88l-4 12', '#3a1a3a', 1.5), R(67, 100, 10, 9, 2, '#8a5a2a'), S('M72 49q-12 20 0 42M72 49q12 20 0 42', '#ffe58a', 3)),
        S('M168 60q5 -5 10 0q5 -5 10 0', '#3a1a4a', 2.4), S('M150 76q4 -4 8 0q4 -4 8 0', '#3a1a4a', 2)),
      S(view, '#0c0818', 3),
      P('M24 40H110L60 136H24z', '#ffffff', 'opacity="0.1"'),
      s.shine(58, 9, 40, 3, 0.5),
    ].join('');
  } },

  'velvet-rope': { size: [240, 180], middle: [120, 108], draw(s) {
    const post = (x) => [
      s.solid(`M${x - 24} 170Q${x - 24} 152 ${x} 152T${x + 24} 170Q${x} 180 ${x - 24} 170z`, GOLD, { rim: 7 }),
      s.solid(box(x - 8, 34, 16, 124, 7), GOLD, { rim: 6, angle: [0, 0, 1, 0] }),
      R(x - 12, 46, 24, 11, 5, s.lin(GOLD, 0, 0, 1, 1)), R(x - 12, 142, 24, 9, 4, s.lin(GOLD, 0, 0, 1, 1)),
      C(x, 24, 16, s.rad(['#fffbe0', '#fbc02d', '#a8660a'], 0.36, 0.3, 0.75)), C(x - 5, 18, 4, '#ffffff'),
    ].join('');
    const rope = 'M34 54C62 118 178 118 206 54';
    return [
      post(32), post(208),
      S(rope, '#6a0a24', 22), S(rope, s.lin(['#f0546a', '#c4153c', '#8a0a2c'], 0, 60, 0, 116, true), 18), S('M40 58C68 112 172 112 200 58', '#ff9aa8', 4, 'opacity="0.75"'),
      R(27, 46, 15, 19, 6, s.lin(GOLD, 0, 0, 1, 1)), R(198, 46, 15, 19, 6, s.lin(GOLD, 0, 0, 1, 1)),
      // a mouse with no ticket is sitting on the rope
      S('M140 104q18 8 14 26', '#c99aa8', 3.5),
      C(126, 82, 9, '#a9a0b8'), C(126, 82, 5, '#ffb3c0'), C(146, 82, 9, '#a9a0b8'), C(146, 82, 5, '#ffb3c0'),
      s.ball(136, 98, 15, ['#e3dcee', '#a9a0b8', '#6f6684'], 13),
      C(131, 95, 2.4, '#1d1024'), C(141, 95, 2.4, '#1d1024'), C(136, 101, 2.6, '#f0668a'), S('M127 100l-9 -2M127 103l-8 2M145 100l9 -2M145 103l8 2', '#6f6684', 1.1),
      E(129, 110, 4.5, 3.5, '#e8b8c4'), E(143, 110, 4.5, 3.5, '#e8b8c4'),
    ].join('');
  } },

  'stage-light': { size: [200, 220], middle: [100, 104], pivot: [100, 14], draw(s) {
    const metal = ['#8a86a8', '#4a4668', '#24213c'];
    return [
      // the beam
      P('M56 134L4 218H196L144 134z', s.lin(['#fff2a8@0.7', '#fff2a8@0.2', '#fff2a8@0'], 0, 0, 0, 1)),
      R(84, 6, 32, 15, 5, s.lin(metal, 0, 0, 0, 1)), R(95, 18, 10, 20, 3, '#4a4668'),
      S('M44 92V52Q44 36 62 36H138Q156 36 156 52V92', '#3a3658', 11), S('M41 90V52Q41 33 62 33H132', '#9a96c0', 3),
      s.solid('M66 44H134Q142 44 144 54L156 128H44L56 54Q58 44 66 44z', metal, { rim: 16 }),
      S('M76 56h48M74 66h52', '#1c1930', 5),
      C(46, 90, 10, s.rad(['#eef0fc', '#8890b0'])), C(154, 90, 10, s.rad(['#eef0fc', '#8890b0'])),
      // barn doors and the glass
      s.solid(poly([[46, 122], [20, 158], [48, 154], [60, 130]], 4), metal, { rim: 5 }), s.solid(poly([[154, 122], [180, 158], [152, 154], [140, 130]], 4), metal, { rim: 5 }),
      E(100, 130, 58, 19, s.lin(['#6a668a', '#2a2744'], 0, 0, 0, 1)),
      E(100, 131, 48, 14, s.rad(['#ffffff', '#fff6b0', '#ffc43d'], 0.5, 0.45, 0.6)),
      // a moth has found the sun
      s.part('moth', 'flutter', 164, 172,
        E(154, 168, 11, 8, '#e8dcc8', turn(28, 154, 168)), E(175, 168, 11, 8, '#e8dcc8', turn(-28, 175, 168)), E(158, 179, 6, 7, '#cdbfa8'), E(171, 179, 6, 7, '#cdbfa8'),
        R(161, 166, 7, 18, 3.5, '#8a7660'), C(162.5, 170, 1.5, '#1d1024'), C(167, 170, 1.5, '#1d1024'), S('M163 167q-3 -8 -8 -9M166 167q3 -8 8 -9', '#8a7660', 1.6)),
      s.shine(72, 70, 9, 28, 0.55, 12),
    ].join('');
  } },

  'cut-out-fan': { size: [170, 240], middle: [85, 108], pivot: [85, 228], draw(s) {
    const edge = 'M16 22Q24 6 38 18L57 56Q52 24 85 23T113 57L132 18Q146 4 154 22Q160 34 150 44L128 100V150L140 190Q142 202 128 202H108L85 164L62 202H42Q28 202 30 190L42 150V100L20 44Q12 34 16 22z';
    return [
      // the stick and its foot
      R(78, 160, 14, 70, 4, s.lin(['#e3a55a', '#96592a'], 0, 0, 1, 0)), R(52, 222, 66, 14, 6, s.lin(['#e3a55a', '#96592a'], 0, 0, 0, 1)),
      // the cardboard shows at the edge
      P(edge, '#9c6a36', 'transform="translate(5 6)" stroke="#9c6a36" stroke-width="10" stroke-linejoin="round"'),
      P(edge, '#fffaf0', 'stroke="#fffaf0" stroke-width="10" stroke-linejoin="round"'),
      // the printed fan
      P('M56 98Q85 88 114 98L120 152H50z', '#2fbf8a'), P(star(85, 124, 16, 7), '#fff'),
      S('M58 104L42 66L30 34', '#2fbf8a', 20), S('M112 104L128 66L140 34', '#2fbf8a', 20),
      C(28, 28, 12, '#c9824e'), C(142, 28, 12, '#c9824e'),
      P('M52 150H118L134 194H114L85 156L56 194H36z', '#3a5cc0'), P('M34 192h24v8H34zM112 192h24v8h-24z', '#ff5c74'),
      C(85, 60, 30, '#c9824e'),
      P('M54 58Q52 24 85 26T116 58Q104 40 92 44Q76 32 68 46Q58 46 54 58z', '#3a2030'),
      S('M66 58q7 -9 14 0M90 58q7 -9 14 0', '#3a2030', 4.5), P('M68 68Q85 74 102 68Q100 86 85 86T68 68z', '#7a1f30'), E(85, 80, 9, 4.5, '#ff7f8c'),
      E(62, 70, 6, 4, '#f2637a', 'opacity="0.75"'), E(108, 70, 6, 4, '#f2637a', 'opacity="0.75"'),
      // somebody has stuck a plaster on a torn corner
      G(turn(-24, 122, 142), R(108, 137, 28, 11, 5.5, '#f4bd92'), R(117, 137, 10, 11, 2, '#fbd8b8')),
    ].join('');
  } },

  'foam-finger': { size: [170, 236], middle: [85, 134], pivot: [83, 218], draw(s) {
    const hand = 'M32 212L28 140V30Q28 8 52 8T76 30V100Q78 86 94 86Q110 86 110 104Q113 92 127 93Q141 95 140 112Q144 104 153 107Q163 112 162 128Q166 172 134 194L132 212z';
    const thumb = 'M30 148Q30 130 52 128Q86 122 104 112Q122 104 128 118Q134 132 118 144Q96 162 62 166Q32 168 30 148z';
    const blue = ['#8fd8ff', '#2f9ae8', '#165a9e'];
    return [
      s.solid(hand, blue, { rim: 12 }),
      S('M76 100V118M110 106V116M140 114V126', '#165a9e', 5, 'opacity="0.65"'),
      s.solid(thumb, blue, { rim: 12 }), S(thumb, '#165a9e', 3, 'opacity="0.55"'), S('M106 122q10 -4 14 3', '#d4f2ff', 4, 'opacity="0.8"'),
      // the wrist band
      s.solid(box(26, 198, 112, 34, 10), ['#ffffff', '#eef0fa', '#b4bcdc'], { rim: 8 }), S('M32 209H132', '#ff5c5c', 6), S('M32 222H132', '#ffd23f', 6),
      P(star(98, 176, 20, 9.5), '#ffffff', 'stroke="#ffffff" stroke-width="5" stroke-linejoin="round"'),
      s.eye(93, 175, 3.2, { white: false }), s.eye(103, 175, 3.2, { white: false }), S('M92 181q6 5 12 0', '#165a9e', 2.4),
      // and somebody tied a string round it so they would remember
      S('M28 46q24 9 48 0', '#ee3b46', 5), S('M68 49q14 -2 18 10M68 49q16 8 8 20', '#ee3b46', 3), C(68, 49, 4.5, '#ee3b46'),
      s.shine(42, 70, 8, 40, 0.85),
    ].join('');
  } },

  trophy: { size: [200, 232], middle: [100, 126], draw(s) {
    const cup = 'M46 20H154Q152 84 130 108Q118 122 100 122T70 108Q48 84 46 20z';
    const handle = (d) => S(d, '#a8660a', 17) + S(d, s.lin(GOLD, 0, 0, 1, 1), 12) + S(d, '#fff6c0', 3, 'transform="translate(-2 -2)"');
    return [
      handle('M54 36C8 26 14 92 70 96'), handle('M146 36C192 26 186 92 130 96'),
      s.solid(box(88, 112, 24, 42, 8), GOLD, { rim: 8, angle: [0, 0, 1, 0] }),
      s.solid('M66 168Q68 146 100 146T134 168z', GOLD, { rim: 8 }),
      s.solid(cup, GOLD, { rim: 22 }),
      E(100, 21, 54, 11, s.lin(['#a8660a', '#e8a41c'], 0, 0, 0, 1)), S(oval(100, 21, 54, 11), '#fff0a0', 4),
      P(star(100, 66, 24, 11), '#fff3b0', 'stroke="#fff3b0" stroke-width="5" stroke-linejoin="round"'),
      // the base, with a plate waiting for a name
      s.solid(box(46, 166, 108, 58, 11), ['#a4603a', '#71381e', '#45200e'], { rim: 10 }),
      R(62, 182, 76, 27, 6, s.lin(['#ffffff', '#d3d9ec', '#a9b1cc'], 0, 0, 1, 1)), C(68, 195.5, 2.4, '#7d85a6'), C(132, 195.5, 2.4, '#7d85a6'),
      // a ladybird got there first
      G('transform="translate(148 20) rotate(24)"', S('M-6 6l-3 4M5 6l3 4', '#3b2033', 2.4), C(9, -2, 5.5, '#3b2033'), C(11, -4, 1.6, '#fff'), s.ball(0, -1, 10, ['#ff8f7a', '#f2432f', '#b01d1c'], 8), S('M0 -9V6', '#7a1216', 1.2), C(-4, -3, 1.9, '#3b2033'), C(4, 1, 1.7, '#3b2033')),
      s.shine(68, 50, 9, 30, 0.9, -12), glint(140, 70, 14), glint(36, 44, 9),
    ].join('');
  } },

  medal: { size: [150, 230], middle: [75, 150], pivot: [75, 12], draw(s) {
    const band = (d, stripe, c) => s.solid(d, c, { rim: 6 }) + S(stripe, '#ffffff', 9, 'style="stroke-linecap:butt"');
    return [
      band(poly([[14, 6], [56, 6], [96, 112], [60, 122]], 4), 'M35 8L78 116', ['#ff8a7a', '#ee3b48', '#a81235']),
      band(poly([[136, 6], [94, 6], [54, 112], [90, 122]], 4), 'M115 8L72 116', ['#8fd8ff', '#2f8ae8', '#1550a0']),
      S(oval(75, 112, 11), '#c9810f', 7),
      C(75, 162, 60, s.rad(['#fff3a8', '#fbc02d', '#c2780c'], 0.36, 0.3, 0.75)),
      times(28, (i) => { const a = (i / 28) * Math.PI * 2; return C(75 + 58 * Math.cos(a), 162 + 58 * Math.sin(a), 5, '#e8a41c'); }),
      C(75, 162, 52, s.lin(['#ffe27a', '#f7b82c', '#c9810f'], 0, 0, 1, 1)),
      S(oval(75, 162, 43), s.lin(['#b9700b', '#fff3a8'], 0, 0, 1, 1), 5),
      P(star(75, 164, 33, 15.5), '#b9700b', 'transform="translate(2 3)" stroke="#b9700b" stroke-width="6" stroke-linejoin="round"'),
      P(star(75, 164, 33, 15.5), '#fff0a0', 'stroke="#fff0a0" stroke-width="6" stroke-linejoin="round"'),
      // the star is trying to be modest
      S('M63 162q5 -5 10 0M79 162q5 -5 10 0', '#8a4a04', 3.4), S('M68 171q7 6 14 0', '#8a4a04', 3.2), E(59, 170, 5, 3, '#ff7a3a', 'opacity="0.6"'), E(91, 170, 5, 3, '#ff7a3a', 'opacity="0.6"'),
      s.shine(52, 136, 22, 11, 0.85, -40), glint(122, 130, 13),
    ].join('');
  } },

  'wax-seal': { size: [200, 200], shape: 'round', draw(s) {
    const blob = 'M100 10C122 6 136 24 154 28C180 34 182 58 184 76C196 92 196 116 182 130C180 154 164 172 142 174C128 192 104 194 86 186C64 192 40 180 34 160C14 148 8 126 18 108C8 86 16 62 36 52C44 28 62 20 80 22C86 16 92 12 100 10z';
    const wax = ['#ff7a6c', '#d92235', '#8c0a26'];
    const paw = (fill, dx, dy) => G(`transform="translate(${dx} ${dy})"`, P('M100 98C118 98 136 118 132 132C128 146 112 138 100 138S72 146 68 132C64 118 82 98 100 98z', fill),
      E(64, 100, 11, 14, fill, turn(-32, 64, 100)), E(84, 76, 12, 15, fill, turn(-10, 84, 76)), E(116, 76, 12, 15, fill, turn(10, 116, 76)), E(136, 100, 11, 14, fill, turn(32, 136, 100)));
    return [
      s.solid(blob, wax, { rim: 20 }),
      C(100, 104, 62, s.lin(['#a80c28', '#e02c3e'], 0, 0, 1, 1)), S(oval(100, 104, 63), s.lin(['#8c0a26', '#ff8a7c'], 0, 0, 1, 1), 7),
      // sealed by a cat
      paw('#8c0a26', -2.5, -3), paw('#ff8a7a', 2.5, 3), paw('#dc2a3c', 0, 0),
      s.shine(62, 48, 32, 15, 0.85, -34), C(44, 66, 4.5, '#ffd0c8'), s.shine(160, 140, 10, 22, 0.5, 30),
    ].join('');
  } },

  magnet: { size: [210, 200], middle: [105, 100], draw(s) {
    const horse = 'M22 180V90C22 40 58 10 105 10S188 40 188 90V180H138V92C138 72 124 60 105 60S72 72 72 92V180z';
    return [
      s.solid(horse, ['#ff8476', '#e8283c', '#98082a'], { rim: 20 }),
      [22, 138].map((x) => s.solid(box(x, 148, 50, 44, 6), ['#ffffff', '#cdd3e8', '#7d86a8'], { rim: 10 }) + R(x, 144, 50, 8, 2, '#8c0a26')).join(''),
      // it takes its job very seriously
      s.part('eyes', 'blink', 105, 40, s.eye(84, 40, 13), s.eye(126, 40, 13)),
      S('M68 19L98 31M142 19L112 31', '#6a0820', 6),
      // a paperclip it did not ask for
      S('M182 172L198 152Q205 144 198 139T186 141L170 162Q166 170 172 174T183 172L194 158', '#5d6788', 6), S('M182 172L198 152Q205 144 198 139T186 141L170 162Q166 170 172 174T183 172L194 158', '#eef1fc', 2.6),
      S('M10 182l-7 8M62 196l-1 3M14 162l-10 1', '#ffd23f', 5),
      s.shine(48, 66, 11, 34, 0.85, 26),
    ].join('');
  } },
};
