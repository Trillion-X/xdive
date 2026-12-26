// one light on one thing: the room dims, a lamp high up swings on, its beam hangs in the air and a pool lies under it

vec4 effect(vec2 at) {
  float come = ease(age / 0.8);
  float go = ease(leave);
  // it swings in to find its mark, overshoots and settles; at the end it swings off and narrows
  float swing = (1.0 - spring((age - 0.25) / 1.1)) * box.x * 0.34 + go * go * box.x * 0.3 + sin(t * 0.7) * 5.0;
  vec2 mark = point + vec2(-swing, 0.0);
  vec2 lamp = vec2(box.x * 0.5 + (point.x - box.x * 0.5) * 0.35, -box.y * 0.22);
  float radius = pool * (1.0 - go * 0.85) * (0.55 + 0.45 * ease((age - 0.25) / 0.7));

  // the pool: an oval, as a round beam falls on a floor seen from the front
  vec2 m = (at - mark) / vec2(radius, radius * 0.82);
  float d = length(m);
  float pool = smoothstep(1.08, 0.86, d) * ease((age - 0.2) / 0.3);

  vec2 axis = mark - lamp;
  float len = length(axis);
  vec2 dir = axis / len;
  vec2 rel = at - lamp;
  float along = dot(rel, dir);
  float across = abs(dot(rel, vec2(-dir.y, dir.x)));
  float wide = mix(14.0, radius * 0.96, clamp(along / len, 0.0, 1.0));
  float beam = smoothstep(wide * 1.12, wide * 0.55, across) * step(0.0, along) * smoothstep(len + radius * 0.5, len - radius * 0.5, along);
  float edge = exp(-pow((across - wide * 0.86) / (wide * 0.14 + 2.0), 2.0)) * step(0.0, along) * smoothstep(len + 20.0, len - radius, along);

  float dim = dark * come * (1.0 - go);
  vec4 c = vec4(vec3(0.015, 0.012, 0.03), dim * (1.0 - pool * 0.98) * (1.0 - beam * 0.22));

  // the air shows the beam: haze that drifts, brighter at its edges, with motes in it
  float haze = 0.6 + 0.4 * layers(vec3(vec2(across, along) / 90.0 - vec2(0.0, t * 0.25), t * 0.15), 3);
  float bright = come * (1.0 - go) * ease((age - 0.2) / 0.3);
  float air = (beam * 0.16 + edge * 0.1) * haze * mix(1.25, 0.65, clamp(along / len, 0.0, 1.0)) * (1.0 - pool * 0.7);
  c = over(c, vec4(colour, air * bright));
  c = over(c, vec4(colour, (exp(-d * d * 2.6) * 0.14 + exp(-pow((d - 0.93) / 0.09, 2.0)) * 0.1) * bright));
  c = over(c, vec4(colour, exp(-pow((d - 1.12) / 0.2, 2.0)) * 0.1 * bright));

  if (beam > 0.0) {
    vec2 p = at + vec2(sin(t * 0.5 + at.y / 60.0) * 11.0, t * -9.0);
    vec2 cell = floor(p / 30.0);
    if (hash(cell + 5.0) > 0.6) {
      vec2 pos = (cell + 0.25 + 0.5 * hash2(cell)) * 30.0;
      float speck = smoothstep(2.2, 0.4, length(p - pos)) * max(sin(t * 1.1 * (0.5 + hash(cell + 1.0)) + hash(cell + 2.0) * TAU), 0.0);
      c = over(c, vec4(1.0, 0.97, 0.88, speck * beam * bright * 0.8));
    }
  }
  return c;
}
