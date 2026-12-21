/**
 * Canonical concentric corner radius math for `screen-look` (Rule 20, Dec 20 2026).
 *
 * Equal corner inset prerequisite:
 *   At any nested corner, leading/horizontal inset MUST equal vertical inset (`insetX == insetY == p`),
 *   otherwise no inner radius can be visually concentric.
 *
 * Equations:
 *   R_inner = max(minimum, R_outer - p)
 *   R_outer = R_inner + p
 *
 * CSS mirror (`tools/screen-look/show/nested-corners.css`):
 *   --sl-radius-inner: max(0px, calc(var(--sl-radius-outer) - var(--sl-inset)));
 */

export const TAHOE_WINDOW_RADIUS = 26;
export const TAHOE_SIDEBAR_INSET = 8;
export const TAHOE_SIDEBAR_RADIUS = concentricInnerRadius(TAHOE_WINDOW_RADIUS, TAHOE_SIDEBAR_INSET);

export function concentricInnerRadius(outer: number, inset: number, minimum = 0): number {
  const floor = Number.isFinite(minimum) ? Math.max(0, minimum) : 0;
  return Math.max(floor, outer - Math.max(0, inset));
}

export function concentricOuterRadius(inner: number, inset: number): number {
  return Math.max(0, inner) + Math.max(0, inset);
}

export function isConcentricCorner(
  outer: number,
  inner: number,
  insetX: number,
  insetY: number,
  tolerance = 0.5,
): boolean {
  if (Math.abs(insetX - insetY) > tolerance) return false;
  const inset = (insetX + insetY) / 2;
  return Math.abs(inner - concentricInnerRadius(outer, inset)) <= tolerance;
}

export function concentricCssVars(outerPx: number, insetPx: number): Record<string, string> {
  return {
    '--sl-radius-outer': `${outerPx}px`,
    '--sl-inset': `${insetPx}px`,
    '--sl-radius-inner': `${concentricInnerRadius(outerPx, insetPx)}px`,
    '--corner': `${outerPx}px`,
    '--corner-inset': `${insetPx}px`,
  };
}
