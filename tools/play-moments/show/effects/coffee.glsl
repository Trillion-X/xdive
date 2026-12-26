// coffee spilled along the top: it sheets, finds runs, creeps down them, and dries to brown rings

float soft(float a, float b, float k) {
  float h = clamp(0.5 + 0.5 * (b - a) / k, 0.0, 1.0);
  return mix(b, a, h) - k * h * (1.0 - h);
}

// distance to the edge of the wet, below 0 inside it
float wet(vec2 p) {
  float deep = box.y * reach;
  float fall = easeOut(age / 0.7);
  float lip = deep * 0.16 * (0.5 + noise(p.x / 130.0) * 1.1 + noise(p.x / 37.0) * 0.35) * (0.75 + 0.25 * easeOut(t / 5.0));
  float d = p.y - lip * fall + (1.0 - fall) * 40.0;

  const float GAP = 96.0;
  float here = floor(p.x / GAP);
  for (int i = -1; i <= 1; i++) {
    float id = here + float(i);
    if (hash(id + 3.0) < 0.25) continue;
    float x0 = (id + 0.2 + 0.6 * hash(id)) * GAP;
    float go = max(t - 0.25 - 1.3 * hash(id + 1.0), 0.0) * (0.22 + 0.35 * hash(id + 2.0));
    // a run sticks, gathers and slips again
    go += 0.022 * sin(go * 22.0 + id);
    float len = deep * (0.3 + 0.95 * hash(id + 4.0) * hash(id + 6.0) + 0.1) * (1.0 - exp(-go * 2.2));
    if (len < 4.0) continue;
    float head = lip * 0.6 + len;
    float wide = 4.5 + 9.0 * hash(id + 5.0);
    float y = min(p.y, head);
    float x = x0 + (noise(vec2(y / 47.0, id)) - 0.5) * 26.0 + (noise(vec2(y / 13.0, id + 9.0)) - 0.5) * 4.0;
    float along = clamp(y / head, 0.0, 1.0);
    float neck = wide * (0.62 + 0.9 * pow(1.0 - along, 3.0) + 0.3 * pow(along, 6.0));
    float run = p.y < head ? abs(p.x - x) - neck : length(vec2(p.x - x, (p.y - head) * 0.85)) - neck;
    // the drop that hangs at its end
    run = soft(run, length(vec2(p.x - x, (p.y - head + wide * 0.4) * 0.8)) - wide * 1.12, 7.0);
    d = soft(d, run, 22.0);
  }

  // what splashed off when it hit
  vec2 cell = floor(p / 46.0);
  vec2 pos = (cell + 0.15 + 0.7 * hash2(cell)) * 46.0;
  float below = pos.y - lip;
  if (below > 14.0 && below < 190.0 && hash(cell + 8.0) > 0.45 + below / 340.0) {
    float size = (1.5 + 8.0 * hash(cell + 9.0) * hash(cell + 10.0)) * easeOut((age - 0.1 - below / 900.0) / 0.12);
    if (size > 0.3) d = min(d, length((p - pos) * vec2(1.0, 0.85)) - size);
  }
  return d + (noise(p / 7.0) - 0.5) * 1.6;
}

vec4 effect(vec2 at) {
  if (at.y > box.y * reach * 1.6 + 200.0) return vec4(0.0);
  float d = wet(at);
  if (d > 14.0) return vec4(0.0);
  vec2 slope = vec2(wet(at + vec2(2.0, 0.0)) - d, wet(at + vec2(0.0, 2.0)) - d) / 2.0;
  float dry = ease(leave * 1.5);
  float fade = 1.0 - smoothstep(0.6, 1.0, leave);
  float body = inside(d);

  // a domed skin: flat in the middle of a pool, round at its edge
  float high = clamp(-d / 9.0, 0.0, 1.0);
  vec3 normal = normalize(vec3(slope * (1.0 - high) * (1.0 - high) * 2.2, 0.5 + high * high));
  float swirl = layers(vec3(at / 60.0 + vec2(0.0, -t * 0.12), t * 0.08), 4);
  float thin = smoothstep(14.0, 0.0, -d);

  // thin coffee is amber and you see through it, deep coffee is nearly black
  vec3 brew = mix(tone(colour, -0.7), tone(colour, 0.05), smoothstep(0.35, 0.75, swirl));
  brew = mix(brew, tone(colour, 0.3), thin * 0.5);
  float alpha = mix(0.9, 0.66, thin) * (0.92 + 0.16 * swirl);
  // dark rim where the grounds gather
  float rim = exp(-pow((d + 2.2) / 1.9, 2.0));
  brew = mix(brew, tone(colour, -0.85), rim * 0.85);
  alpha = max(alpha, rim * 0.93);

  // it dries from the middle out and leaves the ring
  brew = mix(brew, mix(colour, vec3(0.75, 0.55, 0.3), 0.2), dry * (1.0 - rim));
  alpha *= 1.0 - dry * (1.0 - rim) * (0.86 - 0.14 * swirl);
  vec4 c = vec4(brew, alpha * body);

  float shine = 1.0 - dry;
  c = over(c, vec4(1.0, 0.96, 0.9, glint(normal, 34.0) * body * shine * smoothstep(0.02, 0.2, length(normal.xy)) * 0.95));
  c = over(c, vec4(1.0, 0.85, 0.65, body * shine * exp(-pow((d + 6.0) / 2.6, 2.0)) * max(dot(slope, -SUN.xy), 0.0) * 0.6));
  // the shadow of its thickness on the glass
  c = over(vec4(0.1, 0.05, 0.0, (1.0 - body) * exp(-max(wet(at - vec2(3.0, 4.0)), 0.0) / 3.0) * 0.28 * shine), c);
  c.a *= fade * (1.0 - wipedAt(at));
  return c;
}
