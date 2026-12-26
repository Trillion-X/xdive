// one colour that rolls across from a spot like a swell of dye: a bright lip leads, the colour thins behind it

vec4 effect(vec2 at) {
  vec2 from = point;
  float far = max(max(length(from), length(box - from)), max(length(from - vec2(box.x, 0.0)), length(from - vec2(0.0, box.y))));
  vec2 m = at - from;
  float r = length(m);
  float angle = atan(m.y, m.x);
  vec2 dir = vec2(cos(angle), sin(angle));
  // the lip is uneven, as anything liquid is
  float rough = (noise(dir * 3.0 + vec2(0.0, t * 0.9)) - 0.5) * 90.0 + (noise(dir * 9.0 + vec2(t * 1.4, 5.0)) - 0.5) * 30.0;
  // never across in much under a second and a half: its bands going by that fast would flash
  float run = clamp(age / max((span > 0.0 ? span : 1.6) / max(speed, 0.001), 1.3), 0.0, 1.0);
  float front = pow(run, 0.82) * (far + 620.0) - 40.0;
  float d = r + rough * smoothstep(0.0, 300.0, front) - front;          // below 0 behind the lip
  float body = smoothstep(3.0, -14.0, d) * exp(min(d, 0.0) / (210.0 + front * 0.14));
  float lip = exp(-pow((d + 9.0) / 9.0, 2.0));
  float fade = 1.0 - smoothstep(0.82, 1.0, leave);

  vec4 c = vec4(colour, body * strength);
  // a second, paler wave follows close
  float after = d + 150.0 + rough * 0.6;
  c = over(c, vec4(tone(colour, 0.45), smoothstep(3.0, -10.0, after) * exp(min(after, 0.0) / 90.0) * strength * 0.7));
  c = over(c, vec4(tone(colour, 0.8), lip * 0.9 * smoothstep(0.0, 60.0, front)));
  c = over(c, vec4(tone(colour, 0.35), exp(-pow((d - 14.0) / 16.0, 2.0)) * 0.22));
  c = over(c, vec4(tone(colour, -0.55), exp(-pow((d + 30.0) / 13.0, 2.0)) * 0.2));

  // drops flung ahead of it
  vec2 polar = vec2(angle * 26.0, (r - front) / 26.0);
  vec2 cell = floor(polar);
  if (cell.y >= 1.0 && cell.y <= 3.0 && hash(cell + 17.0) > 0.86) {
    vec2 spot_ = cell + 0.25 + 0.5 * hash2(cell);
    float dd = length((polar - spot_) * vec2(r / 26.0, 26.0)) - 2.0 - 5.0 * hash(cell + 3.0) / cell.y;
    c = over(c, vec4(tone(colour, 0.3), inside(dd) * 0.85 * smoothstep(0.0, 120.0, front)));
  }
  c.a *= fade;
  return c;
}
