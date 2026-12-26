// one ring that spreads, as a drop in still water makes it: a swell of light and shadow, not a drawn circle
vec4 effect(vec2 at) {
  float height = 0.0, slope = 0.0;
  vec2 lean = vec2(0.0);
  int drops = int(min(many, 24.0));
  // a crowd of fast rings is stripes sweeping the screen, which flickers: each ring is fainter, and none hurries
  float faint = min(1.0, 1.4 / sqrt(float(drops)));
  float time = age * min(speed, 1.2);
  float reachPoints = reach * max(box.x, box.y);

  for (int i = 0; i < drops; i++) {
    float id = float(i);
    vec2 from = i == 0 ? point : hash2(vec2(id, 4)) * box;
    float since = time - (i == 0 ? 0.0 : id * 0.17 + hash(vec2(id, 5)) * 0.35);
    if (since <= 0.0 || since > 2.6) continue;
    float full = reachPoints * (i == 0 ? 1.0 : 0.25 + 0.35 * hash(vec2(id, 6)));
    vec2 to = at - from;
    float r = length(to);
    float front = full * (1.0 - exp(-since * 1.55));
    float back = r - front;
    if (back > 40.0) continue;
    // long waves lead, short ones trail, and every one of them stretches as it travels
    float wave = 30.0 + since * 34.0;
    float tail = exp(-max(-back, 0.0) / (wave * 0.85)) * exp(-pow(max(back, 0.0) / (wave * 0.3), 2.0))
               * smoothstep(0.0, 40.0, r);
    float phase = back / wave * TAU * (1.0 + clamp(-back / (front + 1.0), 0.0, 1.0) * 0.9)
                + (noise(to / 90.0 + id) - 0.5) * 0.7;
    float strong = exp(-since * 1.05) * smoothstep(2.6, 1.6, since) * min(1.0, 90.0 / (r + 40.0) + 0.5) * (1.0 - leave) * faint;
    float h = cos(phase) * tail * strong;
    float s = -sin(phase) * tail * strong;
    height += h;
    slope += s;
    lean += s * to / max(r, 1.0);

    // the drop itself: a small crown that falls back
    float splash = since / 0.34;
    if (splash < 1.0) {
      float crown = abs(r - 26.0 * easeOut(splash)) - 2.6 * (1.0 - splash);
      float pearl = length(to - vec2(0.0, -46.0 * sin(splash * PI))) - 5.5 * (1.0 - splash * 0.6);
      lean += (inside(crown) + inside(pearl) * 1.5) * vec2(-0.6, -0.75) * (1.0 - splash);
      height += (inside(crown) + inside(pearl)) * (1.0 - splash);
    }
  }

  float steep = length(lean);
  if (steep < 0.003 && abs(height) < 0.003) return vec4(0.0);
  vec3 normal = normalize(vec3(-lean * 1.5, 1.0));
  float lit = dot(normal, SUN) - SUN.z;
  float spark = glint(normal, 60.0) * smoothstep(0.05, 0.5, steep);
  vec4 c = lit > 0.0
    ? vec4(mix(colour, vec3(1.0), 0.55), min(lit * 1.5, 0.7))
    : vec4(tone(colour, -0.9) * 0.45, min(-lit * 0.9, 0.5));
  // the crest gathers light and the trough loses it
  c = over(c, vec4(colour, max(height, 0.0) * 0.16));
  c = over(c, vec4(1.0, 1.0, 1.0, spark * 0.95));
  return c;
}
