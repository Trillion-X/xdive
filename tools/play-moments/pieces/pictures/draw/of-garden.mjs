// One plant in five moods, a jar, a stone, a paw and a suitcase.
import { C, E, G, P, R, S, box, glint, heart, oval, poly, star, times, turn } from './kit.mjs';

const LEAF = ['#b4ee6a', '#55b840', '#23752f'];
const TIRED = ['#c3d98a', '#7fa45a', '#4a6a3c'];

/** A leaf that grows from (x, y), pointing `deg` from straight up. */
const leaf = (s, x, y, long, deg, colours = LEAF) => G(turn(deg, x, y),
  s.solid(`M${x} ${y}C${x - long * 0.5} ${y - long * 0.2} ${x - long * 0.42} ${y - long * 0.82} ${x} ${y - long}C${x + long * 0.42} ${y - long * 0.82} ${x + long * 0.5} ${y - long * 0.2} ${x} ${y}z`, colours, { rim: long * 0.16 }),
  S(`M${x} ${y - 4}Q${x + 2} ${y - long * 0.5} ${x} ${y - long * 0.82}`, '#e8ffb8', long * 0.045, 'opacity="0.75"'));
const stem = (d, wide = 9) => S(d, '#2f7f30', wide) + S(d, '#8fdc55', wide * 0.4, 'transform="translate(-1.5 0)"');

/** The pot never moves, so the five pictures take each other's place. */
function pot(s, asleep) {
  return [
    E(85, 166, 52, 11, '#5a2a14'),
    s.solid(poly([[36, 170], [134, 170], [122, 224], [48, 224]], 13), ['#ffac78', '#e0713f', '#9c3c1c'], { rim: 14 }),
    E(85, 165, 46, 8, s.lin(['#6a3a22', '#43210f'], 0, 0, 0, 1)),
    s.solid(box(30, 164, 110, 19, 8), ['#ffbe8c', '#e87c48', '#ab4722'], { rim: 7 }),
    asleep ? S('M63 196q8 7 16 0M91 196q8 7 16 0', '#5a1e0c', 4) + E(85, 209, 4, 4.5, '#5a1e0c')
      : s.eye(71, 196, 6.5, { white: false }) + s.eye(99, 196, 6.5, { white: false }) + S('M76 206q9 9 18 0', '#5a1e0c', 3.8),
    E(60, 208, 7, 4.5, '#ff6a78', 'opacity="0.55"'), E(110, 208, 7, 4.5, '#ff6a78', 'opacity="0.55"'),
    s.shine(58, 188, 10, 20, 0.5, 14),
  ].join('');
}

const PLANT = { size: [170, 230], middle: [85, 150] };

export default {
  seedling: { ...PLANT, draw: (s) => [
    pot(s, false), stem('M85 168Q83 152 86 136', 8),
    leaf(s, 85, 140, 36, -58), leaf(s, 86, 138, 40, 52),
    // still wearing its shell
    P('M112 108q14 -10 22 4q3 12 -8 16l-4 -7 -5 5 -3 -8 -6 1q-2 -7 4 -11z', s.lin(['#e8b878', '#9c6a34'], 0, 0, 1, 1)),
  ].join('') },

  'plant-small': { ...PLANT, draw: (s) => [
    pot(s, false), stem('M85 168Q80 140 88 108'),
    leaf(s, 84, 154, 52, -68), leaf(s, 84, 146, 50, 64), leaf(s, 84, 128, 46, -42), leaf(s, 85, 120, 44, 40), leaf(s, 88, 110, 40, -4),
  ].join('') },

  'plant-tall': { ...PLANT, draw: (s) => [
    pot(s, false), stem('M85 168Q78 112 88 46', 10),
    leaf(s, 83, 156, 62, -74), leaf(s, 83, 148, 60, 70), leaf(s, 82, 124, 58, -54), leaf(s, 82, 112, 56, 52), leaf(s, 82, 90, 50, -46), leaf(s, 84, 78, 48, 44), leaf(s, 87, 56, 40, -30), leaf(s, 88, 52, 44, 14),
    // a ladybird has made it to the second floor
    G('transform="translate(127 90) rotate(24)"', S('M-6 6l-3 4M5 6l3 4', '#3b2033', 2.4), C(9, -2, 5.5, '#3b2033'), C(11, -4, 1.6, '#fff'), s.ball(0, -1, 10, ['#ff8f7a', '#f2432f', '#b01d1c'], 8), S('M0 -9V6', '#7a1216', 1.2), C(-4, -3, 1.9, '#3b2033'), C(4, 1, 1.7, '#3b2033')),
  ].join('') },

  'plant-flower': { ...PLANT, draw: (s) => [
    pot(s, false), stem('M85 168Q78 112 88 58', 10),
    leaf(s, 83, 156, 62, -74), leaf(s, 83, 148, 60, 70), leaf(s, 82, 124, 56, -54), leaf(s, 82, 112, 54, 52), leaf(s, 83, 94, 40, -40),
    s.part('flower', 'sway', 87, 54,
      times(8, (i) => G(turn(i * 45 + 8, 87, 50), s.solid('M87 46C70 36 68 8 87 4C106 8 104 36 87 46z', ['#ffc2df', '#ff66ac', '#d22a7a'], { rim: 7 }))),
      s.ball(87, 50, 22, ['#fff0a0', '#ffc422', '#e08a0c']),
      s.eye(79, 47, 4.6, { white: false }), s.eye(95, 47, 4.6, { white: false }), S('M80 56q7 7 14 0', '#8a4a04', 3)),
    // and a bee has heard about it
    G('transform="translate(143 32)"', E(-5, -11, 7, 10, '#e8f8ff', `opacity="0.95" ${turn(-28, -5, -11)}`), E(5, -11, 7, 10, '#e8f8ff', `opacity="0.95" ${turn(28, 5, -11)}`),
      E(0, 0, 13, 10, s.rad(['#fff0a0', '#ffc422', '#d98a0a'])), S('M-2 -9q-4 9 0 18M5 -8q-3 8 0 16', '#3b2033', 4), C(-9, -2, 1.8, '#1d1024'), C(-5, -2, 1.8, '#1d1024')),
  ].join('') },

  'plant-asleep': { ...PLANT, draw: (s) => [
    pot(s, true), stem('M85 168Q76 126 92 104Q112 86 122 106', 10),
    leaf(s, 82, 156, 58, -112, TIRED), leaf(s, 84, 152, 56, 108, TIRED), leaf(s, 80, 132, 52, -128, TIRED), leaf(s, 82, 124, 48, 126, TIRED),
    // the bud nods, with a nightcap on
    G(turn(150, 122, 108), s.solid('M122 108C104 100 102 74 122 62C142 74 140 100 122 108z', ['#ffd0e4', '#e884b4', '#a84a84'], { rim: 7 }), leaf(s, 118, 110, 26, -34, TIRED), leaf(s, 126, 110, 26, 34, TIRED)),
    P('M108 110Q122 92 140 108Q156 112 160 134Q146 124 136 126Q124 116 108 110z', s.lin(['#8fa8f0', '#4a5cc0'], 0, 0, 1, 1)), C(160, 136, 7, s.rad(['#ffffff', '#cfd6f4'])),
    C(146, 80, 5, '#a9c4f8', 'opacity="0.9"'), C(153, 62, 7.5, '#a9c4f8', 'opacity="0.8"'), C(146, 40, 10.5, '#a9c4f8', 'opacity="0.7"'),
  ].join('') },

  'laugh-jar': { size: [170, 210], middle: [85, 122], draw(s) {
    const jar = 'M48 40H122V52Q152 64 152 100V178Q152 198 130 198H40Q18 198 18 178V100Q18 64 48 52z';
    return [
      P(jar, s.lin(['#eafaff@0.55', '#bfe6fb@0.28', '#8cc4ee@0.55'], 0, 0, 1, 0)),
      // what was caught
      s.part('smile', 'bob', 85, 122,
        C(85, 122, 46, s.rad(['#fff6a0', '#ffd23f', '#f29c12'], 0.36, 0.3, 0.75)),
        S('M62 110q9 -12 18 0M90 110q9 -12 18 0', '#7a3a04', 6),
        P('M56 128Q85 134 114 128Q108 162 85 162T56 128z', '#7a2410'), P('M62 130Q85 135 108 130L106 138Q85 142 64 138z', '#fff'), E(85, 154, 15, 7, '#ff6f7f'),
        E(52, 126, 8, 6, '#ff8a3a', 'opacity="0.7"'), E(118, 126, 8, 6, '#ff8a3a', 'opacity="0.7"')),
      glint(38, 168, 12, '#ffd23f'), glint(136, 92, 9, '#ff7ac0'), glint(128, 176, 7, '#5ee0b0'), glint(44, 84, 6, '#6ac8ff'),
      P(jar, s.lin(['#ffffff@0.3', '#ffffff@0', '#3f7fc0@0.22'], 0, 0, 1, 0)),
      S(jar, '#5f9ed0', 3.5, 'opacity="0.8"'),
      S('M32 100V170', '#ffffff', 10, 'opacity="0.85"'), S('M34 84q2 -12 14 -20', '#ffffff', 6, 'opacity="0.8"'), S('M141 120V160', '#ffffff', 4, 'opacity="0.6"'),
      R(42, 34, 86, 14, 7, s.lin(['#eaf8ff', '#8cc4ee'], 0, 0, 1, 0)),
      // a cork lid with string, so it can't get out
      s.solid(box(50, 8, 70, 30, 9), ['#f4cc92', '#d0975a', '#94622e'], { rim: 8 }),
      [[64, 20], [82, 28], [99, 16], [108, 27]].map(([x, y]) => C(x, y, 2.2, '#8a5a2a', 'opacity="0.7"')).join(''),
      S('M44 44H126', '#c9602c', 4), S('M118 44q16 4 12 22M118 44q22 -2 24 14', '#c9602c', 3),
    ].join('');
  } },

  'flat-stone': { size: [220, 130], draw(s) {
    const stone = 'M14 74C10 40 58 14 118 14S212 34 208 68C206 102 160 118 104 118S18 108 14 74z';
    return [
      s.solid('M14 76C10 46 58 30 118 30S212 46 208 76C206 108 160 122 104 122S18 110 14 76z', ['#8d93a8', '#626980', '#3d4258'], { rim: 8 }),
      s.solid(stone, ['#e3e7f2', '#a8afc4', '#6b728c'], { rim: 22 }),
      s.inside(stone, S('M70 4C92 40 60 80 92 130', '#ffffff', 9, 'opacity="0.55"'), S('M82 4C104 42 74 80 104 130', '#ffffff', 2.5, 'opacity="0.45"'),
        [[40, 62, 3], [56, 88, 2], [128, 36, 2.6], [176, 58, 3.4], [152, 94, 2], [116, 100, 3], [188, 86, 2.2], [48, 44, 1.8]].map(([x, y, r]) => C(x, y, r, '#4a5070', 'opacity="0.55"')).join('')),
      // it has crossed a lot of ponds, and looks it
      S('M124 66q8 6 16 0M158 66q8 6 16 0', '#3d4258', 4.5), S('M143 80q7 6 13 0', '#3d4258', 4), E(120, 78, 8, 5, '#f08aa0', 'opacity="0.55"'), E(178, 78, 8, 5, '#f08aa0', 'opacity="0.55"'),
      s.shine(66, 36, 36, 11, 0.85, -14),
    ].join('');
  } },

  'cat-paw': { size: [240, 140], middle: [110, 72], pivot: [226, 70], draw(s) {
    const fur = ['#ffd08a', '#f59a38', '#c2641a'];
    const bean = ['#ffd0d8', '#f58a9e', '#c95a74'];
    const arm = 'M214 32C236 34 238 104 214 106C170 108 120 112 92 116C64 134 14 118 12 72C12 26 60 8 92 26C130 34 176 30 214 32z';
    return [
      s.solid(arm, fur, { rim: 22 }),
      s.inside(arm, [122, 154, 186].map((x, i) => S(`M${x} 18q-14 ${24 + i * 2} 4 ${40 + i}`, '#c2641a', 11, 'opacity="0.8"')).join(''),
        // a white mitten
        P('M0 0H88Q108 40 82 72Q108 100 90 140H0z', s.lin(['#ffffff', '#fbeede', '#dcc4a8'], 0, 0, 1, 1))),
      // the underside, turned a little our way: one big pad and four toes
      E(62, 76, 19, 22, s.rad(bean, 0.36, 0.3, 0.75)), E(77, 66, 9, 10, s.rad(bean)), E(77, 87, 9, 10, s.rad(bean)),
      E(40, 36, 11, 10, s.rad(bean), turn(-30, 40, 36)), E(27, 60, 11, 11, s.rad(bean)), E(27, 86, 11, 11, s.rad(bean)), E(42, 108, 11, 10, s.rad(bean), turn(30, 42, 108)),
      E(56, 68, 7, 6, '#ffe8ec', 'opacity="0.8"'),
      // a bell on its bracelet
      S('M172 31Q160 68 174 108', '#2f8ae0', 11), C(164, 104, 13, s.rad(['#fff6b0', '#ffc422', '#b9750a'])), S('M156 106h16M164 106v9', '#8a5204', 2.4),
      s.shine(120, 44, 30, 8, 0.6, -4),
    ].join('');
  } },

  suitcase: { size: [220, 190], middle: [110, 112], draw(s) {
    const leather = ['#e8a862', '#b96f34', '#74401a'];
    const body = box(14, 46, 192, 134, 24);
    return [
      S('M80 50V30Q80 16 96 16H124Q140 16 140 30V50', '#5a3016', 17), S('M80 50V30Q80 16 96 16H124Q140 16 140 30V50', '#96592a', 10), S('M76 40V30Q76 12 96 12', '#d99a62', 3),
      s.solid(body, leather, { rim: 20 }),
      S('M20 82H200', '#5a3016', 3, 'opacity="0.6"'), S('M20 86H200', '#ffd0a0', 2, 'opacity="0.5"'),
      s.inside(body, R(44, 40, 20, 150, 0, s.lin(['#8a4c24', '#5a2c10'], 0, 0, 1, 0)), R(156, 40, 20, 150, 0, s.lin(['#8a4c24', '#5a2c10'], 0, 0, 1, 0))),
      [54, 166].map((x) => R(x - 14, 72, 28, 24, 5, s.lin(['#fff3b0', '#c9890f'], 0, 0, 1, 1)) + R(x - 4, 79, 8, 11, 2, '#8a5a08')).join(''),
      [[14, 46], [182, 46], [14, 156], [182, 156]].map(([x, y]) => P(poly([[x, y], [x + 24, y], [x + 24, y + 24], [x, y + 24]], 11), s.lin(['#f4d8a0', '#a8741c'], 0, 0, 1, 1), 'opacity="0.95"')).join(''),
      // where it has been
      G('transform="rotate(-10 94 126)"', C(94, 126, 25, '#ffffff'), C(94, 126, 21, s.lin(['#8fe4ff', '#3a9ae0'], 0, 0, 0, 1)), C(103, 117, 7, '#ffd23f'), P('M74 136l14 -20 9 12 6 -7 12 15q-20 14 -41 0z', '#2f8a5a'), P('M84 122l4 -6 4 5 -4 3z', '#fff')),
      G('transform="rotate(9 132 142)"', R(112, 126, 42, 32, 6, '#ffffff'), R(115, 129, 36, 26, 4, '#ff5c74'), P(heart(133, 142, 20), '#fff')),
      G('transform="rotate(-6 126 107)"', P(star(126, 104, 15, 7), '#ffd23f', 'stroke="#ffffff" stroke-width="5" stroke-linejoin="round"'), P(star(126, 104, 15, 7), '#ffd23f')),
      s.shine(96, 58, 52, 8, 0.7),
      // a sock that was packed in a hurry
      s.solid('M188 82H214V126Q215 140 203 148L190 156Q175 162 172 150Q171 140 183 136L188 132z', ['#ffffff', '#eef1fc', '#b4bcdc'], { rim: 6 }),
      S('M189 93h25M189 104h25', '#ee3b46', 6, 'style="stroke-linecap:butt"'), E(178, 152, 7, 6, '#ee3b46', turn(-28, 178, 152)),
      R(184, 78, 34, 8, 4, '#74401a'),
    ].join('');
  } },
};
