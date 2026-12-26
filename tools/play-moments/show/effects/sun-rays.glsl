// the sun comes out in a corner: shafts reach across one after another, turn a little, and go in one by one

vec4 effect(vec2 at) {
  vec2 corner = vec2(point.x <= box.x * 0.5 ? 0.0 : box.x, point.y <= box.y * 0.62 ? 0.0 : box.y);
  vec2 sun = corner + vec2(corner.x == 0.0 ? -30.0 : 30.0, corner.y == 0.0 ? -40.0 : 40.0);
  vec2 rel = at - sun;
  float r = length(rel) / length(box);
  float a = atan(abs(rel.y), abs(rel.x));                    // 0 along the side, up to a quarter turn
  float turn = t * 0.028;

  // three sizes of shaft, drifting against each other so they open and close
  float one = noise(vec2(a * 11.0 + turn * 2.0, t * 0.09));
  float two = noise(vec2(a * 27.0 - turn * 5.0 + 3.0, t * 0.13));
  float three = noise(vec2(a * 71.0 + turn * 9.0, t * 0.2 + 7.0));
  float shaft = smoothstep(0.42, 0.95, one * 0.62 + two * 0.38) + smoothstep(0.55, 1.0, two * 0.55 + three * 0.45) * 0.5;

  // each shaft has its own moment to reach out and to go
  float own = noise(a * 9.0 + 40.0);
  float out_ = easeOut((age - own * 1.1) / 1.4) * 1.5;
  float back = ease((leave * 1.7 - own * 0.7));
  float reaching = smoothstep(out_, out_ - 0.4, r) * (1.0 - back);

  float fall = exp(-r * 1.15);
  float motes = layers(vec3(at / 130.0 + vec2(-t * 0.05, -t * 0.03), t * 0.07), 3);
  float light = shaft * fall * reaching * (0.6 + 0.8 * motes);

  vec3 gold = colour;
  vec4 c = vec4(mix(gold, vec3(1.0, 0.97, 0.88), clamp(light * 0.6, 0.0, 1.0)), clamp(light * strength, 0.0, 0.75));

  // the sun itself, just out of sight, and the glare it makes
  float near = length(rel) / 340.0;
  float up = ease(age / 1.2) * (1.0 - ease(leave));
  c = over(c, vec4(mix(gold, vec3(1.0), 0.6), exp(-near * near * 1.6) * 0.8 * up));
  c = over(c, vec4(gold, exp(-near * 0.9) * 0.22 * up));

  // rings the glass of a lens throws, along the line to the middle
  vec2 middle = box * 0.5;
  for (int i = 0; i < 4; i++) {
    float k = float(i);
    vec2 pos = mix(sun, middle * 2.0 - sun, 0.3 + 0.17 * k + 0.06 * hash(k + 3.0));
    float size = 16.0 + 46.0 * hash(k + 1.0);
    float d = length(at - pos) / size;
    float disc = smoothstep(1.0, 0.86, d) * (0.45 + 0.55 * smoothstep(0.4, 1.0, d));
    c = over(c, vec4(turned(mix(gold, vec3(1.0), 0.25), hash(k + 2.0) * 0.5 - 0.15), disc * 0.13 * up));
  }

  // dust turning in the light
  vec2 p = at + vec2(t * -7.0, t * -4.0) + vec2(sin(at.y / 80.0 + t * 0.3), cos(at.x / 80.0 + t * 0.26)) * 14.0;
  vec2 cell = floor(p / 40.0);
  if (hash(cell + 2.0) > 0.72) {
    vec2 pos = (cell + 0.2 + 0.6 * hash2(cell)) * 40.0;
    float speck = smoothstep(2.4, 0.4, length(p - pos)) * max(sin(t * (0.6 + hash(cell)) + hash(cell + 4.0) * TAU), 0.0);
    c = over(c, vec4(1.0, 0.95, 0.75, speck * clamp(light * 2.5, 0.0, 1.0)));
  }
  return c;
}
