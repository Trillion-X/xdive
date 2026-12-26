// thick smoke: puff after puff leaves a spot, swells, turns over and thins out above. Each is a soft ball with a frayed
// edge, and one light from above and the left gives every one a bright side and a dark one

const float APART = 0.42;       // seconds between puffs
const float LIVES = 6.4;

vec4 effect(vec2 at) {
  int sources = int(min(many, 4.0));
  vec4 c = vec4(0.0);
  // faster than this the puffs change the picture more often than anything may flash
  float slow = t * min(1.0, 1.0 / max(speed, 0.001));
  float gone = 1.0 - smoothstep(0.45, 1.0, leave);
  int newest = int(floor(slow / APART));

  // one slow stir of the air that carries all of them, so they fold into each other
  vec2 stir = vec2(noise(at / 130.0 + vec2(3.0, slow * 0.42)), noise(at / 130.0 + vec2(40.0, slow * 0.42))) - 0.5;
  float fray = layers(at / 62.0 + stir * 1.6 + vec2(0.0, slow * 0.95), 4) - 0.5;

  for (int n = 0; n < sources; n++) {
    float id = float(n);
    vec2 from = n == 0 ? vec2(point.x, max(point.y, box.y * 0.9))
                       : vec2(box.x * (0.14 + 0.72 * hash(vec2(id, 2))), box.y * (0.88 + 0.12 * hash(vec2(id, 3))));
    if (abs(at.x - from.x) > box.x * 0.4 + 200.0) continue;

    // old ones first: they are behind, wide and thin
    for (int k = newest - int(LIVES / APART); k <= newest; k++) {
      if (k < 0) continue;
      float key = float(k), old = (slow - key * APART) / LIVES;
      if (old >= 1.0) continue;
      vec2 luck = hash2(vec2(key, id + 11.0));
      float up = old * (1.35 - 0.35 * old);
      float radius = box.y * (0.055 + 0.2 * sqrt(old)) * (0.75 + 0.5 * luck.x);
      vec2 mid = from - vec2(0.0, box.y * 1.02 * up);
      mid.x += (luck.y - 0.5) * radius * 1.5 + (noise(vec2(up * 2.4 - slow * 0.1, id + 4.0)) - 0.5) * box.x * 0.24 * up;
      vec2 m = (at - mid + stir * radius * 0.95) / radius;
      float d2 = dot(m, m);
      if (d2 > 1.7) continue;
      float body = smoothstep(1.0, 0.1, d2 + fray * 1.7);
      if (body <= 0.0) continue;

      // the side of the ball that faces the light, roughened by its own folds
      vec3 normal = vec3(m, sqrt(max(1.0 - d2, 0.0)));
      float light = clamp(0.4 + 0.5 * dot(normal, SUN) - fray * 0.75, 0.0, 1.0);
      vec3 tint = mix(tone(colour, -0.9) * 0.9, colour, smoothstep(0.08, 0.56, light));
      tint = mix(tint, tone(colour, 0.95), smoothstep(0.5, 0.95, light));
      float there = smoothstep(0.0, 0.1, old) * (1.0 - smoothstep(0.35, 1.0, old)) * gone;
      c = over(c, vec4(tint, body * there * 0.74));
    }
  }
  return c;
}
