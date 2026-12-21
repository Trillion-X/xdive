// tools/screens/show/coordinator-desk/DeskThreadsWave.tsx
//
// Canonical Screen Look Threads / Wavelength Ribbon voice visualizer matching
// Swift's `CenterWaveView` (`app/Sources/XdiveClient/UI/LivingSignal.swift`)
// and `LivingSignalPalette.screenLookPrism`:
//   - 14 flowing fluid silk ribbons driven in real time by live 12-band `AudioSignalMeter`
//   - Palette & envelope tokens loaded directly from canonical JSON DATA
//   - 3-pass HiDPI Canvas rendering (soft multi-width halo, mid silk mist, crisp inner wisps)
//   - Serene, dead-still glowing resting filament in silence (0% CPU; rAF auto-pauses)
//   - Adaptive Light & Dark mode (`lighter` blend in dark, crisp chroma in light)
//   - ZERO fake red dot, ZERO static grey equalizer bars, ZERO raw hex in code.

import React, { useEffect, useRef } from 'react';
import paletteTokens from '../../../../app/Sources/XdiveClient/Resources/Tokens/screen-look-palette.json';
import signalTokens from '../../../../app/Sources/XdiveClient/Resources/Tokens/sound-signal-tokens.json';

export interface DeskVoiceSignal {
  level: number;
  bands: number[];
}

export interface DeskVoiceSignalChannel {
  readonly current: DeskVoiceSignal;
  push: (signal: DeskVoiceSignal) => void;
  subscribe: (listener: (signal: DeskVoiceSignal) => void) => () => void;
}

const BAND_COUNT = 12;
const DEFAULT_RIBBON_COUNT = 14;
const SAMPLE_COUNT = 48;
const TAU = Math.PI * 2;

const ATTACK_MS = signalTokens.envelope?.attack_ms ?? 30.0;
const RELEASE_MS = signalTokens.envelope?.release_ms ?? 120.0;
const NOISE_GATE = signalTokens.envelope?.noise_gate ?? 0.015;
const SILENCE_THRESHOLD = signalTokens.envelope?.silence_threshold ?? 0.025;
const WISP_OPACITY_MIN = signalTokens.ribbon?.wisp_core_opacity_min ?? 0.14;
const WISP_OPACITY_MAX = signalTokens.ribbon?.wisp_core_opacity_max ?? 0.34;
const WISP_WIDTH_MIN = signalTokens.ribbon?.wisp_stroke_width_min ?? 0.7;
const WISP_WIDTH_MAX = signalTokens.ribbon?.wisp_stroke_width_max ?? 1.2;

interface RGB {
  r: number;
  g: number;
  b: number;
}

function parseHexColor(hex: string): RGB {
  const clean = hex.replace(/^#/, '').trim();
  if (clean.length === 6) {
    const n = Number.parseInt(clean, 16);
    if (Number.isFinite(n)) {
      return { r: (n >> 16) & 255, g: (n >> 8) & 255, b: n & 255 };
    }
  }
  return { r: 255, g: 29, b: 29 };
}

function resolvePrismPalette(isDark: boolean): RGB[] {
  const p = paletteTokens.palette;
  const key: 'dark' | 'light' = isDark ? 'dark' : 'light';
  return [
    parseHexColor(p.prism_warm[key]),
    parseHexColor(p.prism_coral[key]),
    parseHexColor(p.prism_violet[key]),
    parseHexColor(p.prism_cobalt[key]),
  ];
}

function clamp01(value: number): number {
  if (!Number.isFinite(value)) return 0;
  return Math.min(1, Math.max(0, value));
}

function normalizeBands(raw: readonly number[] | undefined): number[] {
  if (!raw || raw.length === 0) {
    return new Array<number>(BAND_COUNT).fill(0);
  }
  const out = new Array<number>(BAND_COUNT);
  for (let i = 0; i < BAND_COUNT; i += 1) {
    out[i] = clamp01(raw[i % raw.length] ?? 0);
  }
  return out;
}

export function createVoiceSignalChannel(): DeskVoiceSignalChannel {
  let current: DeskVoiceSignal = { level: 0, bands: new Array<number>(BAND_COUNT).fill(0) };
  const listeners = new Set<(signal: DeskVoiceSignal) => void>();
  return {
    get current() {
      return current;
    },
    push(signal: DeskVoiceSignal) {
      const bands = normalizeBands(signal.bands);
      const peakBand = bands.reduce((acc, v) => (v > acc ? v : acc), 0);
      const level = clamp01(Math.max(signal.level ?? 0, peakBand));
      current = { level, bands };
      for (const listener of listeners) {
        listener(current);
      }
    },
    subscribe(listener: (signal: DeskVoiceSignal) => void) {
      listeners.add(listener);
      return () => {
        listeners.delete(listener);
      };
    },
  };
}

function stepEnvelope(previous: number, target: number, dtMs: number): number {
  const prev = clamp01(previous);
  const raw = clamp01(target);
  const gated = raw <= NOISE_GATE ? 0 : clamp01((raw - NOISE_GATE) / Math.max(1e-6, 1 - NOISE_GATE));
  const dt = Number.isFinite(dtMs) ? Math.max(0, dtMs) : 16.67;
  if (dt === 0) return prev;
  const tau = gated > prev ? Math.max(1, ATTACK_MS) : Math.max(1, RELEASE_MS);
  const alpha = 1 - Math.exp(-dt / tau);
  return clamp01(prev + (gated - prev) * alpha);
}

interface SignalTriad {
  low: number;
  mid: number;
  high: number;
  values: number[];
}

function extractSignalTriad(bands: number[], fallbackLevel: number): SignalTriad {
  if (bands.length === 0) {
    const f = clamp01(fallbackLevel);
    return { low: f, mid: f, high: f, values: [f, f, f] };
  }
  const third = Math.max(1, Math.floor(bands.length / 3));
  const avg = (start: number, end: number): number => {
    if (end <= start) return clamp01(fallbackLevel);
    let sum = 0;
    for (let i = start; i < end; i += 1) sum += bands[i] ?? 0;
    return sum / (end - start);
  };
  const lowEnd = Math.min(bands.length, third);
  const midEnd = Math.min(bands.length, third * 2);
  return {
    low: avg(0, lowEnd),
    mid: avg(lowEnd, midEnd),
    high: avg(midEnd, bands.length),
    values: bands,
  };
}

function voiceEnergy(level: number, bands: number[]): number {
  const lv = clamp01(level);
  const triad = extractSignalTriad(bands, lv);
  const raw = clamp01(Math.max(lv, triad.low * 0.45 + triad.mid * 0.35 + triad.high * 0.2));
  if (raw <= SILENCE_THRESHOLD) return 0;
  const normalized = clamp01((raw - SILENCE_THRESHOLD) / Math.max(1e-6, 1 - SILENCE_THRESHOLD));
  return clamp01(Math.pow(normalized, 0.62));
}

interface SilkRibbon {
  xs: Float32Array;
  ys: Float32Array;
  strokeWidth: number;
  opacity: number;
}

function computeSilkRibbon(
  ribbonIndex: number,
  ribbonCount: number,
  sampleCount: number,
  bands: number[],
  level: number,
  time: number,
  activeWeight: number,
  reduceMotion: boolean,
  width: number,
  height: number,
): SilkRibbon {
  const count = Math.max(1, ribbonCount);
  const steps = Math.max(8, sampleCount);
  const fraction = count > 1 ? ribbonIndex / (count - 1) : 0.5;
  const signed = fraction * 2 - 1;
  const triad = extractSignalTriad(bands, level);
  const lv = clamp01(level);
  const w = clamp01(activeWeight);
  const t = reduceMotion ? 0 : time;

  const voice = voiceEnergy(lv, bands);
  const restAmp = 0.012;
  const activeScale = 0.88 + 0.12 * w;
  const voiceAmp = 0.96 * voice * activeScale * (reduceMotion ? 0.72 : 1.0);
  const voiceBlend = clamp01(voice / 0.06);
  const totalAmp = restAmp + voiceAmp;

  const phaseBase = ribbonIndex * 0.57 + signed * 0.85;
  const k1 = (1.55 + 0.38 * Math.abs(signed)) * TAU;
  const k2 = (2.65 + 0.62 * fraction) * TAU;
  const k3 = (4.35 + 0.95 * (1 - Math.abs(signed))) * TAU;
  const s1 = 1.65 + 0.48 * signed;
  const s2 = -(2.25 + 0.54 * (fraction - 0.5));
  const s3 = 3.1 + 0.75 * signed;

  const meanBand = (triad.low + triad.mid + triad.high) / 3;
  const lowWeight = Math.max(0.1, 0.52 + 0.48 * (triad.low - meanBand));
  const midWeight = Math.max(0.1, 0.31 + 0.48 * (triad.mid - meanBand));
  const highWeight = Math.max(0.08, 0.17 + 0.52 * (triad.high - meanBand));
  const normFactor = Math.max(1e-6, lowWeight + midWeight + highWeight);
  const bandValues = triad.values;
  let bandMax = 1e-6;
  for (let i = 0; i < bandValues.length; i += 1) {
    if (bandValues[i]! > bandMax) bandMax = bandValues[i]!;
  }

  const midY = height * 0.5;
  const halfH = Math.max(2, height * 0.44);
  const xs = new Float32Array(steps);
  const ys = new Float32Array(steps);

  for (let step = 0; step < steps; step += 1) {
    const u = step / (steps - 1);
    const centered = u * 2 - 1;
    const edgeTaper = Math.sin(u * Math.PI);
    const gaussian = Math.exp(-2.3 * centered * centered);
    const centerEnvelope = edgeTaper * (0.24 + 0.76 * gaussian);
    const restY = restAmp * signed * 0.72 * centerEnvelope;

    let offsetY = restY;
    if (voiceBlend > 0) {
      const bandPos = Math.abs(centered) * Math.max(0, bandValues.length - 1);
      const bLo = Math.floor(bandPos);
      const bHi = Math.min(bandValues.length - 1, bLo + 1);
      const bFrac = bandPos - bLo;
      const localBand = bandValues[bLo]! * (1 - bFrac) + bandValues[bHi]! * bFrac;
      const spectralContour = 0.72 + 0.48 * (localBand / bandMax);

      const h1 = Math.sin(k1 * u + phaseBase + s1 * t);
      const h2 = Math.sin(k2 * u + phaseBase * 1.43 + 1.15 + s2 * t);
      const h3 = Math.sin(k3 * u + phaseBase * 1.91 + 2.4 + s3 * t);
      const harmonicMix = (h1 * lowWeight + h2 * midWeight + h3 * highWeight) / normFactor;
      const braidOffset = 0.22 * signed * Math.sin(u * Math.PI + signed * 0.65 + t * 0.65);
      const activeY = (harmonicMix * 0.88 + braidOffset) * centerEnvelope * totalAmp * spectralContour;
      const blended = restY * (1 - voiceBlend) + activeY * voiceBlend;
      offsetY = Math.max(-1, Math.min(1, blended));
    }

    xs[step] = u * width;
    ys[step] = midY + offsetY * halfH;
  }

  const centerFocus = 1 - Math.abs(signed);
  const strokeWidth = 0.9 + 1.2 * (0.28 + 0.72 * centerFocus);
  const opacity = 0.2 + 0.56 * (0.22 + 0.78 * centerFocus);
  return { xs, ys, strokeWidth, opacity };
}

function rgba(c: RGB, alpha: number): string {
  return `rgba(${c.r}, ${c.g}, ${c.b}, ${clamp01(alpha).toFixed(4)})`;
}

function makeRibbonGradient(
  ctx: CanvasRenderingContext2D,
  width: number,
  palette: RGB[],
  alpha: number,
  shift: number,
): CanvasGradient {
  const count = palette.length;
  const g = ctx.createLinearGradient(0, 0, width, 0);
  g.addColorStop(0.0, rgba(palette[shift % count]!, alpha * 0.05));
  g.addColorStop(0.16, rgba(palette[shift % count]!, alpha * 0.72));
  g.addColorStop(0.38, rgba(palette[(shift + 1) % count]!, alpha));
  g.addColorStop(0.62, rgba(palette[(shift + 2) % count]!, alpha));
  g.addColorStop(0.84, rgba(palette[(shift + 3) % count]!, alpha * 0.72));
  g.addColorStop(1.0, rgba(palette[(shift + 3) % count]!, alpha * 0.05));
  return g;
}

function strokeSmoothRibbon(ctx: CanvasRenderingContext2D, xs: Float32Array, ys: Float32Array): void {
  const n = xs.length;
  if (n < 2) return;
  ctx.beginPath();
  ctx.moveTo(xs[0]!, ys[0]!);
  if (n === 2) {
    ctx.lineTo(xs[1]!, ys[1]!);
    ctx.stroke();
    return;
  }
  for (let i = 1; i < n - 1; i += 1) {
    const cx = xs[i]!;
    const cy = ys[i]!;
    const nx = xs[i + 1]!;
    const ny = ys[i + 1]!;
    ctx.quadraticCurveTo(cx, cy, (cx + nx) * 0.5, (cy + ny) * 0.5);
  }
  ctx.lineTo(xs[n - 1]!, ys[n - 1]!);
  ctx.stroke();
}

function readLookIsDark(): boolean {
  if (typeof document === 'undefined') return true;
  const attr = document.documentElement.dataset.lookScheme;
  if (attr === 'light') return false;
  if (attr === 'dark') return true;
  if (typeof window !== 'undefined' && typeof window.matchMedia === 'function') {
    return !window.matchMedia('(prefers-color-scheme: light)').matches;
  }
  return true;
}

export interface DeskThreadsWaveProps {
  channel: DeskVoiceSignalChannel;
  active: boolean;
  ribbonCount?: number;
  height?: number;
  ariaLabel?: string;
}

export function DeskThreadsWave({
  channel,
  active,
  ribbonCount = DEFAULT_RIBBON_COUNT,
  height = 36,
  ariaLabel = 'Live voice wavelength ribbon',
}: DeskThreadsWaveProps) {
  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const activeRef = useRef(active);
  activeRef.current = active;

  useEffect(() => {
    const canvas = canvasRef.current;
    if (!canvas) return;
    const ctx = canvas.getContext('2d');
    if (!ctx) return;

    const ribbons = Math.max(10, Math.min(18, ribbonCount));
    const reduceMotion =
      typeof window !== 'undefined' &&
      typeof window.matchMedia === 'function' &&
      window.matchMedia('(prefers-reduced-motion: reduce)').matches;

    let smoothedLevel = 0;
    const smoothedBands = new Array<number>(BAND_COUNT).fill(0);
    let phaseTime = 0;
    let lastFrameMs = 0;
    let rafId: number | null = null;
    let isDark = readLookIsDark();
    let palette = resolvePrismPalette(isDark);

    const resize = () => {
      const rect = canvas.getBoundingClientRect();
      const dpr = Math.max(1, Math.min(3, window.devicePixelRatio || 2));
      const cssW = Math.max(80, Math.round(rect.width));
      const cssH = Math.max(24, Math.round(rect.height || height));
      const targetW = Math.round(cssW * dpr);
      const targetH = Math.round(cssH * dpr);
      if (canvas.width !== targetW || canvas.height !== targetH) {
        canvas.width = targetW;
        canvas.height = targetH;
      }
      ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
      return { width: cssW, height: cssH };
    };

    const drawFrame = (nowMs: number, forceStatic = false) => {
      const { width, height: cssH } = resize();
      const dtMs = lastFrameMs > 0 && !forceStatic ? Math.min(50, Math.max(0, nowMs - lastFrameMs)) : 16.67;
      lastFrameMs = nowMs;

      const raw = channel.current;
      const staticOverrideTime = (window as unknown as { __xdiveStaticWaveTime?: number }).__xdiveStaticWaveTime;
      const isStaticPreview = typeof staticOverrideTime === 'number' && Number.isFinite(staticOverrideTime);

      if (isStaticPreview) {
        smoothedLevel = raw.level;
        for (let i = 0; i < BAND_COUNT; i += 1) {
          smoothedBands[i] = raw.bands[i] ?? 0;
        }
        phaseTime = staticOverrideTime;
      } else {
        smoothedLevel = stepEnvelope(smoothedLevel, raw.level, dtMs);
        for (let i = 0; i < BAND_COUNT; i += 1) {
          smoothedBands[i] = stepEnvelope(smoothedBands[i]!, raw.bands[i] ?? 0, dtMs);
        }
        const voice = voiceEnergy(smoothedLevel, smoothedBands);
        if (!reduceMotion && voice > 0.001) {
          phaseTime += (dtMs / 1000) * (1.0 + 0.35 * voice);
        }
      }

      const voice = voiceEnergy(smoothedLevel, smoothedBands);
      const energyScale = 0.44 + 0.62 * voice;
      const effectiveTime = reduceMotion ? 0 : (voice > 0.001 || isStaticPreview ? phaseTime : 0);
      const activeWeight = activeRef.current ? 1 : 0;

      ctx.clearRect(0, 0, width, cssH);
      ctx.save();
      ctx.lineCap = 'round';
      ctx.lineJoin = 'round';
      if (isDark) {
        ctx.globalCompositeOperation = 'lighter';
      }

      const computed: SilkRibbon[] = new Array(ribbons);
      for (let i = 0; i < ribbons; i += 1) {
        computed[i] = computeSilkRibbon(
          i,
          ribbons,
          reduceMotion ? 36 : SAMPLE_COUNT,
          smoothedBands,
          smoothedLevel,
          effectiveTime,
          activeWeight,
          reduceMotion,
          width,
          cssH,
        );
      }

      // Pass 1: Pre-softened multi-width translucent halo (matches CenterWaveView bloom tiers)
      const bloomIndices = [
        Math.floor(ribbons / 5),
        Math.floor(ribbons / 2),
        Math.floor((ribbons * 4) / 5),
      ];
      const haloTiers: Array<[number, number]> = [
        [0.46, 0.14],
        [0.28, 0.22],
        [0.15, 0.30],
      ];
      for (let pass = 0; pass < bloomIndices.length; pass += 1) {
        const idx = bloomIndices[pass]!;
        const ribbon = computed[idx];
        if (!ribbon) continue;
        const baseBloom = pass === 1 ? (isDark ? 0.36 : 0.28) : (isDark ? 0.24 : 0.19);
        for (const [widthFactor, alphaFactor] of haloTiers) {
          ctx.strokeStyle = makeRibbonGradient(ctx, width, palette, baseBloom * energyScale * alphaFactor, pass);
          ctx.lineWidth = Math.max(4.5, cssH * widthFactor);
          strokeSmoothRibbon(ctx, ribbon.xs, ribbon.ys);
        }
      }

      // Pass 2: Soft translucent mid silk mist on every 2nd ribbon
      for (let idx = 0; idx < computed.length; idx += 2) {
        const ribbon = computed[idx]!;
        const focus = clamp01((ribbon.opacity - 0.2) / 0.56);
        const mistAlpha = ((isDark ? 0.14 : 0.12) + (isDark ? 0.12 : 0.09) * focus) * energyScale;
        ctx.strokeStyle = makeRibbonGradient(ctx, width, palette, mistAlpha, idx);
        ctx.lineWidth = 2.8 + 2.2 * focus;
        strokeSmoothRibbon(ctx, ribbon.xs, ribbon.ys);
      }

      // Pass 3: Delicate crisp inner silk wisps across all 14 ribbons
      const opacitySpan = WISP_OPACITY_MAX - WISP_OPACITY_MIN;
      const widthSpan = WISP_WIDTH_MAX - WISP_WIDTH_MIN;
      for (let idx = 0; idx < computed.length; idx += 1) {
        const ribbon = computed[idx]!;
        const opacityNorm = clamp01((ribbon.opacity - 0.2) / 0.56);
        const widthNorm = clamp01((ribbon.strokeWidth - 0.9) / 1.2);
        const baseWispAlpha = WISP_OPACITY_MIN + opacitySpan * opacityNorm;
        const alpha = clamp01(baseWispAlpha * (isDark ? 1.0 : 0.9) * energyScale);
        const wispWidth = WISP_WIDTH_MIN + widthSpan * widthNorm;
        ctx.strokeStyle = makeRibbonGradient(ctx, width, palette, alpha, idx);
        ctx.lineWidth = wispWidth;
        strokeSmoothRibbon(ctx, ribbon.xs, ribbon.ys);
      }

      ctx.restore();

      // Auto-pause rAF in silence (0% CPU at rest) once envelope finishes decaying cleanly
      const hasRawEnergy = raw.level > 0.001;
      const hasSmoothedEnergy =
        smoothedLevel > 0.001 || smoothedBands.some((b) => b > 0.001);
      if (!reduceMotion && !isStaticPreview && (hasRawEnergy || hasSmoothedEnergy)) {
        rafId = window.requestAnimationFrame(tick);
      } else {
        rafId = null;
        lastFrameMs = 0;
      }
    };

    const tick = (nowMs: number) => {
      rafId = null;
      drawFrame(nowMs, false);
    };

    const wake = () => {
      if (rafId !== null) return;
      rafId = window.requestAnimationFrame(tick);
    };

    // Paint initial resting filament (or active static preview) immediately
    drawFrame(performance.now(), true);
    if (channel.current.level > 0.001) {
      wake();
    }

    const unsubscribe = channel.subscribe(() => {
      const staticOverrideTime = (window as unknown as { __xdiveStaticWaveTime?: number }).__xdiveStaticWaveTime;
      if (typeof staticOverrideTime === 'number' && Number.isFinite(staticOverrideTime)) {
        drawFrame(performance.now(), true);
      } else {
        wake();
      }
    });

    const themeObserver = new MutationObserver(() => {
      const nextDark = readLookIsDark();
      if (nextDark !== isDark) {
        isDark = nextDark;
        palette = resolvePrismPalette(isDark);
        drawFrame(performance.now(), true);
      }
    });
    themeObserver.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ['data-look-scheme'],
    });

    const resizeObserver =
      typeof ResizeObserver !== 'undefined'
        ? new ResizeObserver(() => {
            drawFrame(performance.now(), true);
          })
        : null;
    resizeObserver?.observe(canvas);

    return () => {
      unsubscribe();
      themeObserver.disconnect();
      resizeObserver?.disconnect();
      if (rafId !== null) {
        window.cancelAnimationFrame(rafId);
      }
    };
  }, [channel, height, ribbonCount]);

  return (
    <div
      data-slot="desk-threads-wave"
      data-ribbon-count={ribbonCount}
      data-voice-active={active ? 'true' : 'false'}
      role="img"
      aria-label={ariaLabel}
      className="relative flex min-w-0 flex-1 items-center justify-center overflow-hidden"
      style={{ height: `${height}px` }}
    >
      <canvas
        ref={canvasRef}
        className="block h-full w-full"
        aria-hidden="true"
      />
    </div>
  );
}
