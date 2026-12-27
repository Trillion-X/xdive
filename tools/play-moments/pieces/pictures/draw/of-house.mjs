// The pieces of a little house, and a lift.
import { C, E, G, P, R, S, box, glint, heart, oval, star, times, turn } from './kit.mjs';

/** One window, lit or dark: the frame and the flower box are the same so one can take the other's place. */
function window_(s, lit) {
  const hole = 'M32 80C32 40 58 22 85 22S138 40 138 80V150H32z';
  const cat = 'M84 152C78 126 84 110 93 106L88 84L101 93Q108 90 115 93L128 84L123 106C134 112 138 130 134 152z';
  return [
    s.solid('M16 80C16 32 48 6 85 6S154 32 154 80V160Q154 166 148 166H22Q16 166 16 160z', ['#ffffff', '#f4ead9', '#c9b394'], { rim: 12 }),
    P(hole, lit ? s.rad(['#fffbd6', '#ffd75a', '#f5962a'], 0.5, 0.55, 0.65) : s.lin(['#141c46', '#2a3a78', '#48609f'], 0, 0, 0.4, 1)),
    s.inside(hole,
      lit ? '' : C(58, 58, 13, '#fff3c4') + C(64, 53, 12, '#1d2858') + glint(108, 46, 6, '#fff6d0') + glint(120, 82, 3.5, '#fff6d0') + glint(48, 96, 3, '#fff6d0'),
      // the cat
      P(cat, lit ? '#7a3c1c' : '#0d0f2a'),
      lit ? P('M93 92l5 5M123 92l-5 5', 'none', 'stroke="#5a2a10" stroke-width="3"') + S('M97 109q4 -4 8 0M112 109q4 -4 8 0', '#ffd75a', 2.6) + S('M134 148q18 -4 12 -30', '#7a3c1c', 9)
        : s.part('cat-eyes', 'blink', 108, 108, E(101, 108, 5.5, 6.5, '#d8ff66'), E(116, 108, 5.5, 6.5, '#d8ff66'), E(101, 108, 1.6, 5, '#16210a'), E(116, 108, 1.6, 5, '#16210a'), C(99, 105, 1.6, '#fff'), C(114, 105, 1.6, '#fff')),
      // curtains
      P('M32 22H76C66 54 58 88 34 106L32 150z', lit ? s.lin(['#ff8f7a', '#e2463f'], 0, 0, 1, 1) : s.lin(['#6a3f78', '#3c2250'], 0, 0, 1, 1)),
      P('M138 22H94C104 54 112 70 138 82z', lit ? s.lin(['#ff8f7a', '#e2463f'], 0, 0, 1, 1) : s.lin(['#6a3f78', '#3c2250'], 0, 0, 1, 1)),
      lit ? C(46, 101, 5, '#ffd75a') : C(46, 101, 5, '#a58ad0')),
    S(hole, '#b39a76', 4), S('M85 24V150M32 92H138', '#f8efe0', 7), S('M88 26V150M34 95H138', '#c9b394', 2),
    s.shine(52, 56, 8, 24, lit ? 0.65 : 0.3, 34),
    // the sill and its flowers
    R(8, 150, 154, 13, 5, s.lin(['#fff6e6', '#bfa57f'], 0, 0, 0, 1)),
    s.solid(box(22, 163, 126, 25, 6), ['#e59a62', '#bd6a38', '#86431f'], { rim: 7 }),
    [30, 52, 76, 100, 122, 140].map((x, i) => E(x, 162 - (i % 2) * 4, 13, 9, i % 2 ? '#4f9e44' : '#68bb52')).join(''),
    [[36, 154, '#ff5c8a'], [64, 150, '#ffd23f'], [112, 152, '#ff5c8a'], [134, 155, '#ffffff']].map(([x, y, c]) => times(5, (i) => C(x + 5 * Math.cos(i * 1.2566), y + 5 * Math.sin(i * 1.2566), 4.4, c)) + C(x, y, 3.4, c === '#ffd23f' ? '#e5721f' : '#ffd23f')).join(''),
  ].join('');
}

/** The frame both lift pictures share. */
const liftFrame = (s) => [
  s.solid('M8 14Q8 4 18 4H162Q172 4 172 14V216H8z', ['#e8ecf8', '#b4bcd6', '#737b9c'], { rim: 9 }),
  // the floor dial, with no numbers to be wrong about
  P('M58 40A32 30 0 0 1 122 40z', '#2c2c4a'), times(5, (i) => { const a = Math.PI + (i / 4) * Math.PI; return C(90 + 24 * Math.cos(a), 39 + 22 * Math.sin(a), 2.6, i === 3 ? '#ffd23f' : '#7c7ca8'); }),
  s.part('needle', 'turn', 90, 39, S('M90 39L103 22', '#ff6a5c', 3.6)), C(90, 39, 4.5, '#ffd23f'),
  R(22, 46, 136, 166, 3, '#2a2b47'),
];
const sill = (s) => R(4, 208, 172, 14, 4, s.lin(['#c3cade', '#5f6688'], 0, 0, 0, 1));

export default {
  'house-brick': { size: [200, 100], draw(s) {
    return [
      s.solid(box(3, 3, 194, 94, 13), ['#ff9a6c', '#dc5f3c', '#9a3423'], { rim: 16 }),
      [[26, 24, 4], [48, 70, 3], [70, 34, 2.4], [96, 76, 4.5], [118, 22, 3], [140, 58, 2.6], [164, 30, 4], [178, 74, 3], [34, 50, 2], [150, 82, 2]].map(([x, y, r]) => E(x, y, r * 1.3, r, '#8c2c1e', 'opacity="0.45"') + E(x + 0.8, y + 1.4, r, r * 0.6, '#ffb08a', 'opacity="0.55"')).join(''),
      // somebody scratched a heart here before it was fired
      S('M124 45c-9 -11 -24 2 -10 14l10 9 11 -9c13 -12 -2 -25 -11 -14z', '#8c2c1e', 3.4), S('M126 47c-8 -9 -21 2 -9 13', '#ffb996', 1.6),
      // and moss likes this corner
      P('M6 80q10 -10 18 -2q10 -6 13 5q10 0 8 10q-18 5 -34 2q-6 -5 -5 -15z', s.lin(['#a4dc56', '#4f9433'], 0, 0, 0, 1)),
      C(17, 76, 3.4, '#fff'), C(17, 76, 1.4, '#ffd23f'), C(30, 82, 2.6, '#fff'), C(30, 82, 1.1, '#ffd23f'),
      s.shine(52, 16, 46, 7, 0.65),
    ].join('');
  } },

  'lit-window': { size: [170, 194], draw: (s) => window_(s, true) },
  'dark-window': { size: [170, 194], draw: (s) => window_(s, false) },

  'house-roof': { size: [260, 156], middle: [130, 108], draw(s) {
    const roof = 'M122 24Q130 18 138 24L254 132Q260 146 244 148H16Q0 146 6 132z';
    const tiles = times(7, (row) => times(14, (i) => {
      const x = -6 + i * 22 + (row % 2) * 11, y = 26 + row * 18;
      return P(`M${x} ${y}h21v14a10.5 10 0 0 1 -21 0z`, (i + row) % 3 === 0 ? '#e9543f' : (i + row) % 3 === 1 ? '#d9433a' : '#f06a45')
        + S(`M${x + 1} ${y + 15}a10 9 0 0 0 19 1`, '#8d1f28', 2.6, 'opacity="0.65"') + S(`M${x + 4} ${y + 3}v10`, '#ffa080', 2.4, 'opacity="0.6"');
    }));
    return [
      // the chimney and who lives on it
      s.solid(box(188, 30, 34, 80, 4), ['#f0a070', '#c5603c', '#8a3522'], { rim: 7 }),
      S('M190 52h30M190 72h30M204 34v18M214 52v20M198 72v18', '#8a3522', 2, 'opacity="0.55"'),
      R(183, 24, 44, 12, 4, s.lin(['#d9d2de', '#8d84a0'], 0, 0, 0, 1)),
      C(206, 9, 11, s.rad(['#ffffff', '#eef0fa', '#c2c6e0'])), C(213, 3.5, 6.5, s.rad(['#ffffff', '#eef0fa', '#c2c6e0'])),
      P('M219 3l12 3 -12 4z', '#ff9a2e'), C(215, 2.5, 1.8, '#1d1024'),
      E(205, 20, 22, 8, '#8a5a2c'), S('M184 19q20 8 42 -1M188 23q18 6 34 0M186 16q10 6 18 2', '#c99a58', 2.2),
      s.solid(roof, ['#ff8a5c', '#d9433a', '#97212c'], { rim: 0 }),
      s.inside(roof, tiles, P('M130 0L270 150H130z', '#5a0f2c', 'opacity="0.2"')),
      S('M9 136L124 27Q130 22 136 27L251 136', s.lin(['#ffb48a', '#b8332f'], 0, 0, 1, 0), 11),
      R(6, 140, 248, 12, 6, s.lin(['#fff3df', '#c2a57e'], 0, 0, 0, 1)),
      // a round window in the attic
      C(130, 92, 20, '#fff3df'), C(130, 92, 14.5, s.rad(['#fffbd6', '#ffc43d', '#f08a22'])), S('M130 78v28M116 92h28', '#fff3df', 3.6),
      glint(52, 50, 8, '#fff2b0'),
    ].join('');
  } },

  'lift-doors': { size: [180, 224], middle: [90, 118], pivot: [90, 129], draw(s) {
    const door = (x, id, dx) => s.part(id, 'slide', x + 34, 129,
      s.solid(box(x, 46, 68, 164, 2), ['#f2f5ff', '#bcc4dd', '#7d85a8'], { rim: 7, angle: [0, 0, 1, 0.35] }),
      R(x + 10 + dx, 58, 40, 140, 4, 'none', 'stroke="#8991b4" stroke-width="2" opacity="0.7"'),
      S(`M${x + 16} 62L${x + 16} 190`, '#ffffff', 7, 'opacity="0.45"'), S(`M${x + 29} 62v60`, '#ffffff', 2.5, 'opacity="0.6"'));
    return [
      liftFrame(s),
      door(22, 'left-door', 6), door(90, 'right-door', 8),
      S('M90 46V210', '#3a3c5c', 3),
      // somebody did not quite get their scarf in
      P('M88 140C96 138 104 146 103 162L108 196L92 199L89 166Q88 156 88 140z', s.lin(['#ff6a6a', '#c92d45'], 0, 0, 1, 1)),
      S('M91 154l12 -2M91 170l13 -2M92 185l14 -2', '#ffd9a0', 4.5), S('M93 198l-1 11M99 197l1 11M106 196l3 10', '#c92d45', 3),
      sill(s),
      C(165, 116, 5, '#2c2c4a'), C(165, 116, 2.8, '#ffd23f'),
    ].join('');
  } },

  'lift-cabin': { size: [180, 224], middle: [90, 118], draw(s) {
    const inside = 'M22 46H158V210H22z';
    return [
      liftFrame(s),
      s.inside(inside,
        R(22, 46, 136, 166, 0, '#8a4a3a'),
        // back wall, side walls, ceiling and floor
        R(44, 66, 92, 118, 0, s.lin(['#ffd9a0', '#d99457'], 0, 0, 0, 1)),
        P('M22 46L44 66V184L22 210z', s.lin(['#a8623a', '#d08f55'], 0, 0, 1, 0)), P('M158 46L136 66V184L158 210z', s.lin(['#8a4a2e', '#b97844'], 1, 0, 0, 0)),
        P('M22 46H158L136 66H44z', '#fff0cf'), E(90, 56, 22, 6, '#ffffff'), E(90, 58, 40, 14, s.rad(['#fff8d8@0.9', '#fff8d8@0'], 0.5, 0.5, 0.5)),
        P('M44 184H136L158 210H22z', s.lin(['#6a2c44', '#a5425c'], 0, 0, 0, 1)), S('M66 190L56 208M90 188V208M114 190L124 208', '#e8a0a0', 2.5, 'opacity="0.55"'),
        // mirror and handrail
        R(62, 76, 56, 66, 26, '#ffe9b8'), R(66, 80, 48, 58, 22, s.lin(['#f4fbff', '#a9d3ee', '#7eaed2'], 0, 0, 1, 1)), S('M74 112L94 88M80 124L90 112', '#ffffff', 5, 'opacity="0.8"'),
        S('M44 150H136', '#fff6cf', 7), S('M44 153H136', '#c99a35', 2), S('M24 162L44 150M156 162L136 150', '#e8c46a', 6),
        // buttons
        R(140, 112, 13, 42, 4, '#fff0cf', turn(-4, 146, 133)), times(4, (i) => C(146.5, 119 + i * 9, 3.2, i === 1 ? '#ff8a3d' : '#8a6a5a')),
        // a plant that rides all day
        P('M50 164H74L70 186H54z', s.lin(['#ffffff', '#c7cfe8'], 0, 0, 1, 1)),
        [[50, 150, -40], [62, 138, -4], [74, 150, 38], [57, 154, -16], [69, 156, 18]].map(([x, y, a]) => E(x, y, 7, 15, s.lin(['#9be27a', '#3f9a4a'], 0, 0, 1, 1), turn(a, x, y))).join(''),
        C(58, 173, 2.2, '#2a1622'), C(66, 173, 2.2, '#2a1622'), S('M59 178q3 3.5 6 0', '#2a1622', 1.8)),
      sill(s),
      C(165, 116, 5, '#2c2c4a'), C(165, 116, 2.8, '#ffd23f'),
    ].join('');
  } },
};
