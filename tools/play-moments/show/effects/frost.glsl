// frost that grows ferns from the corners. A wipe leaves water, and the ice creeps back over it

// one feather of ice: a curved stem, side arms at sixty degrees, and small arms on those. 0 to 1 how much ice
float feather(vec2 q, float len, float grown, float key) {
  float u = q.x, v = q.y;
  float reached = min(len, grown);
  if (u < -6.0 || u > reached + 40.0 || abs(v) > len * 0.42 + 8.0) return 0.0;
  float ice = 0.0;
  float thin = clamp(1.0 - u / len, 0.0, 1.0);
  if (u < reached) ice = clamp((0.5 + 1.9 * thin - abs(v)) / pixel + 0.5, 0.0, 1.0);

  float side = sign(v);
  float b = u - abs(v) * 0.577;
  const float GAP = 19.0;
  float k = floor(b / GAP + 0.5);
  float root = k * GAP;
  if (root <= 4.0 || root >= reached) return ice;
  float id = key + k * 2.0 + side * 0.5 + 0.5;
  float arm = min((len - root) * 0.5, 120.0) * (0.15 + 1.05 * hash(id));
  float along = abs(v) * 1.155;
  float tip = min(arm, (grown - root) * 0.75);
  if (along > tip + 12.0) return ice;
  float off = (b - root - (hash(id + 3.0) - 0.5) * 11.0) * 0.866 - sin(along / 37.0 + id) * along * 0.06 - (hash(id + 4.0) - 0.5) * along * 0.14;
  if (along < tip) ice = max(ice, clamp((0.25 + 1.1 * (1.0 - along / max(arm, 1.0)) - abs(off)) / pixel + 0.5, 0.0, 1.0));

  float c = along - abs(off) * 0.577;
  float m = floor(c / 6.5 + 0.5);
  float sub = m * 6.5;
  if (sub <= 2.0 || sub >= tip) return ice;
  float twig = min((arm - sub) * 0.36, 17.0) * (0.3 + 0.9 * hash(id * 13.0 + m + step(0.0, off) * 71.0));
  if (abs(off) * 1.155 < min(twig, (tip - sub) * 0.6)) {
    ice = max(ice, clamp((0.6 - abs(c - sub) * 0.866) / pixel + 0.5, 0.0, 1.0) * 0.85);
  }
  return ice;
}

vec4 effect(vec2 at) {
  vec2 corner = vec2(at.x < box.x * 0.5 ? 0.0 : box.x, at.y < box.y * 0.5 ? 0.0 : box.y);
  vec2 inward = vec2(corner.x < 1.0 ? 1.0 : -1.0, corner.y < 1.0 ? 1.0 : -1.0);
  vec2 p = (at - corner) * inward;           // from the nearest corner, both ways pointing in
  float full = reach * min(box.x, box.y) * 1.25;
  float grown = max(full * 1.15 * easeOut(clamp(age / 3.6, 0.0, 1.0) * 0.92 + age * 0.006), 4.0);
  float which = step(1.0, corner.x) + 2.0 * step(1.0, corner.y);

  // thickness of the white: most in the corners, a skin along the edges
  float rough = layers(at / 90.0, 4);
  float near = length(p * vec2(0.85, 1.0));
  float thick = smoothstep(grown * 0.95, grown * 0.15, near + (rough - 0.5) * 190.0);
  float edge = min(min(at.x, box.x - at.x), min(at.y, box.y - at.y));
  thick = max(thick, smoothstep(34.0, 0.0, edge + (rough - 0.5) * 60.0) * 0.6 * ease(age / 2.0));

  float ice = 0.0, shade = 0.0;
  if (near < grown + 60.0) {
    for (int i = 0; i < 6; i++) {
      float key = which * 977.0 + float(i) * 131.0 + 7.0;
      float a = (float(i) + 0.2 + 0.6 * hash(key)) / 6.0 * 1.75 - 0.09;
      vec2 dir = vec2(cos(a), sin(a));
      float len = full * (0.45 + 0.65 * hash(key + 1.0)) * (i == 2 || i == 3 ? 1.15 : 0.85);
      vec2 q = vec2(dot(p, dir), dot(p, vec2(-dir.y, dir.x)));
      q.y += q.x * q.x / len * (hash(key + 2.0) - 0.5) * 0.55 + (noise(q.x / 55.0 + key) - 0.5) * 7.0;
      ice = max(ice, feather(q, len, grown, key));
      if (i > 0 && i < 5) shade = max(shade, feather(q + vec2(-1.6, 1.6), len, grown, key));
    }
  }

  float melt = ease(leave);
  float wiped = wipedAt(at);
  // ice comes back in patches, feathers first, and goes the same way when it melts
  float hold = noise(at / 17.0) * 0.55 + noise(at / 4.3) * 0.2 + 0.12;
  float gone = max(wiped * 1.05, melt * 1.25);
  float solid = smoothstep(gone - 0.08, gone + 0.08, hold + ice * 0.22);
  float soft = smoothstep(gone - 0.22, gone + 0.22, hold);

  vec4 c = vec4(0.0);
  if (thick > 0.0 || ice > 0.0 || shade > 0.0) {
    vec3 grain = cells(at / 5.5);
    float needle = pow(1.0 - abs(noise(vec2(at.x + at.y, (at.x - at.y) * 4.0) / 17.0) * 2.0 - 1.0), 8.0);
    float haze = thick * (0.16 + 0.5 * thick * rough + 0.12 * grain.z + 0.25 * needle);
    c = vec4(mix(vec3(0.68, 0.81, 0.95), vec3(0.97, 0.99, 1.0), clamp(thick * rough * 1.5 + needle * 0.5, 0.0, 1.0)), haze * soft * 0.92);
    c = over(c, vec4(0.23, 0.4, 0.62, max(shade - ice, 0.0) * 0.42 * solid));
    c = over(c, vec4(mix(vec3(0.82, 0.9, 1.0), vec3(1.0), thick + grain.z * 0.3), ice * (0.72 + 0.26 * thick) * solid));
    // single crystals that catch the light
    float spark = step(0.93, grain.z) * smoothstep(0.22, 0.0, grain.x) * (0.5 + 0.5 * sin(t * 1.3 + grain.z * 90.0));
    c = over(c, vec4(1.0, 1.0, 1.0, spark * thick * solid));
  }

  c.a *= 1.0 - smoothstep(0.5, 0.95, leave);

  // water left behind: a bright lip where the finger stopped, and beads inside
  float frosted = max(thick, ice);
  float water = max(wiped, melt * 0.9 * smoothstep(0.1, 0.5, melt)) * (1.0 - smoothstep(0.7, 1.0, leave));
  if (water > 0.01 && frosted > 0.02) {
    vec2 slope = vec2(wipedAt(at + vec2(4, 0)) - wipedAt(at - vec2(4, 0)), wipedAt(at + vec2(0, 4)) - wipedAt(at - vec2(0, 4)));
    float steep = length(slope);
    if (steep > 0.02) {
      float facing = dot(slope / steep, -SUN.xy);
      float lip = smoothstep(0.02, 0.35, steep) * frosted;
      c = over(c, facing > 0.0 ? vec4(1.0, 1.0, 1.0, lip * facing * 0.75) : vec4(0.16, 0.32, 0.5, -lip * facing * 0.4));
    }
    vec2 cell = floor(at / 15.0);
    vec2 pos = (cell + 0.25 + 0.5 * hash2(cell + 9.0)) * 15.0;
    float size = 4.6 * hash(cell + 11.0) * hash(cell + 12.0) * smoothstep(0.1, 0.6, water) * step(0.35, frosted);
    if (size > 0.8) {
      vec2 m = at - pos - vec2(0.0, melt * melt * 50.0 * hash(cell + 13.0));
      float d = length(m) - size;
      c = over(c, vec4(0.2, 0.38, 0.6, inside(d) * smoothstep(-0.4, 0.9, dot(m, -SUN.xy) / size) * 0.45));
      c = over(c, vec4(0.85, 0.95, 1.0, inside(d) * 0.16 + inside(abs(d + 0.6) - 0.6) * 0.45));
      c = over(c, vec4(1.0, 1.0, 1.0, inside(length(m - SUN.xy * size * 0.45) - size * 0.22)));
    }
  }
  return c;
}
