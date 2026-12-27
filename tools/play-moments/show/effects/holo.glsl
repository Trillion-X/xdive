// holographic foil laid over the desktop: its colours run as it is tilted, and it is tilted by the pointer

vec3 bow(float x) { return 0.5 + 0.5 * cos(TAU * (x + vec3(0.0, 0.33, 0.67))); }

vec4 effect(vec2 at) {
  vec2 tilt = held > 0.5 ? clamp(pointer / box - 0.5, -0.8, 0.8) : vec2(sin(t * 0.75) * 0.45, sin(t * 0.53 + 1.0) * 0.35);
  // a glare lays it on from one corner, and takes it off again
  float across = (at.x + at.y * 0.55) / (box.x + box.y * 0.55);
  float laid = ease(age / 1.2) * 1.3 - 0.15;
  float lifted = ease(leave) * 1.3 - 0.15;
  float there = smoothstep(laid + 0.02, laid - 0.1, across) * smoothstep(lifted - 0.1, lifted + 0.02, across);
  float edge = exp(-pow((across - laid + 0.03) / 0.03, 2.0)) * step(age, 1.3) + exp(-pow((across - lifted + 0.04) / 0.03, 2.0)) * step(0.001, leave);

  // the foil is not quite flat, so the bands bend
  float crumple = layers(at / 290.0 + tilt * 0.3, 3) - 0.5;
  float phase = dot(at, vec2(0.0019, 0.0012)) + tilt.x * 1.5 + tilt.y * 0.9 + crumple * 1.6;
  vec3 hue = bow(phase) * mix(vec3(1.0), colour, 0.6);
  float band = pow(0.5 + 0.5 * cos(TAU * (phase * 1.5 - tilt.y)), 3.0);

  vec4 c = vec4(mix(hue, vec3(1.0), 0.12), (0.1 + 0.24 * band) * strength * there);

  // fine grooves, as pressed into the foil
  float groove = 0.5 + 0.5 * sin((at.x - at.y) * 1.25 + crumple * 30.0);
  c = over(c, vec4(bow(phase + 0.35), groove * 0.07 * band * strength * there));

  // glitter: each flake faces its own way and lights when the tilt finds it
  vec2 cell = floor(at / 17.0);
  vec2 pos = (cell + 0.2 + 0.6 * hash2(cell)) * 17.0;
  float face = hash(cell + 4.0) * TAU + dot(tilt, vec2(hash(cell + 5.0), hash(cell + 6.0)) - 0.5) * 22.0 + t * 0.9 * hash(cell + 7.0);
  float found = pow(max(cos(face), 0.0), 6.0);
  vec2 m = at - pos;
  float size = 1.0 + 3.4 * hash(cell + 8.0) * hash(cell + 9.0);
  float flake = inside(abs(m.x) + abs(m.y) - size) + exp(-abs(m.x) * 1.8 - abs(m.y) / (size * 1.5)) + exp(-abs(m.y) * 1.8 - abs(m.x) / (size * 1.5));
  c = over(c, vec4(mix(bow(phase + hash(cell) * 0.5), vec3(1.0), 0.55), clamp(flake, 0.0, 1.0) * found * there * min(strength * 1.4, 1.0)));

  // the sheen of the room's window sliding over it
  float shine = dot(at / box - 0.5, vec2(0.83, 0.55)) - tilt.x * 1.1 - tilt.y * 0.5 + crumple * 0.14;
  float sheen = exp(-pow(shine / 0.09, 2.0)) * 0.34 + exp(-pow((shine - 0.19) / 0.022, 2.0)) * 0.26;
  c = over(c, vec4(1.0, 1.0, 1.0, sheen * strength * there));
  c = over(c, vec4(mix(bow(across * 3.0), vec3(1.0), 0.6), clamp(edge, 0.0, 1.0) * 0.32 * (1.0 - smoothstep(0.92, 1.0, leave))));
  return c;
}
