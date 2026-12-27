// water that rises over the desktop, sloshes, and drains away again leaving drops on the glass

// height of the surface above where it rests
float wave(float x, float phase, float rough) {
  float a = sin(x * 0.0117 + t * 1.5 + phase) * 5.0 + sin(x * 0.026 - t * 2.3 + phase * 2.0) * 2.6
          + sin(x * 0.061 + t * 3.4 + phase * 5.0) * 0.9 + (noise(vec2(x * 0.018 + phase, t * 1.1)) - 0.5) * 9.0;
  return a * rough;
}

vec4 effect(vec2 at) {
  float deep = level * box.y;
  float came = spring(enter * 1.15);
  float gone = ease(leave * 1.12);
  float high = deep * came * (1.0 - gone) - (gone > 0.0 ? 40.0 * gone : 0.0);
  float rough = 0.55 + 1.5 * exp(-t * 1.3) + 1.1 * sin(PI * gone);
  float tilt = (at.x / box.x - 0.5) * (sin(t * 3.1) * 70.0 * exp(-t * 1.2) + sin(t * 2.6) * 40.0 * sin(PI * gone));
  float rest = box.y - high;
  float front = rest - wave(at.x, 0.0, rough) - tilt;
  float behind = rest - 13.0 - wave(at.x, 2.4, rough * 1.1) + tilt * 0.6;
  if (held > 0.5) {
    float near = exp(-pow((at.x - pointer.x) / 70.0, 2.0)) * exp(-pow((pointer.y - rest) / 90.0, 2.0));
    front -= near * 14.0 * (0.6 + 0.4 * sin(t * 9.0 - abs(at.x - pointer.x) * 0.12));
  }
  vec3 sea = colour, shallow = mix(colour, vec3(0.45, 0.95, 0.92), 0.62);
  vec4 c = vec4(0.0);
  float fading = 1.0 - smoothstep(0.86, 1.0, leave);

  // the far side of the surface, seen a little from above
  float far = clamp((at.y - behind) / pixel + 0.5, 0.0, 1.0);
  if (far > 0.0 && at.y < front) {
    c = vec4(shallow, far * 0.34);
    c = over(c, vec4(1.0, 1.0, 1.0, exp(-pow((at.y - behind - 1.2) / 1.3, 2.0)) * 0.6));
  }

  float under = clamp((at.y - front) / pixel + 0.5, 0.0, 1.0);
  float depth = max(at.y - front, 0.0);
  float d01 = clamp(depth / max(deep, 1.0), 0.0, 1.0);
  if (under > 0.0) {
    vec4 body = vec4(mix(shallow, tone(sea, -0.55), smoothstep(0.0, 0.95, d01)), mix(0.27, 0.72, pow(d01, 0.6)));

    // shafts of light from above
    float slant = at.x - depth * 0.32;
    float shaft = noise(vec2(slant * 0.0135, t * 0.22)) * 0.65 + noise(vec2(slant * 0.041, t * 0.35 + 9.0)) * 0.35;
    body = over(body, vec4(0.85, 1.0, 0.98, smoothstep(0.52, 0.86, shaft) * exp(-d01 * 2.4) * 0.26));

    // the surface throws a moving net of light just under itself
    vec2 q = vec2(at.x, depth * 2.6) / 46.0;
    q += vec2(noise(vec3(q, t * 0.5)), noise(vec3(q + 4.0, t * 0.5))) * 1.6;
    float net = pow(1.0 - abs(noise(vec3(q * 1.2, t * 0.7)) * 2.0 - 1.0), 7.0);
    body = over(body, vec4(0.8, 1.0, 1.0, net * exp(-depth / 46.0) * 0.5));
    c = over(c, vec4(body.rgb, body.a * under));

    // the near edge: a bright lip, a soft band of sky under it, then a shadow line
    float lip = 0.55 + 0.45 * noise(vec2(at.x / 30.0 - t * 1.4, t * 0.8));
    c = over(c, vec4(1.0, 1.0, 1.0, exp(-pow((depth - 1.4) / 1.5, 2.0)) * lip * under));
    c = over(c, vec4(0.8, 0.97, 1.0, exp(-depth / 9.0) * 0.34 * under));
    c = over(c, vec4(tone(sea, -0.6), exp(-pow((depth - 15.0) / 5.0, 2.0)) * 0.16));

    // bubbles, two distances of them
    for (int layer = 0; layer < 2; layer++) {
      float gap = layer == 0 ? 47.0 : 109.0;
      int here = int(floor(at.x / gap));
      for (int n = -1; n <= 1; n++) {
        vec2 id = vec2(here + n, layer * 7 + 1);
        for (int b = 0; b < 2; b++) {
          id.y += float(b) * 3.0;
          if (hash(id + 2.0) < 0.35) continue;
          float size = (layer == 0 ? 1.6 + 2.6 * hash(id) : 3.5 + 12.0 * hash(id) * hash(id + 1.0));
          float climb = fract(t * (0.09 + 0.13 * hash(id + 3.0)) * (layer == 0 ? 0.8 : 1.3) + hash(id + 4.0));
          vec2 pos = vec2((float(here + n) + hash(id + 5.0)) * gap + sin(t * 2.6 + hash(id) * 9.0 + climb * 14.0) * size * 0.9,
                          box.y + 12.0 - climb * (high + 12.0));
          if (pos.y < front + size) continue;
          vec4 drop = bead(at - pos, size * (0.8 + 0.3 * climb), 0.07);
          drop.a *= (layer == 0 ? 0.55 : 0.9) * smoothstep(0.0, 0.08, climb) * under;
          c = over(c, drop);
        }
      }
    }
  }

  // foam that rides the edge, thicker while the water is still in a hurry
  float from = at.y - front;
  if (from > -9.0 && from < 26.0) {
    float much = smoothstep(0.62, 0.2, noise(vec2(at.x / 95.0 + 3.0, t * 0.25))) * 0.75 + 0.45 * exp(-t * 0.9) + 0.5 * sin(PI * gone);
    float band = exp(-pow((from - 2.0) / (3.0 + 8.0 * much), 2.0));
    vec3 lather = cells((at + vec2(sin(t * 0.7) * 6.0, -front)) / 5.2);
    float skin = smoothstep(0.62, 0.42, lather.x) * step(1.0 - much * 0.8 - 0.15, lather.z);
    float rim = smoothstep(0.24, 0.02, abs(lather.x - 0.5)) * step(1.0 - much * 0.8 - 0.15, lather.z);
    c = over(c, vec4(0.93, 0.99, 1.0, clamp(band * (skin * 0.45 + rim * 0.65 + much * 0.18), 0.0, 1.0) * came));
  }

  // what stays on the glass after it has gone down
  if (leave > 0.0 && at.y < front - 6.0 && at.y > box.y - deep - 60.0) {
    vec2 cell = floor(at / 62.0);
    for (int y = -1; y <= 0; y++) {
      vec2 id = cell + vec2(0, y);
      if (hash(id + 70.0) < 0.55) continue;
      float size = 2.0 + 5.5 * hash(id + 71.0) * hash(id + 72.0);
      vec2 start = (id + 0.2 + 0.6 * hash2(id + 73.0)) * 62.0;
      float since = max(leave - 0.15 - 0.3 * hash(id + 74.0), 0.0) * 2.4;
      float slid = since * since * size * 9.0 * step(3.6, size);
      vec2 m = at - start - vec2(0.0, slid);
      float wet = smoothstep(box.y - deep - 30.0, box.y - deep + 40.0, start.y);
      vec4 drop = bead(vec2(m.x, m.y * (slid > 0.0 ? 0.8 : 1.0)), size, 0.16);
      drop = over(vec4(0.7, 0.9, 1.0, slid > 1.0 ? inside(abs(m.x) - size * 0.35) * step(m.y, 0.0) * step(-slid, m.y) * 0.22 : 0.0), drop);
      drop.a *= wet * smoothstep(0.1, 0.35, leave);
      c = over(c, drop);
    }
  }
  c.a *= fading;
  return c;
}
