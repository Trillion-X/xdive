// a drop of ink in water: it blooms in curling fingers with dark rims, then thins to threads and is lost

vec4 effect(vec2 at) {
  vec4 c = vec4(0.0);
  int drops = int(min(many, 5.0));
  float size = reach * max(box.x, box.y);
  for (int n = 0; n < drops; n++) {
    float id = float(n);
    vec2 from = n == 0 ? point : (0.18 + 0.64 * hash2(vec2(id, 3))) * box;
    float since = age * min(speed, 2.0) - id * 0.45;     // faster, the curls flicker
    if (since <= 0.0) continue;
    float spread = size * (0.1 + 0.9 * (1.0 - exp(-since * 0.55))) + since * 5.0 + size * 0.25 * ease(leave);
    vec2 p = (at - from) / spread;
    float far = length(p);
    if (far > 1.9) continue;

    // carried backward through the swirls to find which part of the drop is here now
    float turmoil = 0.17 * (1.0 - exp(-since * 1.4)) + 0.14 * leave;
    vec2 q = p + vec2(id * 7.3, 0.0);
    float time = since * 0.11 + id;
    q += swirl(q * 1.7, time) * turmoil * 1.25;
    q += swirl(q * 3.4 + 11.0, time * 1.4) * turmoil * 0.62;
    q += swirl(q * 7.1 + 23.0, time * 1.9) * turmoil * 0.3;
    vec2 m = q - vec2(id * 7.3, 0.0);
    float r = length(m);

    float angle = atan(m.y, m.x);
    vec2 round_ = vec2(cos(angle), sin(angle));
    float finger = pow(noise(round_ * 3.6 + id * 5.0 + 9.0), 2.0) * 0.75 + pow(noise(round_ * 9.0 + id), 3.0) * 0.45;
    float edge = 0.62 + finger * (0.35 + 0.35 * min(since, 2.0));
    float threads = 1.0 - abs(noise(vec3(q * 5.5, time * 1.7)) * 2.0 - 1.0);
    threads = threads * threads * threads;
    float body = smoothstep(edge + 0.02, edge - 0.14, r);
    float rim = exp(-pow((r - edge + 0.055) / 0.04, 2.0)) * step(r, edge + 0.05);
    float cloud = layers(vec3(q * 2.6, time), 4);

    float thick = body * (0.22 + 0.75 * cloud * cloud + 0.55 * threads);
    thick += rim * (0.35 + 0.5 * threads) * (0.4 + noise(round_ * 4.0 + 2.0));
    // the heart is where it fell, and stays darkest longest
    thick += exp(-r * r * 22.0) * exp(-since * 0.5) * 1.1;
    thick *= 1.25 * exp(-since * 0.05);
    float thinning = ease(leave);
    thick = max(thick - thinning * (0.45 + 0.75 * cloud - 0.5 * threads), 0.0) * (1.0 - smoothstep(0.75, 1.0, leave));
    if (thick <= 0.003) continue;

    vec3 ink = n == 0 ? colour : turned(colour, id * 0.19);
    float alpha = 1.0 - exp(-thick * 2.1);
    vec3 tint = mix(mix(ink, vec3(1.0), 0.14), tone(ink, -0.75), smoothstep(0.25, 1.15, thick));
    c = over(c, vec4(tint, alpha * 0.93));
  }

  // the drop as it lands
  float hit = age / 0.4;
  if (hit < 1.0) {
    float r = length(at - point);
    c = over(c, vec4(tone(colour, -0.6), inside(r - 13.0 * (1.0 - hit * 0.5)) * (1.0 - hit * 0.3)));
    c = over(c, vec4(1.0, 1.0, 1.0, inside(abs(r - 14.0 - 80.0 * easeOut(hit)) - 1.6 * (1.0 - hit)) * (1.0 - hit) * 0.75));
  }
  return c;
}
