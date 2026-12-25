// All the light of the show, in one pass over the whole stage: the house going dark, the lamp's beam with its dust, a glow round
// everybody, the rings that run over the desktop, the metal mark, and the hall the desktop steps back into.
// The picture is premultiplied and lies over the real desktop, so light that has colour and no cover brightens what is under it.
// The mark is the one of goxdive.com (HeroMetallicX), ray traced, with halves that can fly.
#include <metal_stdlib>
using namespace metal;

struct Stage {
    float4 size;     // width and height in pixels, pixels for one unit, seconds
    float4 house;    // how dark, how much dust, how much brighter than white the display can be, how many samples for the mark
    float4 lamp;     // the lamp, the middle of its pool
    float4 pool;     // half its width and height, the beam, the pool
    float4 mark;     // where the mark's middle is, pixels for one world unit, how much it is there
    float4 upperAt, lowerAt;      // where each half is, then nothing
    float4x4 upperTurn, lowerTurn;
    float4 eye, looks;            // the hall: the camera and how much of the hall is there, what it looks at and the view's half height
    int4 counts;     // glows, windows, rings, screens
    int4 more;       // openings
};
struct Glow { float4 at; float4 colour; };                // x, y, radius, strength
struct Ring { float4 at; float4 how; };                   // x, y, radius, strength; width
struct Screen { float4 at; float4 size; };                // x, y, z, yaw; half width, half height, how lit, corner
struct Open { float4 at; float4 how; };                   // what stays bright, as a rectangle: its middle and half its size; its corner, strength

struct Corner { float4 at [[position]]; };

vertex Corner showCorner(uint id [[vertex_id]]) {
    return { float4(float2((id << 1) & 2, id & 2) * 2.0 - 1.0, 0.0, 1.0) };
}

static float hash(float2 p) { p = fract(p * float2(123.34, 456.21)); p += dot(p, p + 45.32); return fract(p.x * p.y); }
static float2 hash2(float2 p) { return float2(hash(p), hash(p + 17.17)); }
static float noise(float2 p) {
    float2 i = floor(p), f = fract(p); f = f * f * (3.0 - 2.0 * f);
    return mix(mix(hash(i), hash(i + float2(1, 0)), f.x), mix(hash(i + float2(0, 1)), hash(i + float2(1, 1)), f.x), f.y);
}
static float haze(float2 p) { return noise(p) * 0.55 + noise(p * 2.1 + 7.0) * 0.3 + noise(p * 4.3 + 19.0) * 0.15; }
static float boxed(float2 p, float2 half_, float corner) { float2 q = abs(p) - half_ + corner; return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - corner; }

// MARK: The mark

constant float Z_HALF = 0.235, BEVEL = 0.035, SEAM = 0.0022, FAR = 9.0;
constant float3 KEY = float3(-0.55997, 0.71996, 0.40998), RIM = float3(0.76164, 0.34073, -0.55119), CRIMSON = float3(1.0, 0.114, 0.114);

static float toLine(float2 p, float2 a, float2 b) { float2 e = b - a, w = p - a; return length_squared(w - e * saturate(dot(w, e) / dot(e, e))); }

// The upper chevron: its point at 0, its two arms up to 1.
static float chevron(float2 p) {
    p.x = abs(p.x);
    float d = min(toLine(p, float2(0.0), float2(0.954545, 1.0)), min(toLine(p, float2(0.954545, 1.0), float2(0.454545, 1.0)), toLine(p, float2(0.454545, 1.0), float2(0.0, 0.522727))));
    bool isIn = p.y > p.x * 1.047619 && p.y < 0.522727 + p.x * 1.05 && p.y < 1.0;
    return isIn ? -sqrt(d) : sqrt(d);
}
static float prism(float3 p) {
    float2 w = float2(chevron(p.xy) + BEVEL, abs(p.z) - Z_HALF + BEVEL);
    return length(max(w, 0.0)) + min(max(w.x, w.y), 0.0) - BEVEL;
}
// A half turns around its own middle, so it tumbles like a thing in the air.
static float3 inHalf(float3 p, constant Stage &s, bool isUpper) {
    float3 at = isUpper ? s.upperAt.xyz : s.lowerAt.xyz, middle = float3(0, isUpper ? 0.5 : -0.5, 0);
    at.y += isUpper ? SEAM : -SEAM;
    float3x3 turn = isUpper ? float3x3(s.upperTurn[0].xyz, s.upperTurn[1].xyz, s.upperTurn[2].xyz) : float3x3(s.lowerTurn[0].xyz, s.lowerTurn[1].xyz, s.lowerTurn[2].xyz);
    float3 q = (p - at - middle) * turn + middle;
    if (!isUpper) q.y = -q.y;
    return q;
}
static float3 dirInHalf(float3 d, constant Stage &s, bool isUpper) {
    float3x3 turn = isUpper ? float3x3(s.upperTurn[0].xyz, s.upperTurn[1].xyz, s.upperTurn[2].xyz) : float3x3(s.lowerTurn[0].xyz, s.lowerTurn[1].xyz, s.lowerTurn[2].xyz);
    float3 q = d * turn;
    if (!isUpper) q.y = -q.y;
    return q;
}
static float3 dirFromHalf(float3 d, constant Stage &s, bool isUpper) {
    if (!isUpper) d.y = -d.y;
    return isUpper ? float3x3(s.upperTurn[0].xyz, s.upperTurn[1].xyz, s.upperTurn[2].xyz) * d : float3x3(s.lowerTurn[0].xyz, s.lowerTurn[1].xyz, s.lowerTurn[2].xyz) * d;
}
static float2 scene(float3 p, constant Stage &s) {
    float up = prism(inHalf(p, s, true)), low = prism(inHalf(p, s, false));
    return up < low ? float2(up, 1.0) : float2(low, -1.0);
}
static float3 facing(float3 p, constant Stage &s) {
    const float2 e = float2(0.00075, -0.00075);
    return normalize(e.xyy * scene(p + e.xyy, s).x + e.yyx * scene(p + e.yyx, s).x + e.yxy * scene(p + e.yxy, s).x + e.xxx * scene(p + e.xxx, s).x);
}
static float2 throughBall(float3 ro, float3 rd, float3 middle, float r) {
    float3 oc = ro - middle; float b = dot(oc, rd), h = b * b - dot(oc, oc) + r * r;
    if (h < 0.0) return float2(-1.0);
    h = sqrt(h); return float2(-b - h, -b + h);
}
static float softbox(float3 r, float3 middle, float3 up, float2 size, float soft) {
    float f = dot(r, middle); if (f <= 0.0) return 0.0;
    float3 side = normalize(cross(up, middle)), top = cross(middle, side);
    float2 q = abs(float2(dot(r, side), dot(r, top)) / f), in = 1.0 - smoothstep(size - soft, size, q);
    return in.x * in.y;
}
// The site's studio at night: the same lamps, dark walls between them, and behind whoever looks a wide soft light, so the faces of
// the mark are silver.
static float3 studio(float3 r, float rough) {
    float blur = saturate(rough * 2.2);
    float3 env = mix(float3(0.085, 0.078, 0.082), float3(0.040, 0.045, 0.062), smoothstep(-0.55, -0.05, r.y));
    env = mix(env, float3(0.30, 0.32, 0.37), smoothstep(0.06 - 0.18 * blur, 0.58 + 0.18 * blur, r.y));
    env = mix(env, float3(0.014, 0.016, 0.024), (1.0 - smoothstep(0.0, 0.19 + 0.22 * blur, abs(r.y + 0.035))) * (0.86 - 0.34 * blur));
    env = mix(env, float3(0.016, 0.018, 0.026), softbox(r, normalize(float3(0.55, 0.08, 0.83)), float3(0, 1, 0), float2(0.24, 0.62), 0.12 + 0.18 * blur) * 0.72 * (1.0 - 0.45 * blur));
    env += float3(0.36, 0.38, 0.43) * smoothstep(0.15, 0.95, r.z) * mix(0.30, 1.0, smoothstep(-0.50, 0.40, r.y + 0.35 * r.x));
    env += float3(1.75, 1.78, 1.86) * softbox(r, normalize(float3(-0.16, 0.20, 0.96)), float3(0.42, 1, 0), float2(0.15, 1.2), 0.20 + 0.10 * blur);
    env += float3(0.80, 0.84, 0.95) * softbox(r, normalize(float3(0.44, -0.16, 0.88)), float3(0.42, 1, 0), float2(0.07, 1.2), 0.12 + 0.10 * blur);
    env += float3(1.85, 1.84, 1.82) * softbox(r, normalize(float3(-0.14, 0.92, 0.36)), float3(0, 0, -1), float2(0.56, 0.40), 0.14 + 0.26 * blur) * (1.0 - 0.35 * blur);
    env += float3(2.40, 2.48, 2.65) * softbox(r, normalize(float3(-0.72, 0.48, 0.50)), float3(0, 1, 0), float2(0.32, 0.52), 0.08 + 0.22 * blur) * (1.0 - 0.40 * blur);
    env += float3(2.05, 2.15, 2.38) * softbox(r, normalize(float3(0.80, 0.30, -0.52)), float3(0, 1, 0), float2(0.36, 0.46), 0.10 + 0.22 * blur) * (1.0 - 0.38 * blur);
    env += float3(0.95, 0.40, 0.36) * softbox(r, normalize(float3(0.22, -0.40, 0.89)), float3(0, 1, 0), float2(0.80, 0.30), 0.30 + 0.20 * blur) * 0.20;
    env += float3(2.90, 2.95, 3.05) * softbox(r, normalize(float3(-0.36, 0.72, 0.59)), float3(0, 1, 0), float2(0.75, 0.075), 0.03 + 0.14 * blur) * (1.0 - 0.55 * blur);
    env += float3(3.8, 3.9, 4.1) * pow(max(dot(r, KEY), 0.0), mix(420.0, 48.0, blur)) * (1.0 - 0.55 * blur);
    return env;
}
static float3 metalAt(float3 p, float3 rd, float3 n, bool isUpper, constant Stage &s) {
    float3 lp = inHalf(p, s, isUpper), ln = normalize(dirInHalf(n, s, isUpper));
    float face = smoothstep(0.84, 0.98, abs(ln.z)), side = 1.0 - smoothstep(0.05, 0.22, abs(ln.z)), bevel = saturate(1.0 - face - side);
    float grain = mix(sin(lp.z * 260.0 + lp.y * 18.0) * 0.65 + sin(lp.z * 520.0 - lp.x * 14.0) * 0.35,
                      sin(lp.y * 235.0 + lp.x * 28.0) * 0.55 + sin(lp.y * 490.0 - lp.x * 16.0 + 1.4) * 0.30 + sin(lp.y * 115.0 + lp.x * 8.0) * 0.15, smoothstep(0.45, 0.85, abs(ln.z)));
    // Its faces are a little round, as cast metal is, so that light runs over them when it sways.
    n = normalize(n + dirFromHalf(float3(lp.x * 0.30, (lp.y - 0.5) * 0.44, 0.0) * sign(ln.z), s, isUpper) * face);
    float3 brush = normalize(dirFromHalf(face > 0.5 ? normalize(float3(-0.14, 0.99, 0.0)) : float3(0, 0, 1), s, isUpper));
    float3 ns = normalize(n + brush * grain * (0.015 * face + 0.011 * side) * (1.0 - bevel));
    float ndv = saturate(dot(-rd, ns)), occ = 0.0, sca = 1.0;
    for (int i = 0; i < 5; i++) { float h = 0.015 + 0.055 * float(i); occ += (h - scene(p + n * h, s).x) * sca; sca *= 0.68; }
    float ao = clamp(1.0 - 2.6 * occ, 0.14, 1.0);
    float rough = mix(mix(0.145 + 0.025 * grain, 0.095, side), 0.026, bevel);
    float3 f0 = mix(mix(float3(0.75, 0.77, 0.82), float3(0.50, 0.53, 0.60), side), float3(0.93, 0.95, 0.98), bevel);
    float3 fresnel = f0 + (1.0 - f0) * pow(1.0 - ndv, 4.2), r = reflect(rd, ns), seen = studio(r, rough);
    if (face > 0.35) seen = mix(seen, 0.5 * seen + 0.25 * studio(normalize(r + brush * 0.055), rough + 0.04) + 0.25 * studio(normalize(r - brush * 0.055), rough + 0.04), face * 0.68);
    // One half is seen in the other.
    float t = 0.014; float3 from = p + n * 0.008;
    for (int i = 0; i < 24; i++) {
        float d = scene(from + r * t, s).x;
        if (d < 0.0012) {
            float3 bn = facing(from + r * t, s);
            seen = mix(seen, studio(reflect(r, bn), 0.12) * float3(0.68, 0.71, 0.77) * (0.45 + 0.55 * max(dot(bn, KEY), 0.0)), 0.78 * smoothstep(2.1, 0.05, t));
            break;
        }
        t += d; if (t > 2.2) break;
    }
    float3 c = seen * fresnel * (0.36 + 0.64 * ao) + f0 * (0.055 * max(dot(ns, KEY), 0.0) + 0.035 * max(dot(ns, RIM), 0.0)) * ao;
    float coat = 0.072 + 0.928 * pow(1.0 - ndv, 4.6), spread = (0.010 + 0.022 * bevel) * pow(1.0 - ndv, 1.6);
    float3 along = normalize(cross(ns, abs(ns.y) < 0.9 ? float3(0, 1, 0) : float3(1, 0, 0)));
    float3 coated = float3(studio(normalize(r + along * spread), 0.02).r, studio(r, 0.02).g, studio(normalize(r - along * spread), 0.02).b);
    c = mix(c, coated * mix(float3(1.0), float3(0.95, 0.98, 1.06), bevel * (1.0 - ndv)), coat * (0.24 + 0.42 * bevel));
    // The red deep in the seam, more of it while the halves are apart.
    float open = saturate((s.upperAt.y - s.lowerAt.y) * 4.0), apex = exp(-dot(p, p) * 18.0), notch = exp(-length_squared(lp.xy - float2(0.0, 0.5227)) * 16.0);
    c += float3(0.72, 0.84, 1.0) * bevel * pow(1.0 - ndv, 2.8) * 0.22 * ao;
    c += CRIMSON * (apex * (0.58 + 0.52 * open) + notch * 0.22) * (0.28 + 0.72 * bevel + 0.35 * side) * (0.30 + 0.44 * pow(1.0 - ndv, 2.2)) * 0.9;
    c += float3(1.45, 1.48, 1.54) * pow(max(dot(ns, normalize(KEY - rd)), 0.0), mix(110.0, 420.0, bevel)) * (0.22 + 0.65 * bevel) * ao;
    c += float3(1.10, 1.18, 1.32) * pow(max(dot(ns, normalize(RIM - rd)), 0.0), mix(90.0, 340.0, bevel)) * (0.16 + 0.50 * bevel) * ao;
    return c;
}
static float3 film(float3 x, float above) {
    float3 bright = max(x - 1.15, 0.0) * 0.55 * above;
    x *= 0.94;
    return pow(saturate((x * (2.51 * x + 0.03)) / (x * (2.43 * x + 0.59) + 0.14)), 1.0 / 2.2) + bright;
}
// The mark at one point of the stage, premultiplied; w is how much it covers. `near`: how close the way of the eye came to it.
static float4 mark(float2 px, constant Stage &s, thread float &near, thread float &deep) {
    float3 ro = float3(0, 0, FAR), rd = normalize(float3((px.x - s.mark.x) / s.mark.z, -(px.y - s.mark.y) / s.mark.z, -FAR));
    float2 a = throughBall(ro, rd, s.upperAt.xyz + float3(0, 0.5, 0), 1.16), b = throughBall(ro, rd, s.lowerAt.xyz - float3(0, 0.5, 0), 1.16);
    if (a.y < 0.0 && b.y < 0.0) return 0.0;
    deep = max(a.y < 0.0 ? 0.0 : a.y - a.x, b.y < 0.0 ? 0.0 : b.y - b.x) / 2.32;
    float t = min(a.y < 0.0 ? 1e4 : max(a.x, 0.0), b.y < 0.0 ? 1e4 : max(b.x, 0.0)), end = max(a.y, b.y), pixel = 0.7 / (s.mark.z * FAR), cover = 0.0, at = t;
    for (int i = 0; i < 80 && t < end; i++) {
        float2 d = scene(ro + rd * t, s);
        near = min(near, d.x);
        float part = saturate(1.0 - d.x / (t * pixel));
        if (part > cover) { cover = part; at = t; }
        if (d.x < 0.00038) { cover = 1.0; at = t; break; }
        t += max(d.x * 0.96, 0.0006);
    }
    if (cover <= 0.0) return 0.0;
    float3 p = ro + rd * at, n = facing(p, s);
    return float4(film(metalAt(p, rd, n, scene(p, s).y > 0.0, s), s.house.z - 1.0), 1.0) * cover;
}

// MARK: The hall

constexpr sampler smooth_(filter::linear, mip_filter::linear, address::clamp_to_edge);

static float3 hallAlong(float3 ro, float3 rd, constant Stage &s, constant Screen *screens, array<texture2d<float>, 8> pictures, float blur, float own, thread float &how) {
    float best = 1e5; float3 c = 0.0, air = 0.0; how = 0.0;
    for (int i = 0; i < s.counts.w; i++) {
        constant Screen &one = screens[i];
        float cy = cos(one.at.w), sy = sin(one.at.w);
        float3 out = float3(sy, 0, cy), right = float3(cy, 0, -sy), to = one.at.xyz - ro;
        float f = dot(rd, out); if (f > -0.02) continue;
        float t = dot(to, out) / f; if (t < 0.0) continue;
        float3 hit = ro + rd * t - one.at.xyz;
        float2 q = float2(dot(hit, right), hit.y), size = one.size.xy;
        float d = boxed(q, size, one.size.w), lit = one.size.z;
        float3 mean = pictures[i].sample(smooth_, float2(0.5, 0.45), level(12.0)).rgb;
        air += mean * lit * (exp(-max(d, 0.0) * 7.0) * 0.20 + exp(-max(d, 0.0) * 2.2) * 0.10);
        float pixel = t * s.looks.w * 2.0 / s.size.y, cover = saturate(0.5 - d / max(pixel, 1e-5) );
        if (cover > 0.0 && t < best) {
            float2 uv = float2(q.x / size.x, -q.y / size.y) * 0.5 + 0.5;
            float wide = float(pictures[i].get_width()), lod = log2(max(pixel * wide / (size.x * 2.0), 1.0));
            float3 p = pictures[i].sample(smooth_, uv, level(lod + blur * (1.0 + 3.0 * saturate(q.y / size.y + 1.0)))).rgb;
            // A screen that is still off is dark glass.
            p = mix(float3(0.018, 0.019, 0.024) + 0.02 * saturate(q.y / size.y), p * (i == 0 ? own : 1.0), lit);
            p += (1.0 - smoothstep(0.0, pixel * 1.6, abs(d + pixel))) * 0.10;
            c = mix(c, p, cover); best = t; how = max(how, cover);
        }
    }
    return mix(air, c, how) + air * 0.18 * how;
}
static float3 hall(float2 px, constant Stage &s, constant Screen *screens, array<texture2d<float>, 8> pictures, float own) {
    float3 ro = s.eye.xyz, ahead = normalize(s.looks.xyz - ro), right = normalize(cross(ahead, float3(0, 1, 0))), up = cross(right, ahead);
    float2 v = (px - s.size.xy * 0.5) / (s.size.y * 0.5) * s.looks.w;
    float3 rd = normalize(ahead + right * v.x - up * v.y);
    float how; float3 c = hallAlong(ro, rd, s, screens, pictures, 0.0, own, how);
    float floor_ = -screens[0].size.y * 1.32;
    if (how < 1.0 && rd.y < -0.001) {
        float t = (floor_ - ro.y) / rd.y; float3 at = ro + rd * t;
        // A polished floor: what stands on it is seen in it, softer the higher it is.
        float grain = (haze(at.xz * 9.0) - 0.5) * 0.02, back; float3 up_ = reflect(rd, normalize(float3(grain, 1.0, grain * 0.7)));
        float3 seen = hallAlong(at, up_, s, screens, pictures, 1.6, 1.0, back);
        float fresnel = 0.10 + 0.55 * pow(1.0 - saturate(-rd.y), 4.0);
        c += (seen * fresnel + float3(0.004, 0.004, 0.006)) * (1.0 - how) * exp(-max(length(at.xz) - 1.2, 0.0) * 0.55);
    }
    return c;
}

// MARK: Everything

fragment float4 showLight(Corner in [[stage_in]], constant Stage &s [[buffer(0)]], constant Glow *glows [[buffer(1)]], constant float4 *windows [[buffer(2)]],
                          constant Ring *rings [[buffer(3)]], constant Screen *screens [[buffer(4)]], constant Open *opens [[buffer(5)]],
                          array<texture2d<float>, 8> pictures [[texture(0)]]) {
    float2 p = in.at.xy; float unit = s.size.z, time = s.size.w, dark = s.house.x, above = s.house.z - 1.0;
    float3 light = 0.0; float shown = 0.0;

    // What is talked about stays as it is, with a line of light around it that goes round. Two that touch have one line.
    if (s.more.x > 0) {
        float d = 1e5; int nearest = 0;
        for (int i = 0; i < s.more.x; i++) {
            float one = boxed(p - opens[i].at.xy, opens[i].at.zw, opens[i].how.x);
            shown = max(shown, smoothstep(3.0 * unit, -1.0 * unit, one) * opens[i].how.y);
            if (one < d) { d = one; nearest = i; }
        }
        float2 to = p - opens[nearest].at.xy; float run = 0.55 + 0.45 * pow(0.5 + 0.5 * cos(atan2(to.y, to.x) - time), 6.0);
        light += float3(1.0, 0.985, 0.94) * (smoothstep(2.4 * unit, 0.4 * unit, abs(d - 2.0 * unit)) * run + exp(-max(d, 0.0) / (26.0 * unit)) * 0.10 * step(0.0, d)) * opens[nearest].how.y;
    }

    // The pool on the desktop, and the beam in the air above it.
    float2 lamp = s.lamp.xy, middle = s.lamp.zw, way = middle - lamp; float len = max(length(way), 1.0); way /= len;
    float e = length((p - middle) / max(s.pool.xy, 1.0)), pool = (1.0 - smoothstep(0.62, 1.22, e)) * s.pool.w;
    shown += (1.0 - shown) * pool * 0.74;
    float s_ = dot(p - lamp, way) / len, side = dot(p - lamp, float2(-way.y, way.x)), wide = mix(9.0 * unit, s.pool.x * 0.98, saturate(s_));
    float air = haze(p / (unit * 210.0) + float2(time * 0.035, -time * 0.05));
    float body = pow(saturate(1.0 - abs(side) / wide), 1.25) * smoothstep(-0.01, 0.05, s_) * (1.0 - smoothstep(0.72, 1.06, s_)) * mix(1.0, 0.28, saturate(s_));
    float beam = body * (0.62 + 0.76 * air) * s.pool.z;
    const float3 warm = float3(1.0, 0.985, 0.94);
    light += warm * (beam * 0.34 + pool * 0.05 * (1.0 - e * 0.4));

    // Dust, seen only where there is light.
    float lit = saturate(beam * 1.8 + pool * 0.45);
    if (lit > 0.004 && s.house.y > 0.0) {
        for (int layer = 0; layer < 3; layer++) {
            float cell = unit * (46.0 + 34.0 * float(layer));
            float2 q = p / cell + float2(sin(time * 0.11 + float(layer)) * 0.35, time * (0.05 + 0.03 * float(layer))) + float(layer) * 31.7, id = floor(q), h = hash2(id);
            float2 at = 0.2 + 0.6 * h + 0.13 * float2(sin(time * (0.4 + h.x) + h.y * 40.0), cos(time * (0.3 + h.y) + h.x * 40.0));
            float r = unit * (0.7 + 1.5 * hash(id + 3.3)) / cell, twinkle = 0.45 + 0.55 * sin(time * (0.7 + 1.6 * h.y) + h.x * 30.0);
            light += warm * smoothstep(r * 1.9, r * 0.2, length(fract(q) - at)) * step(0.52, hash(id + 9.1)) * twinkle * lit * 0.85 * s.house.y;
        }
    }

    // Everybody brings a little light of their own.
    for (int i = 0; i < s.counts.x; i++) {
        float d = length(p - glows[i].at.xy) / max(glows[i].at.z, 1.0), g = exp(-d * d * 2.4) * glows[i].at.w;
        light += glows[i].colour.rgb * g * 0.30; shown += (1.0 - shown) * g * 0.42;
    }

    // A ring runs over the desktop, a little prism at its edge; what it has just passed is seen for a moment.
    float touched = 0.0;
    for (int i = 0; i < s.counts.z; i++) {
        float r = length(p - rings[i].at.xy), w = rings[i].how.x, on = rings[i].at.w;
        float3 off = (float3(r - 0.18 * w, r, r + 0.18 * w) - rings[i].at.z) / w;
        light += exp(-off * off * 2.6) * on * (0.55 + 0.9 * above);
        float past = smoothstep(rings[i].at.z, rings[i].at.z - w * 0.5, r) * exp(-max(rings[i].at.z - r, 0.0) / (w * 3.2));
        shown += (1.0 - shown) * past * on * 0.9;
        touched = max(touched, exp(-abs(r - rings[i].at.z) / (w * 1.3)) * on);
    }
    // It catches the edges of the person's own windows.
    if (touched > 0.003 || lit > 0.01) for (int i = 0; i < s.counts.y; i++) {
        float d = abs(boxed(p - windows[i].xy, windows[i].zw, 10.0 * unit));
        light += warm * smoothstep(1.9 * unit, 0.0, d) * (touched * 1.3 + lit * 0.10);
    }

    float cover = dark * (1.0 - saturate(shown));
    float4 c = float4(float3(0.039, 0.039, 0.047) * cover, cover);
    if (s.eye.w > 0.0) {
        // At home the hall is the desktop itself, as dark as it is now.
        float away = smoothstep(0.0, 0.3, length(s.eye.xy) + s.eye.z - screens[0].size.y / s.looks.w);
        c = mix(c, float4(hall(p, s, screens, pictures, mix(1.0 - cover, 1.0, away)), 1.0), s.eye.w);
    }
    c.rgb += light;

    if (s.mark.w > 0.0) {
        float near = 10.0, deep = 0.0; float4 m = 0.0; int samples = max(int(s.house.w), 1);
        if (samples == 1) m = mark(p, s, near, deep);
        else for (int i = 0; i < samples; i++) m += mark(p + float2(fract(0.5 + float(i) * 0.7548777) - 0.5, fract(0.5 + float(i) * 0.5698403) - 0.5), s, near, deep) / float(samples);
        // It glows a little into the air, and red where its tips are about to meet.
        float2 kiss = p - s.mark.xy; float gap = saturate(1.0 - abs(s.upperAt.y - s.lowerAt.y) * 1.4) * step(length(s.upperAt.xz) + length(s.lowerAt.xz), 0.9);
        float3 round = float3(0.80, 0.87, 1.0) * exp(-max(near, 0.0) * 5.5) * 0.11 * smoothstep(0.0, 0.55, deep) + CRIMSON * exp(-length(kiss) / (s.mark.z * 0.42)) * gap * 0.26;
        // Small and high up it is the lamp itself, and burns.
        float burns = smoothstep(120.0, 35.0, s.mark.z / unit);
        m.rgb = mix(m.rgb, warm * (1.0 + 0.9 * above) * m.a, burns * 0.9);
        round += warm * burns * (exp(-length(kiss) / (s.mark.z * 1.3)) * 0.55 + exp(-length(kiss) / (s.mark.z * 4.5)) * 0.10);
        c.rgb += round * s.mark.w * (1.0 - m.a);
        m *= s.mark.w;
        c = m + c * (1.0 - m.a);
    }
    // Half a step of noise, so that the dark has no stripes.
    c.rgb += (hash(p + fract(time) * 61.0) - 0.5) / 255.0;
    // Light without any cover is light all the same.
    return max(c, float4(0.0, 0.0, 0.0, 1.0 / 512.0));
}
