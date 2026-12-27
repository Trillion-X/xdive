// lines that rush past, inked as in a comic: tapered strokes stream out from a clear middle

vec4 effect(vec2 at) {
  vec2 m = at - point;
  float r = length(m);
  float angle = atan(m.y, m.x);
  float far = max(max(length(point), length(box - point)), max(length(point - vec2(box.x, 0.0)), length(point - vec2(0.0, box.y))));
  // drawn twelve times a second, as a cartoon is
  float held_ = floor(age * 12.0) / 12.0;
  float come = spring(age / 0.45);
  float go = easeIn(leave);
  float clear_ = opening * min(box.x, box.y) * mix(2.6, 1.0, come) + go * far * 1.3;

  vec4 c = vec4(0.0);
  for (int layer = 0; layer < 3; layer++) {
    float k = float(layer);
    float count = floor((70.0 + 45.0 * k) * min(sqrt(many), 2.0));
    float wedge = angle / TAU * count + k * 0.37;
    float id = mod(floor(wedge), count);
    vec2 key = vec2(id, k * 31.0 + 3.0);
    if (hash(key) < 0.42) continue;
    float off = (fract(wedge) - 0.5 - (hash(key + 1.0) - 0.5) * 0.5) / count * TAU * r;
    // each stroke flies outward, again and again, long and sharp at the tail
    float flight = fract(held_ * (0.9 + 1.1 * hash(key + 2.0)) * speed + hash(key + 3.0));
    // a middle opened wider than the box leaves no room for strokes
    if (far - clear_ < 1.0) continue;
    float head = clear_ + (far - clear_) * (0.15 + flight * 1.35);
    float length_ = (far - clear_) * (0.35 + 0.5 * hash(key + 4.0));
    float along = (r - (head - length_)) / length_;
    float inner = clear_ * (0.9 + 0.55 * hash(key + 5.0));
    if (along <= 0.0 || r < inner) continue;
    float thick = (2.0 + 8.0 * hash(key + 6.0) * hash(key + 7.0) + k) * smoothstep(0.0, 0.85, along) * smoothstep(1.35, 0.95, along)
                * smoothstep(inner, inner + 140.0, r);
    float ink = clamp((thick - abs(off)) / pixel + 0.5, 0.0, 1.0);
    float rim = clamp((thick + 1.8 - abs(off)) / pixel + 0.5, 0.0, 1.0) * step(0.4, thick);
    bool white = hash(key + 8.0) > 0.4;
    vec3 dark = tone(colour, -0.85) * 0.3;
    c = over(c, vec4(white ? dark : vec3(1.0), rim * 0.55));
    c = over(c, vec4(white ? mix(colour, vec3(1.0), 0.75) : dark, ink * 0.93));
  }

  // the edge of the picture darkens with the speed of it
  float rim = smoothstep(min(clear_ * 1.3, far), far * 1.02, r);
  c = over(vec4(tone(colour, -0.8) * 0.3, rim * rim * 0.42 * ease(age / 0.3) * (1.0 - go)), c);
  c.a *= 1.0 - smoothstep(0.75, 1.0, leave);
  return c;
}
