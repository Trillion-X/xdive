// packages/addressed-marks/read-data/marks-to-svg.ts
//
// PURE ink → SVG export serializer, OWNED by addressed-marks (the package that owns the
// ink representation). Consumers (e.g. the board export) compose the returned fragment as
// an OPAQUE overlay without knowing stroke structure — the decoupling contract: the board
// never imports addressed-marks internals, it only receives this fragment + bounds.
//
// The export uses the geometry and style of the layer paths: `M x0 y0 L x1 y1 …` (+ ` Z` when closed), round caps, the style's
// stroke/width/opacity, optional DATA-declared head segments (e.g. arrow chevrons), and
// direct raw SVG `<text>` marks (zero bubble/box unless explicitly requested). Zero glow
// by default.

import {
  computeHeadSegments,
  type MarkMaterial,
  type MarkCoordinatePoint,
  type MarkStyleRecord,
} from './addressed-marks.ts';

export interface MarksSvgBounds {
  readonly minX: number;
  readonly minY: number;
  readonly maxX: number;
  readonly maxY: number;
}

export interface MarksSvgResult {
  /** SVG fragment (zero or more `<path>` / `<text>` elements). Empty string when no ink. */
  readonly svg: string;
  /** World-space bounds of all ink, or null when there is no ink to frame. */
  readonly bounds: MarksSvgBounds | null;
}

export interface MarksToSvgOptions {
  /** Fallback stroke when a style carries only a design TOKEN (CSS `var()` cannot resolve
   *  in a standalone exported SVG) or no colour at all. Default neutral ink. */
  readonly defaultStroke?: string;
}

const X = 0;
const Y = 1;

function px(point: MarkCoordinatePoint, axis: number): number {
  const v = point.values[axis];
  return typeof v === 'number' && Number.isFinite(v) ? v : 0;
}

/** The path in world coordinates. */
function pathData(points: readonly MarkCoordinatePoint[], closed?: boolean): string {
  return points
    .map((point, index) => `${index === 0 ? 'M' : 'L'} ${px(point, X)} ${px(point, Y)}`)
    .join(' ')
    .concat(closed ? ' Z' : '');
}

/** The export stroke colour: the concrete style colour, else the default (a CSS-var token
 *  cannot resolve in a standalone SVG, so it falls back rather than emit a broken `var()`). */
function strokeFor(style: MarkStyleRecord | null | undefined, fallback: string): string {
  return style?.stroke && style.stroke.length > 0 ? style.stroke : fallback;
}

function escapeAttr(value: string): string {
  return value
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function escapeText(value: string): string {
  return value
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;');
}

/**
 * Serialize a resolved `MarkMaterial` (from `materializeMarkRecords`) into an SVG stroke/text
 * fragment + its world-space bounds. Zero glow by default. Hidden/erased paths are already
 * excluded by the material builder.
 */
export function marksToSvg(material: MarkMaterial, opts: MarksToSvgOptions = {}): MarksSvgResult {
  const fallback = opts.defaultStroke ?? '#1a1a1a';
  const parts: string[] = [];
  let minX = Infinity;
  let minY = Infinity;
  let maxX = -Infinity;
  let maxY = -Infinity;

  const includePoint = (x: number, y: number) => {
    if (x < minX) minX = x;
    if (y < minY) minY = y;
    if (x > maxX) maxX = x;
    if (y > maxY) maxY = y;
  };

  for (const path of material.paths) {
    const points = path.coordinateSet.points;
    if (points.length === 0) continue;
    const stroke = strokeFor(path.style, fallback);
    const strokeWidth = path.style?.strokeWidth ?? 3;
    const strokeOpacity = path.style?.strokeOpacity ?? 1;

    if (path.text) {
      const anchor = points[0]!;
      const x = px(anchor, X);
      const y = px(anchor, Y);
      const fontFamily = path.text.fontFamily ?? path.style?.fontFamily ?? 'system-ui, sans-serif';
      const fontSize = path.text.fontSize ?? path.style?.fontSize ?? 28;
      const fontWeight = path.text.fontWeight ?? 500;
      const anchorAttr = path.text.align === 'center' ? 'middle' : path.text.align === 'right' ? 'end' : 'start';
      parts.push(
        `<text x="${x}" y="${y}" fill="${escapeAttr(stroke)}" fill-opacity="${strokeOpacity}" ` +
          `font-family="${escapeAttr(fontFamily)}" font-size="${fontSize}" font-weight="${escapeAttr(String(fontWeight))}" ` +
          `text-anchor="${anchorAttr}" dominant-baseline="hanging">${escapeText(path.text.content)}</text>`,
      );
      includePoint(x, y);
      includePoint(x + path.text.content.length * fontSize * 0.6, y + fontSize);
      continue;
    }

    const d = pathData(points, path.coordinateSet.closed);
    parts.push(
      `<path d="${escapeAttr(d)}" fill="none" stroke="${escapeAttr(stroke)}" ` +
        `stroke-width="${strokeWidth}" stroke-opacity="${strokeOpacity}" ` +
        `stroke-linecap="round" stroke-linejoin="round" vector-effect="non-scaling-stroke"/>`,
    );
    for (const point of points) {
      includePoint(px(point, X), px(point, Y));
    }

    if (path.head) {
      for (const [tip, end] of computeHeadSegments(points, path.head)) {
        const hd = pathData([tip, end], false);
        parts.push(
          `<path d="${escapeAttr(hd)}" fill="none" stroke="${escapeAttr(stroke)}" ` +
            `stroke-width="${strokeWidth}" stroke-opacity="${strokeOpacity}" ` +
            `stroke-linecap="round" stroke-linejoin="round" vector-effect="non-scaling-stroke"/>`,
        );
        includePoint(px(tip, X), px(tip, Y));
        includePoint(px(end, X), px(end, Y));
      }
    }
  }

  const bounds = minX === Infinity ? null : { minX, minY, maxX, maxY };
  return { svg: parts.join(''), bounds };
}
