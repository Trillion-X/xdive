// under a tree: its soft shade moves over the desktop, sun comes through the gaps, and leaves let go and tumble down.
// The near ones are large and soft, the far ones small, and no two are alike

// one leaf. m: from its middle, x along it, 1 is half its length. Below 0 inside. Three kinds grow here
float leaf(vec2 m, float kind) {
  if (kind < 0.42) {                                     // long, pointed at both ends
    float x = clamp(m.x * 0.5 + 0.5, 0.0, 1.0);
    return max(abs(m.y) - 0.44 * sin(PI * pow(x, 0.75)), abs(m.x) - 1.0);
  }
  float a = atan(m.y, m.x + 0.35), r = length(m + vec2(0.35, 0.0));
  if (kind < 0.76) {                                     // five fingers, as a maple has
    float finger = abs(fract(a / 1.05 + 0.5) - 0.5) * 2.0;
    float long_ = mix(1.3, 0.62, smoothstep(0.0, 2.7, abs(a)));
    return r - long_ * (mix(1.0, 0.46, pow(finger, 0.75)) + 0.05 * abs(fract(a * 4.3) - 0.5));
  }
  // round, with a tip and a heart at the stalk
  return r - 0.86 * (1.0 + 0.42 * exp(-abs(a) * 3.2) - 0.5 * exp(-(PI - abs(a)) * 2.6));
}

// the leaves of one depth, falling in their own squares. size: half a leaf. soft: how far out of focus
vec4 falling(vec2 at, float time, float size, float soft, float speed_, float share, float key, vec3 sap) {
  float gap = size * 4.6;
  vec2 blown = vec2(time * speed_ * 0.32 + sin(time * 0.5 + key) * 26.0, time * speed_);
  vec2 p = (at - blown) / gap;
  vec2 cell = floor(p - 0.5);
  vec4 c = vec4(0.0);
  for (int n = 0; n < 4; n++) {
    vec2 id = cell + vec2(n & 1, n >> 1);
    if (hash(id + key) > share) continue;
    vec2 luck = hash2(id + key + 7.0), more = hash2(id + key + 19.0);
    vec2 rest = (id + 0.35 + 0.3 * luck) * gap;
    // it lets go up in the tree: none is ever simply there
    if (rest.y > -size) continue;
    float beat_ = time * (0.9 + 0.7 * more.x) + luck.x * TAU;
    vec2 mid = rest + blown + vec2(sin(beat_), 0.35 * sin(beat_ * 2.0)) * size * 0.75;
    float own = size * (0.72 + 0.5 * more.y);
    vec2 m = at - mid;
    float far = dot(m, m);
    if (far > 9.0 * own * own) continue;

    // it rocks as it slides through the air, and turns over: then it is narrow, and shows its pale back
    float angle = luck.y * TAU + sin(beat_ + 0.8) * 0.9 + time * (more.x - 0.5) * 0.8;
    float over_ = cos(beat_ * 0.83 + more.y * TAU);
    float thin = sign(over_) * max(abs(over_), 0.16);
    vec2 dir = vec2(cos(angle), sin(angle));
    vec2 q = vec2(dot(m, dir), dot(m, vec2(-dir.y, dir.x)) / thin) / own;
    q.y += q.x * q.x * 0.14;
    float blur = max(soft, pixel) / own;
    float kind = hash(id + key + 31.0);
    float edge = smoothstep(blur, -blur, leaf(q, kind) * mix(abs(thin), 1.0, 0.35));

    // its shadow on the windows, farther off the nearer it is to you
    vec2 s = q - vec2(dot(-SUN.xy, dir), dot(-SUN.xy, vec2(-dir.y, dir.x)) / thin) * 0.5;
    c = over(c, vec4(0.03, 0.05, 0.06, smoothstep(blur + 0.35, -blur - 0.35, leaf(s, kind)) * 0.26));
    if (edge <= 0.0) continue;

    float ripe = hash(id + key + 43.0);
    // from green through gold and rust to wine red, each a little deeper in colour than the last
    vec3 tint = ripe < 0.3 ? sap : turned(sap, ripe < 0.58 ? -0.11 : ripe < 0.84 ? -0.17 : -0.225);
    float grey = dot(tint, vec3(0.33));
    tint = clamp(mix(vec3(grey), tint, ripe < 0.3 ? 1.0 : 1.45) * (ripe < 0.3 ? 1.0 : ripe < 0.58 ? 1.5 : ripe < 0.84 ? 1.35 : 0.95), 0.0, 1.0);
    vec2 lean = normalize(vec2(-dir.y, dir.x) * thin + 0.01);
    float lit = 0.62 + 0.3 * dot(lean, SUN.xy) * (1.0 - abs(thin)) + 0.32 * abs(thin) + 0.16 * sign(q.y) * dot(vec2(-dir.y, dir.x), SUN.xy);
    tint *= lit * (0.86 + 0.28 * noise(q * 3.0 + luck * 40.0));
    if (thin < 0.0) tint = mix(tint, vec3(0.8, 0.8, 0.66), 0.24);
    // veins, where it is sharp enough to show any
    float crisp = 1.0 - smoothstep(0.04, 0.14, blur);
    if (crisp > 0.0) {
      float mid_ = abs(q.y - q.x * q.x * 0.02);
      float ribs = abs(fract((q.x - mid_ * 0.9) * 3.4) - 0.5);
      float vein = max(smoothstep(0.045, 0.01, mid_), 0.5 * smoothstep(0.4, 0.5, ribs) * step(mid_, 0.6));
      tint = mix(tint, tone(tint, 0.65), vein * 0.55 * crisp);
    }
    c = over(c, vec4(tint, edge * 0.97));
  }
  return c;
}

vec4 effect(vec2 at) {
  // a fine pattern slid fast across the screen flickers, so the wind is never quick
  float time = age * min(speed, 1.3);
  float gone = 1.0 - smoothstep(0.35, 1.0, leave);
  float come = ease(enter);
  vec4 c = vec4(0.0);

  // the shade of the crown, out of focus, thick above and at the corners, with round coins of sun in it
  float high = at.y / (box.y * reach);
  float side = min(at.x, box.x - at.x) / box.x;
  float thick = 1.12 - high * (0.75 + side * 1.1);
  if (thick > -0.55) {
    vec2 sway = vec2(sin(time * 0.8 + at.y / 260.0) * 10.0, sin(time * 0.6 + at.x / 310.0) * 7.0);
    vec2 p = at + sway;
    float leafy = layers(mat2(0.8, 0.6, -0.6, 0.8) * p / 74.0, 4);
    float cover = smoothstep(0.34, 0.8, leafy + (thick - 0.5) * 0.34) * smoothstep(-0.55, 0.35, thick);
    vec3 gaps = cells(p / 64.0);
    float coin = smoothstep(0.44, 0.2, gaps.x) * smoothstep(0.0, 0.12, gaps.y - gaps.x) * step(0.5, gaps.z) * smoothstep(-0.2, 0.6, thick);
    c = vec4(1.0, 0.94, 0.7, coin * 0.3 * (0.7 + 0.3 * sin(time * 0.9 + gaps.z * 40.0)));
    c = over(c, vec4(colour * 0.17, cover * (1.0 - coin * 0.72) * shade));
    c.a *= come * gone;
  }

  // the deeper the shade reaches, the more of them fall
  float much = clamp(reach * 0.9, 0.0, 0.75);
  vec4 leaves_ = falling(at, time, 9.0, 1.0, 74.0, much * 0.8, 100.0, colour);
  leaves_ = over(leaves_, falling(at, time, 25.0, 0.0, 128.0, much, 300.0, colour));
  leaves_ = over(leaves_, falling(at, time, 66.0, 9.0, 215.0, much * 0.55, 500.0, colour));
  leaves_.a *= gone;
  return over(c, leaves_);
}
