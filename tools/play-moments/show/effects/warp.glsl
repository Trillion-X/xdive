// the room bends around one spot. It can't move what is behind, so it lights it as if it had been drawn in like cloth:
// folds that wind toward the pull, rings of light and shadow that crowd together, and the light they gather at the rim

float R, spin;

// how deep the room lies here
float deep(vec2 m) {
  float u = length(m) / R;
  float a = atan(m.y, m.x);
  float wound = a + 2.6 / (u + 0.42) + spin;
  float pull = exp(-u * 0.95);
  float folds = sin(wound * 5.0 + 1.3 * sin(wound * 2.0 + 1.0)) * 0.62 + sin(wound * 11.0 + 2.0) * 0.2;
  float rings = cos(9.5 * log(u + 0.22) + 0.6 * sin(a - spin));
  return R * (-0.86 / (1.0 + u * u * 1.5) + folds * 0.085 * pull * smoothstep(0.12, 0.7, u) + rings * 0.075 * exp(-u * 0.55));
}

vec4 effect(vec2 at) {
  float time = age * min(speed, 1.0);
  float grow = min(spring(age / 0.9), 1.12) * (1.0 - easeIn(leave / 0.7));
  R = bend * grow;
  spin = time * 0.2;
  vec4 c = vec4(0.0);
  vec2 m = at - point;
  float r = length(m);

  // when it lets go, one ring runs out
  if (leave > 0.55) {
    float go = (leave - 0.55) / 0.45;
    float ring = r - easeOut(go) * length(box) * 0.8;
    c = vec4(mix(colour, vec3(1.0), 0.6), exp(-pow(ring / 22.0, 2.0)) * (1.0 - go) * 0.5);
    c = over(c, vec4(0.02, 0.0, 0.08, exp(-pow((ring + 38.0) / 26.0, 2.0)) * (1.0 - go) * 0.34));
  }
  if (R < 1.0) return c;
  float u = r / R;
  if (u > 5.0) return c;

  float here = deep(m);
  vec2 slope = vec2(deep(m + vec2(1.5, 0.0)) - here, deep(m + vec2(0.0, 1.5)) - here) / 1.5;
  vec3 normal = normalize(vec3(-slope, 0.75));
  float lit = dot(normal, SUN) - SUN.z;
  float fade = smoothstep(5.0, 1.6, u) * min(grow, 1.0);

  // what faces away from the light goes dark, what faces it takes it. This is what makes a flat window look bent
  c = over(c, vec4(0.03, 0.0, 0.11, (1.0 - exp(-max(-lit, 0.0) * 1.9)) * 0.86 * fade));
  c = over(c, vec4(mix(colour, vec3(1.0), 0.8), (1.0 - exp(-max(lit, 0.0) * 2.4)) * 0.8 * fade));
  float shine = glint(normal, 26.0);
  c = over(c, vec4(1.0, 1.0, 1.0, shine * 0.6 * exp(-u * 0.6) * fade * smoothstep(0.2, 0.6, u)));

  // it sinks into the dark, with no edge to it
  c = over(c, vec4(0.025, 0.0, 0.07, (exp(-u * u * 7.5) + 0.24 * exp(-u * u * 1.1)) * min(grow, 1.0)));

  // the ring of light a lens gathers, split at its rim as glass splits it
  float round_ = u * (1.0 + 0.035 * sin(atan(m.y, m.x) * 2.0 + spin * 2.0));
  float side = 0.55 + 0.45 * dot(m / max(r, 1.0), SUN.xy) / length(SUN.xy);
  for (int i = 0; i < 3; i++) {
    float k = float(i) - 1.0;
    float off = (round_ - 0.52 - k * 0.035) / 0.036;
    c = over(c, vec4(mix(turned(colour, k * 0.2), vec3(1.0), i == 1 ? 0.8 : 0.3), exp(-off * off) * 0.62 * side * min(grow, 1.0)));
  }
  c = over(c, vec4(tone(colour, 0.35), exp(-abs(round_ - 0.52) / 0.13) * 0.3 * side * min(grow, 1.0)));
  return c;
}
