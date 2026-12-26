// small lights that come and go: four-pointed glints that bloom out from a spot, turn, wink and float away

vec4 effect(vec2 at) {
  vec4 c = vec4(0.0);
  float far = length(box);
  float spread = easeOut(age / 1.1) * far * 1.1 + 40.0;
  float amount = clamp(0.22 * min(many, 4.0), 0.0, 0.8);

  for (int layer = 0; layer < 3; layer++) {
    float k = float(layer);
    float gap = layer == 0 ? 56.0 : layer == 1 ? 118.0 : 250.0;
    // they rise gently, and faster as they leave
    vec2 p = at + vec2(sin(t * 0.7 + at.y / 120.0 + k) * 6.0, t * (7.0 + k * 6.0) + ease(leave) * (90.0 + 120.0 * k));
    vec2 cell = floor(p / gap);
    for (int y = -1; y <= 1; y++) {
      for (int x = -1; x <= 1; x++) {
        vec2 id = cell + vec2(x, y) + k * 500.0;
        float period = 1.3 + 2.0 * hash(id);
        float phase = t / period + hash(id + 1.0);
        vec2 turn = id + floor(phase) * 37.0;
        if (hash(turn + 2.0) > amount) continue;
        float life_ = fract(phase);
        vec2 pos = (cell + vec2(x, y) + 0.2 + 0.6 * hash2(turn + 3.0)) * gap;
        if (length(pos - point) > spread) continue;
        // each comes in a quick swell and goes slowly
        float size = smoothstep(0.0, 0.2, life_) * pow(1.0 - smoothstep(0.2, 1.0, life_), 1.4);
        size *= 1.0 - smoothstep(0.35 + 0.5 * hash(id + 4.0), 0.55 + 0.45 * hash(id + 4.0), leave);
        float reach_ = (layer == 0 ? 8.0 : layer == 1 ? 17.0 : 34.0) * (0.6 + 0.8 * hash(turn + 5.0)) * size;
        if (reach_ < 0.4) continue;
        vec2 m = p - pos;
        if (dot(m, m) > reach_ * reach_ * 9.0) continue;
        float spin = (hash(turn + 6.0) - 0.5) * 0.5 + (life_ - 0.2) * (hash(turn + 7.0) - 0.5) * 1.6;
        m = mat2(cos(spin), sin(spin), -sin(spin), cos(spin)) * m;
        // a star with hollow sides: four long points from a small heart
        vec2 q = abs(m) / reach_;
        float star = pow(q.x + 1e-4, 0.5) + pow(q.y + 1e-4, 0.5) - 1.0;
        float shape = clamp(0.5 - star * reach_ * 0.32 / pixel, 0.0, 1.0);
        vec3 tint = turned(colour, (hash(turn + 8.0) - 0.5) * 0.07);
        float d = length(m);
        c = over(c, vec4(tint, exp(-d * d / (reach_ * reach_ * 0.55)) * 0.55 * min(size * 2.0, 1.0)));
        c = over(c, vec4(tone(tint, -0.45), clamp(0.5 - (star - 0.16) * reach_ * 0.32 / pixel, 0.0, 1.0) * (1.0 - shape) * 0.45));
        c = over(c, vec4(mix(tint, vec3(1.0), smoothstep(0.55, 0.0, d / reach_) * 0.9 + 0.1), shape * min(size * 2.5, 1.0)));
        if (layer == 2) {
          vec2 r = vec2(m.x + m.y, m.x - m.y) * 0.707;
          float thin = exp(-abs(r.y) * 1.6 - abs(r.x) / (reach_ * 0.3)) + exp(-abs(r.x) * 1.6 - abs(r.y) / (reach_ * 0.3));
          c = over(c, vec4(1.0, 0.98, 0.9, clamp(thin, 0.0, 1.0) * size));
        }
      }
    }
  }
  return c;
}
