// Where a thing is on the glass: one square around its body, its shadow, its fur and its glow.
layout(location = 0) in vec4 a0;
layout(location = 1) in vec4 a1;
layout(location = 2) in vec4 a2;
layout(location = 3) in vec4 a3;
layout(location = 4) in vec4 a4;
layout(location = 5) in vec4 a5;
layout(location = 6) in vec4 a6;
layout(location = 7) in vec4 a7;

uniform sampler2D materials, styles, parts;
uniform vec2 stage;
uniform vec3 shadowHow;
uniform float density;

flat out vec4 way;      // from points on the glass to shares of the picture
flat out vec4 who;      // picture layer, how much of it is there, seed, shape layer
flat out vec4 when;     // seconds, pose, colour, size in points
flat out vec4 airs;     // blur, glow, depth, flicker
flat out vec4 cutting;  // cut, seed, first corner, corners
flat out vec4 going;    // speed, half the box
flat out vec4 lean;     // lean across, lean down, turn, shape
flat out vec4 fall;     // shadow: across, down, softness, strength
out vec3 place;         // where on the glass, from its middle, and how far past its edge it can still have something, in shares

void main() {
#ifndef OWN_NUMBERS
  int material = int(a2.x + 0.5), style = int(a2.y + 0.5);
  for (int i = 0; i < MATERIALS; i++) M[i] = texelFetch(materials, ivec2(i, material), 0);
  for (int i = 0; i < STYLES; i++) S[i] = texelFetch(styles, ivec2(i, style), 0);
#endif
  mat2 there = mat2(a0.xy, a0.zw);
  mat2 back = inverse(there);
  way = vec4(back[0], back[1]);
  who = vec4(a1.z, a1.w, a3.y, a3.z);
  when = vec4(a2.zw, a3.x, a3.w);
  airs = vec4(a4.xyz, a7.w);
  cutting = a5;
  going = a6;
  lean = vec4(a7.xyz, a4.w);

  float size = a3.w;
  // The nearer a thing is, the higher it floats: its shadow falls further away and gets softer and lighter.
  float high = 0.5 + 0.5 * a4.z;
  float lift = min(size, 420.0) * mix(0.012, 0.16, high * high) * shadowHow.y + 1.0;
  vec2 along = -mainFrom.xy / max(length(mainFrom.xy), 1e-3) * clamp(length(mainFrom.xy) / max(mainFrom.z, 0.35), 0.35, 1.7);
  float soft = (min(size, 420.0) * mix(0.02, 0.11, high) + 1.5) * shadowHow.z;
  fall = vec4(along * lift, soft, shadowHow.x * mix(1.0, 0.5, high));

  vec2 box = abs(there[0]) * a6.z + abs(there[1]) * a6.w, middle = vec2(0.0);
#ifndef ALWAYS_WHOLE
  if (a5.w > 2.0) {                                  // of a broken thing only the square around this part of it
    vec2 least = vec2(1e5), most = -least;
    for (int i = 0; i < int(a5.w); i++) { vec2 c = there * texelFetch(parts, ivec2(int(a5.z) + i, 0), 0).xy; least = min(least, c); most = max(most, c); }
    middle = (least + most) * 0.5; box = (most - least) * 0.5;
  }
#endif
  float reach = 2.0 + size * (m_heap * 1.6 + m_drops * 0.11 + m_strokes * 0.075 + m_torn + m_border + m_fuzz * 1.6 + s_smear * 0.02 + m_wobble * 0.04) + a4.x * size * 0.16 + s_soft * size * 0.16
    + max(max(m_glow, m_tube), a4.y) * size * 0.2 + m_gas * size * 0.12 + s_line * 2.0 + s_rim * 9.0 + m_thick * size * 1.5 + step(0.5, a4.w) * step(0.0005, a5.x) * size * 0.7;
  float room = reach / size + m_gas * 0.24;
  vec2 blurred = abs(a6.xy) * s_shutter_ms * 0.0005;
  vec2 trail = -a6.xy * (0.06 * s_smear + 0.15 * s_streak);
  vec2 low = middle - box - reach - blurred, top = middle + box + reach + blurred;
  low.y -= m_gas * size * 0.22;
  vec2 under = middle + fall.xy, wide = box + soft * 1.3;
  low = min(low, min(low + trail, under - wide)); top = max(top, max(top + trail, under + wide));
  // Paint only what is on the glass.
  vec2 corner = vec2(gl_VertexID & 1, gl_VertexID >> 1);
  vec2 spot = mix(low, top, corner);
  place = vec3(spot, room);
  vec2 at = (a1.xy + spot) / stage * 2.0 - 1.0;
  gl_Position = vec4(at.x, -at.y, 0.0, 1.0);
}
