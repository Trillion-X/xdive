// a dimmed room: soft pools of coloured light wander over the windows, and a mirror ball sends its spots round the
// walls, all together. Nothing blinks: every change takes seconds

// the spots of one lamp. The ball hangs before the middle of the wall, so its spots are round there and long at the edges
float spots(vec2 m, float far, float gap, float turn, float key, out float which) {
  float round_ = atan(m.x, far);
  float up = atan(m.y * cos(round_), far);
  float row = floor(up / gap);
  float wide = gap / max(cos((row + 0.5) * gap), 0.3);
  round_ += turn + hash(vec2(row, key)) * wide;
  vec2 id = vec2(floor(round_ / wide), row + key * 50.0);
  vec2 whole = vec2(fract(round_ / wide) - 0.5, fract(up / gap) - 0.5);
  vec2 f = whole - (hash2(id) - 0.5) * 0.34;
  which = hash(id + 7.0);
  if (which < 0.3) return 0.0;          // facets that are turned away from the lamp
  float size = 0.085 + 0.075 * hash(id + 9.0);
  float d = length(f) / size;
  // its glow has to be gone where its own square of the wall ends
  float rest = smoothstep(0.5, 0.28, max(abs(whole.x), abs(whole.y)));
  return (smoothstep(1.2, 0.6, d) * 0.9 + 0.3 * exp(-d * d * 0.3) * rest) * (0.35 + 0.65 * hash(id + 11.0));
}

vec4 effect(vec2 at) {
  // however fast it is asked to go, a lamp takes seconds to cross, so nothing can ever strobe
  float time = age * min(speed, 1.4);
  float on = ease(age / 1.4) * (1.0 - ease(leave));
  vec2 m = at - box * vec2(0.5, 0.3);
  float corner = dot(m, m) / dot(box, box);
  vec4 c = vec4(0.025, 0.01, 0.075, min(dim * (1.3 + 0.8 * corner), 0.92) * on);

  // light adds up where pools cross, as it does on a wall
  vec3 light = vec3(0.0);
  float big = max(box.x, box.y * 0.9);
  for (int i = 0; i < 5; i++) {
    float k = float(i);
    float own = ease((age - 0.22 * k) / 1.1) * (1.0 - ease(leave * 1.8 - 0.16 * k));
    if (own <= 0.0) continue;
    vec3 gel = turned(colour, k * 0.2);
    vec2 aim = box * vec2(0.1 + 0.2 * k + 0.2 * sin(time * (0.36 + 0.06 * mod(k * 3.0, 5.0)) + k * 2.3),
                          0.5 + 0.34 * sin(time * (0.27 + 0.03 * k) + k * 4.1 + hash(k + 3.0) * 3.0));
    vec2 lamp = vec2(box.x * (0.02 + 0.24 * k), -box.y * 0.12);
    vec2 axis = aim - lamp;
    float len = length(axis);
    vec2 dir = axis / len;

    // the pool: a full middle and a long soft edge, longer the way the light leans
    vec2 q = vec2(dot(at - aim, vec2(-dir.y, dir.x)), dot(at - aim, dir) * 0.8) / (big * 0.098);
    float d = length(q);
    light += gel * (0.8 * smoothstep(1.65, 0.35, d) + 0.24 * exp(-d * d * 0.3)) * own;

    // a breath of the beam in the air
    float along = dot(at - lamp, dir), across = dot(at - lamp, vec2(-dir.y, dir.x));
    float wide = 10.0 + max(along, 0.0) * 0.13;
    float beam = exp(-across * across / (wide * wide)) * smoothstep(0.0, 60.0, along) * smoothstep(len * 1.02, len * 0.35, along);
    light += tone(gel, 0.25) * beam * 0.2 * own;
  }

  float turn = time * 0.13, one, two;
  float white = spots(m, box.x * 0.4, 0.105, turn, 1.0, one);
  float tinted = spots(m + box * 0.03, box.x * 0.46, 0.15, turn * 0.93 + 2.0, 2.0, two);
  light += vec3(1.0, 0.95, 0.86) * white * 1.5 * on;
  light += mix(turned(colour, floor(two * 5.0) * 0.2), vec3(1.0), 0.35) * tinted * 1.1 * on;

  float most = max(light.r, max(light.g, light.b));
  if (most > 0.002) {
    vec3 seen = mix(light / most, vec3(1.0), clamp((most - 1.0) * 0.5, 0.0, 0.7));
    c = over(c, vec4(seen, (1.0 - exp(-most * 1.15)) * 0.92));
  }
  return c;
}
