// northern lights: folded curtains of light hang over a darkened sky, their rays shimmering slowly

vec4 effect(vec2 at) {
  vec2 p = at / box;
  float on = ease(age / 2.2);
  float off = ease(leave);
  float night = sky * on * (1.0 - smoothstep(0.35, 1.0, leave)) * mix(1.0, 0.35, smoothstep(0.25, 1.1, p.y));
  vec4 c = vec4(0.012, 0.024, 0.07, night);

  // stars behind it
  vec2 cell = floor(at / 27.0);
  if (hash(cell + 1.0) > 0.86) {
    vec2 pos = (cell + 0.15 + 0.7 * hash2(cell)) * 27.0;
    float star = smoothstep(1.5, 0.2, length(at - pos)) * (0.55 + 0.45 * sin(t * (0.5 + hash(cell + 2.0)) + hash(cell + 3.0) * TAU));
    c = over(c, vec4(0.85, 0.92, 1.0, star * on * (1.0 - off) * smoothstep(0.85, 0.3, p.y)));
  }

  vec3 high = turned(colour, 0.36);
  for (int i = 2; i >= 0; i--) {
    float k = float(i);
    float x = at.x / 520.0 + k * 3.7;
    // where the curtain's foot hangs, folding as it goes
    float fold = sin(x * 2.1 + t * 0.17 + k) * 0.09 + (noise(vec2(x * 1.3, t * 0.09 + k)) - 0.5) * 0.3
               + (noise(vec2(x * 4.0, t * 0.21)) - 0.5) * 0.05;
    float foot = 0.56 - k * 0.11 + fold;
    float up = foot - p.y;
    if (up < -0.06) continue;
    // rays run up from the foot, leaning with the fold, and drift along it
    float lean = x * 62.0 + fold * 46.0 + up * 7.0 * (noise(vec2(x, t * 0.07)) - 0.5);
    float rays = noise(vec2(lean * 0.55 - t * 0.55, t * 0.13 + k)) * 0.6 + noise(vec2(lean * 1.7 + t * 0.9, t * 0.3)) * 0.4;
    float surge = smoothstep(0.2, 0.75, noise(vec2(x * 1.9 - t * 0.14, t * 0.11 + k * 5.0)));
    float tall = 0.14 + 0.36 * surge * (0.5 + rays);
    float light = smoothstep(-0.025, 0.012, up) * exp(-max(up, 0.0) / tall) * (0.3 + 1.05 * rays * rays) * (0.35 + 0.9 * surge);
    // it unrolls from one side, and climbs away as it goes
    light *= smoothstep(-0.25, 0.05, on * 1.35 - abs(p.x - (k == 1.0 ? 1.0 : 0.0))) * (1.0 - smoothstep(1.0 - off * 1.4, 1.4 - off * 1.4, max(up, 0.0) * 2.2 + 0.1));
    light *= 1.0 - k * 0.22;
    vec3 tint = mix(colour, high, smoothstep(0.04, 0.3, up));
    tint = mix(tint, vec3(0.9, 1.0, 0.92), exp(-pow((up - 0.008) / 0.02, 2.0)) * 0.65);
    c = over(c, vec4(tint, clamp(light, 0.0, 0.88)));
  }
  c.a *= 1.0 - smoothstep(0.85, 1.0, leave);
  return c;
}
