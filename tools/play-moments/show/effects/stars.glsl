// dusk over the desktop: the bright stars first, then all the others, a pale river of them, and one that falls

vec4 effect(vec2 at) {
  float on = age / 3.0;
  float gone = leave * 1.15;
  float night = dark * ease(age / 1.6) * (1.0 - ease(leave * 1.3 - 0.2));
  vec4 c = vec4(mix(vec3(0.006, 0.01, 0.035), vec3(0.03, 0.05, 0.13), at.y / box.y), night);
  vec2 look = held > 0.5 ? (pointer / box - 0.5) : vec2(sin(t * 0.11), cos(t * 0.09)) * 0.3;

  // the river of far stars across the sky, with dark lanes in it
  vec2 m = at - box * vec2(0.5, 0.45) + look * 14.0;
  float along = dot(m, vec2(0.89, -0.46));
  float across = dot(m, vec2(0.46, 0.89)) + (noise(vec2(along / 260.0, 3.0)) - 0.5) * 130.0;
  float band = exp(-across * across / 24000.0);
  if (band > 0.02) {
    float cloud = layers(at / 110.0 + look * 0.1, 5);
    float lane = smoothstep(0.42, 0.72, layers(at / 74.0 + 20.0, 4));
    float glow = band * smoothstep(0.3, 0.8, cloud) * (1.0 - lane * 0.75);
    vec3 dust = mix(vec3(0.45, 0.55, 0.95), vec3(1.0, 0.82, 0.68), smoothstep(0.45, 0.75, noise(at / 190.0 + 8.0)));
    c = over(c, vec4(dust, glow * 0.34 * ease((age - 0.8) / 2.0) * (1.0 - ease(leave * 1.6))));
  }

  // three depths of stars. The nearer move more when you look about
  for (int layer = 0; layer < 3; layer++) {
    float k = float(layer);
    float gap = layer == 0 ? 17.0 : layer == 1 ? 43.0 : 130.0;
    vec2 p = at + look * (6.0 + k * 14.0);
    vec2 cell = floor(p / gap);
    vec2 id = cell + k * 300.0;
    float chance = hash(id + 1.0) * (layer == 0 ? 1.0 - band * 0.5 : 1.0);
    if (chance > (layer == 2 ? 0.45 : 0.3) * min(many, 3.0)) continue;
    vec2 pos = (cell + 0.2 + 0.6 * hash2(id)) * gap;
    vec2 d = p - pos;
    float bright = pow(hash(id + 2.0), layer == 2 ? 1.0 : 2.0);
    // each has its moment to come out and to go
    float turn = hash(id + 3.0) * 0.45 + (2.0 - k) * 0.18;
    float shown = smoothstep(turn, turn + 0.2, on) * (1.0 - smoothstep(0.8 - turn * 0.8, 1.0 - turn * 0.8, gone));
    if (shown <= 0.0) continue;
    float twinkle = 0.78 + 0.22 * sin(t * (0.9 + 2.2 * hash(id + 4.0)) + hash(id + 5.0) * TAU);
    float size = (0.45 + k * 0.4) * (0.55 + bright);
    float light = smoothstep(size + 0.8, size - 0.5, length(d)) * (0.45 + 0.55 * bright);
    vec3 tint = mix(vec3(0.72, 0.82, 1.0), vec3(1.0, 0.86, 0.66), hash(id + 6.0));
    if (layer == 2) {
      float ray = exp(-abs(d.y) * 2.2 - abs(d.x) / (5.0 + 9.0 * bright)) + exp(-abs(d.x) * 2.2 - abs(d.y) / (5.0 + 9.0 * bright));
      light += ray * 0.7 * bright + exp(-dot(d, d) / 38.0) * 0.3;
    }
    c = over(c, vec4(mix(tint * colour, vec3(1.0), bright * 0.4), clamp(light * twinkle * shown, 0.0, 1.0)));
  }

  // falling stars: one now and then, and one to say goodnight
  for (int i = 0; i < 2; i++) {
    float every = 3.7;
    float nth = i == 0 ? floor((age + 1.0) / every) : 77.0;
    float since = i == 0 ? mod(age + 1.0, every) - 0.3 - hash(nth) * 1.5 : (leave - 0.12) * 1.6;
    if (i == 0 && (nth < 1.0 || leave > 0.0)) continue;
    if (i == 1 && leave <= 0.12) continue;
    float life_ = since / 0.75;
    if (life_ <= 0.0 || life_ >= 1.0) continue;
    vec2 from = box * vec2(0.15 + 0.6 * hash(nth + 1.0), 0.06 + 0.3 * hash(nth + 2.0));
    vec2 way = normalize(vec2(hash(nth + 3.0) > 0.5 ? 1.0 : -1.0, 0.35 + 0.4 * hash(nth + 4.0)));
    vec2 head = from + way * easeOut(life_) * box.x * 0.3;
    vec2 rel = at - head;
    float back = -dot(rel, way);
    float side = abs(dot(rel, vec2(-way.y, way.x)));
    float tail = max(190.0 * sin(life_ * PI), 1.0);
    float trail = step(0.0, back) * smoothstep(tail, 0.0, back) * smoothstep(1.9, 0.2, side + back / max(tail, 1.0));
    float glow = exp(-dot(rel, rel) / 16.0) + exp(-dot(rel, rel) / 260.0) * 0.35;
    c = over(c, vec4(0.92, 0.96, 1.0, clamp(trail + glow, 0.0, 1.0) * sin(life_ * PI)));
  }
  c.a *= 1.0 - smoothstep(0.88, 1.0, leave);
  return c;
}
