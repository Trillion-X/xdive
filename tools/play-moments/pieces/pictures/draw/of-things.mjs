// Buttons, horns, cups and one small visitor.
import { C, E, G, P, R, S, box, glint, heart, oval, star, times, turn } from './kit.mjs';

/** The button and the same button pressed: one drawing, so they swap without a jump. */
function button(s, down) {
  const lift = down ? 12 : 42;
  const top = 122 - lift;
  const side = `M36 ${top}V118A66 27 0 0 0 168 118V${top}z`;
  const bug = (x, y, scare) => G(`transform="translate(${x} ${y}) rotate(-14)"`,
    S('M-7 6l-3 4M1 8v4M8 6l3 3', '#3b2033', 2.4), C(10, -1, 6, '#3b2033'), s.eye(12, -4, scare ? 4 : 2.8, { ry: 1 }),
    s.ball(0, -2, 10, ['#ff8f7a', '#f2432f', '#b01d1c'], 8.5), S('M0 -10V6', '#7a1216', 1.3), C(-4, -4, 2, '#3b2033'), C(4, 0, 1.8, '#3b2033'));
  return [
    // the housing
    s.solid('M10 122A92 40 0 0 1 194 122V146A92 40 0 0 1 10 146z', ['#8b93b4', '#565d80', '#2d3152'], { rim: 10 }),
    E(102, 122, 92, 40, s.lin(['#f4f6ff', '#c3c9e0', '#8890b0'], 0, 0, 0.7, 1)),
    E(102, 121, 76, 32, s.lin(['#4a4f70', '#767d9f'], 0, 0, 0, 1)),
    // the red part
    s.solid(side, ['#ff6a5c', '#dc2433', '#8e0c26'], { rim: 9, angle: [0, 0, 1, 0] }),
    E(102, top, 66, 29, s.rad(['#ff9d8c', '#f4333d', '#bd1230'], 0.38, 0.3, 0.75)),
    S(`M42 ${top + 3}C52 ${top + 34} 152 ${top + 34} 162 ${top + 3}`, '#ff8a80', 3, 'opacity="0.7"'),
    s.shine(78, top - 11, 28, 11, 0.95, -12), C(128, top - 14, 4, '#fff', 'opacity="0.8"'),
    P(heart(102, top + 5, 26), '#ffd3cf', `opacity="0.9" transform="translate(102 ${top + 5}) scale(1 0.6) translate(-102 ${-(top + 5)})"`),
    // screws
    times(3, (i) => { const [x, y] = [[24, 122], [180, 122], [58, 150]][i]; return C(x, y, 5, s.rad(['#ffffff', '#8890b0'])) + S(`M${x - 3} ${y - 2}l6 4`, '#565d80', 1.8); }),
    // a ladybird lives here, and does not care for the noise
    down ? bug(168, 143, true) + S('M176 126l5 -8M186 133l9 -5M164 123l1 -9', '#ffb52e', 3.4) : bug(168, 150, false),
  ].join('');
}

export default {
  'big-button': { size: [204, 190], shape: 'box', middle: [102, 122], draw: (s) => button(s, false) },
  'big-button-down': { size: [204, 190], shape: 'box', middle: [102, 122], draw: (s) => button(s, true) },

  'party-horn': { size: [230, 180], middle: [118, 100], draw(s) {
    const brass = ['#fff2a8', '#f5bb2d', '#b9700b'];
    const tube = (d, w) => S(d, '#a8660a', w + 3) + S(d, s.lin(brass, 0, 0, 1, 1), w) + S(d, '#fff6c2', w * 0.22, 'opacity="0.85" transform="translate(-2 -3)"');
    const bell = 'M124 82C150 74 168 46 176 16L220 108C190 102 160 108 132 118z';
    return [
      // the long loop of tube
      tube('M128 108C96 122 62 128 50 146S60 170 96 164S140 140 108 132C84 126 46 136 22 154', 15),
      tube('M22 154L12 161', 12), E(12, 161, 7, 11, s.lin(brass, 0, 0, 1, 1), turn(52, 12, 161)),
      tube('M70 126L138 98', 22),
      s.solid(bell, brass, { rim: 14 }),
      E(198, 62, 17, 52, s.lin(['#ffe58a', '#f0a81e', '#c57b0c'], 0, 0, 1, 1), turn(-25.5, 198, 62)),
      E(198, 62, 11, 43, s.rad(['#6a3404', '#a35c08', '#d8920f'], 0.5, 0.5, 0.6), turn(-25.5, 198, 62)),
      // a bird has moved in
      C(198, 66, 17, s.rad(['#bfeaff', '#55b8f0', '#2a78c0'])), C(204, 46, 2.5, '#55b8f0'), S('M198 52q0 -8 6 -9', '#2a78c0', 2.5),
      s.part('eyes', 'blink', 198, 63, s.eye(192, 62, 5.5), s.eye(206, 63, 5.5)),
      P('M193 70l6 8 6 -7z', '#ffa62b'), S('M184 82q14 8 30 -1', '#8a4d06', 6),
      // the ribbon
      P('M88 116L74 152L85 148L90 158L100 118z', '#d92d45'), P('M98 112L112 146L103 145L101 156L89 116z', '#ff4f63'),
      S('M93 112C70 92 62 118 93 114C124 110 116 86 93 112', '#ff4f63', 9), C(93, 113, 8, s.rad(['#ff8c98', '#d92d45'])),
      s.shine(150, 90, 24, 6, 0.9, -32),
      glint(150, 26, 12, '#ffd54a'), glint(56, 80, 9, '#ff6fb0'), C(108, 56, 4.5, '#4fc3f7'), C(208, 140, 5, '#9bdc5a'), R(128, 40, 12, 6, 2, '#b57cff', turn(30, 134, 43)),
    ].join('');
  } },

  'coffee-mug': { size: [230, 200], middle: [92, 92], draw(s) {
    const enamel = ['#ffffff', '#e8eefc', '#a9b8de'];
    const coffee = ['#b9773f', '#854a20', '#53270c'];
    return [
      // what gets away
      P('M150 80C184 84 200 112 198 144C197 164 200 176 214 180Q226 188 206 191C186 194 172 188 176 172C180 152 180 124 170 108Q164 98 148 96z', s.lin(coffee, 0, 0, 1, 1)),
      S('M160 86C182 94 190 112 190 134', '#e0a56c', 3.5, 'opacity="0.85"'),
      P('M210 122q10 12 2 17t-9 -4q0 -6 7 -13z', '#854a20'), P('M164 134q9 8 4 14t-11 0q-1 -7 7 -14z', '#a5662f'),
      P(heart(148, 176, 18), '#854a20', turn(20, 148, 176)),
      G('transform="rotate(48 90 92)"',
        S('M44 70C8 66 8 124 46 120', '#8fa0cc', 19), S('M44 70C8 66 8 124 46 120', s.lin(enamel, 0, 0, 1, 1), 13),
        s.solid('M42 40H142L136 136Q134 154 116 154H68Q50 154 48 136z', enamel, { rim: 18 }),
        E(92, 40, 50, 13, s.lin(['#ffffff', '#c5d0ec'], 0, 0, 1, 1)),
        E(92, 41, 43, 9.5, s.lin(coffee, 0, 0, 1, 0)), E(108, 40, 20, 4.5, '#c98d55'),
        S('M45 64Q92 78 139 64', '#ff6a6a', 11), S('M47 132Q92 146 137 132', '#ff6a6a', 6)),
      // the face of a mug that can feel itself going
      G('transform="rotate(22 92 98)"',
        s.part('eyes', 'blink', 90, 92, s.eye(74, 92, 10), s.eye(108, 92, 10)),
        S('M62 76q9 -8 19 -5M101 70q10 -2 17 7', '#3b2b4a', 3.6),
        E(91, 116, 8, 10, '#5a1f38'), E(91, 121, 5, 3.5, '#ff7f8c'),
        E(60, 108, 8, 5, '#ff8c94', 'opacity="0.6"'), E(122, 108, 8, 5, '#ff8c94', 'opacity="0.6"'),
        S('M132 78q7 10 0 13q-7 -3 0 -13z', '#7fd0ff', 3)),
      s.shine(78, 54, 30, 10, 0.9, 42),
    ].join('');
  } },

  'cartoon-bug': { size: [200, 200], shape: 'round', middle: [100, 110], draw(s) {
    const leg = (id, x, y, d, fx, fy) => s.part(id, 'step', x, y, S(d, '#33214a', 10), C(fx, fy, 7, '#33214a'));
    const shell = 'M100 76C146 76 162 108 160 136C158 172 130 190 100 190S42 172 40 136C38 108 54 76 100 76z';
    return [
      leg('leg-left-1', 58, 100, 'M58 100Q34 96 24 76', 22, 73), leg('leg-left-2', 46, 132, 'M46 132Q24 132 12 140', 12, 140), leg('leg-left-3', 56, 164, 'M56 164Q36 172 32 188', 32, 188),
      leg('leg-right-1', 142, 100, 'M142 100Q166 96 176 76', 178, 73), leg('leg-right-2', 154, 132, 'M154 132Q176 132 188 140', 188, 140), leg('leg-right-3', 144, 164, 'M144 164Q164 172 168 188', 168, 188),
      s.part('antennae', 'wave', 100, 46,
        S('M84 44Q76 16 54 14M116 44Q124 16 146 14', '#33214a', 6), C(52, 14, 9, s.rad(['#ffe58a', '#ffab1f'])), C(148, 14, 9, s.rad(['#ffe58a', '#ffab1f']))),
      s.solid(shell, ['#7ff2d8', '#17b9a6', '#0b6377'], { rim: 22 }),
      S('M100 92V188', '#08505f', 3.5),
      [[68, 128, 11], [132, 128, 11], [76, 162, 8], [124, 162, 8], [62, 101, 6], [138, 101, 6]].map(([x, y, r]) => C(x, y, r, '#0c5f70', 'opacity="0.75"')).join(''),
      s.shine(70, 108, 20, 34, 0.75, 28), C(128, 96, 5, '#fff', 'opacity="0.7"'),
      s.ball(100, 66, 44, ['#6a4f8f', '#43295f', '#221234'], 36),
      s.part('eye-left', 'blink', 78, 62, s.eye(78, 62, 19, { look: [2, 3] })),
      s.part('eye-right', 'blink', 122, 62, s.eye(122, 62, 19, { look: [-2, 3] })),
      E(63, 84, 8, 4.5, '#ff6f91', 'opacity="0.75"'), E(137, 84, 8, 4.5, '#ff6f91', 'opacity="0.75"'),
      S('M89 87q11 11 22 0', '#ffffff', 4), R(101, 90, 7, 7, 2, '#ffffff'),
    ].join('');
  } },

  'glass-cup': { size: [160, 200], middle: [80, 112], draw(s) {
    const wall = 'M42 22Q44 12 80 12T118 22L142 174Q140 190 80 190T18 174z';
    return [
      P(wall, s.lin(['#ffffff@0.34', '#bfe6ff@0.12', '#ffffff@0.04', '#9fd0f5@0.2', '#6fa8d8@0.42'], 0, 0, 1, 0)),
      // the thick bottom, which is now the top
      E(80, 22, 38, 10, s.lin(['#ffffff@0.95', '#a9d8f8@0.6', '#6fa8d8@0.8'], 0, 0, 1, 0)),
      P('M42 22Q44 34 80 34T118 22L121 38Q110 48 80 48T39 38z', s.lin(['#eaf8ff@0.75', '#9ccdf0@0.3', '#5f98cc@0.6'], 0, 0, 1, 0)),
      S(wall, '#5f97c6', 3, 'opacity="0.85"'), S(wall, '#ffffff', 1.4, 'opacity="0.9" transform="translate(1.5 1)"'),
      // the rim it stands on
      E(80, 174, 62, 16, 'none', 'stroke="#5f97c6" stroke-width="7" opacity="0.7"'), E(80, 172.5, 61, 15, 'none', 'stroke="#ffffff" stroke-width="3" opacity="0.95"'),
      S('M42 56L30 154', '#ffffff', 11, 'opacity="0.8"'), S('M57 56L52 100', '#ffffff', 5, 'opacity="0.55"'), S('M120 66L130 150', '#ffffff', 5, 'opacity="0.6"'),
      S('M64 16q16 -4 34 1', '#ffffff', 4),
      // one drop, taking its time, with a face
      P('M104 96q14 20 12 28a12 12 0 0 1 -24 0q-1 -9 12 -28z', s.rad(['#ffffff', '#9fd8ff', '#4f9fe0'], 0.38, 0.35, 0.8), 'opacity="0.92"'),
      C(100, 122, 2.2, '#24476e'), C(109, 122, 2.2, '#24476e'), S('M101 128q3.5 4 7 0', '#24476e', 1.8),
      S('M103 88v-20', '#bfe6ff', 3, 'opacity="0.7"'),
    ].join('');
  } },
};
