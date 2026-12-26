// a crack in the glass over the desktop: a blow, a moment later a creak, and at the end it heals from the tips inward
vec4 effect(vec2 at) {
  vec2 p = at - point;
  float len = reach * max(box.x, box.y);
  float healed = ease(leave);
  float grown = (0.74 * easeOut(age / 0.11) + 0.26 * easeOut((age - 0.75) / 0.16)) * (1.0 - healed);
  Crack k = crackAt(p, len, grown);
  float r = length(p);
  vec4 c = vec4(0.0);

  // every shard between two rings leans its own way: some mirror the light in a streak, some fall into shade
  if (k.facet.y > 0.0) {
    float way = k.facet.x * TAU * 3.0;
    float slide = dot(p, vec2(cos(way), sin(way))) / (len * 0.12);
    float gleam = k.facet.x - 0.45;
    float how = 0.35 + 0.65 * k.facet.y;
    if (gleam > 0.0) {
      float streak = smoothstep(0.32, 0.0, abs(fract(slide * 0.8 + k.facet.x * 7.0) - 0.5)) * step(0.72, k.facet.x);
      c = vec4(mix(vec3(0.86, 0.94, 1.0), vec3(1.0), streak), (gleam * (0.25 + 0.3 * sin(slide * 2.2 + way)) + streak * 0.42) * how);
    } else c = vec4(0.02, 0.05, 0.1, -gleam * (0.62 + 0.3 * sin(slide * 2.0)) * how);
    c.a = clamp(c.a, 0.0, 1.0);
  }

  float facing = dot(k.n, SUN.xy) >= 0.0 ? 1.0 : -1.0;
  float s = k.v * facing;                       // + is the side that faces the light
  float thick = k.w / 1.7;
  float along = noise(vec2(k.r / 38.0, k.key)); // how strongly this stretch catches the light
  float away = clamp(1.0 - k.d / 26.0, 0.0, 1.0);

  if (away > 0.0 && k.w > 0.0) {
    // the broken face goes down through the glass: a slanted, ridged, see-through band beside the line
    float wide = 11.0 * thick * smoothstep(0.35, 0.85, noise(vec2(k.r / 55.0, k.key + 9.0)));
    float into = s / max(wide, 0.01);
    if (into > 0.0 && into < 1.0 && abs(k.d - abs(k.v)) < 0.5) {
      float ridges = 0.6 + 0.4 * sin(into * 11.0 + noise(vec2(k.r / 9.0, k.key)) * 6.0);
      c = over(c, vec4(0.86, 0.93, 0.98, (1.0 - into) * 0.55 * ridges * smoothstep(0.0, 0.12, into + 0.06)));
      c = over(c, vec4(1.0, 1.0, 1.0, inside(abs(s - wide) - 0.35) * 0.45 * along));
    }
    // shadow under the side away from the light
    c = over(c, vec4(0.0, 0.02, 0.05, inside(abs(s + k.w + 1.1) - 1.0) * 0.62));
    c = over(c, vec4(0.0, 0.02, 0.05, exp(-max(k.d - k.w, 0.0) / 3.5) * 0.14));
    float line = clamp((k.w - k.d) / pixel + 0.5, 0.0, 1.0);
    c = over(c, vec4(mix(vec3(0.62, 0.69, 0.76), vec3(1.0), smoothstep(0.25, 0.7, along)), line * (0.72 + 0.28 * along)));
    // a few places flare where the break happens to mirror the light
    float flare = smoothstep(0.78, 0.95, noise(vec2(k.r / 21.0, k.key + 33.0)));
    c = over(c, vec4(1.0, 1.0, 1.0, flare * exp(-k.d * k.d / 7.0) * 0.85));
  }

  // where it was hit the glass is ground to a fine white dust, thick in the middle and blown out along the rays
  float grit = len * 0.05 * smoothstep(0.0, 0.3, grown - healed * 0.4);
  if (r < grit * 4.0 && grit > 0.5) {
    float ray = noise(vec2(atan(p.y, p.x) * 5.0 + 20.0, 3.0));
    float there = exp(-r / (grit * (0.34 + 0.75 * ray * ray)));
    float grain = noise(p / 0.9), lump = noise(p / 3.7 + 9.0);
    c = over(c, vec4(0.96, 0.98, 1.0, there * (0.5 + 0.35 * lump)));
    c = over(c, vec4(1.0, 1.0, 1.0, smoothstep(0.92 - there * 0.75, 1.0 - there * 0.55, grain * 0.7 + lump * 0.3) * min(there * 2.6, 1.0)));
    c = over(c, vec4(0.1, 0.15, 0.22, smoothstep(0.3, 0.16, noise(p / 1.9 + 40.0)) * smoothstep(0.12, 0.5, there) * 0.6));
    // the hole itself
    float hole = r - grit * 0.13 * (0.7 + 0.7 * noise(atan(p.y, p.x) * 2.0 + 60.0));
    c = over(c, vec4(0.02, 0.035, 0.06, clamp(0.5 - hole / 1.6, 0.0, 1.0) * 0.9));
  }

  // chips that fell out: a dark hole with one lit lip
  if (k.chip < 2.0) {
    float hole = inside(k.chip);
    float floorOf = noise(at / 4.0);
    c = over(c, vec4(mix(vec3(0.03, 0.05, 0.09), vec3(0.8, 0.88, 0.95), step(0.62, floorOf)), hole * (0.3 + 0.3 * floorOf)));
    c = over(c, vec4(1.0, 1.0, 1.0, inside(abs(k.chip) - 0.7) * smoothstep(0.3, 0.7, noise(at / 7.0 + 3.0))));
  }

  // splinters thrown out by the blow, falling
  if (age < 1.1 && r < 420.0) {
    for (int i = 0; i < 16; i++) {
      float id = float(i);
      float a = hash(vec2(id, 40)) * TAU, v = 90.0 + 330.0 * hash(vec2(id, 41));
      vec2 pos = vec2(cos(a), sin(a)) * (v * age * exp(-age * 0.8) + 8.0) + vec2(0.0, 620.0 * age * age);
      vec2 m = p - pos;
      if (dot(m, m) > 200.0) continue;
      float spin = a + age * (4.0 + 14.0 * hash(vec2(id, 42)));
      m = mat2(cos(spin), -sin(spin), sin(spin), cos(spin)) * m;
      float size = 2.0 + 5.0 * hash(vec2(id, 43));
      float d = max(abs(m.x) * 0.9 + m.y * 0.55, -m.y - size * 0.35) - size * 0.5;
      float fade = smoothstep(1.1, 0.7, age);
      c = over(c, vec4(0.05, 0.08, 0.12, inside(d - 1.2) * 0.35 * fade));
      c = over(c, vec4(vec3(0.75, 0.84, 0.92) + 0.25 * step(0.5, fract(spin * 0.4)), inside(d) * 0.9 * fade));
    }
  }

  // the instant of the blow
  if (age < 0.28) {
    float now = age / 0.28;
    c = over(c, vec4(1.0, 1.0, 1.0, exp(-r * r / (500.0 + 5200.0 * now)) * (1.0 - now) * 0.85));
    c = over(c, vec4(1.0, 1.0, 1.0, inside(abs(r - 150.0 * easeOut(now)) - 1.5 * (1.0 - now)) * (1.0 - now) * 0.5));
  }

  // while it heals, light runs on the closing tips
  if (leave > 0.0 && k.w > 0.0) {
    float tip = len * grown * 0.8;
    float spark = exp(-pow((k.r - tip) / 26.0, 2.0)) * exp(-k.d * k.d / 18.0) * sin(min(leave, 1.0) * PI);
    c = over(c, vec4(0.85, 0.95, 1.0, spark));
    c.a *= 1.0 - smoothstep(0.82, 1.0, leave);
  }
  return c;
}
