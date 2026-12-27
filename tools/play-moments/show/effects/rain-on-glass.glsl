// rain on a window: drops land and sit, the heavy ones run down in fits and starts and leave a beaded track

// where a running drop is: it hangs, gathers, then lets go
float run(float time, float key) {
  float s = time * (0.22 + 0.2 * hash(key)) + hash(key + 1.0);
  float phase = fract(s);
  float stick = phase + 0.05 * sin(phase * TAU * 4.0 + key) + 0.02 * sin(phase * TAU * 9.0);
  return floor(s) + clamp(stick * stick * (1.8 - 0.8 * stick), 0.0, 1.0);
}

vec4 effect(vec2 at) {
  float dry = ease(leave);
  float wet = min(many, 4.0);
  vec4 c = vec4(0.0);
  // the mist the drops sit in, which the runs wipe clear
  float mist = 0.07 * ease(age / 2.5) * (1.0 - dry) * (0.75 + 0.5 * noise(at / 160.0));
  float cleared = 0.0;
  vec4 runs = vec4(0.0);

  const float LANE = 92.0;
  float lane = floor(at.x / LANE);
  for (int i = -1; i <= 1; i++) {
    float key = lane + float(i) + 7.0;
    if (hash(key + 2.0) > 0.58 + 0.12 * wet) continue;
    float since = age - 0.2 - 1.2 * hash(key + 3.0);
    if (since < 0.0) continue;
    float travel = box.y + 260.0;
    float s = run(since * speed * 1.35, key);
    float y = fract(s) * travel - 80.0 + dry * dry * travel;
    float x0 = (lane + float(i) + 0.3 + 0.4 * hash(key + floor(s) * 7.0)) * LANE;
    float size = (7.0 + 6.0 * hash(key + floor(s) * 3.0)) * (1.0 - dry * 0.5);
    float wander = (noise(vec2(at.y / 58.0, key + floor(s))) - 0.5) * 26.0 + (noise(vec2(at.y / 17.0, key)) - 0.5) * 6.0;
    float headWander = (noise(vec2(y / 58.0, key + floor(s))) - 0.5) * 26.0 + (noise(vec2(y / 17.0, key)) - 0.5) * 6.0;
    float above = y - at.y;
    if (above > 0.0 && above < 380.0 && at.y > -20.0) {
      float fresh = 1.0 - above / 380.0;
      float side = abs(at.x - x0 - wander);
      float wide = size * 0.62 * (0.4 + 0.6 * fresh);
      cleared = max(cleared, smoothstep(wide + 3.0, wide - 2.0, side) * fresh);
      runs = over(runs, vec4(0.62, 0.78, 0.92, smoothstep(wide, wide * 0.3, side) * 0.1 * fresh));
      runs = over(runs, vec4(1.0, 1.0, 1.0, exp(-pow((side - wide) / 1.4, 2.0)) * 0.42 * fresh));
      // beads left along the track
      float step_ = 17.0;
      float nth = floor(at.y / step_);
      float seen = hash(vec2(nth, key + floor(s)));
      if (seen > 0.45 && above > size * 1.8) {
        float by = (nth + 0.3 + 0.4 * hash(vec2(nth, key + 1.0))) * step_;
        float bx = x0 + (noise(vec2(by / 58.0, key + floor(s))) - 0.5) * 26.0 + (noise(vec2(by / 17.0, key)) - 0.5) * 6.0;
        vec4 b = bead(at - vec2(bx + (seen - 0.7) * size, by), size * 0.34 * seen * (0.35 + 0.65 * fresh), 0.16);
        runs = over(runs, b);
      }
    }
    vec2 m = at - vec2(x0 + headWander, y);
    if (abs(m.x) < size * 2.0 && abs(m.y) < size * 2.5) {
      vec2 tear = vec2(m.x * (1.0 + 0.35 * clamp(-m.y / size, 0.0, 1.0)), m.y * (m.y < 0.0 ? 0.68 : 0.95));
      cleared = max(cleared, inside(length(tear) - size));
      runs = over(runs, vec4(0.0, 0.1, 0.2, exp(-pow(max(length(tear - vec2(1.5, 3.0)) - size, 0.0) / 3.0, 2.0)) * 0.2 * (1.0 - inside(length(tear) - size))));
      runs = over(runs, bead(tear, size, 0.14));
    }
  }
  c = vec4(0.72, 0.82, 0.92, mist * (1.0 - cleared));

  // drops that sit: many small, fewer large, each landing when its turn comes
  for (int layer = 0; layer < 2; layer++) {
    float gap = layer == 0 ? 15.0 : 47.0;
    vec2 cell = floor(at / gap);
    vec2 id = cell + float(layer) * 700.0;
    if (hash(id + 1.0) > (layer == 0 ? 0.24 : 0.2) * min(wet, 2.4)) continue;      // a drop in every cell is a grid, not rain
    float lands = hash(id + 2.0) * 3.2 / max(speed, 0.2);
    float since = age - lands;
    if (since < 0.0) continue;
    float size = gap * (layer == 0 ? 0.08 + 0.14 * hash(id + 3.0) : 0.07 + 0.16 * hash(id + 3.0) * hash(id + 4.0) + 0.02);
    // it hits flat and wide, then pulls itself round
    float hit = 1.0 + 0.6 * exp(-since * 14.0) * cos(since * 30.0);
    size *= min(since / 0.05, 1.0) * (1.0 - smoothstep(0.2 + 0.6 * hash(id + 5.0), 0.5 + 0.5 * hash(id + 5.0), leave));
    vec2 pos = (cell + 0.22 + 0.56 * hash2(id + 6.0)) * gap;
    vec2 m = (at - pos) * vec2(1.0, 1.0 + 0.1 * hash(id + 7.0));
    if (size > 0.3 && cleared < 0.5) {
      vec4 d = bead(m, size * hit, 0.12);
      if (layer == 1) c = over(c, vec4(0.0, 0.1, 0.2, smoothstep(size + 4.0, size - 1.0, length(m - vec2(1.2, 2.4))) * (1.0 - inside(length(m) - size)) * 0.22));
      c = over(c, d);
    }
  }
  c = over(c, runs);
  c.a *= 1.0 - smoothstep(0.85, 1.0, leave);
  return c;
}
