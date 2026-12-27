// Small wonders and small messes.
import { C, E, G, P, R, S, box, glint, heart, oval, poly, star, times, turn } from './kit.mjs';

export default {
  // A screen with nothing on: the old test bars, and it has dozed off in front of them.
  'no-signal': { size: [320, 180], middle: [160, 90], draw(s) {
    const night = '#241d33', paper = '#f6efdf', each = 320 / 7;
    const row = (paints, y, tall) => paints.map((paint, i) => R(each * i - 0.5, y, each + 1, tall, 0, paint)).join('');
    return s.inside(box(0, 0, 320, 180, 5),
      row([paper, '#efcb4c', '#5fc2d4', '#66b26c', '#c06ab2', '#d95f52', '#4b68bf'], 0, 128),
      row(['#4b68bf', night, '#c06ab2', night, '#5fc2d4', night, paper], 124, 18),
      R(0, 140, 320, 40, 0, '#3a3150'), R(0, 140, 54, 40, 0, '#2f4a86'), R(54, 140, 60, 40, 0, paper), R(114, 140, 54, 40, 0, '#5b3a86'), R(236, 140, 84, 40, 0, night),
      R(92, 40, 136, 78, 24, night),
      S('M116 78q12 12 24 0M180 78q12 12 24 0', paper, 5.5), E(160, 98, 6, 7, paper),
      E(112, 96, 10, 6, '#ff7f9c', 'opacity="0.6"'), E(208, 96, 10, 6, '#ff7f9c', 'opacity="0.6"'),
      S('M234 50h14l-14 16h14', night, 6), S('M256 24h18l-18 20h18', night, 7),
      s.shine(60, 26, 90, 40, 0.28, -18), s.shade(300, 176, 120, 50, 0.3));
  } },

  'wind-up-robot': { size: [200, 240], middle: [96, 136], draw(s) {
    const tin = ['#d9f4f0', '#6fc9c0', '#2a7a80'];
    const dark = ['#8a93b4', '#525a80', '#2c3050'];
    return [
      // the key in its back
      s.part('key', 'spin-flat', 158, 140, S('M142 140H170', '#b9730c', 10), S(oval(180, 124, 12, 14), '#b9730c', 9), S(oval(180, 156, 12, 14), '#b9730c', 9), S(oval(180, 124, 12, 14), '#ffd23f', 4), S(oval(180, 156, 12, 14), '#ffd23f', 4)),
      // legs and feet
      s.part('left-leg', 'step', 70, 190, R(60, 184, 20, 30, 5, '#525a80'), s.solid(box(46, 208, 44, 24, 10), dark, { rim: 7 })),
      s.part('right-leg', 'step', 122, 190, R(112, 184, 20, 30, 5, '#525a80'), s.solid(box(102, 208, 44, 24, 10), dark, { rim: 7 })),
      // body
      s.solid(box(44, 108, 104, 84, 18), tin, { rim: 15 }),
      s.part('left-arm', 'swing', 38, 124, S('M46 124Q18 132 22 162', '#525a80', 13), S('M12 172q0 -14 11 -14t11 14', '#8a93b4', 8)),
      s.part('right-arm', 'swing', 154, 124, S('M146 124Q172 124 170 108', '#525a80', 13), S('M160 98q10 16 22 0', '#8a93b4', 8)),
      R(64, 124, 64, 48, 10, '#f4fbff'), R(68, 128, 56, 40, 7, '#2a3558'),
      s.part('heart', 'beat', 96, 148, P(heart(96, 148, 34), s.rad(['#ffb0c0', '#ff4f74', '#c2184a']))), S('M70 148h11l4 -7 5 12 4 -5h4', '#9dff8a', 2),
      C(56, 118, 3.6, '#eef8ff'), C(136, 118, 3.6, '#eef8ff'), C(56, 182, 3.6, '#eef8ff'), C(136, 182, 3.6, '#eef8ff'),
      // neck and head
      R(82, 94, 28, 18, 4, s.lin(dark, 0, 0, 1, 0)),
      S('M96 30V14', '#525a80', 6), s.part('antenna', 'blink', 96, 12, C(96, 12, 10, s.rad(['#fff6b0', '#ffc422', '#e2621a']))),
      s.solid(box(30, 52, 18, 30, 7), dark, { rim: 5 }), s.solid(box(144, 52, 18, 30, 7), dark, { rim: 5 }),
      s.solid(box(42, 28, 108, 72, 24), tin, { rim: 15 }),
      s.part('eyes', 'blink', 96, 60, C(74, 60, 17, '#525a80'), C(118, 60, 17, '#525a80'), s.eye(74, 60, 13), s.eye(118, 60, 13)),
      R(76, 82, 40, 10, 5, '#2a3558'), S('M86 83v8M96 83v8M106 83v8', '#d9f4f0', 2.4),
      s.shine(66, 40, 22, 8, 0.85, -14), s.shine(60, 120, 16, 6, 0.6, -20),
    ].join('');
  } },

  'rubber-duck': { size: [220, 200], middle: [110, 124], draw(s) {
    const yellow = ['#fff38a', '#ffd21f', '#e69008'];
    return [
      // tail and body
      s.solid('M22 110Q10 76 26 80Q46 90 62 108Q84 100 120 108Q196 100 196 140Q194 188 112 190Q40 192 26 148Q20 132 22 110z', yellow, { rim: 26 }),
      // head
      s.ball(138, 76, 52, yellow, 50),
      // beak
      s.solid('M176 80Q200 78 214 88Q218 94 206 98Q196 108 178 106Q166 98 176 80z', ['#ffbd5c', '#ff8416', '#cc5604'], { rim: 6 }),
      S('M178 94q16 4 32 -3', '#b84a04', 2.6),
      s.part('eye', 'blink', 154, 66, s.eye(154, 66, 11)),
      E(146, 90, 10, 6, '#ff7a3a', 'opacity="0.55"'),
      // wing
      s.part('wing', 'flap', 70, 134, s.solid('M62 130Q82 112 124 128Q132 134 120 140Q132 146 112 152Q118 162 96 162Q64 162 62 130z', yellow, { rim: 12 })),
      // a sailor's cap, worn with confidence
      G('transform="rotate(-12 122 34)"', s.solid('M96 34Q98 8 124 8T152 34z', ['#ffffff', '#f1f3fc', '#bcc4e2'], { rim: 6 }),
        R(92, 30, 64, 14, 7, s.lin(['#5f8fe8', '#24408e'], 0, 0, 0, 1)), P(star(124, 37, 6, 2.8), '#ffd23f'), C(124, 8, 6, '#ee3b46')),
      s.shine(122, 58, 16, 10, 0.8, -30), s.shine(60, 120, 18, 7, 0.65, 20),
    ].join('');
  } },

  kettle: { size: [230, 210], middle: [110, 132], draw(s) {
    const enamel = ['#a9e6ff', '#2f9ad8', '#14568c'];
    const steel = ['#ffffff', '#c3cae0', '#737d9e'];
    return [
      S('M52 96C40 14 180 14 168 96', '#74448a', 17), S('M55 86C48 26 170 24 166 86', '#d3a8e6', 4.5), R(86, 22, 48, 20, 10, s.lin(['#e8a862', '#8a4c24'], 0, 0, 0, 1)),
      // the spout
      s.solid('M168 118Q184 110 192 84Q196 74 210 76Q220 80 214 92Q206 134 178 160z', enamel, { rim: 10 }),
      E(207, 80, 12, 6, '#14568c', turn(14, 207, 80)),
      s.part('steam', 'drift', 208, 70, C(206, 58, 9, '#dfe4f6', 'opacity="0.95"'), C(216, 42, 12, '#eef1fc', 'opacity="0.9"'), C(202, 26, 8, '#dfe4f6', 'opacity="0.8"'), C(214, 14, 6, '#dfe4f6', 'opacity="0.65"')),
      s.solid('M30 184C18 120 46 74 110 74S202 120 190 184Q188 198 172 198H48Q32 198 30 184z', enamel, { rim: 28 }),
      R(38, 190, 144, 12, 6, s.lin(steel, 0, 0, 0, 1)),
      s.solid('M66 80Q70 58 110 58T154 80Q154 88 110 88T66 80z', steel, { rim: 6 }),
      C(110, 52, 11, s.rad(['#e8a862', '#b96f34', '#5a2c10'])),
      // humming to itself while it waits
      S('M70 136q10 -12 20 0M130 136q10 -12 20 0', '#0c2c4a', 5.5),
      E(64, 154, 13, 8, '#ff7f9c', 'opacity="0.7"'), E(156, 154, 13, 8, '#ff7f9c', 'opacity="0.7"'),
      E(110, 156, 8, 9, '#0c2c4a'), E(110, 160, 5, 3.4, '#ff7f8c'),
      s.shine(66, 108, 20, 14, 0.85, -40), C(52, 130, 4, '#ffffff', 'opacity="0.85"'),
    ].join('');
  } },

  hourglass: { size: [150, 220], middle: [75, 110], draw(s) {
    const glass = 'M30 30H120C120 72 86 88 86 110C86 132 120 148 120 190H30C30 148 64 132 64 110C64 88 30 72 30 30z';
    const sand = ['#ffe9a0', '#f4b93c', '#c4801a'];
    const cap = (y) => s.solid(box(10, y, 130, 24, 11), ['#f0b878', '#b9703a', '#74401a'], { rim: 8 });
    return [
      s.solid(box(18, 24, 10, 172, 5), ['#f0b878', '#b9703a', '#74401a'], { rim: 3 }), s.solid(box(122, 24, 10, 172, 5), ['#f0b878', '#b9703a', '#74401a'], { rim: 3 }),
      P(glass, s.lin(['#eafaff@0.6', '#bfe6fb@0.25', '#8cc4ee@0.55'], 0, 0, 1, 0)),
      s.inside(glass,
        s.part('sand-top', 'drain', 75, 108, P('M20 66Q48 58 75 72Q102 58 130 66V112H20z', s.lin(sand, 0, 0, 1, 1))),
        S('M75 100V176', '#f4b93c', 4, 'stroke-dasharray="14 3 6 3"'),
        s.part('sand-bottom', 'fill', 75, 190, P('M20 192Q42 178 75 158Q108 178 130 192z', s.lin(sand, 0, 0, 1, 1))),
        // somebody is making a holiday of it
        S('M98 178Q96 164 101 154', '#8a5a2a', 3.6), S('M101 154q-10 -6 -16 4M101 154q-3 -12 -14 -8M101 154q7 -10 16 -3M101 154q10 0 11 10', '#3f9a4a', 4),
        C(52, 176, 5.5, '#ff7a4a'), C(50.4, 174.6, 1, '#2a1006'), C(54, 174.6, 1, '#2a1006'), P('M41 178q11 -18 24 0z', '#ff5c74', turn(-14, 53, 172))),
      S(glass, '#5f9ed0', 3, 'opacity="0.8"'),
      S('M40 40C42 66 58 82 66 94', '#ffffff', 6, 'opacity="0.85"'), S('M40 176C44 156 54 144 62 134', '#ffffff', 5, 'opacity="0.75"'),
      cap(8), cap(188),
      C(75, 20, 4, '#ffd23f'), C(75, 200, 4, '#ffd23f'),
    ].join('');
  } },

  'calendar-page': { size: [200, 210], middle: [100, 114], draw(s) {
    const page = 'M18 32Q18 22 28 22H172Q182 22 182 32V158L142 200H28Q18 200 18 190z';
    const ring = (x) => C(x, 44, 7, '#7a0c24') + S(`M${x} 44V16a9 9 0 0 1 18 0v6`, '#737d9e', 8) + S(`M${x} 44V16a9 9 0 0 1 18 0`, '#f4f6ff', 3);
    return [
      R(26, 30, 162, 176, 12, '#b9c0da'),
      s.solid(page, ['#ffffff', '#fbfaff', '#d5d6ea'], { rim: 10 }),
      s.inside(page, R(18, 22, 164, 46, 0, s.lin(['#ff7a6c', '#e32b40', '#b0102e'], 0, 0, 0.3, 1))),
      S('M20 68H180', '#8c0a26', 3, 'opacity="0.35"'),
      ring(52), ring(130),
      // the corner curls up
      P('M182 158Q168 166 158 164Q150 162 144 162Q146 180 142 200z', s.lin(['#ffffff', '#c3c6de'], 1, 1, 0, 0)),
      // somebody has already circled nothing in particular, and drawn a face
      S('M38 172c0 -13 24 -15 26 -3s-12 17 -22 9', '#ff5c74', 3.4), C(46, 171, 2, '#ff5c74'), C(55, 170, 2, '#ff5c74'), S('M46 176q5 4 10 0', '#ff5c74', 2.4),
      s.shine(54, 34, 32, 8, 0.7),
    ].join('');
  } },

  torch: { size: [260, 110], middle: [112, 55], draw(s) {
    const body = ['#ff8a7c', '#e2293c', '#8c0a26'];
    const metal = ['#ffffff', '#c3cae0', '#666f92'];
    return [
      P('M196 24L258 2V108L196 86z', s.lin(['#fff2a8@0.85', '#fff2a8@0.3', '#fff2a8@0'], 0, 0, 1, 0)),
      s.solid(box(8, 36, 24, 40, 9), metal, { rim: 8, angle: [0, 0, 0, 1] }),
      s.solid(box(26, 30, 124, 52, 12), body, { rim: 15, angle: [0, 0, 0, 1] }),
      times(5, (i) => R(48 + i * 11, 32, 5, 48, 2.5, '#8c0a26', 'opacity="0.6"') + R(53 + i * 11, 32, 2.5, 48, 1.2, '#ff9a8c', 'opacity="0.6"')),
      s.solid('M148 30L172 16H194V94H172L148 82z', metal, { rim: 12, angle: [0, 0, 0, 1] }),
      E(194, 55, 9, 39, s.rad(['#ffffff', '#fff3a0', '#ffc43d'])),
      // the switch
      s.part('switch', 'click', 122, 27, R(108, 21, 28, 14, 7, s.lin(['#fff3a0', '#f2a81d'], 0, 0, 0, 1))),
      S('M8 56Q-2 80 16 88T34 82', '#3a2440', 3.5),
      // bright-eyed
      C(167, 46, 5, '#1d1024'), C(167, 64, 5, '#1d1024'), C(165.5, 44.5, 1.8, '#fff'), C(165.5, 62.5, 1.8, '#fff'), S('M177 50q6 5 0 10', '#1d1024', 3),
      s.shine(70, 40, 40, 6, 0.85),
    ].join('');
  } },

  'speech-dots': { size: [220, 160], middle: [110, 74], draw(s) {
    const bubble = 'M62 12H158C192 12 212 38 212 72S192 130 158 130H84Q64 150 22 152Q40 138 40 120C20 110 8 94 8 72C8 38 28 12 62 12z';
    const dot = (x, y, c) => s.ball(x, y, 18, c);
    return [
      s.solid(bubble, ['#ffffff', '#e2e7fb', '#96a2d6'], { rim: 24 }),
      s.part('dot-1', 'hop', 64, 78, dot(64, 78, ['#b7bde0', '#8289b8', '#565d90'])),
      s.part('dot-2', 'hop', 110, 62, dot(110, 62, ['#b7bde0', '#7178ac', '#454c80']),
        // the middle one has noticed you
        s.eye(103, 60, 5.5), s.eye(117, 60, 5.5), S('M105 70q5 4 10 0', '#fff', 2.4)),
      s.part('dot-3', 'hop', 156, 78, dot(156, 78, ['#b7bde0', '#8289b8', '#565d90'])),
      s.shine(60, 32, 34, 9, 0.9, -10),
    ].join('');
  } },

  // Ours, because the computer's own family is a flat white sign among glossy faces.
  family: { size: [200, 200], shape: 'round', draw(s) {
    const SKIN = ['#ffe58a', '#ffc83d', '#f09a22'];
    const smile = (x, y, wide) => S(`M${x - wide} ${y}q${wide} ${wide * 0.95} ${wide * 2} 0`, '#6a3410', wide * 0.42);
    const head = (x, y, r, hair, long) => [
      // long hair falls behind the face, short hair sits on it
      long ? s.solid(`M${x - r * 1.28} ${y + r * 1.02}C${x - r * 0.98} ${y + r * 0.55} ${x - r * 1.5} ${y - r * 1.42} ${x} ${y - r * 1.34}C${x + r * 1.5} ${y - r * 1.42} ${x + r * 0.98} ${y + r * 0.55} ${x + r * 1.28} ${y + r * 1.02}Q${x} ${y + r * 1.34} ${x - r * 1.28} ${y + r * 1.02}z`, hair, { rim: 6 }) : '',
      s.ball(x, y, r, SKIN),
      P(`M${x - r} ${y - r * 0.1}C${x - r * 1.05} ${y - r * 1.45} ${x + r * 1.05} ${y - r * 1.45} ${x + r} ${y - r * 0.1}C${x + r * 0.55} ${y - r * 0.72} ${x + r * 0.1} ${y - r * 0.36} ${x - r * 0.3} ${y - r * 0.6}C${x - r * 0.5} ${y - r * 0.36} ${x - r * 0.75} ${y - r * 0.34} ${x - r} ${y - r * 0.1}z`, s.lin([hair[0], hair[1]], 0, 0, 0, 1)),
      s.eye(x - r * 0.34, y + r * 0.06, r * 0.19), s.eye(x + r * 0.34, y + r * 0.06, r * 0.19),
      smile(x, y + r * 0.45, r * 0.24),
      E(x - r * 0.62, y + r * 0.36, r * 0.16, r * 0.11, '#ff6a5a', 'opacity="0.5"'), E(x + r * 0.62, y + r * 0.36, r * 0.16, r * 0.11, '#ff6a5a', 'opacity="0.5"'),
    ].join('');
    const body = (x, y, wide, tall, tones) => s.solid(`M${x - wide} ${y + tall}C${x - wide} ${y - tall * 0.34} ${x + wide} ${y - tall * 0.34} ${x + wide} ${y + tall}Q${x} ${y + tall * 1.16} ${x - wide} ${y + tall}z`, tones, { rim: 9 });
    return [
      body(58, 92, 46, 56, ['#9fd8ff', '#3f9df0', '#2560b8']), body(142, 92, 46, 56, ['#ffb0d8', '#f05aa8', '#b02a70']),
      head(58, 58, 35, ['#a8673a', '#6e3a1c', '#40200e']), head(142, 58, 35, ['#ffb05a', '#d9641f', '#8f3608'], true),
      body(68, 151, 33, 39, ['#b8f0a0', '#4fbf52', '#2a7a38']), body(132, 151, 33, 39, ['#ffe08a', '#ff8a3d', '#c4501a']),
      head(68, 128, 28, ['#c98a4a', '#8a5226', '#553016']), head(132, 128, 28, ['#8a5a3a', '#4a2a18', '#26120a'], true),
    ].join('');
  } },

  'soap-bubble': { size: [200, 200], shape: 'round', draw(s) {
    const circle = oval(100, 100, 93);
    return [
      C(100, 100, 93, s.rad([[0, '#ffffff@0.02'], [0.62, '#c9ecff@0.12'], [0.84, '#7cc4ff@0.45'], [1, '#9a63f0@0.85']], 0.5, 0.5, 0.5)),
      s.inside(circle,
        P('M4 120C30 180 120 206 180 154C150 214 40 214 4 120z', s.lin(['#ff8ad4@0.75', '#ffd23f@0.6', '#5ee0b0@0.7'], 0, 0, 1, 0)),
        P('M196 80C180 20 96 -8 40 28C100 10 170 34 196 80z', s.lin(['#6ac8ff@0.75', '#b57cff@0.65', '#ff8ad4@0.6'], 0, 0, 1, 1))),
      // A rim of deep colors: on a white window it is all there is to see of a small one.
      S(circle, s.lin(['#1f8fe0', '#7a3fe0', '#e8368f', '#e8900a'], 0, 0, 1, 1), 9),
      S(oval(100, 100, 87), '#ffffff', 2.5, 'opacity="0.75"'),
      // the window of a room, bent round it
      P('M50 54Q62 38 82 34L86 54Q70 58 60 70z', '#ffffff', 'opacity="0.95"'), P('M90 32q12 -2 22 1l-4 18q-8 -2 -14 0z', '#ffffff', 'opacity="0.95"'), P('M46 62l12 14q-6 10 -8 22l-16 -3q2 -18 12 -33z', '#ffffff', 'opacity="0.8"'),
      C(152, 148, 8, '#ffffff', 'opacity="0.9"'), C(137, 161, 3.6, '#ffffff', 'opacity="0.8"'),
      glint(160, 58, 9),
    ].join('');
  } },

  glitter: { size: [200, 200], shape: 'round', draw(s) {
    const points = [[100, 8], [180, 54], [180, 146], [100, 192], [20, 146], [20, 54]];
    const tones = [['#ffd6ff', '#f26ad0'], ['#c9b0ff', '#7a5cf0'], ['#a9e8ff', '#2f9ae8'], ['#b8ffd8', '#1fbf8a'], ['#fff3a0', '#f2b01d'], ['#ffc4b0', '#f2607a']];
    return [
      P(poly(points, 14), '#b57cff'),
      s.inside(poly(points, 14), times(6, (i) => { const a = points[i], b = points[(i + 1) % 6]; return P(`M100 100L${a[0]} ${a[1]}L${b[0]} ${b[1]}z`, s.lin(tones[i], i % 2, 0, 1 - (i % 2), 1), `stroke="#ffffff" stroke-width="2" stroke-opacity="0.6"`); })),
      P(poly(points.map(([x, y]) => [100 + (x - 100) * 0.48, 100 + (y - 100) * 0.48]), 8), s.lin(['#ffffff', '#ffd6f4', '#b9c4ff'], 0, 0, 1, 1)),
      glint(70, 64, 22), glint(142, 134, 15), glint(154, 58, 9),
    ].join('');
  } },

  puddle: { size: [260, 104], middle: [130, 54], draw(s) {
    const water = 'M24 58C8 36 52 26 80 28C104 8 170 8 190 28C228 22 260 40 244 58C260 78 218 94 178 86C150 102 88 100 66 86C32 94 4 76 24 58z';
    return [
      P(water, s.lin(['#bfeaff', '#62b8ee', '#2f7fc4'], 0, 0, 0.4, 1), 'opacity="0.94"'),
      s.inside(water, s.shade(130, 6, 140, 40, 0.35, 0, '#14406a'), E(96, 44, 58, 12, '#e8faff', 'opacity="0.55"'), S('M40 68q40 14 90 10t96 -16', '#e8faff', 4, 'opacity="0.6"')),
      S(water, '#2a74b8', 2.5, 'opacity="0.65"'),
      S('M58 46q24 -12 52 -10', '#ffffff', 6, 'opacity="0.95"'), C(126, 37, 3.4, '#ffffff'),
      S(oval(176, 62, 30, 11), '#e8faff', 2.6, 'opacity="0.85"'), S(oval(176, 62, 46, 18), '#e8faff', 1.8, 'opacity="0.55"'),
      // an ant has taken a leaf boating
      s.part('boat', 'bob', 176, 58, P('M148 58Q176 44 204 54Q190 72 164 68Q152 66 148 58z', s.lin(['#b4ee6a', '#3d9a3a'], 0, 0, 0, 1)), S('M152 59q24 2 48 -5', '#e8ffb8', 1.8),
        S('M180 56V30', '#6a4020', 2.2), P('M181 30l18 9 -18 8z', '#ffffff'), C(168, 52, 5, '#4a2a20'), C(162, 45, 5.5, '#4a2a20'), C(160.5, 44, 1.4, '#fff'), S('M159 40q-3 -7 -8 -6M163 39q0 -7 5 -9', '#4a2a20', 1.4)),
      C(16, 34, 4.5, '#62b8ee'), C(246, 82, 5.5, '#62b8ee'), C(232, 20, 3.2, '#62b8ee'),
    ].join('');
  } },

  slush: { size: [240, 140], middle: [120, 88], draw(s) {
    const heap = 'M14 122C4 108 20 92 36 94C30 74 56 58 72 68C74 40 114 24 134 46C152 32 184 44 184 68C208 60 228 80 214 96C236 100 240 122 220 130C160 140 70 140 22 132z';
    return [
      s.solid(heap, ['#f4f6fb', '#bfc6d6', '#7f879e'], { rim: 24 }),
      s.inside(heap,
        [[62, 92, 26, 16], [124, 66, 30, 20], [172, 88, 26, 16], [104, 114, 38, 16], [186, 118, 30, 14], [40, 122, 30, 12]].map(([x, y, a, b]) => E(x, y, a, b, s.rad(['#ffffff@0.75', '#d5dbe8@0.35', '#8a93aa@0'], 0.4, 0.3, 0.6))).join(''),
        [[52, 108, 3], [92, 84, 2.4], [148, 100, 3.4], [164, 124, 2], [80, 126, 2.6], [200, 104, 2.2], [112, 58, 2]].map(([x, y, r]) => C(x, y, r, '#6a6258', 'opacity="0.65"')).join(''),
        S('M24 128Q120 140 222 126', '#6a7290', 8, 'opacity="0.35"')),
      // all that is left of a snowman
      G('transform="rotate(-22 150 62)"', P('M132 56L192 62Q198 66 192 69L132 74Q122 66 132 56z', s.lin(['#ffb45c', '#ff7a16', '#c95204'], 0, 0, 0, 1)), S('M146 59v7M162 62v5M176 64v4', '#c95204', 2.2), S('M128 62q-12 -8 -18 -2M128 66q-12 0 -16 8', '#4f9e44', 4)),
      C(86, 82, 8, s.rad(['#565070', '#1d1830'])), C(83.5, 79.5, 2.2, '#fff'), C(116, 80, 7, s.rad(['#565070', '#1d1830'])), C(114, 78, 2, '#fff'),
      S('M84 102q16 9 32 -2', '#3a3650', 3.4, 'stroke-dasharray="1 8"'),
      C(58, 72, 3.4, '#e8ecf6'), C(206, 68, 2.8, '#e8ecf6'),
      s.shine(104, 48, 22, 9, 0.85, -20), glint(172, 92, 8), glint(40, 104, 6),
    ].join('');
  } },

  splat: { size: [200, 200], shape: 'round', draw(s) {
    const blot = 'M96 34C104 6 122 4 122 26C122 44 132 50 146 40C168 24 184 40 166 56C152 70 158 82 176 84C200 86 198 108 176 108C158 108 154 122 168 138C186 160 166 176 150 158C138 144 124 148 122 166C120 196 94 196 94 170C94 150 80 144 66 158C46 178 26 160 44 142C58 128 52 118 34 118C6 118 6 90 34 90C54 90 58 78 46 66C28 46 46 28 66 46C80 58 92 52 96 34z';
    const pink = ['#ff8ad4', '#ee2f96', '#a80c66'];
    return [
      s.solid(blot, pink, { rim: 13 }),
      C(176, 30, 9, s.rad(pink)), C(190, 134, 6.5, s.rad(pink)), C(130, 190, 5, s.rad(pink)), C(16, 146, 8, s.rad(pink)), C(24, 46, 5.5, s.rad(pink)), C(64, 14, 4, s.rad(pink)),
      // one drop landed as a heart
      P(heart(178, 176, 24), s.rad(pink), turn(-18, 178, 176)),
      // it did not expect the wall
      s.eye(80, 92, 13), s.eye(122, 92, 13), E(101, 122, 9, 11, '#6a0540'), E(101, 127, 5.5, 4, '#ff7a9c'),
      s.shine(70, 64, 24, 10, 0.85, -40), C(108, 24, 4.5, '#ffffff'), C(50, 100, 4, '#ffffff', 'opacity="0.85"'), s.shine(140, 140, 6, 16, 0.6, -40),
    ].join('');
  } },
};
