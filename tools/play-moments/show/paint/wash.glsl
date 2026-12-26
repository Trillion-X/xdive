// A breath of colour over the whole stage. Never enough to make what is behind it hard to read.
in vec2 uv;
out vec4 result;
uniform vec3 high, low, from;
uniform float amount;
void main() {
  vec2 p = vec2(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0);
  float toward = dot(p, from.xy) * 0.5 + 0.5;
  float edge = smoothstep(0.3, 1.5, length(p));
  float much = amount * mix(0.45, 1.0, max(edge, toward * toward * 0.8));
  float even = (dice(gl_FragCoord.xy) - 0.5) / 255.0;
  result = vec4(clamp(mix(low, high, smoothstep(0.1, 0.9, toward)) * much + even * step(0.004, much), 0.0, much), much);
}
