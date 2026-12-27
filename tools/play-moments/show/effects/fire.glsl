// fire along the bottom: it catches from one spot, licks and curls, throws embers, and sinks to glowing ash
// Only small tongues move. The light as a whole stays steady, so nothing flashes.

float time;

vec3 heatColour(float h) {
  vec3 c = mix(tone(colour, -0.8), tone(colour, -0.25), smoothstep(0.0, 0.3, h));
  c = mix(c, colour, smoothstep(0.25, 0.52, h));
  c = mix(c, tone(vec3(colour.r, min(colour.g * 1.55, 1.0), colour.b), 0.25), smoothstep(0.5, 0.75, h));
  return mix(c, vec3(1.0, 0.95, 0.74), smoothstep(0.82, 1.08, h));
}

vec4 effect(vec2 at) {
  // any faster and tall flames flicker as a whole
  time = age * min(speed, 1.5);
  float up = box.y - at.y;
  float tall = height * box.y;
  if (up > tall * 3.4) return vec4(0.0);

  // it runs along the bottom both ways from where it caught
  float away = abs(at.x - point.x);
  float caught = smoothstep(0.0, 130.0, enter * enter * (box.x * 1.35) + 30.0 - away);
  float dying = ease(leave * 1.3);
  float grow = caught * (0.45 + 0.55 * easeOut((age - away / box.x * 0.9) / 0.8)) * (1.0 - dying);

  float sway = (noise(vec3(at.x / 90.0, up / 120.0 - time * 1.4, time * 0.3)) - 0.5) * 46.0 * clamp(up / tall, 0.0, 1.3);
  float x = at.x + sway;
  float reachUp = tall * (0.45 + 1.05 * noise(vec2(x / 96.0, time * 0.55)) * (0.55 + 0.9 * noise(vec2(x / 37.0 + 5.0, time * 0.9)))) * grow;
  float level = up / max(reachUp, 1.0);

  vec4 c = vec4(0.0);
  // the warmth it throws on what is above
  float warm = exp(-up / (tall * 0.85)) * caught * (1.0 - smoothstep(0.55, 1.0, leave));
  c = vec4(tone(colour, -0.15), warm * 0.42);

  if (grow > 0.0 && level < 1.7) {
    vec2 p = vec2(x / 44.0, up / 78.0 - time * 2.1);
    float big = noise(p) * 0.62 + noise(p * 2.13 + vec2(3.1, -time * 0.9)) * 0.26 + noise(p * 4.7 - vec2(0.0, time * 1.7)) * 0.12;
    // where the noise wins over the height there is flame
    float body = big * 1.9 - level * 1.05 - 0.05 + (1.0 - level) * 0.34;
    float shape = smoothstep(0.0, 0.2, body) * smoothstep(1.65, 0.9, level);
    // darker tongues inside the bright part, or the foot of the fire is one flat band
    float inner = noise(vec2(x / 19.0, up / 34.0 - time * 3.0)) * 0.7 + noise(vec2(x / 9.0, up / 17.0 - time * 4.2)) * 0.3;
    float heat = clamp(body * 0.55 + (1.0 - level) * 0.26 + 0.1 + (inner - 0.55) * 0.75, 0.0, 1.0);
    // blue root where the gas burns
    float root = exp(-up / 9.0) * smoothstep(0.35, 0.65, noise(vec2(x / 30.0, time * 1.3)));
    vec3 flame = mix(heatColour(heat), vec3(0.3, 0.5, 1.0), root * 0.75);
    c = over(c, vec4(tone(colour, -0.7), smoothstep(-0.34, 0.05, body) * (1.0 - shape) * 0.42));
    c = over(c, vec4(flame, shape * (0.7 + 0.3 * heat)));
  }

  // the bed it stands on, still glowing when the flames are gone
  float bed = smoothstep(17.0 + 9.0 * noise(at.x / 23.0), 0.0, up) * caught * (1.0 - smoothstep(0.75, 1.0, leave));
  if (bed > 0.0) {
    float coal = layers(vec3(at / vec2(17.0, 11.0), time * 0.45), 3);
    c = over(c, vec4(mix(vec3(0.07, 0.02, 0.01), heatColour(coal * 1.25 - 0.1), smoothstep(0.42, 0.68, coal)), bed));
  }

  // embers ride the hot air
  float gap = 52.0 / sqrt(min(many, 9.0));
  int column = int(floor(at.x / gap));
  for (int n = -2; n <= 2; n++) {
    for (int k = 0; k < 2; k++) {
      vec2 id = vec2(column + n, k * 17);
      float period = 1.4 + 2.2 * hash(id);
      float phase = (time + hash(id + 1.0) * 9.0) / period;
      float life_ = fract(phase);
      vec2 turn = id + floor(phase) * 31.0;
      float born = age - life_ * period;                   // no ember is born before the fire or after it dies
      if (born < 0.2 || hash(turn + 2.0) < 0.35 || (span > 0.0 && born > span - 2.0)) continue;
      float x0 = (float(column + n) + hash(turn + 3.0)) * gap;
      if (abs(x0 - point.x) > born * born * box.x) continue;
      float high = tall * (0.8 + 2.3 * hash(turn + 4.0) * hash(turn + 5.0));
      vec2 pos = vec2(x0 + sin(life_ * 7.0 + hash(turn) * 6.0) * 17.0 * life_ + (hash(turn + 6.0) - 0.5) * 60.0 * life_,
                      box.y - 14.0 - easeOut(life_) * high);
      vec2 m = at - pos;
      if (abs(m.x) > 12.0 || abs(m.y) > 16.0) continue;
      float size = (0.9 + 1.9 * hash(turn + 7.0)) * (1.0 - life_ * 0.55);
      float d = length(vec2(m.x, m.y * 0.6)) - size;
      float fade = smoothstep(0.0, 0.06, life_) * smoothstep(1.0, 0.55, life_);
      c = over(c, vec4(colour, exp(-max(d, 0.0) / 3.0) * 0.55 * fade));
      c = over(c, vec4(heatColour(1.0 - life_ * 0.62), inside(d) * fade));
    }
  }
  return c;
}
