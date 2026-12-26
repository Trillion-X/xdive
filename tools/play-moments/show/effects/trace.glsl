// a line drawn with the pointer: marker, crayon, chalk or light. It stays, or thins away behind like a comet, and at
// the end it is undrawn from where it was begun

vec4 effect(vec2 at) {
  int kind = int(brush + 0.5);                          // 0 marker, 1 crayon, 2 chalk, 3 light
  // asked to be short, it lasts only a little way behind the pointer
  float keep = tail > 0.0 ? tail : (span > 0.0 && span < 6.0 ? span * 0.3 : 0.0);
  float nib = 0.0;
  vec4 c = vec4(0.0);
  float half_ = width * 0.5;

  // a hand never draws a ruled edge
  float shake = kind == 2 ? 3.2 : kind == 1 ? 2.2 : kind == 0 ? 0.7 : 0.0;
  vec2 where = at + (vec2(noise(at / 8.0), noise(at / 8.0 + 40.0)) - 0.5) * shake;
  vec2 line = lineAt(where);
  float d = line.x, born = line.y;
  float old = max(age - born, 0.0);
  float undone = leave > 0.0 ? smoothstep(-0.15, 0.15, born - mix(drawn.x - 0.2, drawn.y + 0.2, leave / 0.85)) : 1.0;
  float here = born > -1.0 ? undone : 0.0;
  float thin = keep > 0.0 ? 1.0 - smoothstep(0.15, 1.0, old / keep) : 1.0;
  if (keep > 0.0) here *= smoothstep(keep, keep * 0.75, old);
  float r = max(half_ * thin, 0.05);

  if (here > 0.0 && d < half_ * 7.0) {
    float near = d / max(r, 0.5);
    if (kind == 0) {
      // felt tip: flat, a little see-through, the ink pooled along the edge, wet for a moment
      float body = clamp((r - d) / pixel + 0.5, 0.0, 1.0);
      float under = lineAt(where - vec2(2.0, 3.0)).x;
      c = vec4(0.0, 0.0, 0.05, (1.0 - smoothstep(r - 1.0, r + 4.0, under)) * 0.22);
      float streak = noise(vec2((at.x + at.y) / 2.4, (at.x - at.y) / 30.0));
      vec3 ink = mix(colour, tone(colour, -0.4), smoothstep(0.55, 0.98, near) * 0.8 + (streak - 0.5) * 0.25);
      c = over(c, vec4(ink, body * 0.93));
      vec2 slope = vec2(lineAt(where + vec2(2, 0)).x - lineAt(where - vec2(2, 0)).x, lineAt(where + vec2(0, 2)).x - lineAt(where - vec2(0, 2)).x) * 0.25;
      float wet = exp(-old / 0.9) * body * exp(-pow((near - 0.55) / 0.2, 2.0)) * clamp(dot(slope, SUN.xy) * 1.6, 0.0, 1.0);
      c = over(c, vec4(1.0, 1.0, 1.0, wet * 0.85));
    } else if (kind == 1) {
      // wax on paper: it catches on the high spots and misses the low ones
      float tooth = noise(at / 1.7) * 0.6 + noise(at / 4.3) * 0.4;
      float body = clamp((r * (0.82 + 0.34 * noise(at / 6.0)) - d) / pixel + 0.5, 0.0, 1.0);
      float caught = smoothstep(0.24, 0.46, tooth + (1.0 - near) * 0.3 - 0.04);
      vec3 wax = mix(tone(colour, -0.3), tone(colour, 0.2), noise(at / 2.6));
      wax = mix(wax, vec3(1.0), smoothstep(0.62, 0.9, noise(at / 3.1 + 9.0)) * 0.3);
      c = vec4(0.0, 0.0, 0.0, body * caught * 0.16);
      c = over(c, vec4(wax, body * caught * 0.97));
    } else if (kind == 2) {
      // chalk: dry, broken, with dust beside it and falling from it
      float grain_ = noise(at / 1.4) * 0.65 + noise(at / 5.0 + 3.0) * 0.45;
      float body = clamp((r * 1.05 - d) / pixel + 0.5, 0.0, 1.0);
      float on_ = smoothstep(0.34, 0.68, grain_ + (1.0 - near) * 0.26 - 0.06);
      vec3 pale = mix(colour, vec3(1.0), 0.42);
      c = vec4(0.03, 0.04, 0.08, (1.0 - smoothstep(r - 2.0, r + 5.0, d)) * 0.24);
      c = over(c, vec4(pale * (0.88 + 0.24 * noise(at / 2.2)), body * on_ * 0.96));
      float speck = step(0.86, hash(floor(at / 2.0))) * smoothstep(r * 2.3, r, d) * (1.0 - body);
      c = over(c, vec4(pale, speck * 0.7));
      // crumbs drop from where the stick has just been
      float fall = old * 46.0;
      if (old < 1.6 && d > r) {
        vec2 from = lineAt(at - vec2(0.0, fall));
        float crumb = step(0.965, hash(floor((at - vec2(0.0, fall)) / 2.6))) * step(from.x, r) * step(abs(age - from.y - old), 0.4);
        c = over(c, vec4(pale, crumb * (1.0 - old / 1.6)));
      }
    } else {
      // a line of light: a white heart, a coloured tube, a wide soft glow
      float lit = thin * here;
      // both soft rings end well inside what is remembered, or their edge shows
      float soft = smoothstep(half_ * 5.5, half_ * 1.5, d);
      c = vec4(0.02, 0.0, 0.06, exp(-d / (half_ * 1.8 + 3.0)) * 0.24 * lit * soft);
      c = over(c, vec4(colour, exp(-max(d - r * 0.6, 0.0) / (half_ * 1.25 + 1.0)) * 0.62 * lit * soft));
      c = over(c, vec4(tone(colour, 0.45), smoothstep(r * 0.95 + pixel, r * 0.5, d)));
      c = over(c, vec4(mix(colour, vec3(1.0), 0.88), smoothstep(r * 0.55 + pixel, r * 0.15, d)));
      // sparks come off the freshest part
      float fresh = exp(-old / 0.35);
      vec2 cell = floor(at / 5.0);
      float spark = step(0.95, hash(cell + floor(age * 11.0))) * smoothstep(2.0, 0.6, length(at - (cell + 0.5) * 5.0));
      c = over(c, vec4(mix(colour, vec3(1.0), 0.7), spark * fresh * smoothstep(half_ * 4.0, half_, d)));
    }
    c.a *= here;
  }

  // the tip of the brush, where the pointer is, so it is seen that it can draw
  if (held > 0.5 && leave <= 0.0) {
    float ring = length(at - pointer) - (half_ + 5.0) * spring(age / 0.45);
    c = over(c, vec4(0.0, 0.0, 0.05, inside(abs(ring) - 2.0) * 0.4));
    c = over(c, vec4(mix(colour, vec3(1.0), 0.75), inside(abs(ring) - 1.0) * 0.95));
  }
  c.a *= 1.0 - smoothstep(0.9, 1.0, leave);
  return c;
}
