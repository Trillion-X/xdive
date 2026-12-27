// Things that are folded, sent and delivered.
import { C, E, G, P, R, S, box, glint, heart, oval, star, times, turn } from './kit.mjs';

export default {
  'paper-plane': { size: [200, 168], draw(s) {
    const far = 'M192 16L30 62Q20 66 29 71L82 92z';
    const keel = 'M192 16L82 92L88 146Q90 156 97 148L116 120z';
    const near = 'M192 16L116 120L160 140Q169 143 171 134z';
    const fold = 'M192 16L82 92L116 120z';
    return [
      s.solid(far, ['#ffffff', '#e3ecfb', '#b4c4e6'], { rim: 7 }),
      s.solid(keel, ['#b9c8ea', '#97a9d6', '#7486ba'], { rim: 6 }),
      s.solid(fold, ['#dbe5f8', '#bac9ea', '#9aacd8'], { rim: 0 }),
      s.solid(near, ['#ffffff', '#f1f5fd', '#c5d2ee'], { rim: 9 }),
      S('M190 18L116 120', '#ffffff', 3), S('M188 18L84 92', '#ffffff', 2, 'opacity="0.8"'),
      P(heart(0, 0, 17), '#ff5c7a', 'transform="translate(149 103) rotate(-48)"'),
      // a ladybird has the window seat
      G('transform="translate(98 58) rotate(-16)"',
        S('M-9 6l-4 4M-1 8l-1 5M8 6l3 4', '#3b2033', 3),
        C(14, -2, 8, '#3b2033'), C(17, -5, 2.6, '#fff'), C(18, -5, 1.3, '#1d1024'),
        s.ball(0, -2, 13, ['#ff8f7a', '#f2432f', '#b01d1c'], 11),
        S('M1 -12V8', '#7a1216', 1.6), C(-6, -4, 2.6, '#3b2033'), C(6, 1, 2.4, '#3b2033'), C(-3, 4, 1.8, '#3b2033'),
        S('M18 -8q2 -9 8 -10M14 -9q-1 -8 2 -11', '#3b2033', 1.8)),
    ].join('');
  } },

  'paper-boat': { size: [200, 158], draw(s) {
    const sail = 'M98 18Q101 12 105 18L152 104H52z';
    const hull = 'M8 82Q5 76 12 78L62 102H142L188 78Q196 76 192 83L158 140Q154 147 146 147H56Q48 147 44 140z';
    return [
      // the flag at the top
      S('M101 18V4', '#8a6a4a', 2.5), P('M102 3q14 1 22 6q-10 3 -22 8z', '#ff5c5c'),
      s.solid(sail, ['#ffffff', '#eef3fd', '#c2cfec'], { rim: 8 }),
      P('M101 16L152 104H101z', '#9fb0dc', 'opacity="0.45"'), S('M101 17V103', '#ffffff', 2.5),
      // a frog who did not buy a ticket
      E(150, 90, 19, 16, s.rad(['#b8ee73', '#72c53f', '#46902a'])),
      C(141, 77, 9, s.rad(['#c5f284', '#72c53f', '#46902a'])), C(159, 77, 9, s.rad(['#c5f284', '#72c53f', '#46902a'])),
      s.part('frog-eyes', 'blink', 150, 76, s.eye(141, 76, 6), s.eye(159, 76, 6)),
      S('M143 93q8 6 16 -1', '#2c5e17', 2.6),
      s.solid(hull, ['#ffffff', '#e6edfb', '#b7c6e8'], { rim: 10 }),
      P('M8 80L62 102L56 146Q48 146 44 140z', '#8fa2d2', 'opacity="0.35"'),
      P('M192 81L142 102L148 146Q154 146 158 140z', '#8fa2d2', 'opacity="0.55"'),
      P('M62 102H142L102 147z', '#ffffff', 'opacity="0.55"'),
      S('M10 80L62 102H142L190 80', '#ffffff', 3), S('M62 103L102 145L142 103', '#a9bbe2', 2),
      // its hands over the side
      E(134, 101, 7, 5, '#72c53f'), E(166, 93, 7, 5, '#72c53f'),
    ].join('');
  } },

  'paper-ball': { size: [200, 200], shape: 'round', draw(s) {
    const edge = 'M66 18Q74 8 90 12L104 8L130 18Q140 14 150 24L170 36Q182 44 180 60L192 82Q196 92 190 102L190 128Q184 140 186 148L164 168Q152 170 146 180L122 190Q108 196 96 186L68 188Q54 188 50 172L24 152Q14 142 20 126L8 104Q8 92 16 82L14 62Q20 50 34 46L40 30Q50 20 66 18z';
    const facet = (points, a, b, x1 = 0, y1 = 0, x2 = 1, y2 = 1) => P(`M${points}z`, s.lin([a, b], x1, y1, x2, y2));
    return [
      P(edge, '#c6c9e0'),
      s.inside(edge,
        facet('66 0L110 0L96 56L52 66L20 40', '#ffffff', '#dfe1f0'), facet('110 0L150 20L138 66L96 56', '#c2c5de', '#eef0fa'),
        facet('150 20L200 40L172 82L138 66', '#f4f5fc', '#c9cce3'), facet('172 82L200 40L210 120L160 116', '#b4b7d3', '#d6d8ea'),
        facet('20 40L52 66L40 104L0 92L0 50', '#e9ebf6', '#c3c6df'), facet('52 66L96 56L104 104L70 118L40 104', '#ffffff', '#e4e6f3'),
        facet('96 56L138 66L134 112L104 104', '#d9dcec', '#f7f8fd'), facet('138 66L172 82L160 116L134 112', '#fdfdff', '#dcdeee'),
        facet('0 92L40 104L70 118L44 152L0 150', '#f6f7fd', '#bfc2dc'), facet('70 118L104 104L134 112L122 150L84 160', '#e9ebf7', '#ffffff'),
        facet('134 112L160 116L200 130L170 172L122 150', '#c9cce3', '#a3a6c6'), facet('160 116L210 120L200 130', '#9da0c2', '#b4b7d3'),
        facet('44 152L84 160L76 200L30 180L0 150', '#c4c7e0', '#a0a3c4'), facet('44 152L70 118L84 160', '#d5d8ea', '#f2f3fb'),
        facet('84 160L122 150L134 200L76 200', '#d9dbed', '#b0b3d0'), facet('122 150L170 172L134 200', '#a6a9c9', '#8f92b6'),
        // ruled lines that went every which way
        S('M36 76Q60 78 90 70M40 90Q64 94 94 84M108 72L132 82M106 86L130 98M50 128Q68 122 80 108M82 134Q100 122 126 132M84 148L116 142', '#6f96e8', 2.6, 'opacity="0.55"'),
        // creases catch the light on one side
        S('M20 40Q40 50 52 66Q74 58 96 56Q118 64 138 66L172 82M52 66Q50 90 40 104Q56 116 70 118Q86 108 104 104Q122 112 134 112Q150 112 160 116M96 56Q104 30 110 4M138 66Q140 40 150 20M70 118Q52 136 44 152M84 160Q102 152 122 150Q146 156 170 172', '#ffffff', 2.6),
        S('M22 43Q42 53 53 69M54 69Q53 92 43 105M72 121Q88 111 104 107Q122 115 133 115M99 57Q107 32 113 6M141 66Q143 42 153 22M124 153Q146 159 168 174', '#8d90b4', 1.6, 'opacity="0.7"'),
        s.shade(160, 170, 90, 70, 0.3, -30, '#3a3a6a')),
      // the line that was crossed out
      P(heart(122, 130, 24), 'none', 'stroke="#ef4d6a" stroke-width="3.8" stroke-linejoin="round" transform="rotate(14 122 130)"'),
      s.shine(62, 48, 44, 28, 0.65, -30),
    ].join('');
  } },

  'letter-bottle': { size: [190, 190], draw(s) {
    const glass = 'M84 14H106Q110 14 110 20V44Q110 54 120 62Q134 72 134 90V168Q134 184 116 184H74Q56 184 56 168V90Q56 72 70 62Q80 54 80 44V20Q80 14 84 14z';
    return G('transform="rotate(38 95 100)"',
      P(glass, s.lin(['#b9f5df@0.75', '#56cfae@0.7', '#1f8f80@0.85'], 0, 0, 1, 0)),
      // the letter, rolled up and tied
      s.solid(box(74, 82, 42, 86, 8), ['#fff8e4', '#f8e6bb', '#d9bb80'], { rim: 8 }),
      E(95, 83, 21, 6, '#fff6de'), S('M86 83q9 -5 18 0q-8 4 -12 1', '#c9a667', 2),
      R(73, 116, 44, 12, 3, s.lin(['#ff7a72', '#d8333f'], 0, 0, 0, 1)),
      S('M95 122q-16 -12 -18 0q4 9 18 0q16 -12 18 0q-4 9 -18 0', '#e8424c', 4), S('M95 124l-8 16M95 124l9 14', '#d8333f', 4.5), C(95, 122, 5.5, '#ff7a72'),
      P(glass, s.lin(['#e2fff3@0.35', '#5fd6b5@0.12', '#0f6b66@0.45'], 0, 0, 1, 0)),
      S(glass, '#1d7f74', 2.5, 'opacity="0.75"'),
      R(77, 14, 36, 11, 5, s.lin(['#a8f0d8', '#2e9d88'], 0, 0, 1, 0)),
      s.solid(box(84, 0, 22, 18, 5), ['#f0c58a', '#cd9352', '#96622e'], { rim: 5 }),
      C(90, 6, 1.6, '#8a5a2a'), C(98, 11, 1.4, '#8a5a2a'), C(101, 4, 1.2, '#8a5a2a'),
      S('M65 92V166', '#ffffff', 8, 'opacity="0.75"'), S('M66 78q3 -8 14 -16', '#ffffff', 5, 'opacity="0.8"'), S('M126 96V128', '#ffffff', 3.5, 'opacity="0.55"'),
      S('M87 26V46', '#ffffff', 3.5, 'opacity="0.8"'),
      // a starfish came along
      G('transform="translate(118 160) rotate(-20)"',
        P(star(0, 0, 20, 9), '#ff9a3d', 'stroke="#ff9a3d" stroke-width="7" stroke-linejoin="round"'),
        P(star(-1, -1, 12, 5), '#ffc068', 'stroke="#ffc068" stroke-width="4" stroke-linejoin="round"'),
        C(-4, -1, 2, '#4a2014'), C(4, -1, 2, '#4a2014'), S('M-4 4q4 3.5 8 0', '#4a2014', 1.8)));
  } },

  'snail-post': { size: [220, 180], middle: [118, 100], draw(s) {
    const body = 'M20 166Q8 164 16 154Q30 142 56 142L140 138Q146 122 148 92Q150 66 176 68Q204 72 200 104Q198 124 190 136Q182 166 152 168z';
    const skin = ['#e6f79a', '#b4dc55', '#76a82e'];
    const stalk = (x, y, ex, ey) => S(`M${x} ${y}Q${(x + ex) / 2 - 2} ${(y + ey) / 2} ${ex} ${ey}`, '#a6d04c', 9);
    return [
      stalk(166, 76, 154, 36), stalk(186, 76, 202, 34),
      s.solid(body, skin, { rim: 14 }),
      s.part('eye-left', 'blink', 152, 30, s.eye(152, 30, 14)),
      s.part('eye-right', 'blink', 204, 28, s.eye(204, 28, 14)),
      // the postman's cap
      P('M154 74Q158 52 178 54Q198 57 196 78z', s.lin(['#5f8fe8', '#2f55ad'], 0, 0, 1, 1)),
      P('M152 76Q174 68 202 79Q208 83 200 85Q176 78 154 82Q148 80 152 76z', '#1f3a7c'), C(176, 65, 5.5, '#ffd54a'),
      E(160, 112, 8, 5, '#ff7f7f', 'opacity="0.55"'), E(193, 114, 6, 5, '#ff7f7f', 'opacity="0.55"'),
      S('M168 112q9 11 20 1', '#4e7a1c', 3.5),
      // the shell, with the strap that holds the letter behind it
      s.ball(86, 98, 58, ['#ffd08a', '#f08b35', '#b24f14'], 56),
      S('M86 154C40 150 24 96 50 68C74 40 128 48 130 90C132 124 96 138 74 120C54 102 64 74 90 76C112 78 112 108 92 108C82 108 78 98 84 94', '#a94a12', 7),
      S('M82 150C42 143 30 100 52 74C74 50 118 54 124 88', '#ffdc9e', 3.5, 'opacity="0.8"'),
      s.shine(62, 66, 22, 13, 0.75, -38),
      s.inside(body, s.shade(96, 152, 64, 14, 0.35, 0, '#35540a')),
      // the letter, strapped on
      G('transform="translate(78 40) rotate(-9)"',
        s.solid(box(-44, -28, 88, 56, 7), ['#ffffff', '#fbf3df', '#dccda8'], { rim: 7 }),
        S('M-42 -24L0 6L42 -24', '#cbb583', 3), S('M-42 25L-12 0M42 25L12 0', '#d9c89c', 2),
        R(14, -23, 23, 25, 2, '#fff'), R(17, -20, 17, 19, 1.5, '#ff5c74'), P(heart(25.5, -10.5, 13), '#fff'),
        S('M-32 9h18M-32 17h26', '#b39b66', 3, 'opacity="0.7"')),
      S('M58 56Q38 92 54 140', '#8b5530', 8), C(45, 98, 7, '#ffd54a'), C(43.5, 96, 2.4, '#fff6c0'),
    ].join('');
  } },

  napkin: { size: [200, 196], draw(s) {
    const cloth = 'M24 20Q100 6 174 16Q186 18 186 30Q192 100 182 170Q180 182 168 182Q98 192 28 184Q16 182 16 170Q8 98 14 32Q15 22 24 20z';
    // the checked band of a kitchen cloth: two bands of half a red that are full red where they cross
    const squares = (x, y, across, down) => times(across, (i) => times(down, (j) => (i + j) % 2 ? '' : R(x + i * 13, y + j * 13, 13, 13, 0, '#e8404f')));
    return [
      s.solid(cloth, ['#ffffff', '#fbf5ee', '#d5ccd8'], { rim: 16 }),
      s.inside(cloth,
        G('opacity="0.45"', R(30, 0, 26, 196, 0, '#e8404f'), R(146, 0, 26, 196, 0, '#e8404f'), R(0, 34, 200, 26, 0, '#e8404f'), R(0, 138, 200, 26, 0, '#e8404f')),
        squares(30, 34, 2, 2), squares(146, 34, 2, 2), squares(30, 138, 2, 2), squares(146, 138, 2, 2),
        s.shade(150, 160, 80, 60, 0.14)),
      // a face that has seen a lot of dinners
      s.eye(82, 88, 14), s.eye(120, 88, 14),
      P('M84 112q17 22 34 0z', '#6a1d2c'), P('M92 120q9 -6 18 0q-9 8 -18 0z', '#ff8d9c'),
      E(65, 111, 10, 6.5, '#ff7a8a', 'opacity="0.55"'), E(137, 111, 10, 6.5, '#ff7a8a', 'opacity="0.55"'),
      // a crumb it has not noticed
      C(126, 130, 5, s.rad(['#ffd58a', '#b9783f'])), C(134, 134, 2.5, '#b9783f'),
      // the corner folded back
      P('M186 30Q184 16 172 16L128 13Q150 34 140 66Q164 56 187 68z', s.lin(['#cfc5d6', '#ffffff'], 0, 1, 1, 0)),
      S('M128 13Q150 34 140 66Q164 56 187 68', '#b7aac2', 2, 'opacity="0.8"'),
    ].join('');
  } },
};
