// Balls, and the things games are played with.
import { C, E, G, P, R, S, box, glint, heart, oval, star, times, turn } from './kit.mjs';

const BUBBLE_BASE = (s) => [
  C(100, 100, 96, s.rad(['#dff4ff@0.18', '#bfe4fb@0.34', '#8cc4ee@0.7'], 0.5, 0.5, 0.5)),
  S(oval(100, 100, 94), '#6fa9d8', 3, 'opacity="0.55"'), S(oval(100, 100, 88), '#ffffff', 3, 'opacity="0.7"'),
];

/** Rope: strands that lie the same way on every piece, so two pieces meet without a seam. */
const HEMP = ['#f8dca0', '#d9a75c', '#a06c2c'];
function rope(s, from, to, y) {
  const outline = `M${from} ${y - 20}H${to}V${y + 20}H${from}z`;
  return [
    R(from, y - 20, to - from, 40, 0, s.lin(HEMP, 0, y - 20, 0, y + 20, true)),
    s.inside(outline,
      times(Math.ceil((to - from) / 25) + 3, (i) => {
        const x = from - 25 + i * 25 - (from % 25);
        return S(`M${x} ${y + 24}C${x + 14} ${y + 12} ${x + 14} ${y - 12} ${x + 30} ${y - 24}`, '#8a5a22', 5, 'opacity="0.75"')
          + S(`M${x + 9} ${y + 22}C${x + 22} ${y + 10} ${x + 22} ${y - 10} ${x + 37} ${y - 22}`, '#ffecc0', 6, 'opacity="0.55"');
      }),
      R(from, y + 8, to - from, 12, 0, '#7a4a18', 'opacity="0.25"'), R(from, y + 15, to - from, 5, 0, '#5a3008', 'opacity="0.35"'), R(from, y - 16, to - from, 7, 0, '#fff3d0', 'opacity="0.5"'), R(from, y - 20, to - from, 3, 0, '#7a4a18', 'opacity="0.25"')),
  ].join('');
}

export default {
  'bubble-wrap': { size: [200, 200], shape: 'round', draw(s) {
    return [
      BUBBLE_BASE(s),
      C(100, 100, 74, s.rad(['#ffffff@0.95', '#d3efff@0.55', '#8cc8f2@0.75', '#4f94cc@0.85'], 0.4, 0.34, 0.68)),
      S(oval(100, 100, 74), '#4f94cc', 3, 'opacity="0.6"'),
      s.shine(72, 66, 30, 20, 1, -42), C(66, 62, 8, '#ffffff'), C(84, 50, 3.5, '#ffffff'),
      S('M146 124A52 52 0 0 1 108 152', '#ffffff', 7, 'opacity="0.85"'), S('M162 100A62 62 0 0 1 154 132', '#ffffff', 3, 'opacity="0.6"'),
    ].join('');
  } },
  'bubble-wrap-popped': { size: [200, 200], shape: 'round', draw(s) {
    const flat = 'M102 32C122 30 130 40 144 46S170 62 168 80S178 108 168 122S152 158 134 160S108 172 90 166S60 164 50 148S30 122 34 104S30 70 46 60S80 34 102 32z';
    return [
      BUBBLE_BASE(s),
      P(flat, s.rad(['#f2fbff@0.8', '#c3e3fa@0.55', '#86bce8@0.7'], 0.45, 0.4, 0.65)),
      S(flat, '#5f9ed0', 2.5, 'opacity="0.7"'),
      // creases run out from where the air left
      S('M100 36Q96 56 104 70M148 50Q132 62 130 76M167 118Q148 112 138 118M128 160Q124 144 112 134M60 160Q70 144 82 140M36 106Q52 112 64 104M48 60Q62 70 66 82', '#5f9ed0', 3, 'opacity="0.8"'),
      S('M104 38Q101 55 108 68M152 54Q137 64 135 77M165 123Q148 118 140 123M56 156Q65 142 78 137M37 100Q52 105 61 99M53 58Q66 68 70 78', '#ffffff', 3.5),
      // it looks relieved
      S('M74 98q9 -9 18 0M110 98q9 -9 18 0', '#2f5a80', 4.5), E(101, 116, 7, 8.5, '#2f5a80'), E(70, 112, 8, 5, '#ff9ab0', 'opacity="0.7"'), E(133, 112, 8, 5, '#ff9ab0', 'opacity="0.7"'),
      S('M22 46L36 56M178 46L164 56M178 158L164 146M24 156L38 146M100 14v12', '#7fbdec', 5),
    ].join('');
  } },

  marble: { size: [200, 200], shape: 'round', draw(s) {
    return [
      C(100, 100, 95, s.rad(['#f2ffff', '#a5e6f0', '#3f9fc4', '#1d5f8e'], 0.4, 0.34, 0.72)),
      s.inside(oval(100, 100, 92),
        P('M16 122C50 62 96 176 126 106S170 44 196 66C172 74 168 118 136 140S76 112 48 150Q24 154 16 122z', s.lin(['#ffe14a', '#ff8a2b', '#f2437a'], 0, 0, 1, 0.4)),
        S('M28 126C58 90 96 164 128 112S166 62 184 66', '#fff3b0', 6, 'opacity="0.85"'),
        P('M30 62C62 40 96 86 134 56S168 34 180 40C150 16 62 12 30 62z', '#ffffff', 'opacity="0.7"'),
        P('M46 158C86 126 112 176 158 142C132 190 70 190 46 158z', '#6f56d8', 'opacity="0.85"'),
        C(150, 154, 4, '#ffffff', 'opacity="0.9"'), C(70, 94, 2.6, '#ffffff'), C(122, 78, 3.4, '#ffffff', 'opacity="0.8"')),
      C(100, 100, 95, s.rad(['#ffffff@0', '#ffffff@0', '#0d3f6a@0.55'], 0.45, 0.42, 0.58)),
      s.shine(68, 52, 40, 24, 1, -36), C(60, 48, 10, '#ffffff'),
      S('M164 130A74 74 0 0 1 116 172', '#d9fbff', 8, 'opacity="0.8"'),
    ].join('');
  } },

  'rubber-ball': { size: [200, 200], shape: 'round', draw(s) {
    const ball = oval(100, 100, 95);
    return [
      C(100, 100, 95, s.rad(['#ff9a86', '#f23b3f', '#9c0f30'], 0.36, 0.3, 0.76)),
      s.inside(ball,
        P('M-4 84C50 130 150 130 204 84V120C150 168 50 168 -4 120z', s.lin(['#fff3a8', '#ffc422', '#d98a0a'], 0, 0, 1, 1)),
        P(star(104, 72, 32, 15, 5, 8), '#fff6ea', 'stroke="#fff6ea" stroke-width="7" stroke-linejoin="round"')),
      C(100, 100, 95, s.rad(['#ffffff@0', '#ffffff@0', '#5a0022@0.5'], 0.42, 0.38, 0.64)),
      // the star is having a good bounce
      S('M91 70q4 -6 8 0M109 72q4 -6 8 0', '#c4232f', 4), S('M95 80q8 10 18 1', '#c4232f', 4),
      s.shine(62, 52, 36, 24, 0.95, -38), C(52, 50, 7, '#ffffff'),
      S('M170 140A80 80 0 0 1 124 180', '#ff9a8c', 7, 'opacity="0.7"'),
    ].join('');
  } },

  'glass-ball': { size: [200, 200], shape: 'round', draw(s) {
    return [
      C(100, 100, 95, s.rad(['#ffffff@0.25', '#d4f0ff@0.3', '#8fc8f0@0.62', '#4586c4@0.92'], 0.5, 0.48, 0.52)),
      // a small fish lives in it
      s.part('fish', 'swim', 100, 116,
        P('M126 116L152 98Q158 116 152 136z', '#ff8a2b', 'stroke="#ff8a2b" stroke-width="6" stroke-linejoin="round"'),
        P('M98 92q12 -18 30 -6q-10 6 -10 14z', '#ff8a2b'),
        s.ball(96, 116, 36, ['#ffd27a', '#ff9a2e', '#e2621a'], 27),
        s.eye(78, 110, 11), S('M66 124q6 6 13 2', '#a53c10', 3), S('M100 108q10 8 0 20M112 112q7 6 0 14', '#ffc06a', 2.6)),
      C(58, 84, 6, 'none', 'stroke="#ffffff" stroke-width="2.6"'), C(52, 64, 3.6, 'none', 'stroke="#ffffff" stroke-width="2"'),
      E(100, 176, 46, 12, s.rad(['#ffffff@0.85', '#ffffff@0'], 0.5, 0.5, 0.5)),
      S(oval(100, 100, 94), '#3f7fc0', 3, 'opacity="0.8"'), S(oval(100, 100, 90), '#ffffff', 2.5, 'opacity="0.6"'),
      s.shine(66, 48, 42, 22, 1, -36), E(56, 46, 13, 8, '#ffffff', turn(-38, 56, 46)),
      S('M168 132A76 76 0 0 1 134 172', '#ffffff', 8, 'opacity="0.85"'),
    ].join('');
  } },

  paddle: { size: [240, 62], draw(s) {
    const cap = (d) => s.solid(d, ['#ff8d80', '#ee3b46', '#a50f2e'], { rim: 10 });
    return [
      s.solid(box(4, 6, 232, 50, 25), ['#ffdc9a', '#dc9a4c', '#96561f'], { rim: 13 }),
      S('M62 17q20 -4 30 -1M150 46q22 2 36 -4', '#a8662a', 2, 'opacity="0.55"'),
      // red rubber ends to hit with, each with its two white stripes
      cap('M29 6H54V56H29A25 25 0 0 1 29 6z'), cap('M186 6H211A25 25 0 0 1 211 56H186z'),
      S('M36 9V53M45 9V53M195 9V53M204 9V53', '#fff6ea', 4, 'style="stroke-linecap:butt"'),
      // somebody who is ready for the ball
      s.eye(105, 27, 11.5, { look: [1.5, 0] }), s.eye(135, 27, 11.5, { look: [-1.5, 0] }),
      S('M94 12l18 5M146 12l-18 5', '#5a2e12', 4),
      P('M108 42q12 14 24 0z', '#6a1d2c'), P('M113 48q7 -4 14 0q-7 5 -14 0z', '#ff8d9c'),
      E(87, 40, 7, 4.5, '#ff6a6a', 'opacity="0.5"'), E(153, 40, 7, 4.5, '#ff6a6a', 'opacity="0.5"'),
      // it has been through a lot: one plaster
      G('transform="translate(172 24) rotate(-32)"',
        R(-14, -6, 28, 12, 6, s.lin(['#ffe0bd', '#f0b488'], 0, 0, 0, 1)), R(-5, -6, 10, 12, 2, '#fbcfa6'),
        times(4, (i) => C(-2 + (i % 2) * 4, -2 + Math.floor(i / 2) * 4, 0.9, '#c98a62'))),
      s.shine(70, 13, 30, 5, 0.75),
    ].join('');
  } },

  'football-goal': { size: [260, 170], middle: [130, 90], draw(s) {
    const mouth = 'M18 18H242V160H18z';
    const post = (x, y, w, h) => R(x, y, w, h, 6, s.lin(['#ffffff', '#e3e7f6', '#7d84ac'], 0, 0, w > h ? 0 : 1, w > h ? 1 : 0));
    return [
      // the net: the back sags, the sides run into it
      s.inside(mouth, G('stroke="#8d96bd" stroke-width="2" opacity="0.8" fill="none"',
        times(17, (i) => P(`M${18 + i * 14} 16Q${22 + i * 13.6} 80 ${24 + i * 13.3} 162`, 'none')),
        times(10, (i) => P(`M16 ${30 + i * 14}Q130 ${40 + i * 14} 244 ${30 + i * 14}`, 'none')))),
      S('M18 18L48 46H212L242 18M48 46V150L18 160M212 46V150L242 160M48 150H212', '#c3c9e2', 3.5),
      post(8, 8, 244, 16), post(8, 8, 16, 156), post(236, 8, 16, 156),
      s.shine(70, 13, 46, 3.5, 1),
      // a spider had the corner first
      S('M226 24l-22 6M226 24l-6 22M226 24l-18 18M214 27q0 8 7 9M208 29q2 14 14 14', '#9aa2c6', 1.2),
      S('M196 24V66', '#8890b0', 1.4),
      s.part('spider', 'dangle', 196, 76,
        S('M188 70l-9 -6M187 76h-10M189 82l-8 7M204 70l9 -6M205 76h10M203 82l8 7', '#33214a', 2.8),
        s.ball(196, 76, 11, ['#6a4f8f', '#43295f', '#221234']), s.eye(192, 74, 3.8), s.eye(200, 74, 3.8), S('M193 81q3 3 6 0', '#fff', 1.6)),
    ].join('');
  } },

  'golf-flag': { size: [160, 230], middle: [74, 190], pivot: [70, 196], draw(s) {
    return [
      // the hole in a little green
      E(80, 200, 74, 25, s.lin(['#a5e268', '#63b33f', '#3d8a2e'], 0, 0, 0, 1)),
      E(72, 198, 36, 13, '#2a5a20'), E(72, 201, 33, 11, '#132c10'),
      S('M16 196l-3 -9M22 198l3 -8M140 204l2 -9M146 202l6 -7M112 218l-1 -8', '#63b33f', 3),
      // the pole
      R(67, 16, 8, 184, 4, s.lin(['#ffffff', '#c9cee2', '#8a90ac'], 0, 0, 1, 0)), C(71, 15, 8, s.rad(['#fff6b0', '#ffc422', '#b9750a'])),
      s.part('flag', 'wave', 75, 50,
        s.solid('M75 24C96 16 112 40 148 30Q154 30 150 36L134 52L150 72Q154 78 146 78C112 86 100 62 75 76z', ['#ff8a7a', '#ef3b48', '#a81235'], { rim: 8 }),
        P(star(100, 50, 11, 5), '#fff6ea')),
      // a worm lives next door, and had hoped for a quiet day
      S('M98 204q2 -26 14 -26t10 14', '#ff9fb0', 13), S('M99 196q6 -2 12 1M100 186q6 -3 11 0', '#e6728a', 2),
      s.eye(116, 181, 5), s.eye(126, 185, 5), S('M113 193q5 2 9 -1', '#8a2c48', 2),
    ].join('');
  } },

  domino: { size: [120, 200], draw(s) {
    const pip = (x, y) => C(x, y + 1.6, 10, '#ffffff') + C(x, y, 9.4, s.rad(['#5a4a78', '#2a1c40'], 0.6, 0.65, 0.7));
    return [
      // the side gives it thickness
      s.solid(box(20, 10, 92, 184, 17), ['#d9cbb8', '#b5a18c', '#7f6a5c'], { rim: 6 }),
      s.solid(box(8, 4, 92, 182, 17), ['#ffffff', '#fbf4e6', '#d8c8ac'], { rim: 11 }),
      S('M20 95H88', '#b8a486', 5), S('M20 98H88', '#ffffff', 2), C(54, 95, 6, s.rad(['#fff0a0', '#e0a11c'])),
      pip(32, 30), pip(76, 30), pip(54, 50), pip(32, 70), pip(76, 70),
      pip(32, 120),
      // one of the dots is a heart, and nobody has noticed
      P(heart(76, 165, 25), '#ffffff', 'transform="translate(0 1.6)"'), P(heart(76, 164, 24), '#f0466a'), C(70, 159, 3, '#ffb3c0'),
      s.shine(30, 18, 20, 8, 0.9, -30),
    ].join('');
  } },

  rope: { size: [200, 62], draw(s) {
    const coil = box(70, 3, 60, 56, 22);
    return [
      // the two ends stay plain, so that a row of pieces is still one rope
      rope(s, 0, 200, 31),
      // and in the middle of each, a knot that looks back
      s.solid(coil, HEMP, { rim: 11 }),
      s.inside(coil,
        S('M66 14Q100 4 134 14M66 49Q100 61 134 49', '#8a5a22', 4.5, 'opacity="0.7"'),
        S('M66 9Q100 -1 134 9M66 54Q100 66 134 54', '#ffecc0', 3.5, 'opacity="0.6"')),
      s.eye(87, 28, 10.5), s.eye(113, 28, 10.5),
      S('M90 43q10 9 20 0', '#5a3008', 3.5),
      E(77, 41, 6, 4, '#ff7a6a', 'opacity="0.6"'), E(123, 41, 6, 4, '#ff7a6a', 'opacity="0.6"'),
    ].join('');
  } },

  'rope-knot': { size: [200, 180], shape: 'round', middle: [100, 90], draw(s) {
    // a real overhand knot: one rope drawn along a three-leafed curve, the parts that are nearer drawn last
    const at = (t) => [100 + 25 * (Math.sin(t) + 2 * Math.sin(2 * t)), 98 + 25 * (Math.cos(t) - 2 * Math.cos(2 * t)), -Math.sin(3 * t)];
    const from = Math.PI + 0.42, to = 3 * Math.PI - 0.42;
    const curve = Array.from({ length: 97 }, (_, i) => at(from + ((to - from) * i) / 96));
    // the two ends run off to meet the straight pieces at the same height and thickness: one passes behind, one in front
    const lead = ([x, y], edge, z) => Array.from({ length: 24 }, (_, i) => {
      const t = (i + 1) / 24, u = 1 - t, pull = edge ? 46 : -46;
      const bend = (p, q, r, w) => u * u * u * p + 3 * u * u * t * q + 3 * u * t * t * r + t * t * t * w;
      return [bend(x, x + pull, edge ? 160 : 40, edge ? 201 : -1), bend(y, y - 10, 90, 90), z];
    });
    const points = [...lead(curve[0], 0, -2).reverse(), ...curve, ...lead(curve[96], 1, 2)];
    const line = (a, b) => `M${points.slice(Math.max(0, a), b).map(([x, y]) => `${x.toFixed(1)} ${y.toFixed(1)}`).join('L')}`;
    const piece = (d, core) => S(d, '#6e4212', 37, 'style="stroke-linecap:butt"') + S(core, s.lin(HEMP, 0, 20, 0, 170, true), 31, 'style="stroke-linecap:butt"')
      + S(core, '#8a5a22', 31, 'stroke-dasharray="4 13" style="stroke-linecap:butt" opacity="0.4"') + S(core, '#ffecc0', 8, 'opacity="0.6" transform="translate(-2 -5)"');
    const parts = Array.from({ length: Math.ceil((points.length - 1) / 8) }, (_, n) => ({ i: n * 8, z: points[Math.min(n * 8 + 4, points.length - 1)][2] })).sort((a, b) => a.z - b.z);
    return [
      parts.map(({ i }) => piece(line(i, i + 10), line(i - 3, i + 12))).join(''),
      // the ribbon that says where the middle is
      P('M91 132L76 174L89 167L97 178L104 138z', '#d92d45'), P('M108 132L124 174L111 168L103 179L96 138z', '#ff4f63'),
      R(87, 122, 26, 21, 9, s.lin(['#ff8c98', '#d92d45'], 0, 0, 1, 1)), C(94, 128, 3, '#ffd0d6'),
    ].join('');
  } },
};
