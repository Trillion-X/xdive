// a velvet stage curtain: two heavy halves sweep in, the hems arriving late and swinging, then open again

// how far shut, for cloth this far down (0 top, 1 bottom). The bottom follows the rail late
float shut(float v) {
  float lag = v * v * 0.24;
  float closing = clamp((age - lag) / 1.25, 0.0, 1.0);
  closing = closing * closing * (3.0 - 2.0 * closing);
  float out_ = span > 0.0 ? clamp((leave * 1.25 - lag * 0.8) / 0.95, 0.0, 1.0) : 0.0;
  return closing * (1.0 - out_ * out_ * (3.0 - 2.0 * out_));
}

// the swing left in the cloth after its rail has stopped
float swing(float v) {
  float since = age - 1.15 - v * 0.24;
  float stopped = since > 0.0 ? sin(since * 6.2) * exp(-since * 1.7) * min(since * 4.0, 1.0) : 0.0;
  float going = leave > 0.0 ? -sin(min(leave * 7.0, PI)) * 0.7 : 0.0;
  return (stopped + going) * v * v * box.x * 0.028;
}

// how far the cloth stands out, across its own width
float fold(float u, float v, float side) {
  float wave = u * 7.0 + noise(vec2(u * 3.5, v * 0.9 + side * 5.0)) * 0.75 + side * 0.31;
  float h = cos(wave * TAU);
  h = sign(h) * pow(abs(h), 0.8);
  return h + 0.34 * cos((wave * 2.3 + noise(vec2(u * 9.0, v * 2.0))) * TAU) * (0.4 + v);
}

vec3 velvet(float slope, float deep, float grain_) {
  vec3 n = normalize(vec3(-slope, 0.0, 1.0));
  float light = clamp(dot(n, normalize(vec3(-0.55, 0.0, 0.83))), 0.0, 1.0);
  // velvet catches light where it turns away, and swallows it where it faces you
  float sheen = pow(1.0 - n.z, 1.35);
  vec3 c = tone(colour, -0.82) * 0.55 + colour * (light * light * 0.78) + tone(colour, 0.34) * sheen * light * 0.9;
  return c * (0.66 + 0.34 * deep) * (0.93 + 0.14 * grain_);
}

vec3 gold(float x) { return mix(vec3(0.42, 0.26, 0.05), vec3(1.0, 0.86, 0.45), x); }

vec4 effect(vec2 at) {
  vec4 c = vec4(0.0);
  float v = at.y / box.y;
  float half_ = box.x * 0.5;
  float side = at.x < half_ ? 0.0 : 1.0;
  float x = side < 0.5 ? at.x : box.x - at.x;          // from its own wall
  float closed = shut(v);
  float whole = (half_ + 30.0) * reach;
  float width = mix(-90.0, whole, closed) + swing(v) + sin(v * 9.0 + side * 2.0) * 5.0;

  // the shadow it throws ahead of itself
  c = vec4(0.03, 0.0, 0.02, exp(-max(x - width, 0.0) / 46.0) * 0.55 * smoothstep(-60.0, 40.0, width));

  if (x < width + pixel && width > 0.0) {
    // the folds hardly travel while the edge does: stripes that run across the screen flicker red. They give a little
    // as the cloth is drawn and as it swings
    float u = x / (whole * mix(0.9, 1.0, closed)) - swing(v) / whole * clamp(x / max(width, 1.0), 0.0, 1.0);
    float spread = whole / 7.0;
    float deep = fold(u, v, side);
    float depth = min(spread * 0.34, 34.0);
    float slope = (fold(u + 2.0 / whole, v, side) - fold(u - 2.0 / whole, v, side)) / 4.0 * depth * (side < 0.5 ? 1.0 : -1.0);
    float nap = noise(vec2(u * 900.0, at.y / 30.0)) * 0.7 + noise(at / 2.0) * 0.3;
    vec3 cloth = velvet(slope, clamp(deep * 0.5 + 0.5, 0.0, 1.0), nap);
    // stage lights from below, shade up in the flies
    cloth *= 0.7 + 0.5 * exp(-pow((v - 0.82) / 0.45, 2.0)) * (1.0 - 0.5 * pow(x / half_ - 0.75, 2.0)) - 0.25 * exp(-v / 0.16);
    cloth *= 1.0 - 0.45 * smoothstep(34.0, 0.0, width - x) * step(x, width);
    cloth += tone(colour, 0.3) * exp(-pow((width - x - 3.0) / 2.6, 2.0)) * 0.45;
    float hem = box.y - 17.0 + deep * 6.0;
    float cover = clamp((width - x) / pixel + 0.5, 0.0, 1.0);
    vec4 body = vec4(cloth, cover * clamp((hem - at.y) / pixel + 0.5, 0.0, 1.0));
    // braid, then fringe that hangs and sways under it
    float braid = clamp(1.0 - abs(at.y - hem + 8.0) / 7.0, 0.0, 1.0);
    if (braid > 0.0) body = over(body, vec4(gold(0.3 + 0.7 * pow(0.5 + 0.5 * sin((x + at.y) * 0.9), 2.0) * (0.5 + 0.5 * deep)), min(braid * 2.5, 1.0) * cover));
    float below = at.y - hem;
    if (below > 0.0 && below < 26.0) {
      float strand = (x - swing(v) * 0.2 + sin(below / 9.0 + t * 3.0) * 1.2) / 4.0;
      float there = smoothstep(0.48, 0.3, abs(fract(strand) - 0.5)) * step(below, 17.0 + 9.0 * hash(floor(strand)));
      body = over(body, vec4(gold(0.25 + 0.6 * hash(floor(strand) + 9.0) * (0.6 + 0.4 * deep)), there * cover));
      body = over(vec4(0.03, 0.0, 0.01, 0.5 * cover * (1.0 - below / 26.0)), body);
    }
    c = over(c, body);
  }

  // the swag across the top drops in first and leaves last
  float down = spring(age / 0.75) * (1.0 - ease((leave - 0.5) / 0.5));
  float part = box.x / 5.0;
  float f = fract(at.x / part);
  float scallop = sin(f * PI);
  float depth = box.y * 0.085;
  float foot = (depth * 0.55 + depth * scallop) * down - depth * 1.6 * (1.0 - down);
  if (at.y < foot + 34.0) {
    // drapes that hang in curves from each pair of hooks
    float drape = (at.y + depth * 1.6 * (1.0 - down)) / (0.55 + scallop) / 19.0 + noise(vec2(at.x / 90.0, at.y / 40.0)) * 0.6;
    float wave = cos(drape * TAU * 0.5);
    float slope = -sin(drape * TAU * 0.5) * 0.9;
    vec3 n = normalize(vec3(0.0, -slope, 1.0));
    float light = clamp(dot(n, normalize(vec3(0.0, -0.55, 0.83))), 0.0, 1.0);
    vec3 cloth = tone(colour, -0.8) * 0.6 + colour * light * light * 0.72 + tone(colour, 0.35) * pow(1.0 - n.z, 1.3) * light * 0.9;
    cloth *= (0.72 + 0.28 * (wave * 0.5 + 0.5)) * (0.8 + 0.2 * scallop) * (0.93 + 0.14 * noise(at / 2.0));
    float under = at.y - foot;
    c = over(c, vec4(0.03, 0.0, 0.02, exp(-max(under, 0.0) / 20.0) * 0.5));
    vec4 body = vec4(cloth, clamp(-under / pixel + 0.5, 0.0, 1.0));
    body = over(body, vec4(gold(0.35 + 0.65 * pow(0.5 + 0.5 * sin((at.x - at.y) * 0.9), 2.0)), clamp(1.0 - abs(under + 5.0) / 5.0, 0.0, 1.0) * 1.0));
    if (under > 0.0 && under < 20.0) {
      float strand = (at.x + sin(t * 2.0 + at.x / 40.0) * 1.0) / 4.0;
      float there = smoothstep(0.48, 0.3, abs(fract(strand) - 0.5)) * step(under, 11.0 + 8.0 * hash(floor(strand) + 3.0));
      body = over(body, vec4(gold(0.3 + 0.55 * hash(floor(strand))), there));
    }
    c = over(c, body);
  }
  // tassels where the swags meet
  float hook = floor(at.x / part + 0.5) * part;
  if (hook > 1.0 && hook < box.x - 1.0 && down > 0.0) {
    float top = depth * 0.55 * down - depth * 1.6 * (1.0 - down);
    float lean = sin(t * 2.3 + hook) * exp(-t * 0.6) * 9.0;
    vec2 m = at - vec2(hook, top);
    m.x -= lean * clamp(m.y / 80.0, 0.0, 1.0);
    float cord = inside(toBox(m - vec2(0.0, 18.0), vec2(2.0, 20.0), 1.5));
    float knot = inside(length(m - vec2(0.0, 40.0)) - 9.0);
    float skirt = step(44.0, m.y) * step(m.y, 76.0 + 5.0 * hash(floor(m.x / 2.6))) * inside(abs(m.x) - 7.0 - (m.y - 44.0) * 0.22);
    c = over(c, vec4(gold(0.45 + 0.4 * sin(m.y * 0.9)), cord));
    c = over(c, vec4(gold(0.3 + 0.4 * step(0.4, fract(m.x / 2.6))), skirt));
    c = over(c, vec4(gold(clamp(0.6 - (m.x + m.y - 40.0) / 16.0, 0.0, 1.0)), knot));
  }
  return c;
}
