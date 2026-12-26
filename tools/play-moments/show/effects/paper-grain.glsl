// a sheet of thin paper over the desktop: it settles in softly, with its tooth, fibres and gentle waves, and at the
// end somebody takes it by the corner and turns it over like a page

// the height of the surface: the tooth of the paper
float tooth(vec2 p) { return noise(p / 1.7) * 0.5 + noise(p / 3.6 + 7.0) * 0.6 + noise(p / 11.0 + 3.0) * 0.5; }

vec4 effect(vec2 at) {
  // the turned page rolls round a tube as wide as this. x: how far past the line where it leaves the desk
  float tube = min(box.x, box.y) * 0.13;
  vec2 dir = normalize(vec2(0.8, 0.6));
  float turning = leave * leave * (1.6 - 0.6 * leave);
  float x = leave > 0.0 ? dot(at - box, dir) + turning * (dot(box, dir) + tube * 3.2) : -1e4;
  vec2 p = at;                    // which spot of the sheet is seen here
  float back = 0.0, bow = 0.0;    // its back, and how it leans there, along dir
  float seen = step(x, 0.0), shadow = 0.0;

  if (x > -2.0 * length(box)) {
    // the part that lies back over the sheet, or stands up on the tube
    float k = clamp(x / tube, 0.0, 1.0);
    float along = x <= 0.0 ? PI * tube - x : tube * (PI - asin(k));
    vec2 q = at + (along - x) * dir;
    float in_ = toBox(q - box * 0.5, box * 0.5, 2.0);
    if (x < tube && in_ < 0.0) {
      p = q; back = 1.0; seen = 1.0;
      bow = x <= 0.0 ? 0.0 : k;
    } else {
      if (x < tube) shadow = exp(-max(in_, 0.0) / 26.0) * 0.34 * smoothstep(tube, 0.0, x);
      if (x > 0.0 && x < tube) {                         // the front, still on its way up
        vec2 f = at + (tube * asin(k) - x) * dir;
        if (all(lessThan(f, box))) { p = f; seen = 1.0; bow = -k; shadow = max(shadow, k * 0.5); }
      } else if (x >= tube) {
        seen = 0.0;
        shadow = exp(-(x - tube) / 34.0) * 0.3 * smoothstep(0.0, 0.12, leave);
      }
    }
  }
  if (seen <= 0.0) return vec4(0.07, 0.05, 0.03, shadow * smoothstep(1.0, 0.85, leave));

  // it comes as if breathed on: everywhere at once, a little sooner here than there
  float broad = noise(p / 260.0 + 3.0);
  float come = smoothstep(0.0, 0.62, enter * 1.62 - broad);

  float lit = tooth(p) - tooth(p - SUN.xy * 1.2);
  float wave = noise(p / 240.0 + 9.0) - noise(p / 240.0 - SUN.xy * 0.07 + 9.0);
  float pulp = layers(mat2(0.8, 0.6, -0.6, 0.8) * p / 90.0, 3);
  vec3 sheet = mix(colour, vec3(1.0, 0.985, 0.95), 0.42 + 0.2 * pulp);
  float body = mix(clamp(strength * (0.3 + (pulp - 0.5) * 0.07), 0.0, 0.6), 0.97, back);
  body = mix(body, max(body, 0.8), abs(bow));
  vec4 c = vec4(sheet, body);
  float light = lit * 0.24 + wave * 1.5;
  c = over(c, light > 0.0 ? vec4(1.0, 0.99, 0.95, min(light, 0.4) * strength) : vec4(0.25, 0.18, 0.11, min(-light, 0.36) * strength));

  // fibres: short curved hairs, some dark, some pale
  vec2 cell = floor(p / 34.0);
  for (int n = 0; n < 4; n++) {
    vec2 id = cell - vec2(n & 1, n >> 1);
    float luck = hash(id + 6.0);
    if (luck < 0.35) continue;
    float a = hash(id + 3.0) * TAU;
    vec2 way = vec2(cos(a), sin(a)), m = p - (id + hash2(id + 2.0)) * 34.0;
    float u = clamp(dot(m, way), 0.0, 5.0 + 17.0 * hash(id + 4.0));
    float off = length(m - way * u - vec2(-way.y, way.x) * sin(u / 6.0 + a) * 1.8);
    float line = clamp(1.1 - off / 0.7, 0.0, 1.0) * strength;
    c = over(c, luck > 0.7 ? vec4(1.0, 0.98, 0.93, line * 0.42) : vec4(0.4, 0.29, 0.18, line * 0.3));
  }

  // old edges are a little browner
  float inset = min(min(p.x, box.x - p.x), min(p.y, box.y - p.y));
  c = over(c, vec4(0.5, 0.34, 0.16, exp(-max(inset + (pulp - 0.5) * 26.0, 0.0) / 34.0) * 0.24 * strength));

  if (leave > 0.0) {
    // light runs round the tube: bright where it faces up, dark where it turns under
    float turn_ = back > 0.0 ? 0.5 * smoothstep(0.35, 1.0, bow) : 0.55 * -bow;
    c = over(c, vec4(0.2, 0.13, 0.07, turn_));
    c = over(c, vec4(1.0, 0.99, 0.95, back * exp(-pow((bow - 0.2) / 0.2, 2.0)) * 0.5 * step(0.001, bow + 0.4)));
    c = over(c, vec4(0.07, 0.05, 0.03, shadow * (1.0 - back)));
  }
  c.a *= come;
  return c;
}
