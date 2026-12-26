// What the effects share. Points from the top left of the place, y down. Every random number comes from the seed.

#define PI 3.14159265359
#define TAU 6.28318530718
const vec3 SUN = vec3(-0.479, -0.599, 0.641);   // light from above and a little to the left

// GLSL says nothing about a smoothstep whose edges are the other way round, or meet. This one does: the other way
// round it falls instead of rising, and where they meet it is a step. Every effect gets this one.
float ramp(float from, float to, float x) {
  float wide = to - from;
  float k = clamp((x - from) / (abs(wide) < 1e-5 ? 1e-5 : wide), 0.0, 1.0);
  return k * k * (3.0 - 2.0 * k);
}
#define smoothstep ramp

uint mixed(uint x) {
  x ^= x >> 16; x *= 0x7feb352du;
  x ^= x >> 15; x *= 0x846ca68bu;
  x ^= x >> 16;
  return x;
}
// 0 to 1 for a whole-numbered cell
float hash(vec2 cell) {
  ivec2 q = ivec2(floor(cell));
  return float(mixed(mixed(uint(q.x) + uint(seed) * 0x9e3779b9u) + uint(q.y)) >> 8) / 16777216.0;
}
float hash(float n) { return hash(vec2(n, 57.0)); }
vec2 hash2(vec2 cell) { return vec2(hash(cell), hash(cell + vec2(113.0, 271.0))); }

// smooth noise, 0 to 1
float noise(float x) {
  float i = floor(x), f = x - i;
  return mix(hash(i), hash(i + 1.0), f * f * (3.0 - 2.0 * f));
}
float noise(vec2 p) {
  vec2 i = floor(p), f = p - i;
  vec2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
  return mix(mix(hash(i), hash(i + vec2(1, 0)), u.x), mix(hash(i + vec2(0, 1)), hash(i + vec2(1, 1)), u.x), u.y);
}
float noise(vec3 p) {
  float i = floor(p.z), f = p.z - i;
  vec2 a = vec2(37.0, 17.0);
  return mix(noise(p.xy + a * i), noise(p.xy + a * (i + 1.0)), f * f * (3.0 - 2.0 * f));
}
// layered noise, 0 to 1. Each layer is turned so no grid shows
float layers(vec2 p, int count) {
  float sum = 0.0, part = 0.5, all = 0.0;
  for (int i = 0; i < count; i++) {
    sum += part * noise(p); all += part; part *= 0.5;
    p = mat2(1.6, 1.2, -1.2, 1.6) * p + 7.3;
  }
  return sum / all;
}
float layers(vec3 p, int count) {
  float sum = 0.0, part = 0.5, all = 0.0;
  for (int i = 0; i < count; i++) {
    sum += part * noise(p); all += part; part *= 0.5;
    p = vec3(mat2(1.6, 1.2, -1.2, 1.6) * p.xy + 7.3, p.z * 1.7 + 3.1);
  }
  return sum / all;
}
// a flow that only swirls, so what it carries curls like ink does
vec2 swirl(vec2 p, float time) {
  const float E = 0.18;
  float x0 = noise(vec3(p.x, p.y - E, time)), x1 = noise(vec3(p.x, p.y + E, time));
  float y0 = noise(vec3(p.x - E, p.y, time)), y1 = noise(vec3(p.x + E, p.y, time));
  return vec2(x1 - x0, y0 - y1) / (2.0 * E);
}

// cells: how far to the nearest point, to the second nearest, and which cell it is
vec3 cells(vec2 p) {
  vec2 i = floor(p), f = p - i;
  vec3 best = vec3(8.0, 8.0, 0.0);
  for (int y = -1; y <= 1; y++) {
    for (int x = -1; x <= 1; x++) {
      vec2 cell = i + vec2(x, y);
      float d = length(vec2(x, y) + hash2(cell) - f);
      if (d < best.x) best = vec3(d, best.x, hash(cell + 31.0));
      else if (d < best.y) best.y = d;
    }
  }
  return best;
}

// distance to shapes, in the same unit as what goes in
float toBox(vec2 p, vec2 halfSize, float corner) {
  vec2 q = abs(p) - halfSize + corner;
  return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - corner;
}
float toLine(vec2 p, vec2 a, vec2 b) {
  vec2 pa = p - a, ba = b - a;
  return length(pa - ba * clamp(dot(pa, ba) / max(dot(ba, ba), 1e-4), 0.0, 1.0));
}
// 1 inside, 0 outside, one drawn pixel soft
float inside(float d) { return clamp(0.5 - d / pixel, 0.0, 1.0); }

float ease(float x) { x = clamp(x, 0.0, 1.0); return x * x * (3.0 - 2.0 * x); }
float easeOut(float x) { x = 1.0 - clamp(x, 0.0, 1.0); return 1.0 - x * x * x; }
float easeIn(float x) { x = clamp(x, 0.0, 1.0); return x * x * x; }
// goes past 1 and settles
float spring(float x) { x = max(x, 0.0); return 1.0 - exp(-5.5 * x) * cos(8.5 * x); }

// a colour's own family: k below 0 goes toward its shadow, above 0 toward its light
vec3 tone(vec3 c, float k) {
  vec3 shade = c * c * vec3(0.55, 0.5, 0.75);
  vec3 bright = 1.0 - (1.0 - c) * (1.0 - c) * vec3(0.35, 0.4, 0.55);
  return k < 0.0 ? mix(c, shade, -k) : mix(c, bright, k);
}
vec3 turned(vec3 c, float turns) {
  vec3 axis = vec3(0.57735);
  float a = turns * TAU;
  return clamp(c * cos(a) + cross(axis, c) * sin(a) + axis * dot(axis, c) * (1.0 - cos(a)), 0.0, 1.0);
}
// lays one colour over another, both not multiplied
vec4 over(vec4 under, vec4 top) {
  float a = top.a + under.a * (1.0 - top.a);
  return vec4((top.rgb * top.a + under.rgb * under.a * (1.0 - top.a)) / max(a, 1e-5), a);
}
// how much a surface with this normal glints toward the eye
float glint(vec3 normal, float sharp) { return pow(max(dot(normal, normalize(SUN + vec3(0, 0, 1))), 0.0), sharp); }

// a little lens of water, bright rim and dark belly: a bubble, or a drop on the glass
vec4 bead(vec2 m, float size, float body) {
  float d = length(m) - size;
  if (d > 1.5 || size < 0.2) return vec4(0.0);
  float edge = smoothstep(-size * 0.55, 0.0, d);
  vec4 c = vec4(0.75, 0.93, 1.0, inside(d) * (body + edge * 0.6));
  c = over(c, vec4(0.0, 0.14, 0.25, inside(d) * edge * smoothstep(-0.2, 0.9, dot(m, -SUN.xy) / size) * 0.35));
  c = over(c, vec4(1.0, 1.0, 1.0, inside(length(m - SUN.xy * size * 0.48) - size * 0.2)));
  c = over(c, vec4(1.0, 1.0, 1.0, inside(length(m + SUN.xy * size * 0.55) - size * 0.1) * 0.7));
  return c;
}

float wipedAt(vec2 at) { return texture(memoryMap, at / box).r; }
// of the lines that were drawn: how far to the nearest, and when it was drawn
vec2 lineAt(vec2 at) { return texture(memoryMap, at / box).rg; }

// ── the lines of one blow to glass, shared so what breaks it and what mends it agree ──
struct Crack {
  float d;       // to the middle of the nearest line
  float v;       // to one side of it (+) or the other (-)
  float w;       // half its width there
  float r;       // how far from the blow
  vec2 n;        // which way + is
  float key;     // which line
  float chip;    // to the nearest missing chip, below 0 inside one
  vec2 facet;    // the shard here: which way it leans, 0 to 1, and how close in it lies, 0 outside all rings
};

// kinks: straight runs that turn, as glass breaks
float kinks(float along, float key) {
  float a = along / 31.0, i = floor(a);
  float b = along / 8.0, j = floor(b);
  return (mix(hash(vec2(i, key)), hash(vec2(i + 1.0, key)), a - i) - 0.5) * 4.6 * clamp(along / 55.0, 0.0, 1.0)
       + (mix(hash(vec2(j, key + 40.0)), hash(vec2(j + 1.0, key + 40.0)), b - j) - 0.5) * 1.3 * clamp(along / 20.0, 0.0, 1.0);
}

void nearest(inout Crack c, float along, float v, float end, float w, vec2 n, float r, float key) {
  if (end <= 0.0) return;
  w *= mix(0.25, 1.0, clamp((end - along) / 70.0, 0.0, 1.0));
  float d = length(vec2(max(max(along - end, -along), 0.0), v));
  if (d - w < c.d - c.w) { c.d = d; c.v = v; c.w = w; c.r = r; c.n = n; c.key = key; }
}

// p: from the blow. reach: how long the cracks get. grown: how much of them there is, 0 to 1
Crack crackAt(vec2 p, float reach, float grown) {
  Crack c = Crack(1e5, 1e5, 0.0, 0.0, vec2(0, 1), 0.0, 1e5, vec2(0.0));
  float r = length(p);
  c.r = r;
  if (grown <= 0.0 || r > reach * 1.35) return c;
  const int RAYS = 14;
  float part = TAU / float(RAYS);
  float turn = hash(3.0) * TAU;
  int k = int(floor(mod(atan(p.y, p.x) - turn, TAU) / part));
  float side[4];
  for (int j = 0; j < 4; j++) {
    int i = (k + j - 1 + RAYS) % RAYS;
    float key = float(i) * 3.0 + 10.0;
    float a = (float(i) + 0.75 * (hash(vec2(i, 1)) - 0.5)) * part + turn;
    vec2 dir = vec2(cos(a), sin(a)), across = vec2(-dir.y, dir.x);
    vec2 q = vec2(dot(p, dir), dot(p, across));
    float len = reach * (0.5 + 0.7 * hash(vec2(i, 2)));
    float bend = (hash(vec2(i, 4)) - 0.5) * 0.2 / reach;
    float v = q.y - kinks(q.x, key) - bend * q.x * q.x;
    side[j] = q.x > 0.0 ? v : 0.0;
    nearest(c, q.x, v, len * grown, mix(1.5, 0.6, clamp(q.x / len, 0.0, 1.0)), across, r, key);

    // far out, where no ring holds the glass, a ray forks and thins out
    for (int b = 0; b < 2; b++) {
      vec2 id = vec2(i, b + 20);
      float from = len * (0.34 + 0.24 * float(b) + 0.16 * hash(id));
      float blen = len * (0.12 + 0.22 * hash(id + 7.0));
      float lean = (hash(id + 11.0) < 0.5 ? -1.0 : 1.0) * (0.24 + 0.34 * hash(id + 13.0));
      vec2 start = vec2(from, kinks(from, key) + bend * from * from);
      vec2 way = vec2(cos(lean), sin(lean));
      vec2 rel = q - start;
      float u = dot(rel, way);
      // nothing drawn reaches this far from its line, and this is asked for at every pixel
      if (u < -4.0 || u > blen + 20.0 || abs(dot(rel, vec2(-way.y, way.x))) > 60.0) continue;
      float bv = dot(rel, vec2(-way.y, way.x)) - kinks(u, key + float(b) + 1.0) * 0.8;
      vec2 bdir = dir * way.x + across * way.y;
      nearest(c, u, bv, (len * grown - from) * 1.6 < blen ? (len * grown - from) * 1.6 : blen, 0.85,
              vec2(-bdir.y, bdir.x), r, key + float(b) + 1.0);
    }

    // a missing chip or two beside the ray, near the blow
    for (int b = 0; b < 2; b++) {
      vec2 id = vec2(i, b + 60);
      float along = reach * (0.03 + 0.24 * hash(id) * hash(id + 1.0) + 0.05 * float(b));
      if (hash(id + 2.0) < 0.45 || along > len * grown) continue;
      float size = 2.5 + 7.0 * hash(id + 3.0) * (1.0 - along / (reach * 0.4));
      vec2 m = q - vec2(along, kinks(along, key) + bend * along * along + (hash(id + 4.0) - 0.5) * size);
      if (dot(m, m) > 900.0) continue;
      float spin = hash(id + 5.0) * TAU;
      float shape = -1e5;
      for (int e = 0; e < 5; e++) {
        float ea = spin + float(e) * TAU / 5.0 + (hash(id + float(e)) - 0.5) * 1.1;
        shape = max(shape, dot(m, vec2(cos(ea), sin(ea))) - size * (0.22 + 0.55 * hash(id + float(e) + 8.0)));
      }
      shape += (noise(m / 2.6 + float(i)) - 0.5) * 2.4;
      c.chip = min(c.chip, shape);
    }
  }

  // rings of short straight cracks from ray to ray, close together near the blow, and the shards they cut out
  int j = side[1] > 0.0 && side[2] < 0.0 ? 1 : side[1] <= 0.0 ? 0 : 2;
  int i = (k + j - 1 + RAYS) % RAYS, o = (i + 1) % RAYS;
  float a = (float(i) + 0.75 * (hash(vec2(i, 1)) - 0.5)) * part + turn;
  float b = (float(o) + 0.75 * (hash(vec2(o, 1)) - 0.5)) * part + turn;
  float shard = 0.0;
  for (int ring = 0; ring < 6; ring++) {
    float n = float(ring);
    float base = reach * (0.032 + 0.04 * n + 0.013 * n * n);
    if (hash(vec2(i, ring + 90)) > 1.25 - n * 0.14) continue;
    // most rings are nowhere near this spot, and where their ends lie is the costly part to ask for
    if (r > base * 1.13 + 12.0) { shard = n + 1.0; continue; }
    if (r < base * 0.84 - 12.0) { if (c.facet.y == 0.0 && base < reach * grown) c.facet = vec2(hash(vec2(i, shard + 95.0)), 1.0 - n / 6.0); break; }
    float ra = base * (0.9 + 0.2 * hash(vec2(i, ring + 80)));
    float rb = base * (0.9 + 0.2 * hash(vec2(o, ring + 80)));
    if (max(ra, rb) > reach * grown) break;
    vec2 from = vec2(cos(a), sin(a)) * ra + vec2(-sin(a), cos(a)) * kinks(ra, float(i) * 3.0 + 10.0);
    vec2 to = vec2(cos(b), sin(b)) * rb + vec2(-sin(b), cos(b)) * kinks(rb, float(o) * 3.0 + 10.0);
    float long_ = length(to - from);
    vec2 dir = (to - from) / long_, across = vec2(dir.y, -dir.x);       // across points away from the blow
    float u = dot(p - from, dir), v = dot(p - from, across);
    float ends = clamp(min(u, long_ - u) / 14.0, 0.0, 1.0);
    v -= ((noise(u / 13.0 + float(i * 7 + ring)) - 0.5) * 3.0 + long_ * 0.03 * (hash(vec2(i, ring + 85)) - 0.2)) * ends;
    if (v > 0.0) shard = n + 1.0;
    else if (c.facet.y == 0.0) c.facet = vec2(hash(vec2(i, shard + 95.0)), 1.0 - n / 6.0);
    if (abs(v) < 60.0) nearest(c, u, v, long_, mix(1.1, 0.65, n / 5.0), across, r, float(i + ring * 20) + 200.0);
  }
  return c;
}
