// fog that rolls in low from the sides in billows, can be pushed aside with a finger, and drifts on

// round puffs: soft heaps around drifting points, roughened by finer noise
float billow(vec2 p, float time) {
  vec2 warp = vec2(noise(vec3(p * 1.3, time * 0.5)), noise(vec3(p * 1.3 + 31.0, time * 0.5))) - 0.5;
  vec3 heap = cells(p * 1.25 + warp * 0.9 + vec2(time * 0.35, 0.0));
  return (1.0 - heap.x) * 0.42 + layers(vec3(p * 1.15 + warp * 0.55, time), 4) * 0.62;
}

vec4 effect(vec2 at) {
  float low = clamp(at.y / box.y, 0.0, 1.0);
  float side = min(at.x, box.x - at.x) / box.x * 2.0;            // 0 at the sides, 1 in the middle
  // two banks come from both sides and meet, later they part and pass on
  float roll = noise(vec2(at.y / 130.0, age * 0.4)) * 0.3 + noise(vec2(at.y / 41.0, age * 0.7)) * 0.12;
  float front = easeOut(enter) * 1.55 - side - roll - (1.0 - low) * 0.3 + 0.12;
  float back = leave * 1.9 - (1.0 - side) - roll + 0.1 * low - 0.25 * (1.0 - low);
  float here = smoothstep(-0.12, 0.4, front) * (1.0 - smoothstep(-0.2, 0.45, back));
  if (here <= 0.0) return vec4(0.0);

  vec2 p = at / 330.0 + vec2(t * 0.075, 0.0);
  p.y *= 1.25;
  float d = billow(p, t * 0.1);
  float toward = billow(p + SUN.xy * 0.13, t * 0.1);
  float near = noise(vec3(at / 120.0 + vec2(t * 0.22, 4.0), t * 0.14));

  float thick = smoothstep(0.34, 0.82, d) * 0.8 + near * 0.12 + 0.16;
  thick *= mix(0.4, 1.12, pow(low, 1.15)) * density;
  float lit = clamp((d - toward) * 3.6 + 0.52, 0.0, 1.0);
  vec3 tint = mix(tone(colour, -0.3), vec3(1.0), lit * 0.88 + d * 0.12);

  // a finger pushes it aside, and it rolls back in curls
  float wiped = wipedAt(at + (vec2(noise(vec3(at / 45.0, t * 0.5)), noise(vec3(at / 45.0 + 7.0, t * 0.5))) - 0.5) * 46.0);
  float alpha = clamp(thick, 0.0, 0.9) * here * (1.0 - wiped * 0.96);
  // it heaps up at the rim of what was pushed away
  float heap = wiped * (1.0 - wiped) * 4.0;
  alpha = clamp(alpha + heap * 0.14 * here * thick, 0.0, 0.92);
  return vec4(tint, alpha);
}
