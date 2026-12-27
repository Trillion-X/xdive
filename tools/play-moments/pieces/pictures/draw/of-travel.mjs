// Things that cross the screen.
import { C, E, G, P, R, S, box, glint, heart, oval, star, times, turn } from './kit.mjs';

/** A wheel that can turn: tyre, hub and spokes, so the turning can be seen. */
const wheel = (s, id, x, y, r) => s.part(id, 'spin', x, y,
  C(x, y, r, s.rad(['#5a5070', '#2e2540', '#17101f'], 0.36, 0.3, 0.75)),
  C(x, y, r * 0.56, s.rad(['#ffffff', '#c9d0e4', '#7d88a8'])),
  times(5, (i) => { const a = (i / 5) * Math.PI * 2; return S(`M${x} ${y}L${x + r * 0.42 * Math.cos(a)} ${y + r * 0.42 * Math.sin(a)}`, '#66708f', r * 0.11); }),
  C(x, y, r * 0.17, '#ffd54a'));

const face = (s, x, y, r, skin = ['#ffd9a8', '#f2b27a', '#c97f4c']) => [
  s.ball(x, y, r, skin),
  C(x - r * 0.34, y - r * 0.05, r * 0.13, '#2a1622'), C(x + r * 0.34, y - r * 0.05, r * 0.13, '#2a1622'),
  S(`M${x - r * 0.35} ${y + r * 0.35}q${r * 0.35} ${r * 0.35} ${r * 0.7} 0`, '#8a3a2a', r * 0.13),
].join('');

export default {
  'night-ferry': { size: [220, 168], middle: [110, 108], draw(s) {
    const hull = 'M8 104Q60 118 110 112Q170 106 214 94Q210 140 180 156Q172 160 160 160H52Q40 160 32 154Q12 136 8 104z';
    const lit = (x, y, w, h) => R(x - 2.5, y - 2.5, w + 5, h + 5, 6, '#2c3a6e') + R(x, y, w, h, 4, s.lin(['#fff7c2', '#ffd04a', '#ffa62b'], 0, 0, 0, 1)) + S(`M${x + w / 2} ${y}V${y + h}`, '#c9781a', 1.5);
    return [
      // smoke
      C(150, 20, 11, '#eef0ff'), C(166, 14, 14, '#f7f8ff'), C(184, 18, 9, '#e3e6fb'), C(137, 27, 7, '#e3e6fb'),
      s.solid('M122 34H150L154 72H118z', ['#ff8a70', '#ec4b3c', '#a9232d'], { rim: 7 }), R(120, 30, 32, 10, 4, '#2c2340'),
      // the upper deck with the captain
      s.solid(box(64, 44, 66, 34, 10), ['#ffffff', '#f1f2fb', '#c0c5e0'], { rim: 7 }),
      lit(73, 52, 27, 20),
      face(s, 86.5, 66, 8), P('M77 59q9 -11 19 0z', '#1f3a7c'), R(75, 58, 23, 4, 2, '#1f3a7c'), C(86.5, 55, 2.4, '#ffd54a'),
      R(58, 40, 78, 9, 4.5, s.lin(['#ff8a70', '#c8303a'], 0, 0, 0, 1)),
      lit(107, 53, 14, 17),
      // the lower deck
      s.solid(box(32, 76, 150, 36, 10), ['#ffffff', '#f1f2fb', '#c0c5e0'], { rim: 8 }),
      times(6, (i) => lit(42 + i * 23, 84, 15, 17)),
      // somebody's cat is on board
      P('M66 101q-1 -11 5 -13l-1 -7 5 4h3l5 -4 -1 7q6 2 5 13z', '#5a3452'), C(73, 89, 1.3, '#ffe58a'), C(79, 89, 1.3, '#ffe58a'),
      // the hull
      s.solid(hull, ['#5b74c9', '#3650a0', '#1f2c66'], { rim: 16 }),
      S('M10 112Q60 126 110 120Q170 114 212 101', '#ff6256', 9),
      times(4, (i) => C(62 + i * 33, 139, 7.5, '#1b2458') + C(62 + i * 33, 139, 5.2, s.rad(['#fff7c2', '#ffc23a']))),
      // a life ring
      S(oval(186, 122, 10), '#ffffff', 7), S(oval(186, 122, 10), '#ff5c50', 7, 'stroke-dasharray="7.8 7.9"'),
      S('M32 154Q12 136 9 106', '#8ea3ee', 3, 'opacity="0.7"'),
      glint(198, 62, 7, '#fff2b0'), glint(34, 46, 9, '#fff2b0'),
    ].join('');
  } },

  'party-bus': { size: [230, 160], middle: [115, 96], draw(s) {
    const body = 'M18 46Q20 34 34 34H186Q206 34 214 54L222 84Q224 92 224 106V122Q224 132 212 132H22Q10 132 10 120V60Q11 50 18 46z';
    const glass = (d) => P(d, s.lin(['#d9f6ff', '#8fd3f5', '#5aa7de'], 0, 0, 1, 1));
    const reveller = (x, y, skin, hat, deg) => G(turn(deg, x, y),
      s.ball(x, y, 11, skin), C(x - 4, y - 1, 1.7, '#2a1622'), C(x + 4, y - 1, 1.7, '#2a1622'), E(x, y + 5, 4, 3.4, '#7a2436'),
      P(`M${x - 8} ${y - 8}L${x + 1} ${y - 26}L${x + 9} ${y - 7}z`, hat), C(x + 1, y - 26, 3, '#fff3b0'));
    return [
      // the mirror ball on the roof
      S('M112 34V24', '#777f9e', 4), C(112, 17, 13, s.rad(['#ffffff', '#b9c6e6', '#5d6791'])),
      S('M100 14q12 4 24 0M100 21q12 4 24 0M108 5q-4 12 0 24M117 5q4 12 0 24', '#6d77a3', 1, 'opacity="0.8"'), glint(106, 11, 8),
      glint(84, 14, 7, '#ff7ac0'), glint(142, 20, 9, '#ffd54a'), glint(62, 24, 5, '#7ae6ff'), glint(160, 9, 5, '#9dff8a'),
      s.solid(body, ['#ff8ad4', '#e83fa8', '#a1167c'], { rim: 18 }),
      glass('M26 50Q28 46 34 46H62V84H24z'), glass(box(70, 46, 40, 38, 5)), glass(box(118, 46, 40, 38, 5)), glass('M166 46H186Q200 46 206 62L212 82Q213 86 208 86H166z'),
      s.inside('M24 46H62V84H24zM70 46H110V84H70zM118 46H158V84H118z',
        reveller(43, 76, ['#ffd9a8', '#f2b27a', '#c97f4c'], '#ffd54a', -10),
        reveller(92, 72, ['#c98a62', '#a5673f', '#76432a'], '#5ee0b0', 8),
        reveller(138, 76, ['#ffe3c4', '#f6c39a', '#d28f66'], '#7aa8ff', -4)),
      face(s, 188, 72, 11), P('M177 66q11 -14 22 0z', '#2c2340'), C(202, 80, 7, 'none', 'stroke="#2c2340" stroke-width="3"'),
      S('M30 50L40 50L30 66M76 50h12L76 68M124 50h12l-12 18', '#ffffff', 3, 'opacity="0.55"'),
      S('M12 100H222', '#ffd54a', 9), times(8, (i) => P(star(30 + i * 25, 100, 7, 3.2), '#fff6d0')),
      E(219, 116, 6, 9, s.rad(['#fffbe0', '#ffd04a'])), R(9, 108, 7, 14, 3, '#ff5c5c'),
      wheel(s, 'wheel-back', 56, 132, 24), wheel(s, 'wheel-front', 178, 132, 24),
      S('M28 130a28 28 0 0 1 56 0M150 130a28 28 0 0 1 56 0', '#7d0f60', 6),
      s.shine(70, 40, 60, 6, 0.8),
    ].join('');
  } },

  'food-truck': { size: [230, 180], middle: [115, 114], draw(s) {
    const body = 'M14 58Q14 46 26 46H146Q154 46 154 54V150H24Q14 150 14 140z';
    const cab = 'M150 74H184Q196 74 204 88L218 112Q222 118 222 126V140Q222 150 212 150H150z';
    const opening = box(32, 70, 96, 50, 7);
    return [
      s.solid(body, ['#8ef0dc', '#2fc3b0', '#137f84'], { rim: 16 }),
      s.solid(cab, ['#ffe08a', '#ffb830', '#d97c12'], { rim: 13 }),
      P('M160 84H182Q190 84 196 94L204 110H160z', s.lin(['#e2f8ff', '#87c9ef'], 0, 0, 1, 1)), S('M168 89l-6 12', '#fff', 3, 'opacity="0.8"'),
      R(158, 118, 14, 5, 2.5, '#a85c08'), E(218, 126, 5, 8, s.rad(['#fffbe0', '#ffd04a'])),
      // inside, and the cook
      P(opening, s.lin(['#3d2b56', '#6a4a74'], 0, 0, 0, 1)),
      s.inside(opening,
        times(3, (i) => C(44 + i * 34, 78, 3.5, '#ffe58a')),
        P('M62 120q2 -26 22 -26t22 26z', '#f7f4ee'),
        P('M68 86L66 68L78 76z M100 86L102 68L90 76z', '#f29a3c'),
        s.ball(84, 90, 20, ['#ffc978', '#f29a3c', '#c2661d'], 17),
        s.part('eyes', 'blink', 84, 87, s.eye(76, 87, 5, { white: false }), s.eye(92, 87, 5, { white: false })),
        P('M81 93h6l-3 4z', '#d2556a'), S('M84 97q-4 5 -9 1M84 97q4 5 9 1', '#7a3a18', 1.8),
        S('M70 92l-13 -2M70 96l-12 3M98 92l13 -2M98 96l12 3', '#fbe3c4', 1.2),
        C(75, 68, 7, '#fff'), C(85, 64, 9, '#fff'), C(94, 68, 7, '#fff'), R(73, 68, 23, 9, 3, '#f4f2f8')),
      // counter and awning
      R(28, 118, 104, 10, 5, s.lin(['#fff3d6', '#d9a866'], 0, 0, 0, 1)),
      E(74, 118, 8, 5.5, '#f7a94e'), E(95, 118, 8, 5.5, '#f7a94e'),
      times(6, (i) => P(`M${28 + i * 17.3} 55H${45.3 + i * 17.3}L${47 + i * 17.3} 72Q${38 + i * 17.3} 82 ${27 + i * 17.3} 72z`, i % 2 ? '#ffffff' : '#ff5c5c')),
      R(26, 52, 108, 7, 3.5, '#d73a45'),
      // the sign on the roof is a taco
      S('M70 46V36M112 46V36', '#566', 4),
      P('M54 40Q56 4 91 4T128 40Q110 46 91 46T54 40z', s.lin(['#ffe29a', '#f4b23c', '#d4851a'], 0, 0, 0, 1)),
      S('M62 30q8 -14 16 -8q8 -14 18 -5q12 -6 16 4q8 2 9 11', '#6cc04a', 8),
      C(76, 19, 4.5, '#f0493e'), C(104, 19, 4.5, '#f0493e'),
      P('M58 41Q64 20 91 20T124 41Q108 46 91 46T58 41z', s.lin(['#ffdb80', '#eea72e'], 0, 0, 0, 1)),
      C(76, 34, 1.8, '#b5720f'), C(96, 29, 1.8, '#b5720f'), C(108, 36, 1.8, '#b5720f'),
      R(10, 140, 216, 14, 7, s.lin(['#d8deee', '#8b93b0'], 0, 0, 0, 1)),
      wheel(s, 'wheel-back', 52, 152, 24), wheel(s, 'wheel-front', 180, 152, 24),
    ].join('');
  } },

  'banner-plane': { size: [320, 120], middle: [160, 62], draw(s) {
    const banner = 'M8 36C40 24 64 46 100 38S152 30 168 36L164 88C140 82 120 96 92 90S36 80 6 92L18 64z';
    return [
      // ropes to the banner
      S('M166 38L214 66M164 86L214 70', '#6d5b4a', 2.5),
      s.solid(banner, ['#ffffff', '#fff3d9', '#ecd3a2'], { rim: 8 }),
      S('M20 40C44 34 66 52 100 45S146 38 160 41', '#ff6a5c', 4), S('M18 83C42 74 66 80 94 83S140 75 157 80', '#ff6a5c', 4),
      R(162, 32, 7, 60, 3.5, '#8b5e3c'),
      // the pilot
      s.part('scarf', 'wave', 238, 40,
        P('M240 38Q222 30 208 40Q196 48 184 40Q192 56 210 50Q224 44 238 46z', '#ff5563'), P('M208 42q-8 6 -16 3', '#ffb0b6')),
      face(s, 250, 30, 15), P('M235 27Q236 11 252 12T266 27Q250 19 235 27z', '#8b5530'),
      C(245, 27, 6, '#bfe8ff', 'stroke="#6b4326" stroke-width="2.6"'), C(260, 27, 6, '#bfe8ff', 'stroke="#6b4326" stroke-width="2.6"'), C(245, 27, 1.8, '#2a1622'), C(260, 27, 1.8, '#2a1622'),
      // tail, body, wing
      s.solid('M214 58L206 26Q205 20 212 22Q232 30 240 56z', ['#ffe07a', '#ffb22e', '#cf760f'], { rim: 7 }),
      s.solid('M208 66Q212 46 250 44H286Q308 48 308 68Q306 90 280 92Q238 90 210 74Q207 70 208 66z', ['#ff8d7c', '#ef4346', '#a81a34'], { rim: 14 }),
      S('M216 66q40 10 88 2', '#ffffff', 5),
      s.solid(box(236, 68, 48, 17, 8.5), ['#ffe79a', '#ffbd2e', '#cf760f'], { rim: 7 }),
      s.solid(box(200, 64, 26, 9, 4.5), ['#ffe79a', '#ffbd2e', '#cf760f'], { rim: 4 }),
      S('M262 88v12M278 86l6 14', '#4a3d5c', 4), C(262, 103, 9, '#2e2540'), C(262, 103, 3.5, '#cfd6ea'), C(285, 101, 8, '#2e2540'), C(285, 101, 3, '#cfd6ea'),
      E(302, 62, 6, 4, '#fff', 'opacity="0.8"'),
      s.part('propeller', 'spin-flat', 312, 68,
        E(312, 46, 6, 22, s.lin(['#e8edfa', '#9aa4c4'], 0, 0, 1, 0), 'opacity="0.95"'), E(312, 90, 6, 22, s.lin(['#e8edfa', '#9aa4c4'], 0, 0, 1, 0), 'opacity="0.95"'),
        C(311, 68, 7.5, s.rad(['#ffffff', '#ffd04a', '#c97c0c']))),
      s.shine(256, 52, 30, 6, 0.8),
    ].join('');
  } },

  'news-kite': { size: [170, 230], middle: [85, 84], pivot: [85, 170], draw(s) {
    const kite = 'M82 6Q85 2 90 6L156 72Q160 76 156 80L89 166Q85 171 81 166L14 80Q10 76 14 72z';
    return [
      s.part('tail', 'wave', 85, 166,
        S('M85 166C110 180 64 190 88 204S110 220 134 222', '#8b6f5a', 2.5),
        [[95, 180, '#ff5c74', 24], [82, 200, '#ffcf3f', -18], [116, 218, '#4fc3f7', 14]].map(([x, y, c, a]) =>
          G(turn(a, x, y), P(`M${x} ${y}L${x - 15} ${y - 9}V${y + 9}z M${x} ${y}L${x + 15} ${y - 9}V${y + 9}z`, c, `stroke="${c}" stroke-width="3" stroke-linejoin="round"`), C(x, y, 4, '#fff', 'opacity="0.85"'))).join('')),
      s.solid(kite, ['#fffdf4', '#f4ecd8', '#cfc2a2'], { rim: 14 }),
      s.inside(kite,
        times(5, (i) => S(`M${30 + i * 3} ${44 + i * 7}H${74}`, '#8d857a', 3, 'stroke-dasharray="14 4 8 4 20 5"')),
        times(5, (i) => S(`M${98} ${40 + i * 7}H${140 - i * 2}`, '#8d857a', 3, 'stroke-dasharray="9 4 18 4 6 4"')),
        R(48, 110, 30, 22, 2, '#a9c9e8'), P('M48 132l10 -12 8 7 6 -5 6 10z', '#6f9ac4'),
        times(4, (i) => S(`M${92} ${114 + i * 7}H${132 - i * 6}`, '#8d857a', 3, 'stroke-dasharray="12 4 7 4"')),
        S('M30 26H140', '#3b3440', 7, 'stroke-dasharray="22 5 14 5 30 6"'),
        P('M85 0L170 76L85 170z', '#8a7a55', 'opacity="0.12"')),
      S('M85 8V164M16 76H154', '#b98d5a', 4, 'opacity="0.9"'),
      // it has read the news
      C(66, 76, 17, '#fffdf4'), C(104, 76, 17, '#fffdf4'),
      s.part('eyes', 'blink', 85, 76, s.eye(66, 76, 13), s.eye(104, 76, 13)),
      S('M54 56q11 -9 23 -2M93 52q12 -6 23 3', '#3b2b3a', 4),
      E(85, 101, 9, 11, '#7a2436'), E(85, 106, 6, 4.5, '#ff7f8c'),
      s.shine(52, 46, 30, 18, 0.55, -45),
    ].join('');
  } },
};
