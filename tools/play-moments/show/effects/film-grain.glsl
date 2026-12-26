// an old film: the leader counts down, then grain, dust, hairs and scratches in a weaving gate, and it burns out

// the figures of the countdown, as strokes. Above is up
float figure(vec2 p, int n) {
  if (n == 1) return min(toLine(p, vec2(4.0, -34.0), vec2(4.0, 34.0)), toLine(p, vec2(4.0, -34.0), vec2(-12.0, -20.0)));
  float d = 1e5;
  if (n == 2) {
    vec2 q = p - vec2(0.0, -16.0);
    d = q.y < 0.0 || q.x > 0.0 ? abs(length(q) - 18.0) : 1e5;
    if (q.y > 12.0) d = 1e5;
    return min(d, min(toLine(p, vec2(14.0, -4.0), vec2(-18.0, 34.0)), toLine(p, vec2(-18.0, 34.0), vec2(20.0, 34.0))));
  }
  vec2 top = p - vec2(0.0, -17.0), foot = p - vec2(0.0, 16.0);
  if (!(top.x < 0.0 && top.y > 0.0)) d = abs(length(top) - 16.0);
  if (!(foot.x < 0.0 && foot.y < 0.0)) d = min(d, abs(length(foot) - 18.0));
  return d;
}

vec4 effect(vec2 at) {
  // the picture jumps a little from frame to frame, eighteen a second
  float frame = floor(age * 18.0);
  vec2 weave = (vec2(noise(frame * 0.37), noise(frame * 0.53 + 9.0)) - 0.5) * 3.4;
  vec2 p = at + weave;
  float started = ease(age / 0.5);

  vec4 c = vec4(colour * 0.75, strength * 0.13 * started);
  float grain = hash(floor(at / 1.6) + vec2(mod(frame, 97.0) * 131.0, mod(frame, 89.0) * 71.0)) - 0.5;
  float clump = noise(at / 4.2 + mod(frame, 61.0) * 17.0) - 0.5;
  float n = grain * 1.15 + clump * 0.2;      // fine: coarse grain that changes this hard flickers
  c = over(c, vec4(vec3(n > 0.0 ? 1.0 : 0.0), min(abs(n) * 0.32 * strength, 0.32) * started));

  // the gate: corners fall into shade and the frame has a soft rounded edge
  vec2 half_ = box * 0.5;
  float gate = toBox(p - half_, half_ - 16.0, 46.0);
  float corner = length((p - half_) / half_);
  c = over(c, vec4(0.05, 0.03, 0.01, smoothstep(0.62, 1.38, corner) * 0.62 * strength * started));
  float open_ = easeOut(age / 0.55);
  float frameEdge = toBox(p - half_, (half_ - 16.0) * mix(0.02, 1.0, open_), 46.0 * open_);
  c = over(c, vec4(0.015, 0.01, 0.005, smoothstep(-9.0, 5.0, mix(frameEdge, gate, step(1.0, open_))) * 0.96));

  // scratches that stay a while and wander
  for (int i = 0; i < 3; i++) {
    float key = float(i) * 40.0 + floor((frame + float(i) * 11.0) / 26.0);
    if (hash(key + 1.0) > 0.65) continue;
    float x = box.x * hash(key) + (noise(at.y / 130.0 + key) - 0.5) * 9.0 + (noise(frame * 0.4 + key) - 0.5) * 16.0;
    float line = smoothstep(1.4, 0.2, abs(p.x - x)) * smoothstep(0.25, 0.6, noise(vec2(at.y / 46.0, mod(frame, 30.0) + key)));
    c = over(c, vec4(vec3(hash(key + 2.0) > 0.4 ? 1.0 : 0.05), line * 0.6 * started));
  }
  // dust and hairs, a new lot every frame
  vec2 cell = floor(at / 190.0);
  vec2 key = cell + mod(frame, 113.0) * 23.0;
  if (hash(key + 3.0) > 0.86) {
    vec2 m = at - (cell + 0.2 + 0.6 * hash2(key)) * 190.0;
    float size = 1.5 + 6.0 * hash(key + 4.0) * hash(key + 5.0);
    float blot = length(m) - size * (0.6 + 0.8 * noise(m / 2.6 + key));
    c = over(c, vec4(vec3(hash(key + 6.0) > 0.3 ? 0.04 : 0.96), inside(blot) * 0.82 * started));
  }
  if (hash(floor(frame / 3.0) + 50.0) > 0.62) {
    float k = floor(frame / 3.0);
    vec2 from = box * (0.1 + 0.8 * hash2(vec2(k, 7)));
    vec2 m = p - from;
    float u = clamp(m.x, -34.0, 34.0);
    float hair = abs(m.y - sin(u / 13.0 + k) * 11.0 - u * u / 130.0 * (hash(k) - 0.5)) - 0.7;
    c = over(c, vec4(0.03, 0.02, 0.01, inside(max(hair, abs(m.x) - 34.0)) * 0.75 * started));
  }

  // the leader: three, two, one, with a hand sweeping round
  float count = (age - 0.35) / 0.62;
  if (count > 0.0 && count < 3.0) {
    vec2 m = p - half_;
    float r = length(m);
    float seen = smoothstep(0.0, 0.3, count) * smoothstep(3.0, 2.7, count);
    float turn = fract(count);
    float a = fract(atan(m.x, -m.y) / TAU);
    // the wedge fills on one count and empties on the next, so the shade never jumps
    float wedge = mod(floor(count), 2.0) < 0.5 ? step(a, turn) : step(turn, a);
    c = over(c, vec4(0.06, 0.04, 0.02, inside(r - 132.0) * (0.34 + 0.16 * wedge) * seen));
    c = over(c, vec4(0.94, 0.9, 0.8, (inside(abs(r - 132.0) - 2.5) + inside(abs(r - 112.0) - 1.5)) * 0.85 * seen));
    c = over(c, vec4(0.94, 0.9, 0.8, inside(min(abs(m.x), abs(m.y)) - 1.0) * inside(r - 176.0) * step(78.0, r) * 0.6 * seen));
    vec2 hand = vec2(sin(turn * TAU), -cos(turn * TAU)) * 130.0;
    c = over(c, vec4(0.94, 0.9, 0.8, inside(toLine(m, vec2(0.0), hand) - 1.8) * step(66.0, r) * 0.8 * seen));
    c = over(c, vec4(0.97, 0.93, 0.84, inside(figure(m, 3 - int(count)) - 6.0) * seen));
  }

  // it catches in the gate and burns through from a few spots
  if (leave > 0.0) {
    float heat = layers(at / 190.0 + 11.0, 4);
    float near = 1.0 - min(length(at - point) / length(box), 1.0);
    float burnt = heat * 0.55 + near * 0.55 - (1.05 - leave * 1.25);
    float hole = smoothstep(0.0, 0.015, burnt);
    float rim = exp(-pow((burnt + 0.015) / 0.03, 2.0));
    float scorch = smoothstep(-0.19, -0.02, burnt);
    c = over(c, vec4(0.2, 0.06, 0.0, scorch * 0.7 * (1.0 - smoothstep(0.85, 1.0, leave))));
    c.a *= 1.0 - hole;
    c = over(c, vec4(mix(vec3(1.0, 0.42, 0.05), vec3(1.0, 0.88, 0.55), rim * rim), rim * (1.0 - smoothstep(0.82, 1.0, leave))));
    c.a *= 1.0 - smoothstep(0.9, 1.0, leave);
  }
  return c;
}
