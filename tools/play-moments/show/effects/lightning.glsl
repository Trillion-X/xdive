// one stroke of lightning: the sky lowers, a faint leader feels its way down, the bolt lights the cloud from the inside
// and the rain under it, then breaks into beads as it cools. One bright moment and one dim glow later. Never more

// how far the channel is off its straight way at this height, and how steeply it runs there: kinks on kinks
vec2 jag(float y, float key, int count) {
  vec2 sum = vec2(0.0);
  float step_ = 170.0, size = 92.0;
  for (int i = 0; i < count; i++) {
    float a = y / step_, j = floor(a), from = hash(vec2(j, key + float(i))), to = hash(vec2(j + 1.0, key + float(i)));
    sum += vec2((mix(from, to, a - j) - 0.5) * size, (to - from) * size / step_);
    step_ *= 0.42; size *= 0.45;
  }
  return sum;
}

vec3 bolt;   // how much of this spot is channel, its near light, its wide light

// d: to the line itself. beside: the same without its small kinks, or its wide light comes out in steps
void shine(float d, float beside, float wide, float bright) {
  bolt = max(bolt, bright * vec3(clamp((wide - d) / pixel + 0.5, 0.0, 1.0), exp(-d / 5.0), exp(-beside / 34.0)));
}

// one branch from its fork to its point: thinner and darker all the way, and round at the end
void branch(vec2 m, float key, float long_, float lean, float thick, float bright) {
  float u = m.y / long_;
  if (u < -0.2 || u > 1.2 || abs(m.x - lean * m.y) > 170.0) return;
  float down = clamp(m.y, 0.0, long_);
  vec2 off = jag(down * 1.4, key, 4);
  float slope = lean + off.y;
  vec2 miss = vec2(m.x - lean * down - (off.x - jag(0.0, key, 4).x) * 0.72, m.y - down);
  u = clamp(u, 0.0, 1.0);
  shine(length(miss * vec2(inversesqrt(1.0 + slope * slope), 1.0)), length(miss * vec2(inversesqrt(1.0 + lean * lean), 1.0)),
        thick * (1.0 - u * 0.92), bright * (1.0 - u * u * 0.8) * smoothstep(1.0, 0.86, u));
}

vec4 effect(vec2 at) {
  float strike = span > 0.0 ? min(1.05, span * 0.25) : 1.05;
  float since = age - strike;
  float flash = since > 0.0 ? min(since / 0.06, 1.0) * exp(-since * 2.4) : 0.0;
  float inner = exp(-pow((since - 1.9) / 0.45, 2.0)) * 0.3;
  float brood = ease(age / (strike * 0.86)) * (1.0 - ease(leave));
  float v = at.y / box.y;
  vec3 hot = mix(colour, vec3(1.0), 0.55);

  // the channel runs from over the top edge, through the spot it is about, and out below
  vec2 way = jag(at.y, 3.0, 5);
  float lean = (hash(1.0) - 0.5) * 0.34;
  float middle = point.x - jag(point.y, 3.0, 5).x - lean * point.y;
  float x = middle + lean * at.y + way.x;
  float drawn = box.y * 1.1;
  float bright = 0.0;
  if (since > 0.0) bright = min(since / 0.04, 1.0) * max(exp(-since * 1.7), 0.32 * exp(-since * 0.8));
  else {
    // it steps down in jerks before it strikes
    drawn *= floor(smoothstep(0.35, 1.0, age / strike) * 13.0) / 13.0;
    bright = 0.13 * step(0.35, age / strike);
  }
  bolt = vec3(0.0);
  if (bright > 0.004) {
    float slope = lean + way.y;
    float dx = abs(at.x - x);
    shine(dx / sqrt(1.0 + slope * slope), dx * 0.8, since > 0.0 ? mix(3.4, 2.2, v) : 1.3, 1.0);
    for (int i = 0; i < 8; i++) {
      float key = float(i) * 11.0 + 20.0;
      float from = box.y * (0.03 + 0.105 * float(i) + 0.07 * hash(key));
      float long_ = box.y * (0.16 + 0.3 * hash(key + 1.0));
      if (at.y < from - 60.0 || at.y > from + long_ * 1.25) continue;
      float side = (i + int(hash(5.0) * 2.0)) % 2 == 0 ? 1.0 : -1.0;
      float away = side * (0.5 + 0.75 * hash(key + 3.0));
      vec2 m = at - vec2(middle + lean * from, from);
      if (abs(m.x - away * m.y) > 340.0) continue;      // nothing of it comes here: spare the costly part
      m.x -= jag(from, 3.0, 5).x;
      branch(m, key, long_, away, 1.7, 0.8);
      // and it forks once more
      float half_ = long_ * (0.3 + 0.3 * hash(key + 4.0));
      vec2 fork = vec2(away * half_ + (jag(half_ * 1.4, key, 4).x - jag(0.0, key, 4).x) * 0.72, half_);
      branch(m - fork, key + 5.0, long_ * 0.5, away - side * (0.55 + 0.5 * hash(key + 5.0)), 0.95, 0.5);
    }
    // the leader ends in a soft point, not in a cut
    bolt *= smoothstep(drawn, drawn - 70.0, at.y);
  }

  // the cloud it comes out of. Thick folds stay dark in front of the light, thin ones glow through
  vec4 c = vec4(0.025, 0.03, 0.08, brood * mix(0.66, 0.46, v));
  float deck = 0.0, fold_ = 0.0;
  if (v < 0.8) {
    vec2 p = at / vec2(330.0, 210.0) + vec2(t * 0.03, 0.0);
    float mass = noise(vec3(p * 0.8, t * 0.04));
    float cloud = layers(p * 1.5 + mass * 0.7 + t * 0.02, 4) * 0.62 + mass * 0.38;
    deck = smoothstep(0.5, 0.2, v + (0.5 - cloud) * 0.85);
    fold_ = smoothstep(0.33, 0.68, cloud);
    vec3 under = mix(vec3(0.05, 0.06, 0.11), vec3(0.3, 0.32, 0.43), fold_ * (0.35 + 0.65 * min(v / 0.35, 1.0)));
    c = over(c, vec4(under, deck * 0.94 * brood));
    float near_ = length(vec2(at.x - x, (at.y - box.y * 0.05) * 1.3)) / (box.x * 0.2);
    float side_ = length((at - vec2(box.x * (0.2 + 0.6 * hash(5.0)), box.y * 0.12)) * vec2(0.8, 1.5)) / (box.x * 0.16);
    float glow = flash * (exp(-near_ * near_) + 0.5 * exp(-near_ * 0.8)) + inner * exp(-side_ * side_);
    float through = 0.24 + 1.1 * pow(1.0 - fold_, 1.4) + 0.6 * smoothstep(0.6, 0.78, cloud);
    c = over(c, vec4(mix(colour, vec3(1.0), clamp(glow * 0.9 - 0.1, 0.0, 0.85)), clamp(glow * through, 0.0, 0.95) * deck));
  }

  // what stands under the bolt takes a little of its light
  float spill = exp(-abs(at.x - x) / (box.x * 0.16));
  c = over(c, vec4(hot, flash * (0.05 + 0.27 * spill) * (1.0 - deck)));

  // rain far off under the cloud, two depths of it, bright where the bolt is behind it
  float wet = brood * smoothstep(0.16, 0.42, v) * (0.35 + 0.65 * smoothstep(0.3, 0.65, noise(vec2(at.x / 260.0, 4.0))));
  for (int i = 0; i < 2; i++) {
    float k = float(i);
    vec2 size = vec2(13.0 - 5.0 * k, 92.0 - 40.0 * k);
    vec2 q = vec2(at.x - at.y * 0.16, at.y - age * (880.0 - 320.0 * k));
    float column = floor(q.x / size.x);
    q.y += hash(vec2(column, k + 60.0)) * 500.0;
    vec2 cell = vec2(column, floor(q.y / size.y)), f = fract(q / size);
    if (hash(cell + 9.0 + k * 40.0) < 0.62) continue;
    float line = smoothstep(0.9, 0.1, abs(f.x - 0.5) * size.x) * smoothstep(0.0, 0.6, f.y) * smoothstep(1.0, 0.85, f.y);
    c = over(c, vec4(mix(vec3(0.62, 0.68, 0.86), hot, min(flash * 2.0, 1.0)), line * wet * (0.24 - 0.08 * k + flash * (0.2 + 0.7 * spill))));
  }

  // the channel: white, then violet, then beads that go out one by one
  if (bright > 0.004) {
    float cool = smoothstep(0.1, 1.3, since);
    float beads = mix(1.0, smoothstep(0.35, 0.65, noise(vec2(at.y / 26.0, 8.0))), smoothstep(0.5, 1.5, since));
    float inCloud = mix(1.0, 0.45, deck * fold_);
    c = over(c, vec4(colour, bolt.z * 0.5 * bright * (1.0 - leave)));
    c = over(c, vec4(mix(colour, vec3(1.0), 0.35), bolt.y * 0.7 * bright * beads * inCloud * (1.0 - leave)));
    c = over(c, vec4(mix(vec3(1.0), colour, cool * 0.75), clamp(bolt.x * min(bright * 1.6, 1.0), 0.0, 1.0) * beads * inCloud * (1.0 - leave)));
  }
  return c;
}
