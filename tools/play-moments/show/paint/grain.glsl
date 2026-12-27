// The surfaces things are made of, each drawn once as a tile that repeats without a seam.
// First turn: height and tone. Second turn: which way each point looks, worked out from the height.
// Kept as: height, look across, look down, tone.
in vec2 uv;
out vec4 result;
uniform sampler2DArray rough;
uniform int which, turn;
uniform float seed;

vec2 wrap(vec2 p, vec2 n) { return mod(p, n) + seed * 13.0; }
float soft(vec2 p, vec2 n) {
  p *= n;
  vec2 i = floor(p), f = p - i, u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
  #define G(o) dot(dice2(wrap(i + o, n)) * 2.0 - 1.0, f - o)
  return mix(mix(G(vec2(0, 0)), G(vec2(1, 0)), u.x), mix(G(vec2(0, 1)), G(vec2(1, 1)), u.x), u.y);
}
float layers(vec2 p, vec2 n, int many) {
  float sum = 0.0, part = 1.0;
  for (int i = 0; i < many; i++) { sum += soft(p + float(i) * 0.37, n) * part; n *= 2.0; part *= 0.5; }
  return sum;
}
float creased(vec2 p, vec2 n, int many) {
  float sum = 0.0, part = 1.0;
  for (int i = 0; i < many; i++) { sum += (1.0 - abs(soft(p + float(i) * 0.37, n)) * 2.4) * part; n *= 2.0; part *= 0.45; }
  return sum;
}
/** Nearest and second nearest of scattered points, and a number for the nearest. */
vec4 scattered(vec2 p, vec2 n) {
  p *= n;
  vec2 i = floor(p), f = p - i;
  vec4 best = vec4(9, 9, 0, 0);
  for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
    vec2 o = vec2(x, y), at = dice2(wrap(i + o, n)), d = o + at - f;
    float far = dot(d, d);
    if (far < best.x) best = vec4(far, best.x, dice(wrap(i + o, n) + 5.3), dice(wrap(i + o, n) + 9.1));
    else if (far < best.y) best.y = far;
  }
  return vec4(sqrt(best.xy), best.zw);
}
/** Many thin curved hairs, each lying at its own height. n: how many places they start from. */
vec2 hairs(vec2 p, vec2 n, float thin, float lengthen, vec2 lie, float loose, float salt) {
  p *= n;
  vec2 i = floor(p), f = p - i, best = vec2(0.0);
  for (int y = -2; y <= 2; y++) for (int x = -2; x <= 2; x++) for (int k = 0; k < 2; k++) {
    vec2 o = vec2(x, y), id = wrap(i + o, n) + float(k) * 31.7 + salt, r = dice2(id), r2 = dice2(id + 3.1);
    float turned = mix(atan(lie.y, lie.x) + (r2.x - 0.5) * 1.2, r2.x * PI * 2.0, loose);
    vec2 way = vec2(cos(turned), sin(turned)), d = f - o - r;
    float along = dot(d, way) / lengthen, side = dot(d, vec2(-way.y, way.x)) + (r2.y - 0.5) * 1.1 * along * along * lengthen;
    float in_it = max(0.0, 1.0 - abs(along)) * 3.0;
    float h = (1.0 - pow(side / thin, 2.0)) * min(1.0, in_it);
    float level = 0.35 + 0.65 * dice(id + 7.7);
    if (h > 0.0 && level * (0.6 + 0.4 * h) > best.x) best = vec2(level * (0.6 + 0.4 * sqrt(h)), dice(id + 1.9));
  }
  return best;
}
/** Rows of Vs. The two legs of a V lean on each other below and stand apart above, where the next V hangs in them. */
float knitted(vec2 p, vec2 n, out float strand) {
  p *= n;
  vec2 i = floor(p), f = p - i;
  float high = 0.0;
  strand = 0.5;
  for (int row = 1; row >= -1; row--) for (int leg = 0; leg < 2; leg++) {
    float side = leg == 0 ? -1.0 : 1.0;
    vec2 a = vec2(0.5 + side * 0.05, float(row) + 1.22), b = vec2(0.5 + side * 0.36, float(row) + 0.06);
    vec2 d = b - a, q = f - a;
    float t = dot(q, d) / dot(d, d), thick = 0.175 * sqrt(max(0.0, 1.0 - pow(abs(t - 0.5) * 1.9, 3.0)));
    float across = dot(q, normalize(vec2(-d.y, d.x)));
    float far = abs(across) / max(thick, 1e-3);
    if (far < 1.0) {
      float h = sqrt(1.0 - far * far) * 0.8 + 0.2 * t;
      if (h > high) { high = h; strand = 0.5 + 0.5 * sin((t * 4.5 + side * across * 7.0) * PI * 2.0 * 0.8); }
    }
  }
  return high;
}

vec2 surface(vec2 p) {
  if (which == 1) {                                  // paper: a soft uneven sheet with a few fibres pressed into it
    vec2 f = hairs(p, vec2(14), 0.035, 0.8, vec2(1, 0.2), 1.0, 0.0);
    float h = layers(p, vec2(24), 4) * 0.22 + layers(p, vec2(90), 2) * 0.2;
    return vec2(0.5 + h + f.x * 0.07, 0.5 + layers(p, vec2(5), 4) * 0.35 + (f.y - 0.5) * step(0.01, f.x) * 0.5);
  }
  if (which == 2) {                                  // felt: hair over hair in every direction, pressed flat
    vec2 a = hairs(p, vec2(17), 0.07, 1.6, vec2(1, 0), 1.0, 0.0), b = hairs(p, vec2(29), 0.09, 1.6, vec2(1, 0), 1.0, 50.0), c = hairs(p, vec2(41), 0.13, 1.5, vec2(0, 1), 1.0, 90.0);
    float h = max(max(a.x, b.x * 0.86), c.x * 0.7);
    return vec2(h * 0.75 + layers(p, vec2(6), 3) * 0.25, 0.32 + h * 0.36 + layers(p, vec2(7), 3) * 0.3);
  }
  if (which == 3) {                                  // knitted wool: rows of small Vs, each of twisted yarn
    float strand, h = knitted(p + vec2(soft(p, vec2(9)), soft(p + 0.3, vec2(9))) * 0.004, vec2(10, 13), strand);
    vec2 fluff = hairs(p, vec2(44), 0.09, 1.5, vec2(1, 0), 1.0, 0.0);
    return vec2(h * 0.78 + strand * 0.12 * step(0.02, h) + fluff.x * 0.10, h * 0.7 + 0.16 * strand * step(0.02, h) + fluff.x * 0.12);
  }
  if (which == 4) {                                  // wood: rings cut lengthwise, wide in the middle, with dark pores along them
    float bend = soft(p, vec2(1, 2)) * 0.62 + soft(p, vec2(2, 6)) * 0.10 + soft(p, vec2(4, 24)) * 0.012;
    float x = p.y * 9.0 + bend * 9.0, ring = fract(x), wide = dice(vec2(mod(floor(x), 9.0), 2.0));
    float late = smoothstep(0.25, 0.94, ring) * (1.0 - smoothstep(0.95, 1.0, ring)) * (0.55 + 0.45 * wide);
    float pores = smoothstep(0.2, 0.5, soft(p + vec2(0, bend * 0.05), vec2(6, 160))), hair = soft(p + vec2(0, bend * 0.05), vec2(4, 240)) + soft(p, vec2(3, 90)) * 0.6;
    return vec2(0.62 - late * 0.14 - pores * 0.3 + hair * 0.10, 0.82 - late * 0.55 - pores * 0.2 + hair * 0.2 + layers(p, vec2(2, 5), 3) * 0.2);
  }
  if (which == 5) {                                  // stone: grains of different minerals, a rough break
    vec4 a = scattered(p + soft(p, vec2(20)) * 0.02, vec2(30)), b = scattered(p, vec2(64));
    float speck = mix(a.z, b.z, 0.45), dark = step(0.8, a.w) * 0.35 + step(0.86, b.w) * 0.3;
    return vec2(0.5 + layers(p, vec2(5), 5) * 0.42 + (a.z - 0.5) * 0.08, clamp(0.3 + speck * 0.55 - dark + layers(p, vec2(4), 3) * 0.16, 0.0, 1.0));
  }
  if (which == 6) {                                  // cloth: threads over and under each other
    vec2 n = vec2(40), q = p * n + vec2(soft(p, vec2(12)), soft(p + 0.5, vec2(12))) * 0.22, i = floor(q), f = q - i - 0.5;
    float over = mod(i.x + i.y, 2.0);
    vec2 thick = 0.43 + 0.07 * vec2(dice(wrap(vec2(i.y, 3), n)), dice(wrap(vec2(i.x, 8), n)));
    float weft = sqrt(max(0.0, 1.0 - pow(f.y / thick.x, 2.0))) * (0.55 + 0.45 * cos(f.x * PI) * (over * 2.0 - 1.0));
    float warp = sqrt(max(0.0, 1.0 - pow(f.x / thick.y, 2.0))) * (0.55 - 0.45 * cos(f.y * PI) * (over * 2.0 - 1.0));
    float h = max(weft, warp), twist = weft > warp ? sin((f.x + f.y * 0.7) * 16.0) : sin((f.y + f.x * 0.7) * 16.0);
    return vec2(h * 0.85 + twist * 0.05, 0.25 + h * 0.5 + twist * 0.06 + (weft > warp ? dice(wrap(vec2(i.y, 3), n)) : dice(wrap(vec2(i.x, 8), n))) * 0.2);
  }
  if (which == 7) {                                  // sand: every grain its own small ball and its own colour
    vec4 a = scattered(p, vec2(70)), b = scattered(p + 0.4, vec2(110));
    float h = max(sqrt(max(0.0, 1.0 - a.x * a.x * 2.2)) * (0.6 + 0.4 * a.w), sqrt(max(0.0, 1.0 - b.x * b.x * 2.4)) * 0.62);
    return vec2(h * 0.7 + layers(p, vec2(5), 3) * 0.2 + 0.1, 0.18 + h * 0.35 + a.z * 0.42 + step(0.93, a.w) * 0.2);
  }
  if (which == 8) {                                  // foil: flat faces that meet in sharp creases
    float h = creased(p + soft(p, vec2(4)) * 0.03, vec2(5), 4) * 0.36 + creased(p + 0.21, vec2(9, 7), 3) * 0.14;
    return vec2(h, 0.5 + layers(p, vec2(3), 3) * 0.5);
  }
  if (which == 9) {                                  // fingerprints: whorls pressed in here and there, over each other
    float h = 0.5, there = 0.0;
    for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
      vec2 n = vec2(3), q = p * n, i = floor(q), id = wrap(i + vec2(x, y), n), at = dice2(id), d = q - i - vec2(x, y) - at;
      float turned = dice(id + 4.4) * PI; d = mat2(cos(turned), sin(turned), -sin(turned), cos(turned)) * d;
      vec2 e = d * vec2(1.0, 1.45);
      float in_it = smoothstep(0.56, 0.34, length(e) + soft(p, vec2(9)) * 0.12);
      vec2 w = d + vec2(0.0, 0.16) + 0.05 * vec2(soft(p, vec2(8)), soft(p + 0.4, vec2(8)));
      float ridge = 0.5 + 0.5 * sin((length(w * vec2(1.0, 0.72 + 0.3 * smoothstep(-0.1, 0.4, d.y))) * 17.0 + soft(p, vec2(16)) * 0.7) * PI * 2.0);
      float mine = in_it * (0.55 + 0.45 * dice(id + 8.8));
      if (mine > there) { h = 0.5 - 0.2 * mine + ridge * 0.26 * mine; there = mine; }
    }
    return vec2(h + layers(p, vec2(5), 3) * 0.16, 0.5 + layers(p, vec2(6), 3) * 0.3 - there * 0.06);
  }
  if (which == 10) return vec2(0.5 + layers(p, vec2(3), 6) * 0.55, 0.5 + layers(p + 0.31, vec2(4), 5) * 0.55);
  if (which == 11) {                                 // ice: clear, with cloudy veils and a few white cracks deep inside
    vec2 w = p + vec2(layers(p, vec2(5), 4), layers(p + 0.5, vec2(5), 4)) * 0.05;
    vec4 c = scattered(w, vec2(3)), e = scattered(w + 0.37, vec2(8));
    float broken = smoothstep(-0.1, 0.35, layers(p + 0.13, vec2(3), 3));
    float crack = (1.0 - smoothstep(0.0, 0.035, c.y - c.x)) + (1.0 - smoothstep(0.0, 0.05, e.y - e.x)) * 0.45 * broken;
    float face = fract(c.z * 7.0 + dot(w, vec2(1.7, 0.9))) * 0.12;
    float veil = pow(clamp(layers(w, vec2(4, 7), 5) * 0.9 + 0.5, 0.0, 1.0), 3.0), rime = max(0.0, creased(w, vec2(9), 4) * 0.42 - 0.35);
    return vec2(0.5 + layers(p, vec2(4), 2) * 0.35 - crack * 0.22 + rime * 0.2, 0.16 + face + veil * 0.45 + crack * 0.55 + rime * 0.3);
  }
  if (which == 12) return vec2(0.5 + soft(p, vec2(3, 180)) * 0.5 + soft(p, vec2(6, 250)) * 0.3 + soft(p, vec2(2, 60)) * 0.2, 0.5 + soft(p, vec2(2, 120)) * 0.6);
  if (which == 13) {                                 // plush: short thick tufts that lie one way, in clumps
    vec2 w = p + vec2(soft(p, vec2(6)), soft(p + 0.5, vec2(6))) * 0.03;
    vec2 a = hairs(w, vec2(26, 20), 0.15, 1.25, vec2(0.12, 1), 0.12, 0.0), b = hairs(w, vec2(40, 30), 0.17, 1.2, vec2(-0.2, 1), 0.16, 40.0);
    float h = max(a.x, b.x * 0.85) + layers(p, vec2(7), 2) * 0.4;
    return vec2(h * 0.8, 0.2 + h * 0.6);
  }
  if (which == 14) {                                 // chalk on a board: only the high places take any
    float h = layers(p, vec2(46), 3) * 0.7 + layers(p, vec2(9), 3) * 0.35 + soft(p, vec2(20, 90)) * 0.3;
    return vec2(0.5 + h * 0.6, smoothstep(-0.35, 0.3, h));
  }
  if (which == 15) {                                 // a sheet that was crumpled once and smoothed out by hand
    vec2 w = p + vec2(soft(p, vec2(3)), soft(p + 0.5, vec2(3))) * 0.08;
    vec4 a = scattered(w, vec2(4)), b = scattered(w + 0.2, vec2(7));
    float h = a.x * 0.6 + b.x * 0.28 + creased(w, vec2(4), 3) * 0.12;
    return vec2(h, 0.5 + (a.z - 0.5) * 0.25 - (1.0 - smoothstep(0.0, 0.03, a.y - a.x)) * 0.2);
  }
  if (which == 16) {                                 // sunlight on the floor of a pool: a net of bright lines
    vec2 w = p + vec2(layers(p, vec2(4), 2), layers(p + 0.5, vec2(4), 2)) * 0.07;
    vec4 a = scattered(w, vec2(5)), b = scattered(w + 0.31, vec2(9));
    float net = pow(1.0 - smoothstep(0.0, 0.42, a.y - a.x), 3.0) + 0.35 * pow(1.0 - smoothstep(0.0, 0.45, b.y - b.x), 3.0);
    return vec2(net * 0.7, clamp(net, 0.0, 1.0));
  }
  return vec2(0.5);
}

void main() {
  if (turn == 0) { result = vec4(surface(uv), 0.0, 1.0); return; }
  vec2 step = vec2(1.0 / 512.0, 0.0);
  float layer = float(which);
  vec2 here = texture(rough, vec3(uv, layer)).rg;
  float across = texture(rough, vec3(uv + step.xy, layer)).r - texture(rough, vec3(uv - step.xy, layer)).r;
  float down = texture(rough, vec3(uv + step.yx, layer)).r - texture(rough, vec3(uv - step.yx, layer)).r;
  // large soft shapes have gentle slopes, so they are kept eight times steeper to use the whole range
  float steep = which == 10 || which == 15 ? 16.0 : 2.0;
  result = vec4(here.r, clamp(0.5 - vec2(across, down) * steep, 0.0, 1.0), here.g);
}
