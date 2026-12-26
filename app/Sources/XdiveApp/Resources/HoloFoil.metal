// HoloFoil.metal — Native macOS Metal GPU Physically-Based Holographic Diffraction Shader
//
// Ported directly from the physical optics of dmitrykurash/holospot:
//   - Wyman, Sloan & Shirley (2013) CIE 1931 multi-lobe colour matching + Bradford E->D65 -> sRGB
//     (holospot/engine/spectral/cmf.ts)
//   - Scalar thin-phase sinusoidal diffraction grating efficiencies eta_m = J_m^2(Phi)
//     with 8-term Bessel series and buried dielectric refraction n_c = 1.56
//     (holospot/engine/shaders/lib/common.glsl, grating.glsl, holo_prism.frag)
//   - Clear-coat dielectric Fresnel & GGX microfacet specular (coat.glsl)
//   - Sculpted 3D metallic embossing for BOTH the touching X emblem AND the user's name & #0001
//     member number into the same physical foil heightmap/normal-map (holo_emboss.frag)
//   - PCG3D sinless-hash micro-sparkle facets & anisotropic brushed metal grain (sparkle.glsl)
//   - Luminance-preserving 1.5-norm gamut mapping + Khronos PBR Neutral tone mapping + TPDF dither
//     (holospot/engine/shaders/lib/common.glsl, output.frag)

#include <metal_stdlib>
using namespace metal;

constant float PI  = 3.14159265359f;
constant float TAU = 6.28318530718f;
constant float3 LUMA_SRGB = float3(0.2126f, 0.7152f, 0.0722f);

// MARK: - Uniforms for GPU Compute Pipeline

struct HoloFoilUniforms {
    float2 size;        // Render pixel dimensions
    float2 light;       // Normalized interactive light / pointer position in [0, 1]^2
    float2 tilt;        // Card tilt in degrees (x: pitch, y: yaw)
    float  isDark;      // 1.0 = Dark Obsidian Chrome Foil, 0.0 = Light Silver Platinum Foil
    float  awake;       // 0..1 brilliance modulation (resting -> interactive hover)
    float  renderScale; // Backing scale factor (2.0 live, 3.0 Retina PNG export)
    float  _pad0;
};

// MARK: - PCG3D Hashing & Statistics (holospot/engine/shaders/lib/common.glsl)

static inline uint3 pcg3d(uint3 v) {
    v = v * 1664525u + 1013904223u;
    v.x += v.y * v.z; v.y += v.z * v.x; v.z += v.x * v.y;
    v ^= v >> 16u;
    v.x += v.y * v.z; v.y += v.z * v.x; v.z += v.x * v.y;
    return v;
}

static inline float3 rnd3(int2 c, uint salt) {
    uint3 h = pcg3d(uint3(uint2(c + int2(1 << 20)), salt));
    return float3(h >> 8u) * (1.0f / 16777216.0f);
}

static inline float2 gauss2(float2 u) {
    float r = sqrt(-2.0f * log(max(u.x, 1e-7f)));
    return r * float2(cos(TAU * u.y), sin(TAU * u.y));
}

static inline float triangularDither(float2 fragCoord) {
    uint3 h = pcg3d(uint3(uint2(max(fragCoord, float2(0.0f))), 0x2545f491u));
    float2 u = float2(h.xy >> 8u) * (1.0f / 16777216.0f);
    return u.x + u.y - 1.0f;
}

// Fine anisotropic horizontal brushed-metal noise (1D along Y, smoothly interpolated along X)
static inline float brushedAnisoNoise(float2 pMm) {
    float yTrack = floor(pMm.y * 16.0f);
    float xBand  = floor(pMm.x * 0.16f);
    float f = fract(pMm.x * 0.16f);
    float s = f * f * (3.0f - 2.0f * f);
    float a = rnd3(int2(int(xBand),     int(yTrack)), 0x9E3779B9u).x;
    float b = rnd3(int2(int(xBand) + 1, int(yTrack)), 0x9E3779B9u).x;
    return mix(a, b, s) - 0.5f;
}

// MARK: - Special Functions & Dielectric Optics (common.glsl, coat.glsl)

static inline float sq(float x) { return x * x; }

// 8-term Bessel series J_m(x), 0 <= m <= 8, 0 <= x <= 5.5 (verbatim from holospot common.glsl)
static inline float besselJ(int m, float x) {
    float h = 0.5f * x;
    float term = 1.0f;
    for (int i = 1; i <= 8; ++i) {
        if (i <= m) term *= h / float(i);
    }
    float s = term;
    float h2 = h * h;
    for (int k = 1; k < 8; ++k) {
        term *= -h2 / float(k * (k + m));
        s += term;
    }
    return s;
}

// Scalar thin-phase sinusoidal grating order efficiency: eta_m = J_m^2(Phi) (grating.glsl)
static inline float orderEff(int m, float lam, float hNm, float nc, float ciIn, float coIn) {
    float phi = min(PI * nc * hNm * (ciIn + coIn) / max(lam, 1.0f), 5.5f);
    float j = besselJ(abs(m), phi);
    return j * j;
}

static inline float cosInside(float cAir, float nc) {
    return sqrt(max(1.0f - (1.0f - cAir * cAir) / (nc * nc), 0.0f));
}

// Exact unpolarised dielectric Fresnel reflectance air -> nc (common.glsl)
static inline float fresnelDiel(float cAir, float nc) {
    float ci = clamp(cAir, 0.0f, 1.0f);
    float ct = cosInside(ci, nc);
    float rs = (ci - nc * ct) / max(ci + nc * ct, 1e-12f);
    float rp = (nc * ci - ct) / max(nc * ci + ct, 1e-12f);
    return 0.5f * (rs * rs + rp * rp);
}

// Refraction into buried lacquer layer of index nc (common.glsl)
static inline float3 refractIn(float3 D, float3 N, float nc) {
    float3 Dt = D - N * dot(D, N);
    return Dt / nc + N * sqrt(max(1.0f - dot(Dt, Dt) / (nc * nc), 0.0f));
}

// Two-way clear-coat transmission (1 - F(theta_i))(1 - F(theta_o)) (coat.glsl)
static inline float coatT(float3 Nc, float3 L, float3 V) {
    return (1.0f - fresnelDiel(max(dot(Nc, L), 0.0f), 1.5f))
         * (1.0f - fresnelDiel(max(dot(Nc, V), 0.0f), 1.5f));
}

// GGX microfacet specular (coat.glsl)
static inline float D_GGX(float NoH, float a) {
    float a2 = a * a;
    float d = NoH * NoH * (a2 - 1.0f) + 1.0f;
    return a2 / (PI * max(d * d, 1e-12f));
}

static inline float V_SmithGGXCorrelated(float NoL, float NoV, float a) {
    float a2 = a * a;
    float gv = NoL * sqrt(NoV * NoV * (1.0f - a2) + a2);
    float gl = NoV * sqrt(NoL * NoL * (1.0f - a2) + a2);
    return 0.5f / max(gv + gl, 1e-6f);
}

// MARK: - CIE 1931 Spectral Colour Matching (holospot/engine/spectral/cmf.ts)

static inline float asymLobe(float lam, float a, float b, float gamma, float delta) {
    float t = (lam - b) * (lam < b ? gamma : delta);
    return a * exp(-0.5f * t * t);
}

// Wyman, Sloan & Shirley (2013) multi-lobe CIE 1931 2-deg observer -> Bradford E->D65 -> linear sRGB [nm^-1]
static inline float3 rgbCmf(float lam) {
    if (lam < 365.0f || lam > 780.0f) return float3(0.0f);
    float x = asymLobe(lam,  0.362f, 442.0f, 0.0624f, 0.0374f)
            + asymLobe(lam,  1.056f, 599.8f, 0.0264f, 0.0323f)
            + asymLobe(lam, -0.065f, 501.1f, 0.0490f, 0.0382f);
    float y = asymLobe(lam,  0.821f, 568.8f, 0.0213f, 0.0247f)
            + asymLobe(lam,  0.286f, 530.9f, 0.0613f, 0.0322f);
    float z = asymLobe(lam,  1.217f, 437.0f, 0.0845f, 0.0278f)
            + asymLobe(lam,  0.681f, 459.0f, 0.0385f, 0.0725f);

    float xn = x * (1.0f / 106.71f);
    float yn = y * (1.0f / 106.95f);
    float zn = z * (1.0f / 106.86f);

    // M_E_TO_SRGB = M_XYZ_TO_SRGB * M_BRADFORD_E_TO_D65 (cmf.ts)
    float r =  3.14666f * xn - 1.66646f * yn - 0.48019f * zn;
    float g = -0.99552f * xn + 1.95576f * yn + 0.03976f * zn;
    float b =  0.06359f * xn - 0.21456f * yn + 1.15097f * zn;
    return float3(r, g, b);
}

// 5-node Gauss-Hermite convolution of CIE 1931 rgbCMF with Gaussian lobe N(lam'; lam, sigL)
static inline float3 cmfConvGaussian(float lam, float sigL) {
    float s = clamp(sigL, 4.0f, 110.0f);
    const float kNodes[5]   = { -2.8569700f, -1.3556262f, 0.0f, 1.3556262f, 2.8569700f };
    const float kWeights[5] = {  0.0112574f,  0.2220759f, 0.5333333f, 0.2220759f, 0.0112574f };
    float3 acc = float3(0.0f);
    for (int i = 0; i < 5; ++i) {
        acc += kWeights[i] * rgbCmf(lam + s * kNodes[i]);
    }
    return acc;
}

// MARK: - Gamut Mapping & Tone Mapping (common.glsl, output.frag)

static inline float3 gamutMapLuma(float3 c) {
    float Y = dot(c, LUMA_SRGB);
    float mn = min(c.r, min(c.g, c.b));
    if (Y <= 0.0f) return float3(0.0f);
    if (mn >= 0.0f) return c;
    float3 e = max(-c, float3(0.0f));
    float3 e15 = e * sqrt(e);
    float S = Y + pow(e15.r + e15.g + e15.b, 2.0f / 3.0f);
    return Y + (c - Y) * (Y / max(S, 1e-6f));
}

static inline float3 neutralTM(float3 color) {
    const float StartCompression = 0.78f;
    const float Desaturation = 0.12f;
    float x = min(color.r, min(color.g, color.b));
    float offset = x < 0.08f ? x - 6.25f * x * x : 0.04f;
    color -= offset;
    float peak = max(color.r, max(color.g, color.b));
    if (peak < StartCompression) return max(color, float3(0.0f));
    float d = 1.0f - StartCompression;
    float newPeak = 1.0f - d * d / (peak + d - StartCompression);
    color *= newPeak / peak;
    float g = 1.0f - 1.0f / (Desaturation * (peak - newPeak) + 1.0f);
    return mix(color, float3(newPeak), g);
}

static inline float3 srgbOETF(float3 x) {
    x = clamp(x, 0.0f, 1.0f);
    float3 lo = 12.92f * x;
    float3 hi = 1.055f * pow(x, float3(1.0f / 2.4f)) - 0.055f;
    return select(hi, lo, x <= float3(0.0031308f));
}

// MARK: - Sculpted Embossed Xdive Logo SDF (twin chevrons TOUCHING cleanly at exact center (12.0, 12.0))

static inline float sdPolygon6(float2 p, thread const float2 v[6]) {
    float d = dot(p - v[0], p - v[0]);
    float s = 1.0f;
    for (int i = 0, j = 5; i < 6; j = i, i++) {
        float2 e = v[j] - v[i];
        float2 w = p - v[i];
        float2 b = w - e * clamp(dot(w, e) / max(dot(e, e), 1e-12f), 0.0f, 1.0f);
        d = min(d, dot(b, b));
        bool3 cond = bool3(p.y >= v[i].y, p.y < v[j].y, e.x * w.y > e.y * w.x);
        if (all(cond) || all(!cond)) s *= -1.0f;
    }
    return s * sqrt(d);
}

static inline float sdXdiveLogo(float2 q) {
    // Upper and lower chevrons kiss/meet cleanly at exact center (12.0, 12.0) with zero air gap!
    // Tiny 0.08-unit center kiss prevents any subpixel hairline split during anti-aliasing.
    const float2 upper[6] = {
        float2(( 3.6f - 12.0f) / 12.0f, (12.0f -  3.6f) / 12.0f),
        float2(( 8.0f - 12.0f) / 12.0f, (12.0f -  3.6f) / 12.0f),
        float2((12.0f - 12.0f) / 12.0f, (12.0f -  7.6f) / 12.0f),
        float2((16.0f - 12.0f) / 12.0f, (12.0f -  3.6f) / 12.0f),
        float2((20.4f - 12.0f) / 12.0f, (12.0f -  3.6f) / 12.0f),
        float2((12.0f - 12.0f) / 12.0f, (12.0f - 12.08f) / 12.0f)
    };
    const float2 lower[6] = {
        float2(( 3.6f - 12.0f) / 12.0f, (12.0f - 20.4f) / 12.0f),
        float2((12.0f - 12.0f) / 12.0f, (12.0f - 11.92f) / 12.0f),
        float2((20.4f - 12.0f) / 12.0f, (12.0f - 20.4f) / 12.0f),
        float2((16.0f - 12.0f) / 12.0f, (12.0f - 20.4f) / 12.0f),
        float2((12.0f - 12.0f) / 12.0f, (12.0f - 16.4f) / 12.0f),
        float2(( 8.0f - 12.0f) / 12.0f, (12.0f - 20.4f) / 12.0f)
    };
    return min(sdPolygon6(q, upper), sdPolygon6(q, lower));
}

// Smooth die-emboss height & slope around the center-right holographic X emblem (holo_emboss.frag)
static inline void embossedMarkRelief(
    float2 pMm,
    thread float &insideMask,
    thread float &bevelMask,
    thread float2 &slopeOut
) {
    const float2 centerMm = float2(21.5f, -1.5f);
    const float halfSizeMm = 15.0f;
    float2 q = (pMm - centerMm) / halfSizeMm;

    if (abs(q.x) > 1.35f || abs(q.y) > 1.35f) {
        insideMask = 0.0f;
        bevelMask = 0.0f;
        slopeOut = float2(0.0f);
        return;
    }

    float d = sdXdiveLogo(q);
    float din = -d;
    const float shoulder = 0.080f;
    float t = clamp(din / shoulder, 0.0f, 1.0f);
    insideMask = smoothstep(-0.010f, 0.016f, din);
    bevelMask = sin(PI * t) * step(0.0f, din) * step(din, shoulder);

    const float eps = 0.008f;
    float gx = sdXdiveLogo(q + float2(eps, 0.0f)) - sdXdiveLogo(q - float2(eps, 0.0f));
    float gy = sdXdiveLogo(q + float2(0.0f, eps)) - sdXdiveLogo(q - float2(0.0f, eps));
    float2 grad = float2(gx, gy);
    float gl = length(grad);
    float2 n2 = gl > 1e-5f ? (grad / gl) : float2(0.0f);

    float dhdt = 0.5f * PI * sin(PI * t);
    slopeOut = -n2 * dhdt * 0.30f * step(0.0f, din) * step(din, shoulder);
}

// MARK: - Physically-Based Diffraction Element Evaluation (holo_prism.frag + grating.glsl)

struct StudioLight {
    float3 dir;      // Unit direction toward light in world frame
    float  rad;      // Radiance scale
    float  angSig;   // Angular footprint std [q]
    float3 tint;     // Illuminant SPD RGB tint (D65 ~ white)
};

static inline void evalGratingLight(
    StudioLight L,
    float3 V,
    float3 Nf,
    float3 Nc,
    float3 gDir,
    float  pitchNm,
    float  depthNm,
    float  nc,
    float  fanQ,
    float  sigS,
    float  coatAlpha,
    float  coverage,
    float3 baseMetal,
    thread float3 &outOrders,
    thread float3 &outMirror,
    thread float3 &outCoat
) {
    float ci = dot(Nf, L.dir);
    float co = dot(Nf, V);
    if (ci <= 0.001f || co <= 0.001f) return;

    float Tc = coatT(Nc, L.dir, V);
    float3 Lp = refractIn(L.dir, Nf, nc);
    float3 Vp = refractIn(V, Nf, nc);
    float ciIn = max(dot(Nf, Lp), 0.001f);
    float coIn = max(dot(Nf, Vp), 0.001f);

    float3 tDir = normalize(cross(Nf, gDir));
    float3 Hp = nc * (Lp + Vp);
    float qg = dot(Hp, gDir);
    float qt = dot(Hp, tDir);
    float sn = dot(Hp, Nf);

    float iso2 = sq(sn * sigS) + sq(L.angSig);
    float sgg = max(iso2 + sq(0.008f * length(float2(qg, qt))), 1e-5f);
    float stt0 = iso2 + sq(0.012f * length(float2(qg, qt)));

    // 1. Diffracted spectral orders m = 1..3 (elemOrders in grating.glsl)
    float3 ordAcc = float3(0.0f);
    for (int m = 1; m <= 3; ++m) {
        float fm = float(m);
        float stt = max(stt0 + fm * sq(fanQ), 1e-5f);
        float lam = pitchNm * abs(qg) / fm;
        float sigL = clamp(pitchNm * sqrt(sgg) / fm, 5.0f, 65.0f);

        if (lam + 3.0f * sigL < 368.0f || lam - 3.0f * sigL > 770.0f) continue;

        float along = exp(-0.5f * qt * qt / stt) * rsqrt(TAU * stt);
        float eta = orderEff(m, lam, depthNm, nc, ciIn, coIn);
        float3 spec = cmfConvGaussian(lam, sigL);
        ordAcc += along * (pitchNm / (fm * 105.0f)) * eta * spec;
    }
    outOrders += L.rad * Tc * coverage * L.tint * ordAcc;

    // 2. Zeroth-order metallic mirror reflection (m = 0, J_0^2 + GGX brushed metal lobe)
    float j0 = besselJ(0, min(PI * nc * depthNm * (ciIn + coIn) / 550.0f, 5.5f));
    float mirEff = mix(1.0f, j0 * j0, coverage * 0.45f);
    float3 H = normalize(L.dir + V);
    float NoH = max(dot(Nf, H), 0.0f);
    float metalAlpha = clamp(sigS * 1.9f + L.angSig * 0.65f, 0.055f, 0.36f);
    float mirSpec = D_GGX(NoH, metalAlpha) * V_SmithGGXCorrelated(ci, co, metalAlpha);
    outMirror += L.rad * Tc * mirEff * baseMetal * L.tint * mirSpec * 0.12f;

    // 3. Clear-coat dielectric specular (coatDirect in coat.glsl)
    float ciC = max(dot(Nc, L.dir), 0.001f);
    float coC = max(dot(Nc, V), 0.001f);
    float NoHc = max(dot(Nc, H), 0.0f);
    float cAlpha = sqrt(sq(coatAlpha) + 0.14f * sq(L.angSig));
    float coatSpec = D_GGX(NoHc, cAlpha) * V_SmithGGXCorrelated(ciC, coC, cAlpha)
                   * fresnelDiel(max(dot(H, L.dir), 0.0f), 1.5f);
    outCoat += L.rad * L.tint * coatSpec * 0.24f;
}

// MARK: - Micro-Sparkle Facets (holospot/engine/shaders/sparkle.glsl)

static inline float3 evalMicroSparkles(
    float2 pMm,
    float3 V,
    float3 Ldir,
    float3 T,
    float3 B,
    float3 N,
    float  isDark,
    float  awake
) {
    const float cellMm = 0.88f;
    float2 rotP = float2(0.9205f * pMm.x + 0.3907f * pMm.y,
                        -0.3907f * pMm.x + 0.9205f * pMm.y) / cellMm;
    int2 cell = int2(floor(rotP));
    float2 fracP = fract(rotP);

    float3 acc = float3(0.0f);
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            int2 c = cell + int2(dx, dy);
            float3 h1 = rnd3(c, 0x51A2C3E0u);
            float3 h2 = rnd3(c, 0xC2B2AE35u);
            if (h1.z > 0.20f) continue;

            float2 center = float2(float(dx), float(dy)) + 0.18f + 0.64f * h1.xy;
            float2 dl = fracP - center;
            float dist2 = dot(dl, dl);
            float radius = 0.072f + 0.042f * h2.z;
            if (dist2 > radius * radius) continue;

            float coverage = smoothstep(radius, radius * 0.2f, sqrt(dist2));
            float2 tiltS = 0.13f * gauss2(h2.xy);
            float3 nf = normalize(N - tiltS.x * T - tiltS.y * B);
            float3 H = normalize(Ldir + V);
            float align = max(dot(nf, H), 0.0f);
            float glint = pow(align, 210.0f);
            if (glint < 0.03f) continue;

            float lam = 425.0f + 235.0f * fract(h1.x * 2.7f + dot(H, T) * 1.9f);
            float3 spec = max(gamutMapLuma(cmfConvGaussian(lam, 14.0f) * 34.0f), float3(0.0f));
            float3 diamond = mix(float3(1.0f), spec, 0.55f);
            float gain = (isDark > 0.5f ? 0.85f : 0.45f) * (0.45f + 0.55f * awake);
            acc += coverage * glint * diamond * gain;
        }
    }
    return acc;
}

// MARK: - Core Physically-Based Holo.Spot Card Evaluation (Unified 3D Emboss for X + Name + #0001)

static inline half4 evaluateHoloSpotFoil(
    float2 position,
    float2 size,
    float2 light,
    float2 tiltDeg,
    float  isDark,
    float  awake,
    float  textMask,       // Crisp anti-aliased glyph fill mask (0..1)
    float  textHeight,     // Rounded 3D metallic die-stamped glyph height (0..1)
    float  textShadowHalo, // Subtle recessed ambient-occlusion shadow around stamped characters
    float2 textSlope       // Physical 3D bevel normal slope (dh/dx, dh/dy_up)
) {
    float2 safeSize = max(size, float2(1.0f));
    float2 uv = position / safeSize;
    // Physical ISO credit card coordinates in mm (85.6 x 53.98 mm, Y-up)
    float2 cUv = uv - 0.5f;
    float2 pMm = float2(cUv.x * 85.6f, -cUv.y * 53.98f);

    // 3D card frame rotated by live tilt + subtle interactive perspective angle
    float pitchRad = (tiltDeg.x * 0.90f + (light.y - 0.5f) * -12.0f) * (PI / 180.0f);
    float yawRad   = (tiltDeg.y * 0.90f + (light.x - 0.5f) *  14.0f) * (PI / 180.0f);

    float cx = cos(pitchRad), sx = sin(pitchRad);
    float cy = cos(yawRad),   sy = sin(yawRad);

    float3 T = normalize(float3(cy, 0.0f, -sy));
    float3 B = normalize(float3(sx * sy, cx, sx * cy));
    float3 N = normalize(cross(T, B));

    float3 X = pMm.x * T + pMm.y * B;
    float3 camPos = float3(0.0f, 0.0f, 165.0f);
    float3 V = normalize(camPos - X);

    // Sculpted embossed holographic X emblem relief (center-right, tips touching at exact center!)
    float markInside = 0.0f, markBevel = 0.0f;
    float2 markSlope = float2(0.0f);
    embossedMarkRelief(pMm, markInside, markBevel, markSlope);

    // Unified embossed relief combining the touching X logo AND the 3D-stamped Name / #0001!
    float textBevel = clamp(length(textSlope) * 1.15f, 0.0f, 1.0f);
    float combinedEmbossed = max(markInside, textMask);

    // Gentle optical curvature (bowSlope from holospot relief.glsl) + ultra-fine satin brushed aluminum
    float2 bowS = float2(0.0020f * pMm.x, 0.0016f * pMm.y);
    float brush = brushedAnisoNoise(pMm);
    float2 foilSlope = bowS + markSlope + textSlope + float2(0.0f, brush * 0.007f);

    float3 Nf = normalize(N - foilSlope.x * T - foilSlope.y * B);
    float3 Nc = normalize(N - (bowS.x + (markSlope.x + textSlope.x) * 0.72f) * T
                            - (bowS.y + (markSlope.y + textSlope.y) * 0.72f) * B);

    // Grating vector g: graceful concentric-sweep prism foil (holospot looks.json "card" preset)
    // Inside the embossed X emblem, switches to concentric radial grating centered on the X (holo_emboss.frag!)
    // Inside embossed lettering, rotates the local grating slightly so stamped metal characters catch crisp holo-edge sheen!
    float2 arcOrigin = float2(-64.0f, -56.0f);
    float2 gCard = normalize(pMm - arcOrigin);

    if (markInside > 0.01f) {
        float2 rMark = pMm - float2(21.5f, -1.5f);
        float rl = length(rMark);
        float2 gMark = rl > 0.1f ? (rMark / rl) : float2(0.707f, 0.707f);
        float2 gMarkRot = float2(0.766f * gMark.x - 0.643f * gMark.y,
                                 0.643f * gMark.x + 0.766f * gMark.y);
        gCard = normalize(mix(gCard, gMarkRot, markInside));
    }
    if (textMask > 0.01f || textBevel > 0.01f) {
        // Rotate local foil grating by 28 deg on stamped lettering for authentic die-stamped holographic glint
        float2 gTextRot = float2(0.883f * gCard.x - 0.469f * gCard.y,
                                 0.469f * gCard.x + 0.883f * gCard.y);
        gCard = normalize(mix(gCard, gTextRot, max(textMask, textBevel * 0.8f)));
    }

    float3 gRaw = gCard.x * T + gCard.y * B;
    float3 gDir = normalize(gRaw - Nf * dot(gRaw, Nf));

    // Crisp holo.spot optical parameters
    float pitchNm   = mix(1440.0f, 1260.0f, combinedEmbossed);
    float depthNm   = mix(82.0f, 98.0f, combinedEmbossed);
    float nc        = 1.56f;
    float fanQ      = 0.165f;
    float sigS      = 0.022f;
    float coatAlpha = 0.032f;
    float coverage  = mix(0.95f, 1.0f, combinedEmbossed);

    float3 baseMetal = (isDark > 0.5f)
        ? float3(0.62f, 0.66f, 0.74f)    // crisp mirror obsidian-titanium chrome
        : float3(0.93f, 0.95f, 0.99f);   // liquid platinum-silver

    // 3-Light Studio Rig calibrated for luminous jewel-sharp CIE 1931 diffraction ribbons
    float2 lp = (light - 0.5f) * float2(1.85f, -1.65f);
    float3 keyPos = float3(74.0f + lp.x * 110.0f, 62.0f + lp.y * 95.0f, 175.0f);
    StudioLight keyLight;
    keyLight.dir    = normalize(keyPos - X);
    keyLight.rad    = (isDark > 0.5f ? 3.15f : 2.65f) * (0.80f + 0.30f * awake);
    keyLight.angSig = 0.024f;
    keyLight.tint   = float3(0.98f, 0.995f, 1.04f);

    float3 panelPos = float3(-98.0f + lp.x * 42.0f, -66.0f + lp.y * 34.0f, 185.0f);
    StudioLight panelLight;
    panelLight.dir    = normalize(panelPos - X);
    panelLight.rad    = (isDark > 0.5f ? 2.15f : 1.95f);
    panelLight.angSig = 0.032f;
    panelLight.tint   = float3(0.94f, 0.985f, 1.06f);

    float3 topPos = float3(-26.0f + lp.x * 55.0f, 82.0f + lp.y * 42.0f, 205.0f);
    StudioLight topLight;
    topLight.dir    = normalize(topPos - X);
    topLight.rad    = (isDark > 0.5f ? 1.15f : 0.95f);
    topLight.angSig = 0.105f;
    topLight.tint   = float3(0.98f, 0.995f, 1.02f);

    float3 Lo = float3(0.0f);
    float3 Lz = float3(0.0f);
    float3 Lc = float3(0.0f);

    evalGratingLight(keyLight,   V, Nf, Nc, gDir, pitchNm, depthNm, nc, fanQ, sigS, coatAlpha, coverage, baseMetal, Lo, Lz, Lc);
    evalGratingLight(panelLight, V, Nf, Nc, gDir, pitchNm, depthNm, nc, fanQ, sigS, coatAlpha, coverage, baseMetal, Lo, Lz, Lc);
    evalGratingLight(topLight,   V, Nf, Nc, gDir, pitchNm, depthNm, nc, fanQ, sigS, coatAlpha, coverage, baseMetal, Lo, Lz, Lc);

    // Subtle crystalline micro-sparkle glints (sparkle.glsl)
    float3 Lsparkle = evalMicroSparkles(pMm, V, keyLight.dir, T, B, Nf, isDark, awake);

    // Ambient studio environment reflection & satin brushed aluminum sheen
    float3 Renv = reflect(-V, Nf);
    float envGrad = clamp(0.5f + 0.5f * dot(Renv, normalize(float3(-0.40f, 0.84f, 0.36f))), 0.0f, 1.0f);
    float studioBand = exp(-sq((Renv.y - 0.10f + Renv.x * 0.44f) * 3.0f));
    float satinGrain = 1.0f + brush * 0.025f;

    // Dielectric Fresnel grazing sheen + delicate metallic rim catchlight
    float NoV = max(dot(Nc, V), 0.001f);
    float fresnelRim = fresnelDiel(NoV, 1.5f);
    float edgeDist = min(min(uv.x, 1.0f - uv.x), min(uv.y, 1.0f - uv.y));
    float bevelRim = smoothstep(0.048f, 0.0f, edgeDist);

    // Clean gamut-mapped physical diffraction spectrum with crisp jewel luminance
    float3 diffSpec = max(gamutMapLuma(Lo), float3(0.0f));
    float diffY = dot(diffSpec, LUMA_SRGB);
    float peakMask = smoothstep(0.025f, 0.22f, diffY);
    float3 diffVibrant = max(float3(diffY) + (diffSpec - float3(diffY)) * 1.45f, float3(0.0f));
    diffVibrant = gamutMapLuma(diffVibrant);

    // Directional lighting on 3D embossed bevels (top-left studio key vs bottom-right underside shadow)
    float3 embossLightDir = normalize(float3(-0.38f + (light.x - 0.5f) * 0.75f,
                                              0.78f - (light.y - 0.5f) * 0.65f,
                                              0.50f));
    float3 embossHalf = normalize(embossLightDir + V);
    // Directional bevel shading: positive on top/left lit shoulder, negative on bottom/right shadowed wall
    float textSlopeDot = dot(-textSlope, embossLightDir.xy);
    float textSpec = pow(max(dot(Nf, embossHalf), 0.0f), 42.0f) * (textBevel + textMask * 0.55f);
    // Crisp contact shadow immediately outside the lower-right perimeter of stamped characters
    float outerAO = clamp(textShadowHalo * (1.0f - textMask), 0.0f, 1.0f);

    float3 L = float3(0.0f);
    if (isDark > 0.5f) {
        // Dark Obsidian Chrome Foil: deep pure mirror-obsidian titanium, silver sheen, electric jewel prism diffraction!
        float3 substrate = mix(float3(0.004f, 0.005f, 0.008f), float3(0.013f, 0.016f, 0.025f), envGrad) * satinGrain;
        substrate += float3(0.032f, 0.037f, 0.052f) * studioBand * satinGrain;

        // Sculpted platinum-on-obsidian embossed X relief
        float bevelLight = 0.32f + 0.68f * max(dot(Nf, normalize(keyLight.dir + topLight.dir)), 0.0f);
        float3 markLift = float3(0.020f, 0.024f, 0.035f) * markInside
                        + float3(0.34f, 0.37f, 0.45f) * markBevel * bevelLight;

        // Crisp luminous prism (gate dim low-energy tails so obsidian valleys stay pure black-silver, zero brown!)
        float3 holoBand = diffVibrant * (0.30f + 0.95f * peakMask) * (1.05f + 0.42f * markInside + 0.38f * textMask);

        L = substrate
          + markLift
          + Lz * 0.44f
          + holoBand
          + Lc * 0.82f
          + Lsparkle * 0.72f
          + float3(0.07f, 0.08f, 0.11f) * (fresnelRim * 0.55f + bevelRim * 0.35f);

        // 3D Sculpted Metallic Relief for `xdive` & Member Name (IDENTICAL material to the embossed X!):
        // Same obsidian-titanium crown catching holo.spot spectral sheen, razor-bright platinum upper bevel,
        // and deep sculpted obsidian underside shadow — physically stamped out of the exact same card metal!
        float  topEdgeHighlight = clamp(textSlopeDot * 1.85f, 0.0f, 1.0f);
        float  bottomEdgeShadow = clamp(-textSlopeDot * 1.85f, 0.0f, 1.0f);

        L *= (1.0f - outerAO * 0.68f);
        L += float3(0.45f, 0.49f, 0.58f) * topEdgeHighlight * (1.0f - textMask) * 0.52f;
        L *= (1.0f - bottomEdgeShadow * (1.0f - textMask) * 0.62f);

        float3 textCrown = mix(L * 1.35f + float3(0.08f, 0.09f, 0.12f),
                               float3(0.46f, 0.50f, 0.58f) * satinGrain + diffVibrant * 0.36f,
                               0.58f);
        textCrown += float3(0.95f, 0.98f, 1.05f) * (topEdgeHighlight * 0.82f + textSpec * 0.85f);
        textCrown *= (1.0f - bottomEdgeShadow * 0.65f);
        L = mix(L, textCrown, textMask);
    } else {
        // Light Silver Platinum Foil: luminous Apple-Titanium silver with unmistakable, crisp holo.spot rainbow optics!
        float3 substrate = mix(float3(0.46f, 0.48f, 0.52f), float3(0.62f, 0.64f, 0.69f), envGrad) * satinGrain;
        substrate += float3(0.14f, 0.15f, 0.17f) * studioBand * satinGrain;

        // Sculpted embossed X relief on platinum-silver
        float bevelLight = 0.28f + 0.72f * max(dot(Nf, normalize(keyLight.dir + topLight.dir)), 0.0f);
        float3 markRelief = float3(-0.072f, -0.068f, -0.052f) * markInside
                          + float3(0.32f, 0.34f, 0.38f) * markBevel * bevelLight;

        // Crisp, jewel-clear prismatic dispersion across the brushed silver surface
        float3 diffChroma = diffVibrant - float3(dot(diffVibrant, LUMA_SRGB));
        float  diffEnergy = clamp(dot(diffVibrant, LUMA_SRGB) * 1.35f, 0.0f, 0.48f);

        L = substrate * (1.0f - diffEnergy * 0.40f)
          + markRelief
          + Lz * 0.22f
          + diffVibrant * (0.48f + 0.28f * markInside)
          + diffChroma * (1.35f + 0.30f * markInside)
          + Lc * 0.52f
          + Lsparkle * 0.45f
          + float3(0.09f, 0.10f, 0.12f) * (fresnelRim * 0.45f + bevelRim * 0.38f);

        // Dark stamped letters on pearl foil. Keep the silver catchlight on the outer lip.
        float topEdgeHighlight = clamp(textSlopeDot * 1.95f, 0.0f, 1.0f);
        float bottomEdgeShadow = clamp(-textSlopeDot * 1.95f, 0.0f, 1.0f);

        // Raised specular catchlight on top-left lip + sculpted shadow wall on bottom-right lip
        L += float3(0.48f, 0.50f, 0.54f) * topEdgeHighlight * (1.0f - textMask) * 0.72f;
        L *= (1.0f - outerAO * 0.38f);
        L *= (1.0f - bottomEdgeShadow * (1.0f - textMask) * 0.48f);

        float3 ink = float3(0.055f, 0.060f, 0.078f) * satinGrain;
        ink += float3(0.035f) * saturate(topEdgeHighlight + textSpec);
        L = mix(L, ink * (1.0f - bottomEdgeShadow * 0.45f), textMask);
    }

    // Luminance-preserving gamut map -> Khronos PBR Neutral tone curve -> sRGB OETF -> TPDF dither (holospot output.frag)
    L = gamutMapLuma(max(L, float3(0.0f)));
    L = neutralTM(L);
    float3 enc = srgbOETF(L);
    enc += triangularDither(position) * (1.0f / 255.0f);
    enc = clamp(enc, 0.0f, 1.0f);

    return half4(half3(enc), half(1.0f));
}

// MARK: - SwiftUI [[stitchable]] Shader Entry Point

[[stitchable]] half4 holoFoil(
    float2 position,
    half4  color,
    float2 size,
    float2 light,
    float2 tilt,
    float  isDark,
    float  awake
) {
    (void)color;
    return evaluateHoloSpotFoil(position, size, light, tilt, isDark, awake, 0.0f, 0.0f, 0.0f, float2(0.0f));
}

// MARK: - Native macOS Metal GPU Compute Entry Point (Unified 3D Emboss Heightmap + Holo.Spot Shader)

kernel void holoFoilKernel(
    texture2d<half, access::write> out       [[texture(0)]],
    texture2d<float, access::read> embossTex [[texture(1)]],
    constant HoloFoilUniforms     &u         [[buffer(0)]],
    uint2                          gid       [[thread_position_in_grid]]
) {
    uint w = out.get_width();
    uint h = out.get_height();
    if (gid.x >= w || gid.y >= h) return;

    // Sample unified typography heightmap (R: crisp mask, G: smooth bevel height, B: recessed shadow halo)
    float4 c = embossTex.read(gid);
    int stepPx = max(1, int(round(u.renderScale * 0.65f)));
    uint xL = uint(max(int(gid.x) - stepPx, 0));
    uint xR = uint(min(int(gid.x) + stepPx, int(w) - 1));
    uint yU = uint(max(int(gid.y) - stepPx, 0));
    uint yD = uint(min(int(gid.y) + stepPx, int(h) - 1));

    // 3x3 Sobel bevel gradient on the smooth bevel height channel (G)
    float hTL = embossTex.read(uint2(xL, yU)).g;
    float hT  = embossTex.read(uint2(gid.x, yU)).g;
    float hTR = embossTex.read(uint2(xR, yU)).g;
    float hL  = embossTex.read(uint2(xL, gid.y)).g;
    float hR  = embossTex.read(uint2(xR, gid.y)).g;
    float hBL = embossTex.read(uint2(xL, yD)).g;
    float hB  = embossTex.read(uint2(gid.x, yD)).g;
    float hBR = embossTex.read(uint2(xR, yD)).g;

    // dh/dx (right-positive) and dh/dy_up (up-positive, matching card pMm frame!)
    float dhdx = ((hTR + 2.0f * hR + hBR) - (hTL + 2.0f * hL + hBL)) * 0.25f;
    float dhdy = ((hTL + 2.0f * hT + hTR) - (hBL + 2.0f * hB + hBR)) * 0.25f;
    float2 textSlope = float2(dhdx, dhdy) * 0.72f;

    half4 px = evaluateHoloSpotFoil(
        float2(gid) + 0.5f,
        u.size,
        u.light,
        u.tilt,
        u.isDark,
        u.awake,
        c.r,
        c.g,
        c.b,
        textSlope
    );
    out.write(px, gid);
}
