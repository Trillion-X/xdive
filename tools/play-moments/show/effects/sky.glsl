// the sky at an hour with its weather. It arrives with the sun still on its way, and lifts away from the bottom

// overhead and horizon colour through the day
void daylight(float h, out vec3 top, out vec3 low) {
  float hours[9] = float[9](0.0, 4.5, 6.3, 8.5, 12.5, 16.5, 18.6, 20.0, 24.0);
  vec3 tops[9] = vec3[9](vec3(0.015, 0.03, 0.1), vec3(0.06, 0.08, 0.22), vec3(0.24, 0.38, 0.68), vec3(0.22, 0.52, 0.89),
    vec3(0.12, 0.45, 0.9), vec3(0.23, 0.5, 0.84), vec3(0.2, 0.24, 0.52), vec3(0.06, 0.08, 0.24), vec3(0.015, 0.03, 0.1));
  vec3 lows[9] = vec3[9](vec3(0.06, 0.1, 0.24), vec3(0.3, 0.22, 0.42), vec3(1.0, 0.66, 0.47), vec3(0.72, 0.87, 1.0),
    vec3(0.68, 0.87, 1.0), vec3(0.98, 0.85, 0.65), vec3(1.0, 0.47, 0.3), vec3(0.34, 0.18, 0.4), vec3(0.06, 0.1, 0.24));
  top = tops[0]; low = lows[0];
  for (int i = 0; i < 8; i++) {
    float k = ease((h - hours[i]) / (hours[i + 1] - hours[i]));
    if (h >= hours[i]) { top = mix(tops[i], tops[i + 1], k); low = mix(lows[i], lows[i + 1], k); }
  }
}

// heaps of cloud: broad masses that say where one is, and round lumps on lumps that make its edge
float puffs(vec2 p, int fine) {
  float sum = noise(p * 0.9) * 0.62, part = 0.19;
  p = p * 1.9 + sum;
  for (int i = 0; i < fine; i++) {
    sum += part * abs(noise(p) * 2.0 - 1.0) * 1.5; part *= 0.55;
    p = mat2(1.6, 1.2, -1.2, 1.6) * p + 7.3;
  }
  return sum;
}

vec4 effect(vec2 at) {
  float now = mod(hour - (1.0 - easeOut(enter)) * 3.0 + 24.0, 24.0);
  float grey = clamp(max(rain * 0.85, max(storm, snow * 0.6)), 0.0, 1.0);
  float night = 1.0 - smoothstep(4.8, 7.0, now) * (1.0 - smoothstep(18.4, 20.4, now));
  float v = at.y / box.y;

  vec3 top, low;
  daylight(now, top, low);
  vec3 overcast = mix(vec3(0.42, 0.47, 0.55), vec3(0.04, 0.05, 0.09), night);
  top = mix(top, overcast * 0.6, grey * 0.9);
  low = mix(low, overcast * 1.2, grey * 0.85);
  vec3 air = mix(top, low, pow(clamp(v * 1.15, 0.0, 1.0), 1.5));

  // it unrolls from the top, and leaves upward
  float edge = (noise(vec2(at.x / 210.0, age * 0.5)) - 0.5) * 0.22;
  float there = smoothstep(0.1, -0.25, v + edge - easeOut(enter) * 1.45) * (1.0 - smoothstep(-0.25, 0.1, v + edge - (1.3 - ease(leave) * 1.7)));
  there *= 1.0 - smoothstep(0.85, 1.0, leave);
  if (there <= 0.0) return vec4(0.0);
  vec4 c = vec4(air, mix(0.5, 0.08, smoothstep(0.0, 0.75, v)) + grey * 0.16 + night * 0.12);

  // sun by day, moon by night, each on its arc
  float day = clamp((now - 5.5) / 14.0, 0.0, 1.0);
  float dusk = clamp(mod(now - 19.0 + 24.0, 24.0) / 11.0, 0.0, 1.0);
  float u = night > 0.5 ? dusk : day;
  vec2 sun = vec2(box.x * (0.12 + 0.76 * u), box.y * (0.62 - 0.46 * sin(u * PI)));
  float r = length(at - sun);
  float hidden = 1.0 - grey * 0.92;
  if (night > 0.5) {
    vec2 cell = floor(at / 31.0);
    if (hash(cell + 1.0) > 0.8) {
      vec2 pos = (cell + 0.15 + 0.7 * hash2(cell)) * 31.0;
      float star = smoothstep(1.6, 0.2, length(at - pos)) * (0.6 + 0.4 * sin(t * (0.6 + hash(cell + 2.0) * 2.0) + hash(cell) * TAU));
      c = over(c, vec4(0.92, 0.95, 1.0, star * hidden * smoothstep(0.9, 0.35, v) * smoothstep(0.5, 1.0, night)));
    }
    float disc = inside(r - 34.0);
    vec2 m = (at - sun) / 34.0;
    float bright = 0.93 - 0.2 * smoothstep(0.42, 0.62, layers(m * 2.4 + 5.0, 4));
    float shadow = smoothstep(-0.12, 0.12, length(m - vec2(0.62, -0.3)) - 0.98);
    c = over(c, vec4(0.66, 0.76, 1.0, exp(-r / 80.0) * 0.4 * hidden));
    c = over(c, vec4(vec3(bright, bright, bright * 0.95) * mix(0.34, 1.0, shadow), disc * hidden * mix(0.35, 1.0, shadow)));
  } else {
    // no edge anywhere: a white heart that melts into its glow, a wide halo, and the faint ring thin cloud draws round it
    float lowness = 1.0 - sin(u * PI);
    vec3 fire_ = mix(vec3(1.0, 0.9, 0.6), vec3(1.0, 0.5, 0.2), lowness);
    float ray = noise(vec2(atan(at.y - sun.y, at.x - sun.x) * 5.0 + 30.0, t * 0.12));
    c = over(c, vec4(fire_, exp(-r / 270.0) * 0.5 * hidden));
    c = over(c, vec4(mix(fire_, vec3(1.0), 0.25), exp(-r / 95.0) * (0.5 + 0.35 * ray) * hidden));
    c = over(c, vec4(mix(fire_, vec3(1.0), 0.5), exp(-pow((r - 215.0) / 15.0, 2.0)) * 0.13 * hidden));
    c = over(c, vec4(mix(fire_, vec3(1.0, 0.99, 0.94), smoothstep(62.0, 26.0, r)), smoothstep(66.0, 18.0, r) * hidden));
  }

  // clouds, two heights of them, lit on the side toward the light
  float cover = clamp(max(clouds, grey * 0.95), 0.0, 1.0);
  float flash = 0.0;
  if (storm > 0.0) {
    float nth = floor(age / 4.6);
    float since = age - nth * 4.6 - 0.8 - hash(nth + 70.0) * 2.4;
    if (since > 0.0) flash = storm * min(since / 0.09, 1.0) * exp(-since * 3.6);
  }
  if (cover > 0.0) {
    vec3 lit = night > 0.5 ? vec3(0.3, 0.35, 0.52) : mix(vec3(1.0), low, 0.28);
    vec3 dim_ = mix(mix(top, low, 0.3), vec3(0.62, 0.63, 0.73), 0.62) * mix(1.0, 0.35, night);
    lit = mix(lit, vec3(0.45, 0.48, 0.56), grey * 0.85);
    dim_ = mix(dim_, vec3(0.13, 0.15, 0.21), grey * 0.85);
    for (int i = 1; i >= 0; i--) {
      float k = float(i);
      vec2 p = at / (300.0 - k * 120.0) + vec2(t * (0.05 - k * 0.02) * (1.0 + storm * 2.5) + k * 8.0, k * 3.0 + t * 0.006);
      p.y *= 1.45;
      float height_ = smoothstep(1.0, 0.1, v + k * 0.12);
      // the sun keeps a clear place around itself
      float body = puffs(p, 5) + height_ * 0.12 - 0.06 - exp(-r / 120.0) * 0.4 * hidden * (1.0 - night);
      float from = 0.86 - cover * 0.5 + k * 0.03;
      float thick = smoothstep(from, from + 0.13, body);
      if (thick <= 0.0) continue;
      // light comes from a coarse copy of the shape, so the heaps are round and not creased
      vec2 way = normalize(sun - at + 0.01);
      float slope = puffs(p, 3) - puffs(p + way * vec2(0.13, 0.19), 3);
      float near_ = exp(-r / (box.x * 0.3)) * hidden;
      vec3 tint = mix(dim_, lit, clamp(0.62 + slope * 3.4 - (body - from) * 0.9, 0.0, 1.0));
      // thin at the rim, so the sun behind it shines through
      tint = mix(tint, mix(low, vec3(1.0), 0.6), (1.0 - smoothstep(0.0, 0.16, body - from)) * near_);
      tint += flash * exp(-length(at - vec2(box.x * hash(floor(age / 4.6) + 71.0), box.y * 0.2)) / (box.x * 0.22)) * vec3(0.75, 0.78, 1.0);
      c = over(c, vec4(tint, thick * (0.93 - k * 0.3) * mix(0.5, 1.0, height_)));
    }
  }
  c = over(c, vec4(0.8, 0.83, 1.0, flash * 0.12));

  float slant = 0.14 + storm * 0.3 + sin(t * 0.4) * 0.03;
  if (rain > 0.0 || storm > 0.4) {
    float much = max(rain, storm * 0.8);
    for (int i = 0; i < 3; i++) {
      float k = float(i);
      vec2 p = vec2(at.x - at.y * slant, at.y - age * speed * (980.0 - k * 220.0));
      vec2 size = vec2(17.0 - k * 3.0, 96.0 - k * 18.0);
      float column = floor(p.x / size.x);
      p.y += hash(column + k * 90.0) * 700.0;
      vec2 cell = vec2(column, floor(p.y / size.y));
      if (hash(cell + k * 40.0) > much * 0.7) continue;
      vec2 f = fract(p / size);
      float line = smoothstep(1.1, 0.1, abs(f.x - 0.3 - 0.4 * hash(cell + 3.0)) * size.x) * smoothstep(0.0, 0.55, f.y) * smoothstep(0.75, 0.55, f.y);
      c = over(c, vec4(0.82, 0.89, 1.0, line * (0.6 - k * 0.15)));
      c = over(c, vec4(0.2, 0.28, 0.45, line * 0.18 * (1.0 - night)));
    }
    // where drops land along the bottom
    float column = floor(at.x / 34.0);
    float phase = age * 2.6 + hash(column + 5.0);
    vec2 pos = vec2((column + 0.2 + 0.6 * hash(column + floor(phase) * 13.0)) * 34.0, box.y - 5.0);
    float life_ = fract(phase);
    float ring = abs(length((at - pos) * vec2(1.0, 3.2)) - 2.0 - 14.0 * life_) - 0.9;
    if (hash(column + floor(phase) * 7.0) < much) c = over(c, vec4(0.86, 0.92, 1.0, inside(ring) * (1.0 - life_) * 0.8 * step(at.y, box.y - 3.0)));
  }

  if (snow > 0.0) {
    for (int i = 0; i < 4; i++) {
      float k = float(i);
      float gap = 118.0 - k * 24.0;
      vec2 p = at - vec2(sin(age * 0.6 + k * 2.0 + at.y / 170.0) * 22.0 + age * storm * 90.0, age * speed * (64.0 - k * 10.0));
      vec2 cell = floor(p / gap);
      if (hash(cell + k * 60.0 + 2.0) > snow * 0.85) continue;
      vec2 pos = (cell + 0.2 + 0.6 * hash2(cell + k * 60.0)) * gap + vec2(sin(age * (0.7 + hash(cell)) + hash(cell + 1.0) * TAU) * gap * 0.13, 0.0);
      float size = (4.6 - k) * (0.6 + 0.7 * hash(cell + 9.0));
      float d = length(p - pos);
      float soft = i == 0 ? size * 0.7 : 0.8;
      c = over(c, vec4(0.35, 0.45, 0.65, smoothstep(size + soft + 1.4, size - soft, d) * 0.16 * (1.0 - night)));
      c = over(c, vec4(0.98, 0.99, 1.0, smoothstep(size + soft, size - soft, d) * (i == 0 ? 0.72 : 0.95 - k * 0.14)));
    }
  }
  c.a *= there;
  return c;
}
