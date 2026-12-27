// a steamed-up mirror: warm breath climbs from below, soft from its first moment, and lies down as milk on the glass.
// Draw in it with a finger, drops gather along what you drew and run, and the steam closes over it again

vec4 droplet(vec2 m, float size, float light) {
  float d = length(m) - size;
  if (d > 1.0) return vec4(0.0);
  float low = smoothstep(-0.5, 0.9, dot(m, -SUN.xy) / size);
  vec4 c = vec4(mix(vec3(0.42, 0.5, 0.6), vec3(0.95, 0.98, 1.0), low), inside(d) * (0.25 + 0.4 * light));
  return over(c, vec4(1.0, 1.0, 1.0, inside(length(m - SUN.xy * size * 0.45) - size * 0.26) * 0.95));
}

vec4 effect(vec2 at) {
  float rise = 1.0 - at.y / box.y;
  vec2 from = (at - box * 0.5) / box;
  float outer = dot(from, from) * 2.0;                                   // 0 in the middle, about 1 at the corners
  vec2 p = at / vec2(250.0, 290.0) + vec2(0.0, t * 0.13);
  float mass = noise(p * 0.9);
  float cloud = layers(p + vec2(mass * 0.9, t * 0.05), 3) * 0.7 + mass * 0.3;

  // what has settled: one wide soft edge that climbs, higher where the breath is thick. It clears from the middle out
  float here = smoothstep(0.0, 0.85, enter * 2.15 - rise * 0.95 + (cloud - 0.5) * 1.1 - 0.12);
  float keep = 1.0 - smoothstep(-0.1, 0.4, leave * 1.65 - outer * 0.75 - (cloud - 0.5) * 0.7 - 0.12);

  // what still hangs in the air: puffs that climb ahead of it and roll
  float curl = layers(at / vec2(190.0, 270.0) + vec2((mass - 0.5) * 1.1, t * 0.46), 2) * 0.75 + mass * 0.25;
  float ahead = smoothstep(0.0, 0.35, enter * 1.7 - rise + 0.32) * smoothstep(-1.0, 0.15, rise - enter * 1.2 + 0.35);
  float breath = smoothstep(0.38, 0.8, curl) * ahead * (1.0 - smoothstep(0.75, 1.0, enter) * 0.72) * min(age / 0.5, 1.0);
  if (keep <= 0.0 || here + breath <= 0.0) return vec4(0.0);

  float wiped = wipedAt(at + (noise(at / 9.0) - 0.5) * 7.0);
  float streak = smoothstep(0.55, 0.9, noise(vec2((at.x + at.y) / 4.0, (at.x - at.y) / 60.0))) * 0.2;
  float clear = smoothstep(0.1, 0.75, wiped);
  float bright = smoothstep(0.3, 0.7, cloud);
  float milk = (0.36 + 0.4 * bright + 0.2 * outer) * here;
  // breath on glass is never quite even: a fine bloom, far too small to show a pattern
  milk *= 0.93 + 0.1 * noise(at / 1.7 + 50.0);
  vec3 tint = mix(tone(colour, -0.12), vec3(1.0), bright * 0.75);
  vec4 c = vec4(tint, milk * keep * (1.0 - clear * (1.0 - streak)));
  c = over(c, vec4(mix(tone(colour, -0.25), vec3(1.0), smoothstep(0.45, 0.75, curl)), breath * 0.62 * keep * (1.0 - clear)));

  // at the edge of a wiped path the water gathers into real drops
  float rim = wiped * (1.0 - wiped) * 4.0;
  vec2 cell = floor(at / 13.0);
  vec2 pos = (cell + 0.25 + 0.5 * hash2(cell + 40.0)) * 13.0;
  float gathered = wipedAt(pos);
  float big = smoothstep(0.02, 0.3, gathered) * smoothstep(0.98, 0.6, gathered);
  if (big > 0.0 && hash(cell + 41.0) > 0.35) c = over(c, droplet(at - pos, (2.0 + 2.8 * hash(cell + 42.0)) * big * keep, 0.6));
  if (rim > 0.05) c = over(c, vec4(1.0, 1.0, 1.0, rim * 0.16 * keep));

  // drips run down from the low side of what was drawn
  float column = floor(at.x / 23.0);
  if (hash(column + 800.0) > 0.45 && clear < 1.0) {
    float x = (column + 0.3 + 0.4 * hash(column + 801.0)) * 23.0 + sin(at.y / 19.0 + column) * 1.6 + sin(at.y / 7.0 + column * 3.0) * 0.6;
    float run = 40.0 + 150.0 * hash(column + 802.0);
    float above = -1.0;
    for (int i = 0; i <= 10; i++) {
      float up = run * float(i) / 10.0;
      if (wipedAt(vec2(x, at.y - up)) > 0.6) {
        // close in on the true edge, or the drop at the end comes out square
        float nearer = max(up - run / 10.0, 0.0), farther = up;
        for (int j = 0; j < 5; j++) {
          float mid = (nearer + farther) * 0.5;
          if (wipedAt(vec2(x, at.y - mid)) > 0.6) farther = mid; else nearer = mid;
        }
        above = farther;
        break;
      }
    }
    if (above > 3.0) {
      float thin = 1.0 - above / run;
      float wide = 1.2 + 1.8 * hash(column + 803.0);
      float line = inside(abs(at.x - x) - wide * (0.45 + 0.4 * thin)) * smoothstep(0.0, 0.25, thin);
      c.a *= 1.0 - line * 0.85;
      c = over(c, vec4(0.85, 0.93, 1.0, inside(abs(abs(at.x - x) - wide * 0.8) - 0.5) * thin * 0.45 * keep));
      float head = above - run * 0.86;
      c = over(c, droplet(vec2(at.x - x, head * 0.7), wide * 1.8 * keep * step(0.5, keep), 0.7));
    }
  }
  return c;
}
