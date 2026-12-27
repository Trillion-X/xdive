// Coins, notes and the paper of a celebration.
import { C, E, G, P, R, S, box, glint, heart, oval, poly, star, times, turn } from './kit.mjs';

const GOLD = ['#ffe88a', '#f7b82c', '#c9740f'];

export default {
  'gold-coin': { size: [200, 200], shape: 'round', draw(s) {
    const face = s.lin(['#e9a018', '#f9c43a', '#ffe27a'], 0.2, 0, 0.8, 1);
    const emblem = star(100, 104, 52, 27);
    const soft = (fill, dx, dy) => P(emblem, fill, `transform="translate(${dx} ${dy})" stroke="${fill}" stroke-width="10" stroke-linejoin="round"`);
    return [
      s.solid(oval(100, 100, 95), GOLD, { rim: 18, edge: 0.8 }),
      // the milled edge
      times(64, (i) => { const a = (i / 64) * Math.PI * 2; return S(`M${100 + 88 * Math.cos(a)} ${100 + 88 * Math.sin(a)}L${100 + 93 * Math.cos(a)} ${100 + 93 * Math.sin(a)}`, i > 2 && i < 34 ? '#a85c08' : '#fff0a8', 3, 'opacity="0.7"'); }),
      C(100, 100, 76, face),
      S(oval(100, 100, 77), s.lin(['#a55c05', '#ffcf45', '#fff6c4'], 0.2, 0, 0.8, 1), 6),
      times(36, (i) => { const a = (i / 36) * Math.PI * 2; return C(100 + 66 * Math.cos(a), 100 + 66 * Math.sin(a), 2.6, '#fff0a0', 'opacity="0.85"'); }),
      soft('#a9630a', 3, 4), soft('#fff5bd', -2, -2.5),
      soft(s.lin(['#ffd54a', '#f2a81d'], 0.2, 0, 0.8, 1), 0, 0),
      // a star that is pleased with itself
      S('M84 101q5 -7 10 0', '#8a4a04', 4.5), S('M106 101q5 -7 10 0', '#8a4a04', 4.5),
      P('M89 111q11 14 22 0q-11 4 -22 0z', '#8a4a04', 'stroke="#8a4a04" stroke-width="3" stroke-linejoin="round"'),
      E(80, 112, 5.5, 3.5, '#ff7a3a', 'opacity="0.55"'), E(120, 112, 5.5, 3.5, '#ff7a3a', 'opacity="0.55"'),
      s.shine(62, 50, 46, 24, 0.75, -38),
      S('M22 84a80 80 0 0 1 54 -62', '#fffbe0', 5, 'opacity="0.85"'),
      glint(158, 46, 17), glint(40, 150, 8, '#fff6c0'),
    ].join('');
  } },

  'gold-star': { size: [200, 196], shape: 'round', middle: [100, 108], draw(s) {
    const shape = star(100, 108, 88, 46);
    const body = (fill, more) => P(shape, fill, `stroke="${fill}" stroke-width="20" stroke-linejoin="round" ${more}`);
    return [
      body('#b9700b', 'transform="translate(2 5)"'), body('#e8a017', ''),
      s.solid(star(100, 107, 92, 50), GOLD, { rim: 16 }),
      s.eye(83, 108, 8, { white: false }), s.eye(117, 108, 8, { white: false }), S('M88 125q12 12 24 0', '#8a4a04', 5.5),
      E(70, 124, 8, 5, '#ff7a3a', 'opacity="0.55"'), E(130, 124, 8, 5, '#ff7a3a', 'opacity="0.55"'),
      s.shine(84, 60, 9, 26, 0.9, 24), glint(168, 38, 18), glint(30, 168, 9, '#fff6c0'),
    ].join('');
  } },

  'gold-bar': { size: [200, 140], draw(s) {
    const [a, b, c, d, e, f, g] = [[14, 58], [60, 20], [190, 40], [154, 82], [144, 128], [30, 106], [180, 92]];
    return [
      P(poly([a, b, c, g, e, f], 10), '#d18610'),
      s.solid(poly([d, c, g, e], 8), ['#e79a16', '#c9740c', '#9c5205'], { rim: 8 }),
      s.solid(poly([a, d, e, f], 9), ['#ffcd3f', '#eda21c', '#c4700c'], { rim: 12 }),
      s.solid(poly([a, b, c, d], 9), ['#fff3a6', '#ffd23f', '#f0a41c'], { rim: 10 }),
      // the maker's stamp is a heart that smiles, pressed into the top
      G('transform="translate(104 50) rotate(9) scale(1 0.55)"',
        P(heart(1.5, 3, 58), '#fff3ae'), P(heart(0, 0, 58), '#c9780c'), P(heart(0.6, 1.8, 51), '#e79a14'),
        C(-9, -6, 3.6, '#8a4a04'), C(9, -6, 3.6, '#8a4a04'), S('M-9 5q9 9 18 0', '#8a4a04', 4)),
      S('M20 60L152 82', '#fff6bd', 3, 'opacity="0.9"'), S('M157 80L186 44', '#ffd860', 2.5, 'opacity="0.7"'),
      s.shine(66, 38, 34, 9, 0.9, -24), s.shine(52, 86, 8, 24, 0.55, -20),
      glint(178, 30, 17), glint(32, 74, 9),
    ].join('');
  } },

  banknote: { size: [200, 112], draw(s) {
    const paper = 'M14 14C50 2 70 24 108 16S170 2 188 10Q196 14 196 22L190 94Q189 102 181 101C150 96 134 112 98 104S40 96 16 108Q7 110 7 101L5 25Q6 17 14 14z';
    const inner = 'M20 24C52 14 72 34 108 26S166 14 182 20L178 89C150 84 130 100 98 93S46 86 19 96L17 27z';
    return [
      s.solid(paper, ['#c9f0c4', '#83cc92', '#3f9a6c'], { rim: 8 }),
      S(inner, '#2f7f58', 2.5), S(inner, '#eaffe4', 7, 'opacity="0.45"'),
      s.inside(inner,
        times(9, (i) => S(`M0 ${22 + i * 9.5}q25 -9 50 0t50 0t50 0t50 0`, '#2f7f58', 0.9, 'opacity="0.35"'))),
      // no king: a duck with a crown
      E(100, 59, 34, 34, '#effbe9'), S(oval(100, 59, 34), '#2f7f58', 3), S(oval(100, 59, 29), '#2f7f58', 1, 'stroke-dasharray="3 3"'),
      P('M76 82q6 -20 25 -19q20 0 23 19q-24 16 -48 0z', '#3b8a62'),
      C(100, 55, 16, '#3b8a62'), P('M110 55q17 -3 18 4q-4 8 -20 4z', '#2b6b4c'),
      C(104, 51, 3.2, '#effbe9'), C(104.6, 51.4, 1.6, '#1d4a35'),
      P('M87 43l-2 -15 8 7 6 -11 6 11 8 -7 -2 15q-12 -4 -24 0z', '#f4b429', 'stroke="#a96d06" stroke-width="1.6" stroke-linejoin="round"'),
      [[34, 37], [167, 33], [33, 80], [163, 78]].map(([x, y]) => [C(x, y, 9.5, '#effbe9'), S(oval(x, y, 9.5), '#2f7f58', 2), P(star(x, y, 6, 2.8), '#2f7f58')].join('')).join(''),
      R(48, 46, 10, 26, 5, '#2f7f58', 'opacity="0.5"'), R(142, 42, 10, 26, 5, '#2f7f58', 'opacity="0.5"'),
      s.shine(56, 30, 48, 13, 0.7, -8),
    ].join('');
  } },

  confetti: { size: [200, 92], draw(s) {
    const front = 'M8 30Q8 25 13 24L96 12Q101 11 103 15L124 52Q108 56 96 66L22 80Q16 81 15 76z';
    const back = 'M103 15L186 24Q192 25 191 31L178 70Q177 75 171 74L96 66Q108 56 124 52z';
    return [
      s.solid(back, ['#d94797', '#b42c7d', '#8d1a62'], { rim: 5, angle: [0, 0, 1, 1] }),
      s.solid(front, ['#ffaad4', '#ff62af', '#e23b91'], { rim: 6, angle: [0, 0, 1, 1] }),
      P('M103 15L124 52Q108 56 96 66Q108 38 103 15z', '#ffc4e1'),
      s.shine(48, 33, 40, 10, 0.75, -10), s.shine(162, 40, 22, 9, 0.35, 8),
      P(heart(52, 49, 17), '#ffe3f1'),
    ].join('');
  } },

  streamer: { size: [220, 100], draw(s) {
    // a ribbon wound like a spring: the far half of each turn is drawn first, darker
    const loops = 4, start = 24, step = 40;
    const far = times(loops, (i) => { const x = start + i * step; return S(`M${x + 20} 24C${x + 4} 26 ${x - 6} 74 ${x + 8} 78`, s.lin(['#0f7fa8', '#0b5f86'], 0, 20, 0, 80, true), 15); });
    const near = times(loops, (i) => { const x = start + i * step; return [
      S(`M${x + 8} 78C${x + 30} 86 ${x + 34} 18 ${x + 60} 24`, s.lin(['#7ff0f4', '#25bede', '#1488bd'], 0, 18, 0, 84, true), 17),
      S(`M${x + 17} 66C${x + 30} 52 ${x + 36} 24 ${x + 52} 20`, '#dffcff', 4, 'opacity="0.8"'),
    ].join(''); });
    return [
      far,
      S('M8 44C14 26 28 20 44 24', s.lin(['#7ff0f4', '#25bede'], 0, 20, 0, 50, true), 16),
      near,
      // the loose end, cut like a swallow's tail
      S('M180 24C190 26 192 40 190 50', s.lin(['#7ff0f4', '#25bede'], 0, 20, 0, 50, true), 15),
      P('M183 46L197 46L200 74L190 64L181 74z', '#25bede', 'stroke="#25bede" stroke-width="2" stroke-linejoin="round"'),
      glint(210, 40, 9, '#ffd54a'), glint(14, 74, 8, '#ff6fb0'),
    ].join('');
  } },

  'ticket-stub': { size: [200, 116], draw(s) {
    const paper = 'M18 12H178L190 22L178 31L191 41L179 51L190 61L178 71L191 81L179 90L188 100Q184 104 176 104H18Q10 104 10 96V72A14 14 0 0 0 10 44V20Q10 12 18 12z';
    return [
      s.solid(paper, ['#ffd27a', '#ff9f43', '#e5721f'], { rim: 10 }),
      S('M34 24H128Q136 24 136 32V84Q136 92 128 92H34Q27 92 27 84V74A18 18 0 0 0 27 42V32Q27 24 34 24z', '#fff0d0', 3.5),
      P(star(82, 59, 26, 12), '#fff6dc', 'stroke="#fff6dc" stroke-width="5" stroke-linejoin="round"'),
      C(75, 57, 2.8, '#c05a10'), C(89, 57, 2.8, '#c05a10'), S('M75 65q7 6 14 0', '#c05a10', 3),
      times(8, (i) => C(148, 22 + i * 10.4, 2.6, '#a84a0c', 'opacity="0.55"')),
      [156, 162, 166, 173].map((x, i) => R(x, 34, [3, 2, 4, 2][i], 48, 1, '#8c3c08', 'opacity="0.75"')).join(''),
      // somebody punched a heart at the door
      P(heart(48, 34, 13), '#b4540f'),
      s.shine(54, 26, 40, 10, 0.8, -6),
    ].join('');
  } },
};
