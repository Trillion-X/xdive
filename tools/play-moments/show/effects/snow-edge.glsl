// snow falls and settles along the bottom into soft drifts, and at the end a wind picks it up and carries it off

// how deep the snow lies at x
float drift(float x, float key) {
  float grown = 0.12 + 0.88 * easeOut(age / max(span > 0.0 ? span * 0.65 : 7.0, 1.0) * max(speed, 0.2));
  float shape = 0.45 + noise(vec2(x / 260.0, key)) * 0.75 + noise(vec2(x / 81.0, key + 3.0)) * 0.25 + noise(vec2(x / 19.0, key + 5.0)) * 0.05;
  // it banks up in the corners
  shape += 0.7 * exp(-min(x, box.x - x) / 150.0);
  float wind = leave * 1.5 * box.x;
  float left = 1.0 - smoothstep(-260.0, 60.0, wind - x - noise(vec2(x / 90.0, 9.0)) * 160.0);
  // however much is asked for, it stays a drift along the bottom and never a wall over the screen
  return min(deep * min(sqrt(many), 2.0), 0.35) * box.y * shape * grown * left * ease(age / 1.4);
}

// a six-armed flake
float flake(vec2 m, float size, float spin) {
  float a = mod(atan(m.y, m.x) + spin, TAU / 6.0) - TAU / 12.0;
  vec2 q = vec2(cos(a), abs(sin(a))) * length(m);
  float arm = toLine(q, vec2(0.0), vec2(size, 0.0)) - size * 0.09;
  float twig = toLine(q, vec2(size * 0.5, 0.0), vec2(size * 0.75, size * 0.26)) - size * 0.07;
  return min(arm, twig);
}

vec4 effect(vec2 at) {
  vec4 c = vec4(0.0);
  float wind = ease(leave * 2.0);
  float up = box.y - at.y;

  // two banks, the far one higher and bluer
  for (int i = 0; i < 2; i++) {
    float near = float(i);
    float key = 2.0 + near * 11.0;
    float h = drift(at.x, key) * mix(1.25, 1.0, near);
    if (up > h + 14.0 || h < 0.5) continue;
    float slope = (drift(at.x + 6.0, key) - drift(at.x - 6.0, key)) / 12.0;
    float under = h - up;                      // below 0 in the air
    float body = clamp(under / 1.6 + 0.5, 0.0, 1.0);
    // the lie of the top shades only the snow near it, or a deep bank is striped to the floor
    vec3 normal = normalize(vec3(-slope * 0.9 * exp(-max(under, 0.0) / 46.0), -1.0 + clamp(under / 26.0, 0.0, 0.75), 0.55));
    float lit = clamp(dot(normal, SUN) * 0.9 + 0.22 + (noise(at / vec2(70.0, 26.0) + key) - 0.5) * 0.35, 0.0, 1.0);
    vec3 white = mix(colour * vec3(0.66, 0.76, 0.93), vec3(1.0), lit);
    white = mix(white, colour * vec3(0.62, 0.72, 0.9), (1.0 - near) * 0.45 + smoothstep(10.0, 90.0, under) * 0.3);
    white += (noise(at / 2.6) - 0.5) * 0.07;
    // the shadow one bank throws on what is behind it
    c = over(c, vec4(0.2, 0.3, 0.52, exp(-max(-under, 0.0) / 5.0) * 0.22 * (1.0 - body) * min(h / 10.0, 1.0)));
    c = over(c, vec4(white, body * mix(0.88, 0.97, near)));
    c = over(c, vec4(1.0, 1.0, 1.0, exp(-pow((under - 1.8) / 1.6, 2.0)) * 0.85));
    // crystals that wink
    vec2 cell = floor(at / 13.0);
    vec2 pos = (cell + 0.2 + 0.6 * hash2(cell + key)) * 13.0;
    float wink = pow(max(sin(t * (0.8 + hash(cell + 2.0)) + hash(cell + 3.0) * TAU), 0.0), 6.0);
    if (hash(cell + key + 4.0) > 0.7 && under > 3.0) {
      vec2 m = at - pos;
      float star = exp(-dot(m, m) / 1.6) + exp(-abs(m.x) * 2.0 - abs(m.y) / 2.4) + exp(-abs(m.y) * 2.0 - abs(m.x) / 2.4);
      c = over(c, vec4(1.0, 1.0, 1.0, clamp(star * wink, 0.0, 1.0)));
    }
  }

  // powder torn off the drift by the wind
  if (leave > 0.0) {
    float front = leave * 1.5 * box.x - 100.0;
    float along = front - at.x;
    float band = exp(-pow(along / 280.0, 2.0)) * smoothstep(deep * box.y * 4.0, 0.0, up);
    float streak = layers(vec2((at.x - age * 900.0) / 120.0, (at.y + (at.x - age * 900.0) * 0.12) / 22.0), 4);
    c = over(c, vec4(0.96, 0.98, 1.0, band * smoothstep(0.42, 0.75, streak) * 0.85 * (1.0 - smoothstep(0.85, 1.0, leave))));
  }

  // the snow still in the air
  float fade = 1.0 - smoothstep(0.55, 0.95, leave);
  for (int i = 0; i < 4; i++) {
    float k = float(i);
    float gap = i == 3 ? 260.0 : 130.0 - k * 30.0;
    float fall = i == 3 ? 130.0 : 74.0 - k * 14.0;
    vec2 p = at - vec2(sin(age * 0.55 + k * 2.1 + at.y / 190.0) * 24.0 + wind * age * 260.0, t * fall);
    vec2 cell = floor(p / gap);
    vec2 id = cell + k * 80.0;
    if (hash(id + 1.0) > 0.62) continue;
    vec2 pos = (cell + 0.25 + 0.5 * hash2(id)) * gap + vec2(sin(age * (0.6 + hash(id + 2.0)) + hash(id + 3.0) * TAU) * gap * 0.12, 0.0);
    // nothing falls before its turn
    if (at.y > age * fall * 2.6 + 30.0) continue;
    vec2 m = p - pos;
    float size = i == 3 ? 9.0 + 7.0 * hash(id + 4.0) : (4.2 - k * 1.1) * (0.7 + 0.6 * hash(id + 4.0));
    float d = i == 3 ? flake(m, size, age * (hash(id + 5.0) - 0.5) * 2.0) : length(m) - size;
    float soft = i == 0 ? size * 0.6 : 0.6;
    float shown = smoothstep(soft, -soft, d) * fade;
    c = over(c, vec4(0.3, 0.42, 0.66, smoothstep(soft + 2.6, -soft, d) * 0.2 * fade));
    c = over(c, vec4(0.98, 0.99, 1.0, shown * (i == 0 ? 0.8 : 0.96 - k * 0.1)));
    if (i == 3) c = over(c, vec4(1.0, 1.0, 1.0, exp(-dot(m, m) / (size * size * 0.35)) * 0.4 * fade));
  }
  c.a *= 1.0 - smoothstep(0.9, 1.0, leave);
  return c;
}
