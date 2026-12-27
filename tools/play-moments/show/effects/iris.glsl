// the black ring of an old cartoon: it sweeps in to a spot, waits, snaps shut, and opens again from there

vec4 effect(vec2 at) {
  float full = length(box) + 40.0;
  float held_ = hole * min(box.x, box.y);
  // in: fast, past the mark and back
  float come = clamp(age / 1.0, 0.0, 1.0);
  float eased = come < 0.5 ? 4.0 * come * come * come : 1.0 - pow(2.0 - 2.0 * come, 3.0) / 2.0;
  float radius = mix(full, held_, eased);
  float since = age - 1.0;
  if (since > 0.0) radius = held_ * (1.0 - 0.16 * exp(-since * 6.0) * sin(since * 15.0));

  if (leave > 0.0) {
    // a breath wider, shut with a snap, a beat of black, then open
    if (leave < 0.18) radius = held_ * (1.0 + 0.18 * sin(leave / 0.18 * PI * 0.5));
    else if (leave < 0.36) radius = held_ * 1.18 * (1.0 - easeIn((leave - 0.18) / 0.18));
    else if (leave < 0.54) radius = 0.0;
    else radius = full * easeIn((leave - 0.54) / 0.46);
  }

  vec2 m = at - point;
  float angle = atan(m.y, m.x);
  // the edge is inked by hand, a new line twelve times a second
  float drawn = floor(age * 12.0);
  float wobble = (noise(vec2(angle * 5.0 + 20.0, drawn * 3.1)) - 0.5) * 2.6 + (noise(vec2(cos(angle) * 2.0, sin(angle) * 2.0 + drawn)) - 0.5) * 2.0;
  float d = length(m) - radius - wobble * step(1.0, radius);

  vec4 c = vec4(colour, smoothstep(-1.5, 1.5, d));
  if (radius > 1.0) {
    // the lens darkens toward the ring, as old ones did
    c = over(vec4(colour, smoothstep(-radius * 0.35, 0.0, d) * 0.36 * (1.0 - step(0.54, leave))), c);
    c = over(c, vec4(1.0, 0.93, 0.8, exp(-pow((d + 2.5) / 1.6, 2.0)) * 0.28));
  }
  float grain = hash(floor(at / 2.0) + mod(drawn, 31.0) * 57.0) - 0.5;
  c.rgb += grain * 0.05 * step(0.0, d);
  // the last of it fades only when it has opened past the corners
  c.a *= 1.0 - smoothstep(0.985, 1.0, leave);
  return c;
}
