// the lights go down and a torch is at the pointer: a real beam, with its rings, its warm edge and dust adrift in it

vec4 effect(vec2 at) {
  // without a pointer the torch looks about by itself
  vec2 aim = held > 0.5 ? pointer : point + vec2(sin(t * 0.55) * box.x * 0.16, sin(t * 0.83 + 1.0) * box.y * 0.14);
  float wake = ease((age - 0.75) / 0.35);                 // the click of the torch
  float dawn = ease(leave);
  float radius = torch * wake * (1.0 + 0.22 * pow(1.0 - clamp((age - 0.75) / 0.6, 0.0, 1.0), 2.0)) + dawn * dawn * length(box) * 1.2;

  vec2 m = at - aim;
  float wobble = noise(vec2(atan(m.y, m.x) * 2.0 + 7.0, t * 0.2)) - 0.5;
  float d = length(m * vec2(1.0, 1.06)) * (1.0 + wobble * 0.035) / max(radius, 1.0);

  // how much of the beam reaches here: a hot middle, a faint ring, a long soft edge
  float beam = smoothstep(1.3, 0.55, d) * wake;
  float spill = exp(-d * d * 0.5) * wake;
  float hot = exp(-d * d * 5.0) * wake;
  float ring = exp(-pow((d - 0.86) / 0.09, 2.0)) * wake;

  // night falls from the edges of the room inward
  float fall = ease(age / 0.85 + 0.0) * 1.7 - (1.0 - length((at - box * 0.5) / box) * 1.4) * 0.7;
  float night = clamp(fall, 0.0, 1.0) * dark * (1.0 - smoothstep(0.35, 1.0, dawn));

  float alpha = night * (1.0 - beam * 0.985) * (1.0 - spill * 0.12);
  vec4 c = vec4(colour, alpha);
  vec3 lamp = vec3(1.0, 0.9, 0.68);
  c = over(c, vec4(lamp, (hot * 0.13 + ring * 0.06 + spill * 0.035) * (1.0 - dawn)));
  c = over(c, vec4(1.0, 0.66, 0.3, exp(-pow((d - 1.05) / 0.16, 2.0)) * 0.075 * wake * (1.0 - dawn)));

  // dust: near motes are big and soft, far ones small and sharp, and only the lit ones show
  if (d < 1.35 && wake > 0.0) {
    for (int layer = 0; layer < 3; layer++) {
      float deep = float(layer);
      float gap = 34.0 + deep * 24.0;
      vec2 drift = vec2(t * (5.0 + deep * 4.0), -t * (3.0 + deep * 2.0)) - aim * deep * 0.05;
      vec2 p = at + drift + vec2(sin(at.y / 90.0 + t * 0.4 + deep), sin(at.x / 70.0 + t * 0.33)) * 9.0;
      vec2 cell = floor(p / gap);
      vec2 id = cell + deep * 40.0;
      if (hash(id + 3.0) < 0.45) continue;
      vec2 pos = (cell + 0.22 + 0.56 * hash2(id)) * gap + vec2(sin(t * (0.4 + hash(id + 1.0)) + hash(id) * 9.0), cos(t * 0.6 * hash(id + 2.0) + hash(id + 1.0) * 9.0)) * gap * 0.14;
      float size = (0.8 + 1.2 * hash(id + 4.0)) * (1.0 + deep * 1.1);
      float speck = length(p - pos);
      float soft = 0.6 + deep * 1.3;
      float shine = smoothstep(size + soft, size - soft, speck) * (deep > 1.5 ? 0.35 : 0.8 - deep * 0.2);
      shine *= 0.45 + 0.55 * sin(t * (0.7 + hash(id + 5.0)) + hash(id + 6.0) * TAU);
      c = over(c, vec4(lamp, clamp(shine, 0.0, 1.0) * (spill * 1.1 + hot * 0.3) * smoothstep(1.35, 0.8, d) * (1.0 - dawn)));
    }
  }
  return c;
}
