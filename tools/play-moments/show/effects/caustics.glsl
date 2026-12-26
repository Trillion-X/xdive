// light on the floor of a pool: a net of bright lines that focuses, wanders for ever and blurs away again

// how close to a border between two drifting cells. Every point swings at its own pace, so it never comes round
float net(vec2 p, float time) {
  vec2 i = floor(p), f = p - i;
  float a = 8.0, b = 8.0;
  for (int y = -1; y <= 1; y++) {
    for (int x = -1; x <= 1; x++) {
      vec2 cell = i + vec2(x, y);
      vec2 h = hash2(cell);
      vec2 point_ = vec2(x, y) + 0.5 + 0.42 * sin(time * (0.55 + 0.8 * h) + h.yx * TAU);
      float d = length(point_ - f);
      if (d < a) { b = a; a = d; } else if (d < b) b = d;
    }
  }
  return b - a;
}

vec4 effect(vec2 at) {
  float focus = ease(enter) * (1.0 - ease(leave));
  // it arrives as a swell from the point it was dropped on
  float far = length(at - point) / (length(box) + 1.0);
  float come = smoothstep(far - 0.18, far + 0.02, enter * 1.25) * (1.0 - smoothstep(1.0 - far - 0.25, 1.0 - far, leave * 1.2 - 0.2));
  if (come <= 0.0) return vec4(0.0);

  vec2 p = at / (120.0 * net_size);
  p += (vec2(noise(vec3(p * 0.7, t * 0.21)), noise(vec3(p * 0.7 + 17.0, t * 0.21))) - 0.5) * 1.5;
  p += vec2(t * 0.045, t * 0.028);
  float soft = mix(0.5, 0.13, focus);
  vec3 lines = vec3(0.0);
  // each colour of light bends a little differently
  for (int i = 0; i < 3; i++) {
    float shift = (float(i) - 1.0) * (0.018 + 0.05 * (1.0 - focus));
    float one = net(p + shift, t * 0.7);
    float two = net(p * 1.63 + 5.2 - shift, t * 0.9 + 4.0);
    float l = pow(clamp(1.0 - one / soft, 0.0, 1.0), 2.4) * 0.8 + pow(clamp(1.0 - two / (soft * 1.25), 0.0, 1.0), 3.0) * 0.45
            + pow(clamp(1.0 - max(one, two) / (soft * 1.7), 0.0, 1.0), 2.0) * 0.55;
    lines[i] = l;
  }
  float pool = noise(vec3(at / 420.0, t * 0.12));
  float light = dot(lines, vec3(1.0 / 3.0)) * (0.55 + 0.9 * pool);

  // the water itself, so the light has something to stand out from
  vec4 c = vec4(tone(colour, -0.45), (0.15 + 0.12 * (1.0 - pool)) * come);
  vec3 ray = mix(vec3(0.82, 1.0, 0.98), lines / max(max(lines.r, max(lines.g, lines.b)), 0.001), 0.3);
  c = over(c, vec4(ray, clamp(light, 0.0, 1.0) * 0.7 * come * (0.35 + 0.65 * focus)));
  return c;
}
