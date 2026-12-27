// fireworks: a rocket climbs with a tail of sparks, the shell opens into a ball of stars that slow down, droop and go
// out one after the other, and the next one lights the smoke it left. Behind them the sky gets a little darker, so
// they are seen over a white window too

const float EVERY = 0.9;        // seconds between rockets
const float CLIMB = 0.85;
const float LONGEST = 3.2;

// peony, willow, crackle, ring: how long it burns, how hard the air holds it, how fast it sinks, how long its trails are
const vec4 KINDS[4] = vec4[4](vec4(2.3, 2.7, 34.0, 0.2), vec4(3.2, 1.7, 82.0, 0.95), vec4(2.2, 2.5, 30.0, 0.42), vec4(2.1, 2.6, 30.0, 0.16));
// the stars of a ball, seen from outside: how far from its middle each circle of them is, and how many it has
const vec2 CIRCLES[5] = vec2[5](vec2(1.0, 46.0), vec2(0.9, 40.0), vec2(0.73, 33.0), vec2(0.5, 22.0), vec2(0.25, 10.0));

float flown(float s, float held_) { return 1.0 - exp(-max(s, 0.0) * held_); }
float sunk(float s, float heavy) { s = max(s, 0.0); return heavy * s * s / (1.0 + s * 0.55); }

vec4 effect(vec2 at) {
  float big = min(box.x, box.y);
  float dusk = ease(age / 0.8) * (1.0 - ease(leave));
  vec4 c = vec4(0.012, 0.016, 0.055, dusk * mix(0.8, 0.62, at.y / box.y));

  int shots = int(min(max(many, 1.0) * 6.0, 60.0));
  float lasting = span > 0.0 ? span - LONGEST - CLIMB : 1e5;
  int newest = int(floor(age / EVERY));
  vec3 light = vec3(0.0), onSmoke = vec3(0.0);
  float smoke = 0.0;

  for (int n = max(newest - 5, 0); n <= newest; n++) {
    if (n >= shots) continue;
    float id = float(n);
    float fired = id * EVERY + (n == 0 ? 0.0 : hash(vec2(id, 1)) * 0.3);
    float since = age - fired;
    if (since < 0.0 || (fired > lasting && n > 0)) continue;
    vec2 peak = n == 0 ? vec2(point.x, min(point.y, box.y * 0.4))
                       : vec2(box.x * (0.17 + 0.66 * fract(id * 0.618 + hash(3.0))), box.y * (0.24 + 0.2 * hash(vec2(id, 2))));
    float s = since - CLIMB;

    if (s < 0.0) {
      float u = since / CLIMB;
      vec2 from = vec2(peak.x + (hash(vec2(id, 4)) - 0.5) * box.x * 0.14, box.y + 20.0);
      vec2 rel = at - mix(from, peak, vec2(u, easeOut(u)));
      if (abs(rel.x) < 60.0 && rel.y > -40.0 && rel.y < 240.0) {
        rel.x -= (from.x - peak.x) * rel.y / box.y;
        float low = max(rel.y, 0.0);
        rel.x -= (noise(vec2(low / 26.0 - age * 9.0, id)) - 0.5) * low * 0.07;
        // the tail is loose sparks, not a line
        float wide = 1.3 + low * 0.045;
        float tail = exp(-rel.x * rel.x / (wide * wide)) * exp(-low / 70.0) * step(0.0, rel.y);
        tail *= 0.25 + 1.5 * smoothstep(0.55, 0.85, noise(vec2(rel.x / 1.8, rel.y / 5.0 - age * 60.0)));
        float d2 = dot(rel, rel);
        light += vec3(1.0, 0.62, 0.24) * tail + vec3(1.0, 0.86, 0.62) * (exp(-d2 / 6.0) * 1.4 + 0.35 * exp(-d2 / 160.0));
      }
      continue;
    }

    int kind = (n + int(hash(9.0) * 4.0)) % 4;
    vec4 is = KINDS[kind];
    if (s > LONGEST + 1.2) continue;
    vec3 hue = kind == 1 ? vec3(1.0, 0.66, 0.26) : turned(colour, fract(id * 0.29 + hash(vec2(id, 7)) * 0.12));
    vec3 other = kind == 0 ? turned(hue, 0.42) : kind == 2 ? vec3(1.0, 0.82, 0.5) : turned(hue, 0.55);
    float R = big * (0.36 + 0.07 * hash(vec2(id, 6)));
    vec2 rel = at - peak;
    float r2 = dot(rel, rel) / (R * R);

    // the smoke it leaves drifts off and swells; what burns now lights all of it
    vec2 drift = (rel - vec2(s * 22.0, sunk(s, is.z) * 0.6)) / (R * (0.62 + 0.12 * s));
    smoke += exp(-dot(drift, drift) * 1.6) * smoothstep(0.15, 1.0, s) * smoothstep(LONGEST + 1.2, 1.6, s);
    float open = min(s / 0.09, 1.0);
    onSmoke += hue * open * exp(-s * 1.7) * exp(-r2 * 0.9);
    light += mix(hue, vec3(1.0, 0.95, 0.85), 0.6) * open * exp(-s * 6.0) * (exp(-sqrt(r2) * 11.0) * 1.5 + 0.16 * exp(-r2 * 5.0));

    float edge = R * 1.12 + 26.0;
    float fall = sunk(s, is.z);
    vec2 span_ = vec2(abs(rel.x), max(rel.y - fall, -rel.y));
    if (s > is.x || max(span_.x, span_.y) > edge) continue;

    // a ring is flat and leans, everything else is a ball
    float a0 = hash(vec2(id, 8)) * TAU;
    mat2 lean = mat2(1.0);
    if (kind == 3) { float squash = 0.34 + 0.3 * hash(vec2(id, 11)), k = (hash(vec2(id, 12)) - 0.5) * 1.6;
      lean = mat2(cos(k), sin(k), -sin(k), cos(k)) * mat2(1.0, 0.0, 0.0, squash); }
    mat2 flat_ = inverse(lean);

    for (int i = 0; i < 5; i++) {
      if (kind == 3 && i != 0 && i != 4) continue;
      vec2 circle = CIRCLES[i];
      if (kind == 3) circle = i == 0 ? vec2(1.0, 52.0) : vec2(0.36, 16.0);
      mat2 seen = i == 0 ? lean : mat2(1.0);
      mat2 back = i == 0 ? flat_ : mat2(1.0);
      float out_ = R * circle.x;

      vec2 q = back * (rel - vec2(0.0, fall));
      if (length(q) > out_ * flown(s, is.y) * 1.1 + 40.0) continue;
      // when did the stars of this circle fly past here? What they shed there is still glowing
      float e = max(s - is.w * 3.4, 0.0), later = s;
      float short_ = 1.0, past = 1.0;
      for (int k = 0; k < 6; k++) {
        float mid = (e + later) * 0.5;
        float miss = out_ * flown(mid, is.y) - length(back * (rel - vec2(0.0, sunk(mid, is.z))));
        if (miss < 0.0) { e = mid; short_ = -miss; } else { later = mid; past = miss; }
      }
      e = mix(e, later, short_ / (short_ + past));      // between the last two, or the trail comes out as dots
      vec2 old = back * (rel - vec2(0.0, sunk(e, is.z)));
      float part = TAU / circle.y, start = a0 + float(i) * 1.7;

      // the two nearest stars as they are now, then the two whose trails are nearest
      for (int j = 0; j < 4; j++) {
        bool trail = j > 1;
        vec2 m = trail ? old : q;
        float nth = floor(mod(atan(m.y, m.x) - start, TAU) / part - 0.5) + float(j % 2);
        float star_ = mod(nth, circle.y);
        vec2 own = vec2(id * 97.0 + star_, float(i) + 20.0);
        float luck = hash(own), more = hash(own + vec2(0.0, 40.0));
        float angle = (nth + 0.5 + (luck - 0.5) * (kind == 3 ? 0.12 : 0.62)) * part + start;
        float when = trail ? e : s;
        vec2 dir = seen * vec2(cos(angle), sin(angle)) * out_ * (kind == 3 ? 1.0 : 0.94 + 0.12 * more);
        vec2 miss = rel - dir * flown(when, is.y) - vec2(0.0, sunk(when, is.z));
        float d2 = dot(miss, miss);
        if (d2 > 1600.0) continue;

        // each goes out in its own time
        float burns = is.x * (0.6 + 0.4 * hash(own + vec2(0.0, 80.0)));
        vec3 tint = i % 2 == 1 || i == 4 ? other : hue;
        if (kind == 0) tint = mix(hue, other, smoothstep(0.75, 1.15, s + 0.25 * more));
        tint = mix(vec3(1.0, 0.96, 0.88), tint, smoothstep(0.02, 0.4, s));

        if (trail) {
          float shed = exp(-(s - e) / is.w) * smoothstep(burns + is.w, burns * 0.7, s) * smoothstep(0.0, 0.12, e);
          float loose = 0.4 + 1.2 * smoothstep(0.35, 0.8, noise(vec2(e * (kind == 1 ? 40.0 : 24.0) - age * 2.0, star_ * 3.0 + id)));
          vec3 ember = mix(tint, kind == 1 ? vec3(1.0, 0.45, 0.12) : tint * tint, smoothstep(0.0, is.w * 1.6, s - e));
          light += ember * shed * loose * (exp(-d2 / 2.0) * 1.15 + 0.2 * exp(-d2 / 30.0));
        } else {
          float alive = smoothstep(burns, burns * 0.72, s);
          light += alive * (mix(tint, vec3(1.0), 0.75) * exp(-d2 / (kind == 1 ? 2.4 : 5.0)) * 1.7
                          + tint * (kind == 1 ? 0.3 : 0.8) * (exp(-d2 / 38.0) + 0.26 * exp(-d2 / 330.0)));
        }
      }
    }

    // a crackle ends in a cloud of tiny white pops
    if (kind == 2 && s > 0.8) {
      vec2 q = rel - vec2(0.0, fall);
      float where = length(q) / (R * flown(s, is.y));
      vec2 cell = floor(q / 13.0);
      float beat_ = age * 7.0 + hash(cell + 700.0) * 9.0;
      vec2 now = cell + floor(beat_) * 31.0;
      if (where < 1.12 && hash(now + 701.0) > 0.86) {
        vec2 m = q - (cell + 0.25 + 0.5 * hash2(now + 702.0)) * 13.0;
        float pop = exp(-fract(beat_) * 3.5) * smoothstep(0.8, 1.25, s) * smoothstep(is.x, is.x * 0.7, s) * smoothstep(1.12, 0.95, where) * smoothstep(0.2, 0.75, where);
        light += vec3(1.0, 0.93, 0.75) * pop * (exp(-dot(m, m) / 2.2) * 1.3 + exp(-abs(m.x * m.y) * 1.2 - dot(m, m) / 16.0) * 0.6);
      }
    }
  }

  float gone = 1.0 - smoothstep(0.55, 1.0, leave);
  if (smoke > 0.01) {
    float puff = layers(at / 105.0 + vec2(-age * 0.14, age * 0.05), 4);
    float side = layers(at / 105.0 + vec2(-age * 0.14, age * 0.05) + SUN.xy * 0.18, 2);
    float body = smoothstep(0.28, 0.75, puff) * min(smoke, 1.3);
    vec3 lit = vec3(0.13, 0.14, 0.2) * (0.8 + 1.2 * clamp(puff - side + 0.3, 0.0, 1.0)) + onSmoke * (0.35 + 0.9 * puff);
    c = over(c, vec4(min(lit, 1.0), body * 0.5 * gone));
  }
  light = (light + onSmoke * 0.1) * gone;
  float most = max(light.r, max(light.g, light.b));
  if (most > 0.002) {
    // past full brightness a light goes to white, as an eye sees it
    vec3 seen = mix(light / most, vec3(1.0), clamp((most - 1.0) * 0.6, 0.0, 0.9));
    c = over(c, vec4(seen, 1.0 - exp(-most * 1.7)));
  }
  return c;
}
