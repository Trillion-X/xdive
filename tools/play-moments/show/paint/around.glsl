// What shiny things mirror: a sky, a dark horizon, a floor, a big window where the main light is and a strip for the
// second one. It is kept as a round picture, read by the way a surface looks.
in vec2 uv;
out vec4 result;
uniform float soft;

float pane(vec2 p, vec2 box, float blur) {
  vec2 d = abs(p) - box;
  vec2 inside = 1.0 - smoothstep(vec2(-blur), vec2(blur), d);
  return inside.x * inside.y;
}
vec2 around(vec3 r, vec3 light) {
  vec3 side = normalize(cross(vec3(0, 0, 1), light) + vec3(1e-4, 0, 0)), up = cross(light, side);
  return vec2(dot(r, side), dot(r, up)) / max(0.15 + 0.85 * max(dot(r, light), 0.0), 0.15) + (dot(r, light) < 0.0 ? 9.0 : 0.0);
}
void main() {
  vec2 p = (uv * 2.0 - 1.0) * 1.04;
  float far = min(dot(p, p), 0.9999);
  vec3 n = vec3(p, sqrt(1.0 - far));
  vec3 r = reflect(vec3(0, 0, -1), n);
  float b = mix(0.03, 0.9, soft * soft) ;
  float h = -r.y;
  // The room: light above, a dark band where the walls meet the floor, some light back from below.
  vec3 c = mix(ground * 1.15, sky * 1.05, smoothstep(-0.25 - b, 0.55 + b, h));
  c *= 1.0 - 0.72 * exp(-pow((h + 0.16) / (0.13 + b * 0.8), 2.0)) * (1.0 - soft * 0.6);
  c += ground * 0.9 * exp(-pow((h + 0.62) / (0.2 + b), 2.0));
  c += sky * 0.9 * exp(-pow((h - 0.12) / (0.09 + b * 0.8), 2.0)) * (1.0 - soft * 0.6);
  vec2 w = around(r, normalize(mainFrom + vec3(0, 0, 0.15)));
  float glass = pane(w, vec2(0.42, 0.3), 0.02 + b * 0.7);
  float bars = 1.0 - (1.0 - smoothstep(0.012, 0.03 + b, abs(w.x))) * (1.0 - soft) * 0.55;
  c += mainColour * glass * bars * mix(5.0, 1.5, soft);
  vec2 s = around(r, normalize(secondFrom));
  c += secondColour * pane(s, vec2(0.16, 0.8), 0.04 + b * 0.7) * mix(3.2, 1.1, soft);
  // what is behind the thing is only its own dark side: this is what gives a shiny thing its outline
  c *= mix(0.22, 1.0, smoothstep(-1.0, -0.35, r.z));
  result = vec4(c, 1.0);
}
