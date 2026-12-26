const float PI = 3.14159265;

// Numbers that look random and are always the same for the same place.
float dice(vec2 p) { vec3 q = fract(vec3(p.xyx) * 0.1031); q += dot(q, q.yzx + 33.33); return fract((q.x + q.y) * q.z); }
vec2 dice2(vec2 p) { vec3 q = fract(vec3(p.xyx) * vec3(0.1031, 0.1030, 0.0973)); q += dot(q, q.yzx + 33.33); return fract((q.xx + q.yz) * q.zy); }

float noise(vec2 p) {
  vec2 i = floor(p), f = p - i;
  f = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
  return mix(mix(dice(i), dice(i + vec2(1, 0)), f.x), mix(dice(i + vec2(0, 1)), dice(i + vec2(1, 1)), f.x), f.y);
}
float clouds(vec2 p) {
  float sum = 0.0, part = 0.5;
  for (int i = 0; i < 4; i++) { sum += noise(p) * part; p = mat2(1.6, 1.2, -1.2, 1.6) * p + 7.1; part *= 0.5; }
  return sum / 0.9375;
}

vec3 colourOf(float n) { int i = int(n); return vec3(i >> 16 & 255, i >> 8 & 255, i & 255) / 255.0; }
vec3 toLight(vec3 c) { return c * (c * (c * 0.305306011 + 0.682171111) + 0.012522878); }
vec3 toScreen(vec3 c) { c = max(c, 0.0); return max(1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055, 0.0); }
float grey(vec3 c) { return dot(c, vec3(0.2126, 0.7152, 0.0722)); }

uniform vec3 mainFrom, mainColour, secondFrom, secondColour, sky, ground;
