// tools/screens/show/screen-layer-host/theme.ts
//
// Applies canonical screen-look palette tokens onto :root (and optional per-layer
// look_ref / accent overrides onto layer elements) while preserving a 100% transparent
// document canvas for desktop overlay hosting.

import {
  CANONICAL_DARK_LOOK,
  CANONICAL_LIGHT_LOOK,
  DEFAULT_LOOK_CATALOG,
  resolveLayerLookOverrides,
  resolveOverlayLookTokens,
} from '../../../screen-look/read-data/overlay-look-tokens.js';
import type { LayerRecord } from './types.ts';

export interface ResolvedOverlayTheme {
  id: string;
  scheme: 'dark' | 'light';
  palette: Record<string, string>;
}

const customLookCatalog: Record<string, Record<string, unknown>> = {
  ...DEFAULT_LOOK_CATALOG,
};

let currentResolvedTheme: ResolvedOverlayTheme = resolveOverlayLookTokens(
  CANONICAL_DARK_LOOK,
  customLookCatalog,
) as ResolvedOverlayTheme;

export const DEFAULT_OVERLAY_THEME = CANONICAL_DARK_LOOK;
export const DEFAULT_LIGHT_OVERLAY_THEME = CANONICAL_LIGHT_LOOK;

export function registerScreenLook(id: string, theme: Record<string, unknown>): void {
  const key = id.trim().toLowerCase();
  if (!key) return;
  customLookCatalog[key] = { ...theme, id: key };
}

export function detectPreferredOverlayLook(): typeof CANONICAL_DARK_LOOK | typeof CANONICAL_LIGHT_LOOK {
  if (typeof window === 'undefined') return CANONICAL_DARK_LOOK;
  try {
    const params = new URLSearchParams(window.location.search);
    const explicit = (params.get('theme') ?? params.get('look') ?? '').trim().toLowerCase();
    if (explicit === 'light' || explicit === 'trillion-light' || explicit === 'paper') {
      return CANONICAL_LIGHT_LOOK;
    }
    if (explicit === 'dark' || explicit === 'trillion-black' || explicit === 'charcoal') {
      return CANONICAL_DARK_LOOK;
    }
    if (typeof window.matchMedia === 'function' && window.matchMedia('(prefers-color-scheme: light)').matches) {
      return CANONICAL_LIGHT_LOOK;
    }
  } catch {
    // Fallback to dark look in constrained runtimes
  }
  return CANONICAL_DARK_LOOK;
}

export function getCurrentOverlayTheme(): ResolvedOverlayTheme {
  return currentResolvedTheme;
}

export function applyScreenLookTheme(
  theme: string | Record<string, unknown> = detectPreferredOverlayLook(),
  doc: Document = document,
): ResolvedOverlayTheme {
  const resolved = resolveOverlayLookTokens(theme, customLookCatalog) as ResolvedOverlayTheme;
  currentResolvedTheme = resolved;

  const root = doc.documentElement;
  root.dataset.lookScheme = resolved.scheme;
  root.dataset.lookId = resolved.id;

  for (const [name, value] of Object.entries(resolved.palette)) {
    if (name.startsWith('--') && typeof value === 'string' && value.length > 0) {
      root.style.setProperty(name, value);
    }
  }

  return resolved;
}

export function resolveLayerLook(layer?: LayerRecord | null): {
  lookId: string;
  scheme: 'dark' | 'light';
  vars: Record<string, string>;
} | null {
  if (!layer) return null;
  return resolveLayerLookOverrides(layer, currentResolvedTheme, customLookCatalog) as {
    lookId: string;
    scheme: 'dark' | 'light';
    vars: Record<string, string>;
  } | null;
}

export function applyLayerLookToElement(
  el: HTMLElement | SVGElement,
  layer?: LayerRecord | null,
): void {
  const override = resolveLayerLook(layer);
  if (!override) {
    delete el.dataset.lookRef;
    return;
  }
  el.dataset.lookRef = override.lookId;
  for (const [name, value] of Object.entries(override.vars)) {
    el.style.setProperty(name, value);
  }
}
