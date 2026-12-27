// One thing. m_ is its material, s_ is the hand that draws it (numbers.mjs lists both). No row is known here by name.
// d: how far inside the edge a point is, in shares of the thing. Up is -y. Light is reckoned in real light, and
// turned into screen colours at the end.
flat in vec4 way, who, when, airs, cutting, going, lean, fall;
in vec3 place;
out vec4 result;
uniform sampler2DArray small, large, largest, shapes, grains;
uniform sampler2D world, cuts, parts;
uniform float density, tint;
uniform vec3 shadowColour, shadowHow;
#ifdef PLAIN_LIGHT
#define shadowFades 0.0
#define net vec2(0.0)
#else
uniform float shadowFades;      // how much of a shadow is lost on its way
uniform vec2 net;               // sunlight through water: how bright, and its seconds
#endif

#define seconds when.x
#define pose when.y
#define size when.w
#define seed who.z
#define spot place.xy
#define room place.z

#ifdef NEVER_CUT
#define cutsNow false
#else
#define cutsNow (lean.w > 0.5 && cutting.x > 0.0005)
#endif

mat2 back;
float px;                       // one point of the glass, in shares
float far;                      // how much a surface is seen from afar: 0 near, 1 so small that its grain is noise

// A mirrored picture has its own left on the screen's right, and the light must still come from where it is.
#define mirrorX sign(way.x * way.w - way.y * way.z)
vec2 toScreenWay(vec2 v) { float c = cos(lean.z), s = sin(lean.z); v.x *= mirrorX; return vec2(c * v.x - s * v.y, s * v.x + c * v.y); }
vec2 toOwnWay(vec2 v) { float c = cos(lean.z), s = sin(lean.z); return vec2((c * v.x + s * v.y) * mirrorX, -s * v.x + c * v.y); }

vec4 shape(vec2 p, float page) { return texture(shapes, vec3(clamp(p, -0.745, 0.745) / 1.5 + 0.5, who.w + page)); }

// A page fills the screen and covers all of its box, as the screen itself does. It is shown to the point: sharp corners, and
// its own colours up to the edge.
#define isPage (who.x > 12000.0)
float inside(vec2 p) {
  if (isPage) { vec2 to = going.zw - abs(p); return min(to.x, to.y); }
  vec2 q = clamp(p, -0.745, 0.745); return shape(q, 0.0).x - length(p - q);
}

// Levels are counted for the small size. The others are finer: the large one twice, the largest as fine as the glass.
vec4 paintLayer(vec2 q, float level) {
  if (who.x > 8000.0) return textureLod(largest, vec3(q, who.x - (isPage ? 12288.0 : 8192.0)), level + log2(float(textureSize(largest, 0).x) / 512.0));
  return who.x > 4000.0 ? textureLod(large, vec3(q, who.x - 4096.0), level + 1.0) : textureLod(small, vec3(q, who.x), level);
}
vec4 paintAt(vec2 p, float blurred) {
  vec2 q = clamp(p, -going.zw, going.zw) * (isPage ? 1.0 : 508.0 / 512.0) + 0.5;
  float level = log2(512.0 * px);                    // below 0 for what is shown larger than the small size
  if (blurred > 0.0) level = max(level, 0.0) + blurred;
  vec4 c = paintLayer(q, level);
  // past the edge there is no colour, so take what the neighbourhood has
  if (c.a < 0.4) c = paintLayer(q, max(level, 2.0) + 1.0);
  if (c.a < 0.1) c = paintLayer(q, max(level, 4.0) + 1.0);
  return vec4(c.rgb / max(c.a, 0.004), c.a);
}

struct Edge { float d; vec2 out_; float along, loop, high; vec2 tilt, relief; float lines; float own; };

Edge edgeAt(vec2 p) {
  vec2 q = clamp(p, -0.745, 0.745);
  vec4 a = shape(q, 0.0), b = shape(q, 1.0), c = shape(q, 2.0);
  Edge e;
  e.d = inside(p);
  e.out_ = a.yz / max(length(a.yz), 0.001);
  e.high = a.w; e.tilt = b.xy; e.relief = b.zw;
  e.along = atan(c.y, c.x) / (2.0 * PI) + 0.5; e.loop = c.z; e.lines = c.w;
  if (isPage) {
    vec2 to = going.zw - abs(p), way_ = sign(p);
    e.out_ = to.x < to.y ? vec2(way_.x, 0.0) : vec2(0.0, way_.y);
  }
  e.own = e.d;
#ifndef ALWAYS_WHOLE
  int many = int(cutting.w);
  if (many > 2) {                                    // only a part of it: how far to the outline of that part
    float near = 9.0, turnsIn = 1.0;
    vec2 to = vec2(0.0);
    for (int i = 0; i < many; i++) {
      vec4 s = texelFetch(parts, ivec2(int(cutting.z) + i, 0), 0);
      vec2 w = p - s.xy, l = s.zw - s.xy, o = w - l * clamp(dot(w, l) / max(dot(l, l), 1e-6), 0.0, 1.0);
      float f = dot(o, o);
      if (f < near) { near = f; to = o; }
      bvec3 c3 = bvec3(p.y >= s.y, p.y < s.w, l.x * w.y > l.y * w.x);
      if (all(c3) || all(not(c3))) turnsIn = -turnsIn;
    }
    float o = sqrt(near) * -turnsIn;
    if (o < e.d) { e.d = o; e.out_ = -to / max(sqrt(near), 1e-4) * sign(o); e.tilt *= smoothstep(0.0, 0.1, o); e.high = min(e.high, max(o, 0.0) * 2.0); }
  }
#endif
  return e;
}

vec3 lightOn(vec3 n, float wrap) {
  float a = max((dot(n, mainFrom) + wrap) / (1.0 + wrap), 0.0), b = max((dot(n, secondFrom) + wrap) / (1.0 + wrap), 0.0);
  return mainColour * a + secondColour * b + mix(ground, sky, 0.5 - 0.5 * n.y);
}
vec3 mirrored(vec3 n, float dull) { return textureLod(world, n.xy * 0.48 + 0.5, clamp(dull * 5.0, 0.0, 5.0)).rgb; }
vec3 rainbowAt(float t) { return clamp(0.5 + 0.55 * cos(2.0 * PI * (t + vec3(0.0, 0.33, 0.67))), 0.0, 1.0); }
/** Bright light turns white slowly, the way film does it, and never burns out. */
vec3 settled(vec3 c) {
  float top = max(c.r, max(c.g, c.b));
  if (top <= 0.75) return c;
  float kept = 0.75 + 0.25 * (1.0 - exp(-(top - 0.75) / 0.35));
  vec3 same = c * (kept / top), each = mix(c, 0.75 + 0.25 * (1.0 - exp(-(c - 0.75) / 0.35)), step(0.75, c));
  return mix(mix(same, each, 0.6), vec3(kept), 1.0 - 1.0 / (1.0 + 0.10 * (top - kept)));
}
vec3 grainAt(vec2 g, float which, out float tone) {
  vec4 t = texture(grains, vec3(g, which));
  tone = t.a - 0.5;
  return vec3((t.gb - 0.5) * 2.0, t.r);
}

/** The net of light at the bottom of a pool, in points of the glass, so it runs over all things together. */
float netAt() {
  vec2 q = gl_FragCoord.xy / density / 260.0;
  float a = texture(grains, vec3(q + net.y * vec2(0.013, 0.021), 16.0)).a, b = texture(grains, vec3(q.yx * 0.83 - net.y * vec2(0.017, 0.011), 16.0)).a;
  return min(a, b) * 1.6 + a * b;
}

float cloudAt(vec2 p) { return texture(grains, vec3(p / 3.0, 10.0)).r; }
/** Fire and smoke: the picture's shape rises, breaks up into tongues and cools. */
vec4 gasAt(vec2 p, float d0) {
  if (d0 < -room) return vec4(0.0);
  float t = seconds * m_flow, up = 0.0, best = 0.0, all_ = 0.0;
  vec2 q = toScreenWay(p);
  vec2 slow = vec2(q.x * 3.4 + seed, q.y * 2.2 + t * 1.0), quick = vec2(q.x * 8.5 - seed, q.y * 4.2 + t * 1.9);
  float wander = cloudAt(slow) - 0.5, lick = cloudAt(quick + wander * 1.5) - 0.5, side = cloudAt(slow * 1.7 + 19.0) - 0.5;
  // Look down from here: is there something below that burns, and how far below?
  // Deep inside smoke nobody sees it rise.
  if (m_glow == 0.0 && d0 > 0.06) { best = d0; all_ = 1.0; }
  else for (int k = 0; k < 5; k++) {
    float h = float(k) * 0.08;
    vec2 from = toOwnWay(vec2((side * 1.5 + lick * 0.5) * h, h));
    float here = inside(p + from) - h * mix(0.75, 0.08, clamp(wander * 1.9 + lick * 1.1 + 0.5, 0.0, 1.0));
    float w = exp(here * 38.0);
    best += here * w; up += h * w; all_ += w;
  }
  best /= all_; up /= all_ * 0.33;
  float thick = best + lick * 0.085 + wander * 0.04;
  float body = smoothstep(-0.008 - m_soft, 0.022 + m_soft * 1.6 + 0.045 * up, thick);
  float inIt = smoothstep(-0.01, 0.05, d0);
  float heat = clamp(0.30 + thick * 4.2 - up * 0.75 + lick * 1.5, 0.0, 1.0);
  vec3 cool = toLight(colourOf(m_deep_colour)), mid = toLight(when.z >= 0.0 ? colourOf(when.z) : colourOf(m_colour)), hot = toLight(colourOf(m_edge_colour));
  vec3 c = mix(mix(cool, mid, smoothstep(0.05, 0.42, heat)), hot, smoothstep(0.55, 1.0, heat));
  // round billows, lit from the lamp's side
  float t_; vec3 puff = grainAt(q * 0.62 + vec2(seed * 0.11, t * 0.16) + vec2(side, lick) * 0.10, 10.0, t_);
  vec3 n = normalize(vec3(puff.xy * 0.40 + shape(p, 1.0).xy * 0.5, 0.75));
  vec3 lit = lightOn(n, 0.45) / max(mix(grey(lightOn(vec3(0, 0, 1), 0.45)), 1.0, tint), 0.05);
  c *= mix(lit * lit * 0.95, vec3(1.0 + 0.5 * heat * heat), m_glow);
  // the picture inside: licked by the flames, or dim behind the smoke
  vec3 own = toLight(paintAt(p, 0.0).rgb);
  own *= mix(lit, vec3(1.35, 0.72, 0.42) * (0.75 + 0.5 * wander + 0.4 * heat), m_glow);
  float covered = smoothstep(0.02, 0.30, lick + wander * 0.55 + 0.05 + 0.18 * smoothstep(0.10, 0.0, d0) + 0.22 * clamp(-q.y, -0.5, 0.5));
  c = mix(c, own, inIt * m_keep * (1.0 - covered));
  float a = body * mix(1.0, smoothstep(-0.02, 0.24, thick + 0.10 * inIt) * (0.62 + 0.7 * t_), m_clear) * (1.0 - smoothstep(0.55, 1.15, up) * mix(0.9, 0.25, m_glow));
  c = mix(c, mix(cool, mid, 0.7) * 1.15, m_glow * smoothstep(0.92, 0.45, a) * (1.0 - inIt));
  a = clamp(max(a, inIt * mix(m_keep * (1.0 - covered * 0.5), 1.0, m_glow)), 0.0, 1.0);
  if (m_glow == 0.0) {                               // smoke: soft heaps in the picture's own colours, that thin out and rise
    vec2 curl = vec2(side, wander) * 0.8;
    // bent and turned, each size another way, so that the squares the noise is made of are never seen
    vec2 at = q * 5.6 + vec2(seed * 0.7, t * 1.9); at += sin(at.yx * 1.7 + vec2(0.0, 2.0)) * 0.42; at = mat2(0.80, 0.60, -0.60, 0.80) * at;
    vec2 toward = mat2(0.80, 0.60, -0.60, 0.80) * mainFrom.xy * 0.36;
    float heap = noise(at), small_ = noise(mat2(0.5, -0.87, 0.87, 0.5) * at * 2.1 + 7.3), high_ = heap * 0.62 + small_ * 0.38, slope = heap - noise(at + toward), top = clamp(0.5 - q.y, 0.0, 1.0);
    float shade = clamp(0.52 + slope * 1.15 + (high_ - 0.5) * 1.0 + dot(shape(p, 1.0).xy, toOwnWay(mainFrom.xy)) * 0.45, 0.0, 1.1);
    float thin = smoothstep(0.50, 0.92, high_ * 0.42 + top * 0.72 + (small_ - 0.5) * 0.20);
    vec3 dyed = toLight(paintAt(p + toOwnWay(curl * (0.018 + 0.07 * top * top)), 0.8 + 2.0 * thin).rgb);
    vec3 grey_ = mix(cool, hot, shade), hue = lit / max(grey(lit), 0.05);
    dyed = mix(dyed * (0.45 + 0.85 * shade), grey_, 0.16 * shade);
    float there = smoothstep(-0.042, 0.036, d0 + (high_ - 0.5) * 0.09);
    float wisp = body * (1.0 - there) * smoothstep(1.35, 0.25, up) * (0.35 + 0.9 * high_);
    a = clamp(there * (1.0 - m_clear * thin * 0.55) + wisp, 0.0, 1.0);
    c = mix(mix(mid, hot, 0.25 + 0.5 * shade), mix(dyed, grey_, thin * (1.0 - m_keep * 0.45)), there) * mix(vec3(1.0), hue, 0.8);
  }
  if (m_sparkle > 0.0) {                             // sparks fly up, stretched by their speed, and die
    float near = smoothstep(-0.10, 0.02, inside(p + toOwnWay(vec2(0.0, 0.20))));
    for (int k = 0; k < 2; k++) {
      vec2 grid = vec2(8.0, 3.2), s = (q + vec2(side * 0.10, 0.0)) * grid + vec2(float(k) * 3.7 + seed, t * (1.1 + 0.5 * float(k)) + float(k) * 1.7), i = floor(s), r = dice2(i + 3.0);
      vec2 o = (s - i - 0.2 - 0.6 * r) / grid * size;
      float alive = step(0.7, dice(i + 8.0)) * near;
      float dot_ = smoothstep(1.5, 0.4, length(o * vec2(1.0, 0.45))) * alive * m_sparkle;
      c = mix(c, hot * 1.5, dot_); a = max(a, dot_);
    }
  }
  return vec4(toScreen(settled(c)), 1.0) * a;
}

/** How far a point still is from the line where the thing is being used up. Below 0 it is gone. */
float frontAt(vec2 p, float own, vec4 c0, vec4 c1, float rows, out float patches) {
  float cut = cutting.x;
  vec2 u = clamp(p / (going.zw * 2.0) + 0.5, 0.0, 1.0);
  if (c1.y > 0.0) u.x = (floor(u.x * c1.y) + 0.5) / c1.y;
  patches = clouds(p * c1.x + cutting.y * 3.1);
  if (rows > 0.0) {                                  // drawn: to and fro, one stroke under the other
    float y = u.y * rows + (noise(vec2(u.x * 5.0, cutting.y)) - 0.5) * 0.7 + (u.x - 0.5) * 0.5, row = floor(y);
    float along = mod(row, 2.0) < 0.5 ? u.x : 1.0 - u.x, at = (1.0 - cut) * (rows + 1.4) - 0.7;
    float ends = (at - row - along) * going.z * 2.0, side = 0.5 - abs(fract(y) - 0.5);
    // a stroke has a round end and covers a little of the row below
    return max(ends, (at - row - 1.0 + (fract(y) < 0.22 ? 1.0 : 0.0) * (1.0 - fract(y) / 0.22) - 0.0) * going.z) + (side < 0.12 ? -0.01 : 0.0);
  }
  float whole = abs(c0.x) + abs(c0.y) + c0.z + c0.w;
  float v = (abs(c0.x) * (c0.x > 0.0 ? u.x : 1.0 - u.x) + abs(c0.y) * (c0.y > 0.0 ? u.y : 1.0 - u.y)
    + c0.z * (1.0 - smoothstep(0.0, 0.3, own)) + c0.w * smoothstep(0.18, 0.82, patches)) / whole;
  if (c0.w > 0.0 && c0.z > 0.0) v = (v - 0.10) / 0.75;        // patches never use the whole range
  float steep = max(length(c0.xy) / whole, 0.35 * (c0.z * 3.0 + c0.w * c1.x * 0.6) / whole) + 0.02;
  return (1.04 - cut * 1.08 - v) / steep;
}

/** What is there at p, in shares of the thing. `tone` gets how light it is there, for the hand that draws it. */
vec4 bodyAt(vec2 p, out float tone) {
  tone = 1.0;
  vec4 c0 = vec4(0), c1 = vec4(0), c2 = vec4(0);
  float cut = cutting.x, back_side = 0.0, shaded = 1.0, char_ = 0.0, ember = 0.0, gone = 0.0, bendy = 0.0;
  bool cutNow = cutsNow;
  vec2 bow = vec2(0.0);
  float front = 9.0;
  if (cutNow) {
    int row = int(lean.w + 0.5);
    c0 = texelFetch(cuts, ivec2(0, row), 0); c1 = texelFetch(cuts, ivec2(1, row), 0); c2 = texelFetch(cuts, ivec2(2, row), 0);
    if (c2.y > 0.0) {                                // melts: long drops grow from below
      float x = p.x * 5.0 + cutting.y, drop = smoothstep(0.35, 0.8, noise(vec2(x, 1.0))) + 0.35 * noise(vec2(x * 2.3, 4.0));
      p.y -= cut * 0.34 * drop * smoothstep(-going.w, going.w, p.y);
      p.x += cut * 0.03 * sin(p.y * 14.0 + cutting.y);
    }
    if (c2.w > 0.0) {                                // crumpled: pressed together into a ball of facets
      float t_; vec3 k = grainAt(p * 0.42 + cutting.y * 0.17, 15.0, t_), k2 = grainAt(p * 0.9 + cutting.y * 0.31, 15.0, t_);
      p += (k.xy * 0.16 + k2.xy * 0.05) * cut;
      bow = (k.xy * 1.0 + k2.xy * 0.55) * min(cut * 1.6, 1.0); bendy = cut;
      shaded = 1.0 - 0.35 * cut * smoothstep(0.42, 0.62, k.z);
      back_side = step(0.62, dice(floor(vec2(k.z, k2.z) * 5.0) + cutting.y)) * step(0.3, cut);
    }
    if (c2.z > 0.0) {                                // peeled or rolled: the sheet runs round a roller that moves across it
      vec2 w = normalize(c0.xy);
      float whole = dot(going.zw, w), r = mix(0.045 + 0.04 * cut, 0.085, step(0.75, c2.z));
      float t = dot(p, w) - mix(whole + 0.01, -whole - r * 1.2, cut);
      float over = t > 0.0 ? (PI - asin(min(t / r, 1.0))) * r : PI * r - t;
      if (c2.z < 0.75) over = t > -r ? (PI - asin(clamp(t / r, -1.0, 1.0))) * r : 99.0;
      vec2 onTop = p + w * (over - t);
      float there = t < r ? inside(onTop) : -1.0;
      if (there > 0.0) { p = onTop; back_side = 1.0; bow = -w * clamp(t / r, -0.0, 1.0) * 0.9 + w * (c2.z < 0.75 ? clamp(-t / r, 0.0, 1.0) * 0.8 : smoothstep(r * 1.6, 0.0, -t) * 0.25); }
      else {
        if (t >= r) return vec4(0.0);
        shaded = 1.0 - 0.5 * smoothstep(-0.075, 0.0, there) * step(t, r * 0.99);
        if (t > 0.0) { p += w * (asin(t / r) * r - t); bow = w * t / r * 0.8; shaded *= 1.0 - 0.45 * t / r; }
      }
    }
  }

  // The hand never draws a line twice the same way, and soft stuff is pressed anew.
  float restless = max(m_boil, s_boil);
  vec2 wob = vec2(0.0);
  if (restless > 0.0 || s_line_wobble > 0.0) {
    float w = pose * 17.3 + seed;
    vec2 a = p * 5.5 + w, b = p * 17.0 - w;
    wob = (vec2(noise(a), noise(a + 31.0)) - 0.5) * 0.028 * restless + (vec2(noise(b), noise(b + 31.0)) - 0.5) * 0.012 * s_line_wobble;
    p += wob;
  }
  if (m_wobble > 0.0) {
    float t = seconds * 5.5 + seed;
    p += vec2(sin(p.y * 9.0 + t), sin(p.x * 8.0 + t * 0.83 + 1.7)) * 0.011 * m_wobble;
  }

  float grainScale = pow(max(size, 24.0) / 200.0, -0.3);     // small things get a grain that is coarser for their size
  Edge e = edgeAt(p);
  vec2 tile = (p - e.tilt * e.high * m_bulge) * grainScale + vec2(dice(vec2(seed, 1.0)), dice(vec2(seed, 2.0)));
  vec2 g = tile / max(m_grain_size, 0.01), k = tile / max(m_mark_size, 0.01) + restless * vec2(dice(vec2(pose, 3.0)), dice(vec2(pose, 4.0)));
  if (m_gas > 0.0) { vec4 c = gasAt(p, e.d); tone = grey(c.rgb); return c; }
  float d = e.d;

  if (cutNow && c2.y + c2.z + c2.w == 0.0) {         // used up: along a line, from the edge, or in patches
    float patches;
    front = frontAt(p, e.own, c0, c1, texelFetch(cuts, ivec2(3, int(lean.w + 0.5)), 0).x, patches);
    if (c2.x > 0.0) gone = 1.0 - smoothstep(-0.10, 0.16, front + (noise(p * 60.0 + cutting.y) - 0.5) * 0.12);
    else if (front < d) { d = front; e.out_ = normalize(c0.xy + e.out_ * c0.z + 1e-4); }
    if (c1.z > 0.0 || c1.w > 0.0) {
      float lick = noise(p * 26.0 + vec2(0.0, seconds * 3.0)) ;
      char_ = c1.w * smoothstep(0.17, 0.02, front + (patches - 0.5) * 0.08);
      ember = c1.z * smoothstep(0.034, 0.004, front - 0.012 * lick) * smoothstep(0.0, 0.05, cut);
    }
  }
  if (bendy > 0.0) {
    float ball = mix(0.78, 0.40, bendy) + 0.09 * (noise(p * 7.0 + cutting.y) - 0.5) - length(p);
    if (ball < d) { d = ball; e.out_ = normalize(p + 1e-4); }
    bow += p * bendy * 1.2;
  }

  // ---- its edge ----
  float fringe = 0.0, printed = 1.0, airy = 1.0;
  if (m_torn > 0.0) {
    float n1 = clouds(p * m_torn_size + seed * 3.0) - 0.5, n2 = noise(p * m_torn_size * 6.0 + seed) - 0.5, n3 = noise(p * m_torn_size * 21.0) - 0.5;
    d += m_torn * (n1 * 1.7 + n2 * 0.45 + n3 * 0.2);
    float bare = m_rim * (0.35 + 1.5 * clamp(noise(p * m_torn_size * 0.8 + 40.0 + seed) - 0.12, 0.0, 1.0));
    printed = m_rim > 0.0 ? smoothstep(-px, px, d - bare + n3 * 0.012 + n2 * 0.01) : 1.0;
    fringe = 1.0 - printed;
  } else if (m_rim > 0.0) { printed = smoothstep(-px, px, d - m_rim); fringe = 1.0 - printed; }
  float heaped = 0.0, under = 0.0;
  if (m_heap > 0.0) {                                // snow lies on what looks up, and hangs over a little
    vec2 q = toScreenWay(p);
    float looksUp = smoothstep(0.10, 0.80, dot(e.out_, toOwnWay(vec2(0.0, -1.0)))), lump = clamp((texture(grains, vec3(q.x * 1.1, seed * 0.21, 10.0)).r - 0.5) * 1.8 + 0.5, 0.0, 1.0);
    float h = m_heap * looksUp * (0.45 + 0.95 * lump), low = h * (1.15 + 1.5 * (0.5 + 0.5 * sin(lump * 9.0)));
    d += h;
    heaped = smoothstep(0.002, 0.012, h) * smoothstep(-0.006, 0.006, low + h - d);
    under = looksUp * smoothstep(0.045, 0.0, d - low - h) * (1.0 - heaped);
    bow += e.out_ * heaped * (0.75 * smoothstep(0.035, 0.0, d) - 0.55 * smoothstep(0.030, 0.0, low + h - d));
  }
  if (m_drops > 0.0 && d < 0.0 && d > -0.13) {                               // small drops beside it, that run down and are taken in again
    float many = 7.5, there = 0.70 - 0.34 * clamp(toScreenWay(p).y * 2.5, -1.0, 1.0);
    vec2 s = (toScreenWay(p) - vec2(0.0, seconds * 0.10 * m_flow / many)) * many + seed * 3.0, i = floor(s);
    if (dice(i + 33.0) > there) {
      vec2 r = dice2(i + 5.0), o = s - i - 0.3 - 0.4 * r;
      float away = inside(p - toOwnWay(o) / many), rad = (0.08 + 0.19 * r.y * r.y) * m_drops * smoothstep(-0.105, -0.07, away) * smoothstep(-0.022, -0.045, away);
      float bead = (rad - length(o * vec2(1.0, 0.86))) / many;
      if (rad > 0.02 && bead > max(d, -px)) { d = bead; e.own = bead; e.high = rad / many; e.tilt = toOwnWay(o) / rad * 0.92; e.out_ = normalize(toOwnWay(o) + 1e-4); e.lines = 1.0; e.relief = vec2(0.0); }
    }
  }
  float body_d = d + m_border;
  // Nothing of it reaches this far out: neither hairs nor dust, a glow, its cut side, a line or a flame.
  if (!cutNow && m_glow + m_tube + m_thick + s_line + s_rim + airs.y == 0.0 && body_d < -(m_fuzz + m_soft + m_strokes * 0.075 + 2.0 * px)) return vec4(0.0);
  if (m_border > 0.0) { printed = smoothstep(-px, px, d); }

  float t1 = 0.0, t2 = 0.0;
  float quiet = 1.0 - s_plain;
  vec3 bumps = m_grain > 0.5 ? grainAt(g, m_grain, t1) : vec3(0, 0, 0.5);
  vec3 marks = m_mark > 0.5 ? grainAt(k, m_mark, t2) : vec3(0, 0, 0.5);

  float ragged = m_soft > 0.0 ? (bumps.z - 0.5) * m_soft * 1.6 : 0.0;
  float cover = clamp((body_d + ragged) / px + 0.5, 0.0, 1.0);
  if (m_fuzz > 0.0) {                                // hairs that stand out past the edge, fewer the further out
    float out_ = -body_d / m_fuzz;
    float hair = smoothstep(0.0, 0.16, (m_mark > 0.5 ? marks.z : bumps.z) * 1.05 - 0.28 - out_ * 0.72);
    cover = max(cover, out_ < 1.0 ? hair * (1.0 - max(out_, 0.0)) : 0.0);
  }
  if (m_strokes > 0.0) {                             // chalk: dry strokes one way, a firmer one round it, dust that fell down
    vec2 q = toScreenWay(p + wob);
    float many = 19.0 * clamp(pow(max(size, 24.0) / 200.0, 0.3), 0.7, 1.4), hand = sin(q.x * 5.0 + seed) * 0.22 + sin(q.y * 7.0 - seed) * 0.16;
    float across = (q.x * 0.64 + q.y * 0.77) * many + hand, along = q.x * 0.77 - q.y * 0.64, row = floor(across), f = abs(fract(across) - 0.5) * 2.0;
    vec4 rub = texture(grains, vec3(along * 0.55 + seed * 0.31, across * 0.17, 10.0));
    float press = clamp((rub.a - 0.5) * 1.7 + 0.5, 0.0, 1.0), tooth = bumps.z * 0.55 + (t1 + 0.5) * 0.45;
    float ends = d + (dice(vec2(row, seed)) - 0.45) * 0.040;
    float dry = clamp((rub.r - 0.5) * 1.8 + 0.5, 0.0, 1.0);
    float laid = (0.50 + 0.42 * press + 0.95 * (dry - 0.42) - 0.42 * f * f) * smoothstep(-0.004, 0.006, ends);
    float round_ = smoothstep(0.034, 0.016, abs(d - 0.016 + (press - 0.5) * 0.012)) * (0.75 + 0.4 * press);
    float took = max(laid, round_);
    cover = clamp(smoothstep(0.26, 0.56, took * m_strokes * (0.40 + tooth)) * 0.97 + 0.16 * step(0.0, d), 0.0, 1.0) * smoothstep(-0.03, -0.022, d);
    if (d < 0.02) {
      float above = d + 0.075 * dot(e.out_, toOwnWay(vec2(0.0, 1.0))), speck = dice(floor(p * size / 1.1) + 9.0);
      cover = max(cover, smoothstep(-0.02, 0.06, above) * smoothstep(0.02, -0.01, d) * (0.10 + 0.75 * step(0.80, speck) * smoothstep(0.35, 0.65, tooth)));
    }
  }

  // ---- its colour ----
  float inset = isPage ? 0.0 : 0.014;
  vec2 where = p + bumps.xy * m_bulge * 0.02 + e.out_ * (min(e.own, inset) - inset);
  vec4 pic = paintAt(where, 0.0);
  vec3 own = toLight(clamp(pic.rgb, 0.0, 1.0));
  float veil = smoothstep(0.02, 0.05, e.own) * (1.0 - clamp(paintAt(p, 0.0).a, 0.0, 1.0));
  if (m_lit == 0.0) cover *= 1.0 - veil; else own = mix(own, vec3(0.93), veil);
  float light_ = pow(clamp(grey(own), 0.0, 1.0), 0.45);
  float asked = when.z >= 0.0 ? 1.0 : 0.0;
  vec3 stuff = toLight(asked > 0.5 ? colourOf(when.z) : m_colour >= 0.0 ? colourOf(m_colour) : vec3(1.0));
  float cover_by = asked > 0.5 ? max(m_tint, 0.88) : m_tint;
  vec3 base = mix(own, stuff * mix(1.0, 0.32 + 1.0 * light_, m_keep), cover_by);
  if (m_deep * m_clear > 0.0) {                      // seen through it: it filters the light, most where you look along its side
    float through_ = clamp(cover_by + smoothstep(0.15, 0.0, e.own) * 0.75 * m_deep, 0.0, 1.0);
    vec3 kept = own * (1.0 - m_keep * 0.25) + 0.03;
    base = mix(exp(mix(log(kept), log(stuff + 0.02), through_)), base, asked);
  }
  base = mix(vec3(grey(base)), base, 1.0 + m_vivid + s_vivid);
  base = max(base, 0.0);
  vec3 bare = toLight(m_edge_colour >= 0.0 ? colourOf(m_edge_colour) : vec3(0.97));
  if (m_brush > 0.0) {                               // ink on paper: washes for the shades, strokes for the lines, and it bleeds
    vec4 blot = texture(grains, vec3(p * 1.15 + seed * 0.17, 10.0));
    float n1 = (blot.r - 0.5) * 1.3, n2 = blot.a - 0.5, n3 = t1;
    float shades = clamp(1.12 - light_ - dot(e.tilt, toOwnWay(mainFrom.xy)) * 0.42, 0.0, 1.0);
    float v = shades * 3.0 + n1 * 1.1 + n2 * 0.22, f = fract(v), on = smoothstep(-0.010, 0.006, d + n1 * 0.03 + n3 * 0.008);
    float laid = (floor(v) + smoothstep(0.0, 0.16, f) - 0.4) * 0.30 + 0.20 * exp(-f * 9.0) * step(0.8, v);
    laid = max(laid, 0.05) * (1.0 + (t1 + n3 * 0.5) * 0.7);
    vec4 hand = texture(grains, vec3(e.along * e.loop * 0.55, seed * 0.13, 10.0));
    float pen = 0.55 + 0.9 * hand.a, hairy = bumps.z - 0.5;
    float w = 0.021 * pen, line = abs(d - 0.006 + n1 * 0.016), inner = e.lines + step(d, 0.035);
    float stroke = smoothstep(w + 0.005, w - 0.004, line + hairy * 0.010);
    stroke = max(stroke, 0.85 * smoothstep(w * 0.62 + 0.004, w * 0.62 - 0.004, inner + hairy * 0.006 + n1 * 0.008));
    float wet = 0.42 * exp(-max(line - w, 0.0) / (0.010 + 0.034 * clamp(n1 * 1.6 + 0.4 + n2 * 0.5, 0.0, 1.0)));
    float much = clamp(max(laid * on, 0.0) + stroke * 1.5 + wet, 0.0, 2.2) * m_brush;
    vec3 dye = mix(stuff, max(own * 0.55, vec3(0.012)), m_keep * (1.0 - stroke) * 0.8);
    base = toLight(m_edge_colour >= 0.0 ? colourOf(m_edge_colour) : vec3(0.97)) * pow(max(dye, vec3(0.004)), vec3(much * 0.72));
    printed = 1.0;
  }
  float plainPart = 1.0 - printed;
  base = mix(base, bare, plainPart);
  if (back_side > 0.5) base = mix(bare, base, 0.12);
  base *= 1.0 + (t1 * m_grain_stain + t2 * m_mark_stain) * 2.0 * quiet;
  if (m_heap > 0.0) {
    float lies = max(heaped, smoothstep(0.12, 0.45, dot(e.relief, toOwnWay(vec2(0.0, -1.0)))) * 0.75);
    base = mix(base * (1.0 - 0.38 * under * (1.0 - vec3(0.0, 0.25, 0.55))), bare, lies);
  }
  if (m_rime > 0.0) base = mix(base, bare, clamp(smoothstep(0.02, 0.34, t1) * m_rime + 0.55 * m_rime * smoothstep(0.05, 0.0, d) * smoothstep(0.35, 0.65, bumps.z + t1), 0.0, 1.0));
  if (m_groove > 0.0) base *= 1.0 - m_groove * smoothstep(0.016, 0.003, e.lines) * step(0.02, d) * 0.65;

  // ---- which way it looks ----
  float bevel = max(m_bevel, 0.0001), up = clamp(1.0 - max(body_d, 0.0) / bevel, 0.0, 1.0);
  vec2 tilt = e.tilt * min(m_puff + s_body, 1.0);
  tilt += e.out_ * up * step(0.0005, m_bevel) * 0.94 * (1.0 - min(length(tilt), 1.0));
  tilt += e.relief * m_relief * printed * smoothstep(0.0, 0.03, d) + bow;
  if (m_fold > 0.0) {
    // long soft drapes that hang a little askew
    mat2 hang = mat2(0.94, 0.34, -0.34, 0.94);
    vec2 along = vec2(0.62, 0.13);
    vec4 f = textureLod(grains, vec3(hang * p * along + seed * 0.07 + vec2(seconds * 0.02 * m_flow), 10.0), 4.0);
    tilt += transpose(hang) * ((f.gb - 0.5) * along) * 9.0 * m_fold;
    base *= 1.0 + (f.r - 0.5) * m_fold * 0.35;
  }
  vec2 fine = (bumps.xy * m_grain_bump * mix(1.0, 1.5, fringe) + marks.xy * m_mark_bump) * quiet;
  tilt += fine;
  float dent = 1.0;
  // stitches walk around the edge at one even step, pull the cloth in and cast a small shade
  vec3 thread = vec3(0.0); float sewn = 0.0; vec2 threadTilt = vec2(0.0);
  if (m_stitch > 0.0) {
    float many = max(3.0, floor(e.loop / m_stitch + 0.5)), u = e.along * many, f = fract(u) - 0.5, len = e.loop / many;
    float lop = (dice(vec2(floor(u), seed)) - 0.5) * 0.12;
    vec2 q = vec2(f * len, e.own - m_stitch_in + f * len * lop);
    float half_ = len * 0.31, r = m_stitch * 0.115;
    vec2 o = vec2(q.x - clamp(q.x, -half_, half_), q.y);
    float dist = length(o);
    sewn = clamp((r - dist) / px + 0.5, 0.0, 1.0) * step(0.0, e.own - m_stitch_in * 0.4)
      * smoothstep(1.6, 1.85, e.high / m_stitch_in);              // no needle goes through a part that is too small
    vec2 side = vec2(-e.out_.y, e.out_.x);
    threadTilt = (side * o.x - e.out_ * o.y) / r * 0.85;
    threadTilt += side * sin((q.x / r + q.y / r * 0.9) * 2.6) * 0.3;
    float gap = abs(q.x) - half_;
    dent = 1.0 - 0.42 * smoothstep(r * 2.6, r * 0.7, dist) * (1.0 - sewn) - 0.35 * smoothstep(r * 1.5, 0.0, length(vec2(gap, q.y))) * (1.0 - sewn);
    tilt += e.out_ * (e.own - m_stitch_in) / m_stitch * exp(-pow((e.own - m_stitch_in) / (m_stitch * 0.5), 2.0)) * 0.9;
    thread = toLight(m_thread_colour >= 0.0 ? colourOf(m_thread_colour) : vec3(0.95));
  }
  tilt = mix(tilt, threadTilt, sewn);
  base = mix(base, thread, sewn);
  tilt = toScreenWay(tilt) + vec2(lean.x, lean.y);
  float steepness = length(tilt);
  tilt *= min(1.0, 0.985 / max(steepness, 1e-3));
  vec3 n = vec3(tilt, sqrt(max(1.0 - dot(tilt, tilt), 0.0)));
  n = normalize(n);

  if (m_deep > 0.0) {                                // looked through its edge there is more of it: a dark rim, that stands on white
    float rim = max(smoothstep(0.075, 0.0, body_d) * (0.55 + 0.45 * dot(n.xy, mainFrom.xy)), smoothstep(2.2 * px * density, 0.0, body_d) * 0.9);
    base = mix(base, asked > 0.5 ? stuff * 0.30 : toLight(colourOf(m_deep_colour)), clamp(rim * m_deep, 0.0, 1.0));
  }

  // ---- light on it ----
  vec3 plain = lightOn(vec3(0, 0, 1), m_through);
  vec3 even = mix(plain, vec3(1.0), tint);
  vec3 lit = mix(plain, lightOn(n, m_through), max(m_lit, clamp(s_body * 1.2, 0.0, 1.0)));
  lit /= max(even, 0.05);
  lit *= dent * shaded;
  float hollow = mix(1.0, clamp(0.55 + bumps.z * 0.9, 0.0, 1.15), clamp(m_grain_bump * 1.6, 0.0, 0.75) * quiet);
  lit *= mix(1.0, hollow, m_lit);
  // light that goes in and comes out somewhere else: thin places glow in their own colour
  float thin = exp(-max(body_d, 0.0) * 9.0);
  if (m_through > 0.0) lit += base * m_through * (0.30 * thin + 0.35 * max(0.0, dot(n.xy, -mainFrom.xy))) * grey(mainColour) / max(grey(even), 0.2);

  float level = grey(lit), shine = mix(1.0, 0.0, clamp(s_plain * 0.6, 0.0, 1.0)) + s_shine;
  if (s_tones > 0.0) {                               // flat tones: the light goes in steps, the shade turns a little cold
    float steps = s_tones, soft_ = 0.03, v = clamp((level - 0.42) / 0.62, 0.0, 0.999) * steps;
    float q = (floor(v) + smoothstep(0.5 - soft_, 0.5 + soft_, fract(v)) ) / steps;
    q = min(q + 0.5 / steps, 1.0);
    lit = mix(vec3(0.50, 0.50, 0.66), vec3(1.06), q) * mix(vec3(1.0), lit / max(level, 0.05), 0.5);
    level = mix(0.5, 1.0, q);
  }
  vec3 c = base * lit;
  tone = level;

  // ---- what it mirrors ----
  vec3 bent = n;
  bent.xy += toScreenWay(p) * 0.42 * m_metal;         // a flat sheet still sees different parts of the room
  bent.xy *= min(1.0, 0.985 / max(length(bent.xy), 1e-3));
  float graze = pow(1.0 - n.z, 4.0);
  vec3 seenIn = mirrored(bent, m_dull) / max(mix(grey(plain), 1.0, tint), 0.12);
  if (s_tones > 0.0) seenIn = mix(seenIn, vec3(step(1.6, grey(seenIn)) * 2.6 + step(0.5, grey(seenIn)) * 0.5 + 0.28), 0.85);
  vec3 film_ = vec3(1.0);
  if (m_rainbow > 0.0) {
    float phase = n.z * 1.6 + dot(bent.xy, vec2(0.9, -0.7)) * 1.3 + t2 * 0.8 + t1 * 0.5 + dot(toScreenWay(p), vec2(0.8, 1.1)) + lean.x * 0.8 + seconds * 0.05 * m_flow;
    film_ = toLight(mix(vec3(0.72), rainbowAt(phase), mix(0.62, 1.0, m_metal)));
  }
  c *= mix(vec3(1.0), film_ * 1.2, m_rainbow * (1.0 - m_metal) * 0.8);
  if (m_metal > 0.0) {
    vec3 face = mix(base, base * (0.5 + 1.15 * film_), m_rainbow);
    float bright = grey(seenIn);
    vec3 m = 1.3 * seenIn * mix(face * mix(vec3(1.0), face, 0.75), face, smoothstep(0.1, 0.8, bright)) * mix(1.0, 0.82 + 0.3 * light_, m_keep);
    m += seenIn * graze * 0.35;
    m *= mix(0.72, 1.0, dent) * shaded * mix(1.0, hollow, 0.6);
    c = mix(c, m, m_metal);
  }
  if (net.x > 0.0) c *= 1.0 + net.x * (netAt() * 2.2 - 0.35);
  float coat = m_coat * (0.05 + 0.55 * graze) + m_mirror * (0.12 + 0.88 * graze);
  coat += s_gloss * (0.05 + 0.6 * graze) * (1.0 - m_metal);
  vec3 gloss = mirrored(n, m_metal > 0.5 ? 0.02 : mix(m_dull, 0.12, step(0.001, s_gloss) * (1.0 - m_lit))) * coat * shine * (1.0 - sewn);
  if (m_rainbow > 0.0 && m_metal < 0.5) gloss *= mix(vec3(1.0), film_ * 1.7, m_rainbow);
  if (s_tones > 0.0) gloss = vec3(step(0.16, grey(gloss)) * 0.75) * step(0.01, m_coat + m_mirror + s_gloss);
  c += gloss;
  c += m_sheen * pow(1.0 - n.z, 2.0) * (sky * 0.5 + mainColour * max(dot(n, mainFrom), 0.0) * 0.5) * mix(vec3(1.0), base * 2.0, 0.6);

  if (m_sparkle > 0.0) {
    for (int j = 0; j < 2; j++) {
      float every = max((5.0 + 6.0 * float(j)) / size, 0.026 + 0.03 * float(j));
      vec2 s = p / every + seed + float(j) * 17.0, i = floor(s), r = dice2(i), face = dice2(i + 40.0) * 2.0 - 1.0;
      vec2 o = (s - i - 0.3 - r * 0.4) * every * size;                 // points from its middle
      vec2 tip = toScreenWay(face * 0.6) + n.xy * 0.7 + lean.xy - normalize(mainFrom + vec3(0, 0, 1)).xy;
      float glint = pow(max(1.0 - length(tip) * 0.75, 0.0), 7.0) * step(0.35, dice(i + 77.0));
      float big = 0.5 + 0.6 * r.x + 0.4 * float(j), l = length(o);
      float star = exp(-l * l / (big * big * 0.5)) + 0.5 * exp(-abs(o.x * o.y) * 3.5 / big - l * 0.9 / big);
      c += star * glint * m_sparkle * 6.0 * mix(vec3(1.0), film_ * 1.5, m_rainbow) * mix(mainColour, vec3(1.0), 0.6) * step(0.004, d);
    }
  }
  c = mix(c, c * 0.05 + vec3(0.010, 0.006, 0.004), char_);

  // ---- how much of what is behind shows through ----
  float a = cover;
  vec3 glint = vec3(0.0);
  float edgeWeight = clamp(up * up * 0.55 + graze * 1.2 + pow(steepness, 3.0) * 0.4, 0.0, 1.0);
  if (m_clear > 0.0) {
    float solid = mix(1.0, mix(0.06, 0.86, edgeWeight) + 0.22 * (1.0 - light_) * m_keep, m_clear);
    solid = max(solid, sewn);
    c = (c - gloss) * mix(1.0, 0.45, m_clear * smoothstep(0.35, 1.0, edgeWeight) * (1.0 - m_through * 0.5));
    // light gathers on the side away from the lamp, as in a real drop
    float gathers = smoothstep(0.1, 0.9, dot(n.xy, -mainFrom.xy) + 0.35 * up) * m_clear;
    c += base * gathers * 0.55 * mainColour / max(grey(even), 0.3);
    // a reflection is light on top of what is behind: weak ones only add, strong ones cover
    float bright = min(grey(gloss), 1.0);
    a = cover * clamp(solid + (1.0 - solid) * (bright * bright * 0.8 + bright * 0.12), 0.0, 1.0);
    c *= solid / max(a, 0.02) * cover * (1.0 - 0.85 * smoothstep(0.35, 1.0, bright));
    glint = toScreen(settled(gloss)) * cover * (1.0 - gone) * mix(1.0, 0.75, solid);
  }
  if (m_bubbles > 0.0) {
    for (int j = 0; j < 2; j++) {
      vec2 s = p * (7.0 + 6.0 * float(j)) + seed + float(j) * 9.0, i = floor(s), r = dice2(i + 2.0);
      float rad = (0.06 + 0.16 * dice(i + 6.0)) * step(0.45, dice(i + 12.0));
      vec2 o = s - i - 0.25 - 0.5 * r;
      float l = length(o) / max(rad, 0.001);
      if (l < 1.0 && d > 0.05) {
        float ring = smoothstep(0.55, 0.95, l) * smoothstep(1.0, 0.92, l), dot_ = smoothstep(0.35, 0.1, length(o / rad - toOwnWay(mainFrom.xy) * 0.5));
        c += (ring * 0.28 + dot_ * 0.9) * m_bubbles; a = max(a, cover * (ring * 0.4 + dot_ * 0.8) * m_bubbles);
        c *= 1.0 - 0.12 * (1.0 - ring) * m_bubbles;
      }
    }
  }
  a *= 1.0 - gone;

  // ---- light it gives itself ----
  vec3 aura = vec3(0.0); float auraA = 0.0;
  if (m_tube > 0.0) {                                // a glass tube bent along the outline and the drawn lines
    float r = m_tube, line = min(abs(e.d - r * 1.5), e.d > r * 3.2 ? e.lines : 9.0);
    float core = smoothstep(r * 0.80, 0.0, line), glass = clamp((r - line) / px + 0.5, 0.0, 1.0);
    vec3 hue = asked > 0.5 ? stuff : own; float top = max(hue.r, max(hue.g, hue.b));
    hue = pow(hue / max(top, 0.05), vec3(1.7)) + 0.012;
    float on = airs.w;
    c = (hue * 1.15 + mix(hue, vec3(1.0), 0.72) * core * 1.5) * on;
    c += smoothstep(0.35, 0.0, abs(line / r - 0.55)) * 0.15;
    a = glass;
    float near = max(line - r, 0.0);
    float close = exp(-near / (r * 1.3)), wide = exp(-near / (r * 6.0));
    auraA = (0.62 * close + 0.30 * wide) * on * m_glow * smoothstep(-0.24, -0.10, e.d);
    aura = hue * 1.25;
    if (m_backing > 0.0) {                           // a dark sheet behind the tubes: they glow on white too, and light it
      float sheet = e.d + 0.055, there = clamp(sheet / px + 0.5, 0.0, 1.0) * m_backing;
      vec3 dark = vec3(0.010, 0.008, 0.020) + pic.rgb * pic.rgb * 0.10 * smoothstep(-0.01, 0.01, e.d) + vec3(0.10, 0.10, 0.14) * smoothstep(1.6 * px * density, 0.0, sheet);
      dark += hue * on * (0.40 * close + 0.12 * wide);
      float all_ = a + there * (1.0 - a);
      c = (c * a + dark * there * (1.0 - a)) / max(all_, 0.001); a = all_;
      auraA *= 0.75;
    }
  } else if (m_glow > 0.0) {
    c += base * m_glow * 1.2; auraA = exp(-max(-d, 0.0) / 0.05) * m_glow * 0.7 * (1.0 - cover); aura = base * 1.3;
  }
  if (ember > 0.0) {
    float flick = 0.72 + 0.28 * noise(p * 38.0 + vec2(0.0, seconds * 4.0));
    c = mix(c, mix(vec3(0.95, 0.09, 0.005), vec3(1.6, 0.72, 0.12), smoothstep(0.020, 0.003, front)) * flick * 1.25, ember);
  }
  if (cutNow && c1.z > 0.0 && front < 0.02 && e.own > -0.05) {
    // small flames stand on the burning line and light what is next to it
    vec2 q = toScreenWay(p);
    float lick = clouds(vec2(q.x * 13.0 + seed, q.y * 7.0 + seconds * 2.6));
    float flame = smoothstep(0.0, 0.05, lick * 0.17 + front - 0.045) * smoothstep(0.03, -0.004, front) * smoothstep(-0.05, 0.02, e.own) * smoothstep(0.0, 0.08, cut) * smoothstep(1.0, 0.9, cut);
    vec3 fire = mix(vec3(0.95, 0.13, 0.005), vec3(1.5, 0.62, 0.08), smoothstep(-0.05, 0.0, front));
    c = mix(fire, c, a); a = max(a, flame * 0.92);
  }
  if (airs.y > 0.0) {                                // lit up for a moment
    c = mix(c, c * 1.5 + 0.12, airs.y);
    float halo = exp(-max(-body_d, 0.0) / (0.07 + 0.05 * airs.y)) * airs.y * 0.6;
    if (halo > auraA) { auraA = halo * smoothstep(-0.24, -0.12, body_d); aura = mix(base, vec3(1.0, 0.93, 0.78), 0.6); }
  }
  c *= 1.0 + s_bright;
  bool asItIs = isPage && m_lit + m_metal + m_clear + m_glow + m_coat == 0.0;       // made of nothing: a white window stays white
  vec3 seen = toScreen(asItIs ? min(c, 1.0) : settled(max(c, 0.0)));

  // ---- the hand ----
  vec3 ink = s_line_colour >= 0.0 ? colourOf(s_line_colour) : vec3(0.08, 0.06, 0.09);
  if (s_pencil > 0.0) {                              // hatched in the picture's own colour, darker where it is darker
    float dark = clamp(1.10 - level * 0.62 - light_ * 0.45, 0.0, 1.0), w = 4.2 * clamp(sqrt(size / 140.0), 0.7, 1.7);
    vec2 s = spot + wob * size * 0.6 + pose * vec2(3.7, 1.9);
    float grit = texture(grains, vec3(spot / 190.0 + pose * 0.21, 14.0)).a, hand = noise(s * 0.022) * 1.6, press_ = noise(s * vec2(0.05, 0.09) + 40.0);
    float h1 = abs(fract((s.x * 0.80 + s.y * 0.60) / w + hand) - 0.5) * 2.0;
    float h2 = abs(fract((s.x * 0.92 - s.y * 0.38) / (w * 1.15) + hand + 0.4) - 0.5) * 2.0;
    float wide = clamp(dark * 1.05 + (press_ - 0.5) * 0.45, 0.10, 0.96);
    float strokes = max(smoothstep(1.0 - wide - 0.18, 1.0 - wide + 0.18, h1), smoothstep(0.45, 0.75, dark) * smoothstep(0.35, 0.7, h2));
    strokes *= mix(0.35, 1.0, smoothstep(0.1, 0.75, grit + dark * 0.3));
    vec3 lead = mix(seen * mix(vec3(1.0), seen, 0.8), ink, 0.08 + 0.3 * dark), sheet = mix(vec3(0.985, 0.975, 0.95), seen, mix(1.0, 0.16, s_paper));
    seen = mix(seen, mix(sheet, lead, clamp(strokes, 0.0, 1.0)), s_pencil);
  }
  float pen = clamp(sqrt(size / 140.0), 0.7, 1.9), strokeW = s_line * pen / size;      // a bigger drawing gets a thicker pen
  if (s_line > 0.0 && m_tube == 0.0) {
    float press = 0.72 + 0.5 * noise(vec2(e.along * e.loop * 9.0, pose + seed));
    float outer = clamp((strokeW * press - abs(body_d)) / px + 0.5, 0.0, 1.0);
    float inner = clamp((s_line_in * pen / size * press + 0.0045 - e.lines) / px + 0.5, 0.0, 1.0) * step(0.001, s_line_in) * step(strokeW, body_d) * smoothstep(45.0, 130.0, size) * cover;
    float mark = max(outer, inner);
    if (s_pencil > 0.0) mark *= mix(0.55, 1.0, texture(grains, vec3(spot / 160.0 + pose * 0.37, 14.0)).a);
    mark *= 1.0 - gone;
    seen = mix(seen, ink, mark); a = max(a, mark);
  }
  if (s_shade > 0.0) seen = mix(seen, ink, s_shade);
  if (s_film > 0.0) seen += (dice(floor(gl_FragCoord.xy / max(1.0, density)) + pose * 7.1 + 3.0) - 0.5) * s_film * 0.22;
  if (s_rim > 0.0) {                                 // a thin pale line round it and a breath of light: nothing on white, all there is on black
    float past = -body_d * size, line = clamp((past + 0.6) * density, 0.0, 1.0) * clamp((1.9 - past) * density, 0.0, 1.0) * (1.0 - gone);
    float breath = 0.30 * exp(-max(past, 0.0) / 2.6) * (1.0 - gone), more = max(line * 0.92, breath * step(0.0, past)) * s_rim;
    vec3 pale_ = vec3(0.93, 0.92, 1.0);
    seen = mix(seen, pale_, line * s_rim); 
    if (more > a) { seen = pale_; a = more; }
  }
  vec4 done = vec4(clamp(clamp(seen, 0.0, 1.0) * a + glint * (1.0 - s_shade), 0.0, 1.0), a);
  if (m_thick > 0.0 && a < 0.999) {                  // its cut side, seen a little from above
    vec2 deep = toOwnWay(normalize(vec2(0.28, 1.0))) * m_thick;
    float side = max(inside(p - deep), inside(p - deep * 0.5)) + m_border + m_torn * 0.3;
#ifndef ALWAYS_WHOLE
    if (cutting.w > 2.0) side = max(edgeAt(p - deep).d, edgeAt(p - deep * 0.5).d);
#endif
    if (cutNow) side = min(side, front + m_thick * 0.8);
    float there = clamp(side / px + 0.5, 0.0, 1.0) * (1.0 - a) * step(back_side, 0.5) * (1.0 - gone);
    float into = clamp(-body_d / m_thick, 0.0, 1.0);
    float turns = dot(toScreenWay(p), vec2(1.0, 0.25)) / m_thick * 3.6, wave = 0.5 + 0.5 * sin(turns);
    // two flat sheets, and between them one that goes up and down
    float sheets = smoothstep(0.20, 0.14, into) + smoothstep(0.80, 0.86, into);
    float folds = max(sheets, smoothstep(0.17, 0.10, abs(into - 0.22 - 0.56 * wave) / sqrt(1.0 + 1.6 * cos(turns) * cos(turns))));
    vec3 wall = mix(bare, base, 0.12) * mix(vec3(0.55), mix(vec3(0.30, 0.24, 0.19), vec3(0.98), clamp(folds, 0.0, 1.0)), m_flute) * mix(1.0, 0.86, into);
    done += vec4(toScreen(settled(wall * lightOn(normalize(vec3(0.0, 0.7, 0.5)), 0.5) / max(even, 0.05) * 1.3)), 1.0) * there;
  }
  if (auraA > 0.0) {
    float b = auraA * (1.0 - a);
    done += vec4(toScreen(settled(aura)) * b, b);
    done.rgb = min(done.rgb, vec3(1.0));
  }
  return done;
}

/** WebKit goes wrong where a point gives more light than it covers, so it always covers at least as much. */
vec4 whole(vec4 c) { c = clamp(c, 0.0, 1.0); return vec4(c.rgb, max(c.a, max(c.r, max(c.g, c.b)))) * who.y; }

void main() {
  back = mat2(way.xy, way.zw);
  px = 1.0 / (size * density);
  vec2 at = spot;
  if (s_pixel > 0.0) { px = s_pixel / size; at = (floor(spot / s_pixel) + 0.5) * s_pixel; }
  if (airs.x > 0.0) px = max(px, airs.x * 0.16);

  // Fast things leave a streak: what is behind is pulled long, in uneven strands.
  float fast = length(going.xy);
  vec2 ahead = fast > 1.0 ? going.xy / fast : vec2(1, 0);
  if (s_smear > 0.0 && fast > 60.0) {
    float long_ = fast * 0.045 * s_smear, x = dot(at, ahead), y = dot(at, vec2(-ahead.y, ahead.x)) , half_ = size * 0.38;
    float strand = noise(vec2(y / (size * 0.045), pose * 3.0 + seed)) * 0.75 + noise(vec2(y / (size * 0.16), 7.0 + pose)) * 0.5;
    float pull = long_ * strand;
    if (x < 0.0) at += ahead * (-x) * (1.0 - half_ / (half_ + pull));
  }

  vec4 behind = vec4(0.0);
  if (s_streak > 0.0 && fast > 60.0) {               // a soft streak: the same picture pulled long, thinner the further back
    float long_ = min(fast * 0.11 * s_streak, size * 2.2), x = dot(at, ahead), y = dot(at, vec2(-ahead.y, ahead.x)), start = size * 0.12, half_ = size * 0.34;
    float pull = long_ * (0.55 + 0.75 * noise(vec2(y / (size * 0.07), 7.0 + seed)));
    float past = clamp((start - x) / (half_ + pull + start), 0.0, 1.0), sharp = px, none;
    if (x < start && past < 1.0) {
      px *= 5.0;
      behind = bodyAt(back * (at + ahead * (start - x) * (1.0 - half_ / (half_ + pull))), none);
      behind *= smoothstep(0.0, 0.75, 1.0 - past) * 0.92 * smoothstep(60.0, 260.0, fast);
      px = sharp;
    }
  }

  float tone;
  vec4 c = vec4(0.0);
  vec2 here = back * at;
  float deepHere = inside(here);
  float open_ = fast * s_shutter_ms * 0.001;
  if (!cutsNow && m_gas == 0.0 && open_ <= 2.0 && deepHere < -room) { }          // nothing of it here, at most its shadow
  else if (open_ > 2.0) {                                 // a slow shutter sees the thing in several places
    c = vec4(0.0);
    float shake_ = dice(gl_FragCoord.xy) ;
    for (int i = 0; i < 9; i++) c += bodyAt(back * (at + ahead * open_ * ((float(i) + shake_) / 9.0 - 0.5)), tone);
    c /= 9.0;
  } else c = bodyAt(back * at, tone);

  c += behind * (1.0 - c.a);
  if (s_pixel > 0.0) c = c.a > 0.5 ? vec4(floor(c.rgb / c.a * 7.0 + 0.5) / 7.0, 1.0) : vec4(0.0);       // and few colours
  if (s_dots > 0.0) {                                // printed: dots of ink on paper, big where it is dark
    float w = s_dots * clamp(sqrt(size / 140.0), 0.75, 1.6); mat2 r = mat2(0.866, 0.5, -0.5, 0.866);
    vec2 q = r * spot / w, i = floor(q) + 0.5; vec2 centre = transpose(r) * i * w;
    float there; vec4 dot_ = bodyAt(back * centre, there);
    vec3 own = c.rgb / max(c.a, 0.01), of = dot_.rgb / max(dot_.a, 0.01);
    if (inside(back * centre) < 2.5 * s_line / size) of = own;                       // the outline is a line, not dots
    float dark = dot_.a > 0.2 ? clamp(1.12 - grey(of) * 1.05, 0.06, 0.92) : 0.0;
    float ring = clamp((sqrt(dark) * 0.62 - length(q - i)) * w * density + 0.5, 0.0, 1.0);
    vec3 inked = mix(of * of * 0.8, of, 0.25), sheet = mix(vec3(1.0, 0.985, 0.95), own, 0.42);
    float outline = clamp((s_line * clamp(sqrt(size / 140.0), 0.7, 1.9) / size - abs(inside(here))) / px + 0.5, 0.0, 1.0);
    c.rgb = mix(mix(sheet, inked, ring), own, outline) * c.a;
  }
  if (s_soft > 0.0) {                                // a dream: its light spills over its own edge
    vec2 p = back * at;
    vec3 near = shape(clamp(p, -0.745, 0.745), 0.0).xyz;
    float d = near.x;
    // the thing itself stays sharp: only its light parts shine, and a fine bright line parts it from its glow
    if (c.a > 0.0 && airs.x < 0.01) {
      vec3 light = paintAt(p, 3.5).rgb;
      c.rgb += (c.a - c.rgb) * light * light * s_soft * 0.30;
      c.rgb = mix(c.rgb, vec3(c.a), s_soft * 0.55 * smoothstep(2.4 / size, 0.4 / size, d) * step(0.0, d));
    }
    if (c.a < 0.99 && d > -0.20) {
      vec3 spill = mix(paintAt(p + near.yz * min(d - 0.05, 0.0), 4.5).rgb, vec3(1.0), 0.22);
      float out_ = max(-d, 0.0), much = s_soft * (0.40 * exp(-out_ / 0.030) + 0.20 * exp(-out_ / 0.085)) * smoothstep(-0.20, -0.12, d);
      c += vec4(spill, 0.90) * much * (1.0 - c.a);
    }
    c = min(c, 1.0);
  }

  c = vec4(c.rgb, max(c.a, min(max(c.r, max(c.g, c.b)), 1.0)));
  if (c.a >= 0.999 || m_shadow + s_shadow <= -1.0) { result = whole(c); return; }

  // Its shadow. Clear things let some light and colour through.
  vec2 f = back * (spot - fall.xy);
  float w = fall.z / size, d = inside(f) + m_border + m_torn * 0.2;
#ifndef ALWAYS_WHOLE
  if (cutting.w > 2.0) d = edgeAt(f).d;
#endif
  if (d < -w * (1.0 + 1.3 * shadowFades) && c.a == 0.0) { result = vec4(0.0); return; }
  if (cutsNow) {
    int row = int(lean.w + 0.5);
    vec4 c0 = texelFetch(cuts, ivec2(0, row), 0), c1 = texelFetch(cuts, ivec2(1, row), 0), c2 = texelFetch(cuts, ivec2(2, row), 0);
    float patches;
    if (c2.z > 0.0) { vec2 to = normalize(c0.xy); float whole = dot(going.zw, to); d = min(d, mix(whole + 0.01, -whole - 0.1, cutting.x) + 0.05 - dot(f, to)); }
    else if (c2.w > 0.0) d = min(d, mix(0.78, 0.40, cutting.x) - length(f));
    else if (c2.y == 0.0) d = min(d, frontAt(f, d, c0, c1, texelFetch(cuts, ivec2(3, row), 0).x, patches));
    if (c2.x > 0.0) d -= cutting.x * 0.3;
  }
  float lost = 1.0;
  if (shadowFades > 0.0) {                           // the further a shadow falls, the softer and fainter
    float way_ = clamp(-deepHere / max(length(fall.xy) / size, 0.02), 0.0, 1.0);
    w *= 1.0 + 1.3 * way_ * shadowFades; lost = 1.0 - way_ * shadowFades;
  }
  float shade = smoothstep(-w, w, d);
  shade *= shade * (3.0 - 2.0 * shade) * fall.w * lost * max(0.0, 1.0 + m_shadow + s_shadow);
  vec3 dye = shadowColour;
  if (m_clear > 0.0) {
    shade *= 1.0 - 0.45 * m_clear * smoothstep(0.0, 0.12, d);
    dye = mix(dye, toScreen(toLight(paintAt(f, 4.0).rgb)) * 0.75, 0.55 * m_clear);
  }
  if (s_shade > 0.0) shade *= 0.0;
  if (airs.x > 0.0) shade *= 1.0 - airs.x * 0.5;
  shade += (dice(gl_FragCoord.xy + 0.5) - 0.5) / 255.0 * step(0.003, shade);
  result = whole(c + vec4(dye * shade, shade) * (1.0 - c.a));
}
