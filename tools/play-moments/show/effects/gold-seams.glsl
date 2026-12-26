// gold that runs along the crack from the middle, swells, glints, and is gone. The same lines as crack.glsl
vec4 effect(vec2 at) {
  vec2 p = at - point;
  float len = reach * max(box.x, box.y);
  float r = length(p);
  if (r > len * 1.4) return vec4(0.0);
  Crack k = crackAt(p, len, 1.0);
  if (k.w <= 0.0 && k.chip > 8.0) return vec4(0.0);

  float run = clamp((age - 0.3) / 1.7, 0.0, 1.0);
  float front = len * 1.35 * (run * run * (3.0 - 2.0 * run));
  float behind = front - k.r;                         // how long ago, as distance, the gold came by
  float eaten = len * 1.45 * ease(leave);             // at the end it sinks away, from the middle out
  float there = smoothstep(-2.0, 3.0, behind) * smoothstep(-20.0, 20.0, k.r - eaten + (leave > 0.0 ? 0.0 : 40.0));
  vec4 c = vec4(0.0);

  // the crack itself, waiting for its gold
  if (behind < 3.0 && k.w > 0.0) {
    float line = clamp((k.w * 0.9 - k.d) / pixel + 0.5, 0.0, 1.0) * smoothstep(0.0, 0.25, age);
    c = vec4(0.1, 0.07, 0.03, line * 0.75);
    c = over(c, vec4(1.0, 0.97, 0.9, inside(abs(k.d - k.w - 0.8) - 0.6) * 0.45 * smoothstep(0.0, 0.25, age)));
  }

  float swell = 1.0 + 0.55 * exp(-pow((behind - 26.0) / 24.0, 2.0)) + 0.35 * noise(vec2(k.r / 17.0, k.key + 5.0));
  float wide = (k.w * 1.5 + 1.5) * swell * clamp(spring(behind / 90.0), 0.0, 1.15) * (1.0 - 0.6 * smoothstep(40.0, 0.0, k.r - eaten) * step(0.001, leave));
  float line = k.w > 0.0 ? clamp((wide - k.d) / pixel + 0.5, 0.0, 1.0) : 0.0;
  float pooled = inside(k.chip - 0.6);
  float gold = max(line, pooled) * there;

  // warm light it throws on the glass, and the shadow it stands in
  if (k.w > 0.0) {
    c = over(c, vec4(tone(colour, 0.25), exp(-max(k.d - wide, 0.0) / 9.0) * there * (0.2 + 0.45 * exp(-behind / 130.0))));
    c = over(c, vec4(0.12, 0.06, 0.0, exp(-max(k.d - wide, 0.0) / 2.4) * there * 0.34));
  }

  if (gold > 0.0) {
    // a rounded bead of metal: what it mirrors changes across it and along it
    float u = line >= pooled ? clamp(k.v / max(wide, 0.5), -1.0, 1.0) : (noise(at / 7.0) - 0.5) * 1.6;
    vec2 lean = line >= pooled ? k.n * u : vec2(noise(at / 6.0 + 4.0) - 0.5, noise(at / 6.0 + 9.0) - 0.5) * 1.6;
    vec3 normal = normalize(vec3(lean, sqrt(max(1.0 - dot(lean, lean), 0.06))));
    float lit = dot(normal, SUN);
    float room = noise(vec2(k.r / 23.0 + k.key * 3.1, u * 1.4 + k.r / 90.0));
    vec3 metal = mix(tone(colour, -0.85), colour, smoothstep(-0.15, 0.6, lit + room - 0.5));
    metal = mix(metal, tone(colour, 0.78), smoothstep(0.62, 0.98, lit + (room - 0.5) * 1.3));
    metal += (noise(at / 1.7) - 0.5) * 0.13;                                    // hammered leaf
    metal = mix(metal, vec3(1.0, 0.98, 0.86), glint(normal, 28.0) * 0.85);
    // a glint that travels out along the seams, twice
    float pass = (age - 2.05) / 0.85;
    if (pass > 0.0 && pass < 2.0) {
      float band = k.r - fract(pass) * len * 1.3 + (at.x - point.x + at.y - point.y) * 0.08;
      metal = mix(metal, vec3(1.0, 0.99, 0.9), exp(-band * band / 900.0) * 0.95);
    }
    metal = mix(metal, vec3(1.0, 0.93, 0.6), exp(-max(behind, 0.0) / 34.0));    // still molten at the front
    c = over(c, vec4(metal, gold));
  }

  // the drop at the head of the running gold
  if (k.w > 0.0 && run > 0.0 && run < 1.0) {
    float head = exp(-pow(behind / 9.0, 2.0)) * exp(-k.d * k.d / 30.0);
    c = over(c, vec4(1.0, 0.96, 0.75, head));
  }

  // stars that wink on the gold, and the sparks it leaves as it goes
  vec2 cell = floor(at / 46.0);
  for (int y = -1; y <= 1; y++) {
    for (int x = -1; x <= 1; x++) {
      vec2 id = cell + vec2(x, y);
      if (hash(id + 500.0) < 0.6) continue;
      vec2 pos = (id + hash2(id + 501.0)) * 46.0;
      float from = length(pos - point);
      if (from > len) continue;
      float when = hash(id + 502.0);
      float life_ = leave > 0.0 ? (ease(leave) * 1.45 * len - from) / 130.0 : (age - 1.4 - when * 2.4) / 0.55;
      if (life_ <= 0.0 || life_ >= 1.0) continue;
      // only where the star could reach this pixel, and only where there is a seam to shine from. The seam is the
      // costly part to ask for
      vec2 drift_ = leave > 0.0 ? vec2((when - 0.5) * 30.0 * life_, -26.0 * life_ + 50.0 * life_ * life_) : vec2(0.0);
      vec2 near_ = abs(at - pos - drift_);
      if (min(near_.x, near_.y) > 17.0 || max(near_.x, near_.y) > 52.0) continue;
      Crack s = crackAt(pos - point, len, 1.0);
      if (s.d > 11.0) continue;
      pos -= s.n * s.v;
      pos += drift_;
      vec2 m = at - pos;
      float size = sin(life_ * PI);
      float star = exp(-dot(m, m) / (7.0 * size + 0.5))
                 + exp(-abs(m.y) * 1.7 - abs(m.x) / (6.0 * size + 0.5)) + exp(-abs(m.x) * 1.7 - abs(m.y) / (6.0 * size + 0.5));
      c = over(c, vec4(1.0, 0.94, 0.7, clamp(star * size, 0.0, 1.0)));
    }
  }
  return c;
}
