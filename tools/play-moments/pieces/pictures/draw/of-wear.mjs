// A chair, and things to dress up in.
import { C, E, G, P, R, S, box, glint, heart, oval, poly, star, times, turn } from './kit.mjs';

const WOOD = ['#f2bd7a', '#cd8844', '#8d5222'];

export default {
  chair: { size: [160, 210], middle: [80, 130], draw(s) {
    const leg = (x, y, h, lean = 0) => S(`M${x} ${y}L${x + lean} ${y + h}`, '#8d5222', 14) + S(`M${x - 2.5} ${y + 2}L${x + lean - 2.5} ${y + h - 2}`, '#e2a35c', 4);
    return [
      // back legs and the back
      leg(44, 118, 68, -3), leg(122, 118, 68, 3),
      s.solid(poly([[32, 14], [128, 14], [126, 122], [110, 122], [110, 62], [50, 62], [50, 122], [34, 122]], 8), WOOD, { rim: 7 }),
      s.solid(box(26, 6, 108, 58, 22), WOOD, { rim: 14 }),
      P(heart(80, 35, 30), '#6a3a14'), P(heart(80, 37.5, 24), '#8d5222', 'opacity="0.7"'),
      // the seat, with its cushion
      s.solid(poly([[30, 112], [130, 112], [152, 142], [8, 142]], 10), ['#ffd095', '#e0a05a', '#b47234'], { rim: 7 }),
      s.solid(box(8, 138, 144, 17, 7), WOOD, { rim: 5 }),
      s.solid('M38 116Q80 108 122 116Q140 126 134 136Q80 146 26 136Q22 124 38 116z', ['#ff8d80', '#ea3a48', '#a81234'], { rim: 12 }),
      C(80, 126, 3.5, '#a81234'),
      leg(20, 154, 50, -2), leg(140, 154, 39, 2),
      S('M24 182H136', '#8d5222', 8),
      // one leg is short, so somebody folded a note and put it under
      s.solid(poly([[124, 193], [156, 192], [158, 204], [126, 204]], 3), ['#ffffff', '#fff2d0', '#d9bd86'], { rim: 3 }), S('M128 199l27 -1', '#c9a86a', 1.8),
    ].join('');
  } },

  scarf: { size: [160, 220], middle: [80, 100], pivot: [80, 24], draw(s) {
    const end = (id, x, long, lean) => {
      const d = `M${x - 25} 34L${x + 25} 34L${x + 25 + lean} ${long}L${x - 25 + lean} ${long}z`;
      return s.part(id, 'swing', x, 34,
        times(6, (i) => S(`M${x - 21 + lean + i * 8.4} ${long - 2}l${lean * 0.1} 18`, i % 2 ? '#e23a4a' : '#ffd23f', 5)),
        s.solid(d, ['#ff6a6a', '#e23a4a', '#a3162f'], { rim: 9, angle: [0, 0, 1, 0] }),
        s.inside(d,
          times(3, (i) => R(x - 40, long - 30 - i * 28, 80, 12, 0, '#ffd23f')),
          // knitted: rows of little vees
          times(Math.ceil((long - 34) / 9), (row) => S(times(6, (i) => `M${x - 27 + lean * (row / 14) + i * 10} ${38 + row * 9}l4 5 4 -5`), '#7a0f2a', 1.8, 'opacity="0.35" style="fill:none"')),
          R(x - 40, 34, 80, 22, 0, s.lin(['#5a0820@0.55', '#5a0820@0'], 0, 0, 0, 1))));
    };
    return [
      end('left-end', 52, 186, -10), end('right-end', 108, 156, 10),
      // the fold it hangs by
      s.solid('M24 44Q18 12 80 10T136 44Q136 56 122 54Q110 32 80 32T38 54Q24 56 24 44z', ['#ff7a78', '#e23a4a', '#a3162f'], { rim: 10 }),
      S('M36 30q6 8 0 16M56 18q6 8 2 16M80 14q6 8 2 16M104 18q4 8 -2 16M124 30q0 8 -8 14', '#ffd23f', 7),
      // a badge that is very proud
      C(46, 118, 15, s.rad(['#ffffff', '#e6e9f8', '#9aa2c6'])), P(star(46, 118, 10, 5), '#2f8ae0'), C(42.5, 116, 1.4, '#fff'), C(49.5, 116, 1.4, '#fff'), S('M42.5 121q3.5 3 7 0', '#fff', 1.6),
    ].join('');
  } },

  shirt: { size: [210, 200], middle: [105, 122], pivot: [105, 12], draw(s) {
    const tee = 'M74 44Q105 70 136 44L164 54Q178 60 200 96Q204 102 196 106L174 118Q168 122 164 114L158 104V184Q158 192 150 192H60Q52 192 52 184V104L46 114Q42 122 36 118L14 106Q6 102 10 96Q32 60 46 54z';
    return [
      // the hanger
      S('M105 34V24C105 18 118 18 118 10C118 1 96 0 94 12', '#9aa2c6', 5.5), S('M105 34V24C105 18 118 18 118 10C118 1 96 0 94 12', '#f4f6ff', 2, 'opacity="0.9"'),
      S('M58 56L105 32L152 56', '#8d5222', 11), S('M58 54L105 30L152 54', '#e2a35c', 4),
      s.solid(tee, ['#c4f1ff', '#7fd0f0', '#3f8fc8'], { rim: 15 }),
      E(105, 49, 30, 13, s.lin(['#2f6f9f', '#5fabd4'], 0, 0, 0, 1)), S('M74 44Q105 74 136 44', '#3f8fc8', 7), S('M74 44Q105 74 136 44', '#ffffff', 2),
      S('M58 108V98M152 108V98', '#3f8fc8', 3), S('M52 172H158', '#e8fbff', 3, 'stroke-dasharray="6 5" opacity="0.85"'),
      // somebody is travelling in the pocket
      C(132, 101, 9, s.rad(['#d9cfdc', '#a797ad'])), C(123, 93, 6, '#a797ad'), C(123, 93, 3, '#ffb3c0'), C(141, 93, 6, '#a797ad'), C(141, 93, 3, '#ffb3c0'),
      C(129, 100, 1.8, '#1d1024'), C(136, 100, 1.8, '#1d1024'), C(132.5, 105, 2, '#f0668a'),
      s.solid('M116 108H148V128Q148 136 140 136H124Q116 136 116 128z', ['#ffffff', '#dfe5fb', '#b3bee2'], { rim: 6 }), S('M119 113H145', '#aeb9dd', 2, 'stroke-dasharray="4 3"'),
      E(123, 108, 4, 3, '#d9cfdc'), E(141, 108, 4, 3, '#d9cfdc'),
    ].join('');
  } },

  sombrero: { size: [230, 160], middle: [115, 100], draw(s) {
    const straw = ['#ffe9a0', '#efbf4e', '#b87d1c'];
    const crown = 'M68 104C72 72 82 14 115 12S158 72 162 104Q115 122 68 104z';
    const brim = 'M8 88Q14 74 30 90Q60 118 115 120T200 90Q216 74 222 88Q232 122 190 138Q158 150 115 150T40 138Q-2 122 8 88z';
    return [
      s.solid(brim, straw, { rim: 14 }),
      S('M14 94Q30 130 115 134T216 94', '#e2463f', 8), S('M24 118Q58 142 115 143T206 118', '#2f8ae0', 4),
      S('M14 94Q30 130 115 134T216 94', '#ffffff', 2.5, 'stroke-dasharray="2 13"'),
      s.solid(crown, straw, { rim: 18 }),
      s.inside(crown,
        R(56, 78, 118, 30, 0, s.lin(['#ff6a5c', '#c9203c'], 0, 0, 0, 1)),
        S('M60 98L72 84L84 98L96 84L108 98L120 84L132 98L144 84L156 98L168 84', '#ffd23f', 4.5),
        S('M62 108H170', '#2fbf8a', 7),
        S('M92 26q22 -12 44 0M84 50q30 -12 62 0M80 68q34 -12 70 0', '#b87d1c', 2.4, 'opacity="0.6"')),
      // pompoms round the edge
      [[16, 100], [30, 122], [54, 137], [84, 146], [146, 146], [176, 137], [200, 122], [214, 100]].map(([x, y], i) => C(x, y + 3, 8, s.rad(i % 2 ? ['#ff9ac8', '#f2439a', '#b0135e'] : ['#8ff0c8', '#1fbf8a', '#0d7a5a']))).join(''),
      // a tiny cactus lives on the brim
      R(183, 100, 10, 24, 5, s.lin(['#9be27a', '#2f8a42'], 0, 0, 1, 0)), S('M184 114q-8 0 -8 -10M192 110q8 0 8 -10', '#4fae52', 6), C(188, 100, 4, '#ff5c8a'), C(186, 109, 1.4, '#163a1c'), C(191, 109, 1.4, '#163a1c'),
      s.shine(98, 36, 11, 26, 0.7, 14),
    ].join('');
  } },

  crown: { size: [210, 170], middle: [105, 105], draw(s) {
    const gold = ['#fff2a0', '#fbc02d', '#b9730c'];
    const body = poly([[24, 140], [14, 46], [64, 90], [105, 22], [146, 90], [196, 46], [186, 140]], 8);
    const gem = (x, y, r, c) => C(x, y, r + 3, '#c98512') + C(x, y, r, s.rad(c, 0.36, 0.3, 0.75)) + C(x - r * 0.35, y - r * 0.38, r * 0.28, '#ffffff');
    const red = ['#ffb0b8', '#ee2b4c', '#8e0c2c'], blue = ['#c0ecff', '#2a9bf0', '#10508f'], green = ['#c4ffd8', '#1fbf6a', '#0c6a3c'];
    return [
      E(105, 56, 70, 26, s.lin(['#8a1230', '#c4213f'], 0, 0, 0, 1)),
      s.solid(body, gold, { rim: 13 }),
      s.solid(box(20, 124, 170, 34, 12), gold, { rim: 10 }),
      S('M26 126H184', '#fff6bd', 3), S('M28 156H182', '#a8660a', 3),
      gem(14, 42, 11, red), gem(105, 18, 13, blue), gem(196, 42, 11, green),
      gem(48, 141, 8, green), gem(162, 141, 8, green),
      P(heart(105, 142, 30), '#c98512'), P(heart(105, 141.5, 24), s.rad(red, 0.36, 0.3, 0.75)), C(99, 137, 2.6, '#fff'),
      gem(76, 141, 5, blue), gem(134, 141, 5, blue),
      P('M105 58l16 30 -16 28 -16 -28z', s.lin(['#ffe56a', '#e8a012'], 0, 0, 1, 1)), gem(105, 88, 9, red),
      s.shine(52, 100, 11, 26, 0.85, -28), glint(152, 108, 13), glint(105, 12, 9),
    ].join('');
  } },

  'cowboy-hat': { size: [230, 150], middle: [115, 92], draw(s) {
    const leather = ['#e3a86a', '#ab6c36', '#6a3a17'];
    const crown = 'M66 96C62 60 68 20 88 14Q100 10 115 26Q130 10 142 14C162 20 168 60 164 96Q115 112 66 96z';
    return [
      s.solid('M8 70Q20 62 34 80Q62 106 115 106T196 80Q210 62 222 70Q232 100 196 124Q164 144 115 144T34 124Q-2 100 8 70z', leather, { rim: 14 }),
      S('M16 84Q32 126 115 132T214 84', '#e8c08a', 2.4, 'stroke-dasharray="7 6" opacity="0.8"'),
      s.solid(crown, leather, { rim: 18 }),
      S('M115 28Q112 46 116 62', '#6a3a17', 5, 'opacity="0.6"'),
      s.inside(crown, P('M56 76Q115 92 174 76V96Q115 114 56 96z', s.lin(['#4a2a40', '#2c1426'], 0, 0, 0, 1))),
      // the sheriff's star, and a feather it picked up
      P('M150 82C150 52 166 34 188 26C186 50 176 72 156 88z', s.lin(['#8ff0e4', '#1f9fb4', '#14607e'], 0, 0, 1, 1)), S('M154 86Q166 56 186 30', '#e8fffb', 2),
      P(star(115, 92, 17, 8), s.rad(['#fff6b0', '#ffc422', '#b9750a']), 'stroke="#d8960f" stroke-width="3" stroke-linejoin="round"'),
      C(111, 91, 1.9, '#6a4204'), C(119, 91, 1.9, '#6a4204'), S('M111 97q4 3.5 8 0', '#6a4204', 2),
      s.shine(86, 40, 10, 24, 0.55, 16),
    ].join('');
  } },

  'party-hat': { size: [160, 210], middle: [80, 132], draw(s) {
    const cone = 'M80 34Q84 34 86 40L140 176Q142 184 134 186Q80 202 26 186Q18 184 20 176L74 40Q76 34 80 34z';
    return [
      S('M30 184Q80 232 130 184', '#c9cee2', 2.6),
      s.solid(cone, ['#8fe4ff', '#25a8ee', '#1566b4'], { rim: 18, angle: [0, 0, 1, 0.3] }),
      s.inside(cone,
        S('M0 100Q80 128 170 82M0 158Q80 190 170 138', '#ffd23f', 16),
        [[78, 66, 7], [60, 92, 5], [100, 90, 6], [52, 138, 8], [110, 130, 6], [84, 144, 5], [40, 176, 5], [124, 174, 7]].map(([x, y, r]) => C(x, y, r, '#ff5ca8')).join(''),
        P(star(82, 116, 13, 6), '#ffffff'), P('M80 30L150 200H96z', '#0c2a6a', 'opacity="0.18"')),
      S('M24 182Q80 200 136 182', '#ff5ca8', 9),
      // a pompom with a face
      times(14, (i) => { const a = (i / 14) * Math.PI * 2; return C(80 + 22 * Math.cos(a), 30 + 22 * Math.sin(a), 8, i > 1 && i < 9 ? '#f2439a' : '#ff7fc0'); }),
      C(80, 30, 24, s.rad(['#ffc4e2', '#ff5ca8', '#c91c74'])),
      s.eye(72, 28, 6, { white: false }), s.eye(88, 28, 6, { white: false }), S('M74 38q6 5 12 0', '#7a0f46', 2.8),
      s.shine(64, 90, 8, 40, 0.65, 22),
    ].join('');
  } },

  'wizard-hat': { size: [220, 210], middle: [108, 132], draw(s) {
    const cloth = ['#8f8cf0', '#4a40b8', '#241a68'];
    const cone = 'M50 168C68 122 78 62 108 28Q128 6 162 18Q190 30 196 62Q176 42 152 48Q140 52 140 66C146 100 154 138 172 168Q111 190 50 168z';
    return [
      E(110, 172, 102, 30, s.lin(['#6a60d8', '#2c2278'], 0, 0, 0.4, 1)),
      s.solid(cone, cloth, { rim: 18 }),
      S('M142 64Q138 52 152 47', '#1c1458', 4, 'opacity="0.6"'),
      s.inside(cone,
        P(star(108, 72, 13, 6), '#ffe58a'), P(star(84, 118, 9, 4), '#ffe58a'), P(star(140, 130, 10, 4.5), '#ffe58a'), glint(122, 34, 9, '#fff6d0'), glint(170, 40, 6, '#fff6d0'), C(96, 96, 2.5, '#fff6d0'), C(128, 100, 2, '#fff6d0'),
        C(116, 112, 13, '#ffe58a'), C(123, 107, 12, '#4a40b8'),
        P('M40 144Q111 166 182 144V166Q111 190 40 168z', s.lin(['#ffd23f', '#d98a0a'], 0, 0, 0, 1))),
      R(96, 148, 30, 24, 5, s.lin(['#fff6c0', '#f2a81d'], 0, 0, 1, 1)), R(104, 154, 14, 12, 2, '#4a40b8'),
      S('M8 172C22 208 198 208 212 172', '#1c1458', 5, 'opacity="0.55"'),
      // a spider has taken the tip for a swing
      S('M194 60V92', '#c9cee2', 1.6),
      s.part('spider', 'dangle', 194, 100, S('M188 96l-9 -5M187 101h-10M189 106l-8 6M200 96l9 -5M201 101h10M199 106l8 6', '#3b2b5a', 2.6), C(194, 101, 10, s.rad(['#8a6ab0', '#43295f', '#221234'])), s.eye(190, 99, 3.6), s.eye(198, 99, 3.6)),
      s.shine(90, 78, 9, 34, 0.5, 28),
    ].join('');
  } },

  sunglasses: { size: [240, 100], middle: [120, 50], draw(s) {
    const lens = (x) => `M${x} 26Q${x} 14 ${x + 14} 14H${x + 78}Q${x + 92} 14 ${x + 91} 28C${x + 89} 70 ${x + 70} 88 ${x + 46} 88S${x + 3} 70 ${x} 26z`;
    const sky = s.lin(['#2c1650', '#8a2a86', '#ff6a6a', '#ffc04a'], 0, 0, 0, 1);
    return G('transform="translate(5 0)"',
      S('M10 26L2 14M220 26L228 14', '#2a1c38', 9),
      S('M100 30Q115 16 130 30', '#2a1c38', 10),
      [10, 128].map((x) => P(lens(x), sky) + s.inside(lens(x),
        C(x + 46, 62, 13, '#fff2a8'), R(x, 66, 92, 30, 0, '#3a1a5a', 'opacity="0.75"'), S(`M${x + 34} 70h24M${x + 40} 77h12`, '#ffc04a', 2.4),
        // the holiday that the other person is looking at
        S(`M${x + 70} 82Q${x + 66} 56 ${x + 70} 42`, '#1c0c30', 4.5),
        S(`M${x + 70} 43q-14 -8 -22 6M${x + 70} 43q-4 -16 -20 -12M${x + 70} 43q10 -14 22 -6M${x + 70} 43q14 0 16 14`, '#1c0c30', 5),
        P(`M${x + 8} 6L${x + 40} 6L${x + 4} 70H${x - 14}z`, '#ffffff', 'opacity="0.22"'), P(`M${x + 50} 6h9L${x + 24} 80h-9z`, '#ffffff', 'opacity="0.14"'))
        + S(lens(x), s.lin(['#6a5880', '#2a1c38', '#120a1c'], 0, 0, 0.5, 1), 9)).join(''),
      S('M22 14H86M140 14H204', '#a898c0', 2.5),
      glint(94, 18, 11), C(16, 24, 3, '#ffd23f'), C(214, 24, 3, '#ffd23f'));
  } },

  moustache: { size: [230, 110], middle: [115, 58], draw(s) {
    const half = 'M115 42C96 20 66 26 52 50C42 68 26 70 18 58C12 48 18 40 28 42C22 28 4 34 4 54C6 84 42 98 72 86C92 80 108 68 115 62z';
    const hairs = S('M106 46C86 40 68 48 58 66M108 56C92 58 80 68 66 78M96 38C76 36 62 46 52 62M82 76C66 86 40 88 24 76M48 70C36 78 22 74 14 62', '#a06a44', 2.4, 'opacity="0.75"');
    const one = s.solid(half, ['#8d5a38', '#54301c', '#2c150c'], { rim: 12 }) + hairs;
    return [
      one,
      G('transform="matrix(-1 0 0 1 230 0)"', one),
      s.shine(82, 44, 24, 8, 0.55, -20), s.shine(166, 42, 18, 6, 0.35, 16),
      // one grey hair, and a butterfly that likes the curl
      S('M150 46C166 44 178 54 184 68', '#e8e2f0', 2.2),
      s.part('butterfly', 'flutter', 204, 30,
        E(195, 22, 11, 13, s.rad(['#ffe58a', '#ff8a2b']), turn(-30, 195, 22)), E(214, 22, 11, 13, s.rad(['#ffc0a0', '#f2562f']), turn(30, 214, 22)),
        E(199, 36, 6, 8, '#ff8a2b', turn(30, 199, 36)), E(210, 36, 6, 8, '#f2562f', turn(-30, 210, 36)),
        R(202, 18, 5, 24, 2.5, '#2c150c'), S('M204 18q-6 -10 -10 -10M205 18q6 -10 10 -9', '#2c150c', 1.8)),
    ].join('');
  } },
};
