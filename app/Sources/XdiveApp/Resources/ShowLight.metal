// All the light of the show, in one pass over the whole stage: the house going dark, the lamp's beam with its dust, a glow round
// everybody (including the three living xDive cursors), the rings that run over the desktop, the soft crown aura at the top lamp,
// and the hall the desktop steps back into.
// The picture is premultiplied and lies over the real desktop, so light that has colour and no cover brightens what is under it.
#include <metal_stdlib>
using namespace metal;

struct Stage {
    float4 size;     // width and height in pixels, pixels for one unit, seconds
    float4 house;    // how dark, how much of that the light takes away, how much brighter than white the display can be, unused
    float4 lamp;     // the lamp, the middle of its pool
    float4 pool;     // half its width and height, the beam, the pool
    float4 lampHalo; // where the top 3-cursor lamp sits, radius in pixels, how much the warm lamp crown shines
    float4 eye, looks;            // the hall: the camera and how much of the hall is there, what it looks at and the view's half height
    int4 counts;     // glows, windows, rings, screens
};
struct Glow { float4 at; float4 colour; };                // x, y, radius, strength
struct Ring { float4 at; float4 how; };                   // x, y, radius, strength; width
struct Screen { float4 at; float4 size; };                // x, y, z, yaw; half width, half height, how lit, corner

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
                          constant Ring *rings [[buffer(3)]], constant Screen *screens [[buffer(4)]],
                          array<texture2d<float>, 8> pictures [[texture(0)]]) {
    float2 p = in.at.xy; float unit = s.size.z, time = s.size.w, dark = s.house.x, above = s.house.z - 1.0;
    float3 light = 0.0; float shown = 0.0;

    // The pool on the desktop, and the daylight beam falling from the torn sky hole at the top edge.
    float2 lamp = s.lamp.xy, middle = s.lamp.zw, way = middle - lamp; float len = max(length(way), 1.0); way /= len;
    float e = length((p - middle) / max(s.pool.xy, 1.0)), pool = (1.0 - smoothstep(0.62, 1.22, e)) * s.pool.w;
    shown += (1.0 - shown) * pool * 0.74;
    float s_ = dot(p - lamp, way) / len, side = dot(p - lamp, float2(-way.y, way.x)), wide = mix(34.0 * unit, s.pool.x * 0.98, saturate(s_));
    float air = haze(p / (unit * 210.0) + float2(time * 0.035, -time * 0.05));
    float body = pow(saturate(1.0 - abs(side) / wide), 1.25) * smoothstep(-0.02, 0.05, s_) * (1.0 - smoothstep(0.72, 1.06, s_)) * mix(1.0, 0.28, saturate(s_));
    float beam = body * (0.62 + 0.76 * air) * s.pool.z;
    const float3 warm = float3(1.0, 0.985, 0.94);
    const float3 skyDay = float3(0.84, 0.93, 1.0);
    float3 daylight = mix(skyDay, warm, smoothstep(0.0, 0.42, saturate(s_)));
    light += daylight * (beam * 0.36) + warm * (pool * 0.05 * (1.0 - e * 0.4));

    // Dust, seen only where there is light.
    float lit = saturate(beam * 1.8 + pool * 0.45);
    if (lit > 0.004) {
        for (int layer = 0; layer < 3; layer++) {
            float cell = unit * (46.0 + 34.0 * float(layer));
            float2 q = p / cell + float2(sin(time * 0.11 + float(layer)) * 0.35, time * (0.05 + 0.03 * float(layer))) + float(layer) * 31.7, id = floor(q), h = hash2(id);
            float2 at = 0.2 + 0.6 * h + 0.13 * float2(sin(time * (0.4 + h.x) + h.y * 40.0), cos(time * (0.3 + h.y) + h.x * 40.0));
            float r = unit * (0.7 + 1.5 * hash(id + 3.3)) / cell, twinkle = 0.45 + 0.55 * sin(time * (0.7 + 1.6 * h.y) + h.x * 30.0);
            light += warm * smoothstep(r * 1.9, r * 0.2, length(fract(q) - at)) * step(0.52, hash(id + 9.1)) * twinkle * lit * 0.85;
        }
    }

    // Everybody brings a little light of their own (including the three living xDive cursors).
    for (int i = 0; i < s.counts.x; i++) {
        float d = length(p - glows[i].at.xy) / max(glows[i].at.z, 1.0), g = exp(-d * d * 2.4) * glows[i].at.w;
        light += glows[i].colour.rgb * g * 0.30; shown += (1.0 - shown) * g * 0.42;
    }

    // A ring runs over the desktop, a little prism at its edge; what it has just passed is seen for a moment.
    float touched = 0.0;
    for (int i = 0; i < s.counts.z; i++) {
        float rad = rings[i].at.z;
        if (rad <= 0.001) continue;
        float r = length(p - rings[i].at.xy), w = rings[i].how.x, on = rings[i].at.w;
        float3 off = (float3(r - 0.18 * w, r, r + 0.18 * w) - rad) / w;
        light += exp(-off * off * 2.6) * on * (0.55 + 0.9 * above);
        float inner = max(rad - w * 0.5, 0.0);
        float past = (1.0 - smoothstep(inner, rad, r)) * exp(-max(rad - r, 0.0) / (w * 3.2));
        shown += (1.0 - shown) * past * on * 0.9;
        touched = max(touched, exp(-abs(r - rad) / (w * 1.3)) * on);
    }
    // It catches the edges of the person's own windows.
    if (touched > 0.003 || lit > 0.01) for (int i = 0; i < s.counts.y; i++) {
        float d = abs(boxed(p - windows[i].xy, windows[i].zw, 10.0 * unit));
        light += warm * smoothstep(1.9 * unit, 0.0, d) * (touched * 1.3 + lit * 0.10);
    }

    float cover = dark * (1.0 - saturate(shown) * s.house.y);
    float4 c = float4(float3(0.039, 0.039, 0.047) * cover, cover);
    if (s.eye.w > 0.0) {
        // At home the hall is the desktop itself, as dark as it is now.
        float away = smoothstep(0.0, 0.3, length(s.eye.xy) + s.eye.z - screens[0].size.y / s.looks.w);
        c = mix(c, float4(hall(p, s, screens, pictures, mix(1.0 - cover, 1.0, away)), 1.0), s.eye.w);
    }
    c.rgb += light;

    // Warm luminous studio crown behind the three dynamic top light-beam cursors.
    if (s.lampHalo.w > 0.001) {
        float d = length(p - s.lampHalo.xy);
        float r = max(s.lampHalo.z, 1.0);
        float core = exp(-d / (r * 0.72)) * 0.36 + exp(-d / (r * 2.4)) * 0.10;
        c.rgb += warm * (1.0 + 0.45 * above) * core * s.lampHalo.w;
    }

    // Half a step of noise, so that the dark has no stripes.
    c.rgb += (hash(p + fract(time) * 61.0) - 0.5) / 255.0;
    // Light without any cover is light all the same.
    return max(c, float4(0.0, 0.0, 0.0, 1.0 / 512.0));
}
