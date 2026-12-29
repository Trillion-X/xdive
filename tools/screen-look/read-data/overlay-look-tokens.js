// tools/screen-look/read-data/overlay-look-tokens.js
//
// Generic overlay & floating-chrome token resolver backed by canonical
// screen-look DATA (colour-ladder.json, tint-rules.json, type-registers.json,
// tokens-on-element.json) and resolve-screen-look-palette.js.
//
// Provides:
//   - Canonical dark (warm charcoal + off-white + vermilion) and light (warm paper + charcoal + vermilion) looks
//   - Colour ladder validation (authored -> default -> neutral) rejecting unsafe CSS text
//   - Type register selection from type-registers.json (compact | editorial)
//   - Per-layer / per-actor look_ref & accent inheritance overrides
//   - CSS stylesheet generator emitting :root dark + prefers-color-scheme light + explicit scheme overrides

import colourLadder from '../colour-ladder.json' with { type: 'json' };
import tintRules from '../tint-rules.json' with { type: 'json' };
import typeRegisters from '../type-registers.json' with { type: 'json' };
import tokensOnElement from './tokens-on-element.json' with { type: 'json' };
import {
  parseHexColor,
  readableTextFor,
  resolveScreenLookPalette,
  rgba,
} from './resolve-screen-look-palette.js';

const UNSAFE_CSS_RE = new RegExp(colourLadder.unsafe_text || '[;{}<>\\\\]');
const HEX_LENGTHS = new Set(Array.isArray(colourLadder.hex_lengths) ? colourLadder.hex_lengths : [3, 4, 6, 8]);
const COLOUR_KEYWORDS = new Set(Array.isArray(colourLadder.keywords) ? colourLadder.keywords : []);
const PASSTHROUGH_FNS = new Set(
  Array.isArray(colourLadder.passthrough_functions) ? colourLadder.passthrough_functions : ['var', 'color-mix'],
);
const ALLOWED_FNS = new Set(Object.keys(colourLadder.functions || {}));
const LADDER_NEUTRAL = typeof colourLadder.neutral === 'string' ? colourLadder.neutral : '#808080';

const TYPE_REGISTER_MAP = Object.fromEntries(
  (Array.isArray(typeRegisters.registers) ? typeRegisters.registers : []).map((reg) => [reg.id, reg]),
);

const COMPACT_REGISTER = TYPE_REGISTER_MAP.compact?.tokens ?? {
  defaultPrimaryFontFamily: 'Instrument Sans',
  displayFontFamily: 'Instrument Sans',
};

const EDITORIAL_REGISTER = TYPE_REGISTER_MAP.editorial?.tokens ?? {
  defaultPrimaryFontFamily: 'Georgia',
  displayFontFamily: 'Recoleta',
};

export const ELEMENT_LOOK_PROPERTIES = Object.freeze({ ...(tokensOnElement.properties || {}) });
export const TINT_GROUND_TOKENS = Object.freeze([...(tintRules.ground_tokens || ['backgroundColor', 'surface-base'])]);

export const CANONICAL_DARK_LOOK = Object.freeze({
  id: 'trillion-black',
  mode: 'dark',
  register: 'compact',
  tokens: [
    { key: 'backgroundColor', value: '#0d0d0d' },
    { key: 'surfaceColor', value: '#141414' },
    { key: 'foregroundColor', value: '#f4f0e8' },
    { key: 'primaryColor', value: '#ff1d1d' },
    { key: 'errorColor', value: '#ff6b6b' },
    { key: 'shadowTintColor', value: '#000000' },
    { key: 'defaultBorderRadius', value: 16 },
    { key: 'defaultPrimaryFontFamily', value: COMPACT_REGISTER.defaultPrimaryFontFamily },
    { key: 'displayFontFamily', value: COMPACT_REGISTER.displayFontFamily },
    { key: '--accent-primary', css_variable: '--accent-primary', value: '#ff1d1d' },
    { key: '--button-primary-bg', css_variable: '--button-primary-bg', value: '#ff1d1d' },
    { key: '--color-info', css_variable: '--color-info', value: '#6aa8ff' },
    { key: '--color-success', css_variable: '--color-success', value: '#4fcf94' },
    { key: '--color-warning', css_variable: '--color-warning', value: '#f59e0b' },
    { key: '--color-error', css_variable: '--color-error', value: '#ff6b6b' },
  ],
});

export const CANONICAL_LIGHT_LOOK = Object.freeze({
  id: 'trillion-light',
  mode: 'light',
  register: 'compact',
  tokens: [
    { key: 'backgroundColor', value: '#f4f0e8' },
    { key: 'surfaceColor', value: '#fffdf8' },
    { key: 'foregroundColor', value: '#191919' },
    { key: 'primaryColor', value: '#ff1d1d' },
    { key: 'errorColor', value: '#b42318' },
    { key: 'shadowTintColor', value: '#191919' },
    { key: 'defaultBorderRadius', value: 16 },
    { key: 'defaultPrimaryFontFamily', value: COMPACT_REGISTER.defaultPrimaryFontFamily },
    { key: 'displayFontFamily', value: COMPACT_REGISTER.displayFontFamily },
    { key: '--accent-primary', css_variable: '--accent-primary', value: '#ff1d1d' },
    { key: '--button-primary-bg', css_variable: '--button-primary-bg', value: '#ff1d1d' },
    { key: '--color-info', css_variable: '--color-info', value: '#2563eb' },
    { key: '--color-success', css_variable: '--color-success', value: '#16865c' },
    { key: '--color-warning', css_variable: '--color-warning', value: '#b45309' },
    { key: '--color-error', css_variable: '--color-error', value: '#b42318' },
  ],
});

function withRegister(baseLook, registerId, id) {
  const regTokens = TYPE_REGISTER_MAP[registerId]?.tokens ?? EDITORIAL_REGISTER;
  const filtered = baseLook.tokens.filter(
    (t) => t.key !== 'defaultPrimaryFontFamily' && t.key !== 'displayFontFamily',
  );
  return Object.freeze({
    ...baseLook,
    id,
    register: registerId,
    tokens: [
      ...filtered,
      { key: 'defaultPrimaryFontFamily', value: regTokens.defaultPrimaryFontFamily },
      { key: 'displayFontFamily', value: regTokens.displayFontFamily },
    ],
  });
}

export const DEFAULT_LOOK_CATALOG = Object.freeze({
  'trillion-black': CANONICAL_DARK_LOOK,
  'trillion-light': CANONICAL_LIGHT_LOOK,
  dark: CANONICAL_DARK_LOOK,
  light: CANONICAL_LIGHT_LOOK,
  charcoal: CANONICAL_DARK_LOOK,
  paper: CANONICAL_LIGHT_LOOK,
  'editorial-dark': withRegister(CANONICAL_DARK_LOOK, 'editorial', 'editorial-dark'),
  'editorial-light': withRegister(CANONICAL_LIGHT_LOOK, 'editorial', 'editorial-light'),
});

/** Validate a colour value against colour-ladder.json; degrade authored -> default -> neutral. */
export function isValidLookColour(value) {
  if (typeof value !== 'string') return false;
  const trimmed = value.trim();
  if (!trimmed || UNSAFE_CSS_RE.test(trimmed)) return false;
  if (trimmed.startsWith('#')) {
    const hex = trimmed.slice(1);
    return HEX_LENGTHS.has(hex.length) && /^[0-9a-f]+$/i.test(hex);
  }
  const lower = trimmed.toLowerCase();
  if (COLOUR_KEYWORDS.has(lower)) return true;
  const fnMatch = /^([a-z-]+)\((.+)\)$/i.exec(trimmed);
  if (fnMatch) {
    const fnName = fnMatch[1].toLowerCase();
    return ALLOWED_FNS.has(fnName) || PASSTHROUGH_FNS.has(fnName);
  }
  return false;
}

export function validateLookColour(authored, fallback) {
  if (isValidLookColour(authored)) return authored.trim();
  if (isValidLookColour(fallback)) return fallback.trim();
  return LADDER_NEUTRAL;
}

function isDarkHex(color, fallbackDark = true) {
  const rgb = parseHexColor(color);
  if (!rgb) return fallbackDark;
  const lum = (0.2126 * rgb.r + 0.7152 * rgb.g + 0.0722 * rgb.b) / 255;
  return lum < 0.5;
}

function alphaColor(color, alpha, fallback) {
  const rgb = parseHexColor(color);
  if (rgb) return rgba(color, alpha);
  if (isValidLookColour(color)) {
    const pct = Math.round(alpha * 100);
    return `color-mix(in srgb, ${color} ${pct}%, transparent)`;
  }
  return fallback;
}

function normalizeThemeInput(input, catalog = DEFAULT_LOOK_CATALOG, depth = 0) {
  if (typeof input === 'string') {
    const ref = input.trim().toLowerCase();
    const entry = catalog[ref];
    if (entry) {
      if (Array.isArray(entry.tokens)) return { ...entry, tokens: [...entry.tokens] };
      if (depth < 4) return normalizeThemeInput(entry, catalog, depth + 1);
    }
    return { ...CANONICAL_DARK_LOOK, tokens: [...CANONICAL_DARK_LOOK.tokens] };
  }
  if (!input || typeof input !== 'object') {
    return { ...CANONICAL_DARK_LOOK, tokens: [...CANONICAL_DARK_LOOK.tokens] };
  }

  const lookRef = typeof input.look_ref === 'string'
    ? input.look_ref.trim().toLowerCase()
    : typeof input.lookRef === 'string'
      ? input.lookRef.trim().toLowerCase()
      : null;

  const requestedMode = String(input.mode ?? input.scheme ?? '').trim().toLowerCase();
  let baseLook;
  if (lookRef && catalog[lookRef]) {
    const entry = catalog[lookRef];
    baseLook = Array.isArray(entry.tokens)
      ? entry
      : (depth < 4 ? normalizeThemeInput(entry, catalog, depth + 1) : CANONICAL_DARK_LOOK);
  } else {
    baseLook = requestedMode === 'light' ? CANONICAL_LIGHT_LOOK : CANONICAL_DARK_LOOK;
  }

  const tokenMap = new Map();
  for (const t of Array.isArray(baseLook.tokens) ? baseLook.tokens : []) {
    const k = t.css_variable || t.key;
    tokenMap.set(k, { ...t });
  }

  const setTok = (key, value, cssVar) => {
    if (value == null || value === '') return;
    if (typeof value === 'string' && UNSAFE_CSS_RE.test(value)) return;
    const mapKey = cssVar || key;
    tokenMap.set(mapKey, cssVar ? { key, css_variable: cssVar, value } : { key, value });
  };

  // Apply named typographic register if requested
  const regId = typeof input.register === 'string' ? input.register.trim().toLowerCase() : null;
  if (regId && TYPE_REGISTER_MAP[regId]?.tokens) {
    for (const [k, v] of Object.entries(TYPE_REGISTER_MAP[regId].tokens)) {
      setTok(k, v);
    }
  }

  // Support shorthand fields (accent, base, surface, foreground, radius)
  const shorthandAccent = input.accent ?? input.accentPrimary ?? input.primaryColor ?? input['--accent-primary'];
  if (typeof shorthandAccent === 'string') {
    const safeAccent = validateLookColour(shorthandAccent, '#ff1d1d');
    setTok('primaryColor', safeAccent);
    setTok('--accent-primary', safeAccent, '--accent-primary');
    setTok('--button-primary-bg', safeAccent, '--button-primary-bg');
  }
  const shorthandBase = input.base ?? input.backgroundColor ?? input['--bg-primary'];
  if (typeof shorthandBase === 'string') {
    setTok('backgroundColor', validateLookColour(shorthandBase, baseLook.mode === 'light' ? '#f4f0e8' : '#0d0d0d'));
  }
  const shorthandSurface = input.surface ?? input.surfaceColor ?? input['--surface-panel'] ?? input['--bg-surface'];
  if (typeof shorthandSurface === 'string') {
    setTok('surfaceColor', validateLookColour(shorthandSurface, baseLook.mode === 'light' ? '#fffdf8' : '#141414'));
  }
  const shorthandFg = input.foreground ?? input.foregroundColor ?? input['--text-primary'];
  if (typeof shorthandFg === 'string') {
    setTok('foregroundColor', validateLookColour(shorthandFg, baseLook.mode === 'light' ? '#191919' : '#f4f0e8'));
  }
  if (typeof input.radius === 'number' && Number.isFinite(input.radius)) {
    setTok('defaultBorderRadius', Math.max(0, Math.min(32, input.radius)));
  }

  // Merge flat CSS custom properties directly if provided
  for (const [k, v] of Object.entries(input)) {
    if (k.startsWith('--') && typeof v === 'string' && !UNSAFE_CSS_RE.test(v)) {
      setTok(k, v, k);
    }
  }

  // Merge explicit `tokens` array (standard screen-look format)
  if (Array.isArray(input.tokens)) {
    for (const raw of input.tokens) {
      if (!raw || typeof raw !== 'object') continue;
      const key = typeof raw.key === 'string' ? raw.key : undefined;
      const cssVar = typeof raw.css_variable === 'string' ? raw.css_variable : (key?.startsWith('--') ? key : undefined);
      const val = raw.value;
      if (val == null || val === '') continue;
      if (typeof val === 'string' && UNSAFE_CSS_RE.test(val)) continue;
      if (key === 'accentPrimary' || cssVar === '--accent-primary' || key === 'primaryColor') {
        const safe = validateLookColour(String(val), '#ff1d1d');
        setTok('primaryColor', safe);
        setTok('--accent-primary', safe, '--accent-primary');
        setTok('--button-primary-bg', safe, '--button-primary-bg');
      } else if (key === 'bgPrimary' || cssVar === '--bg-primary') {
        setTok('backgroundColor', validateLookColour(String(val), baseLook.mode === 'light' ? '#f4f0e8' : '#0d0d0d'));
      } else if (key === 'bgSecondary' || key === 'surfaceColor' || cssVar === '--bg-surface') {
        setTok('surfaceColor', validateLookColour(String(val), baseLook.mode === 'light' ? '#fffdf8' : '#141414'));
      } else if (key === 'textPrimary' || key === 'foregroundColor' || cssVar === '--text-primary') {
        setTok('foregroundColor', validateLookColour(String(val), baseLook.mode === 'light' ? '#191919' : '#f4f0e8'));
      } else if (key === 'borderPrimary' || cssVar === '--border-primary') {
        setTok('--border-primary', String(val), '--border-primary');
      } else if (key === 'colorInfo' || cssVar === '--color-info') {
        setTok('--color-info', validateLookColour(String(val), '#6aa8ff'), '--color-info');
      } else if (key === 'colorSuccess' || cssVar === '--color-success') {
        setTok('--color-success', validateLookColour(String(val), '#4fcf94'), '--color-success');
      } else if (key === 'colorWarning' || cssVar === '--color-warning') {
        setTok('--color-warning', validateLookColour(String(val), '#f59e0b'), '--color-warning');
      } else if (key === 'colorError' || cssVar === '--color-error') {
        setTok('--color-error', validateLookColour(String(val), '#ff6b6b'), '--color-error');
      } else if (key) {
        setTok(key, val, cssVar);
      }
    }
  }

  return {
    id: typeof input.id === 'string' && input.id.trim() ? input.id.trim() : baseLook.id,
    mode: requestedMode === 'light' || requestedMode === 'dark' ? requestedMode : baseLook.mode,
    tokens: [...tokenMap.values()],
  };
}

/**
 * Resolve any screen-look theme reference, object, or token overrides into a complete
 * CSS custom property map suitable for transparent desktop/canvas overlay chrome.
 */
export function resolveOverlayLookTokens(input = CANONICAL_DARK_LOOK, catalog = DEFAULT_LOOK_CATALOG) {
  const normalized = normalizeThemeInput(input, catalog);
  const resolved = resolveScreenLookPalette(normalized);

  const bg = resolved['--bg-primary'] || '#0d0d0d';
  const surface = resolved['--bg-surface'] || '#141414';
  const fg = resolved['--text-primary'] || '#f4f0e8';
  const dark = normalized.mode === 'light' ? false : normalized.mode === 'dark' ? true : isDarkHex(bg, true);
  const scheme = dark ? 'dark' : 'light';

  const accent = validateLookColour(resolved['--accent-primary'], '#ff1d1d');
  const buttonPrimaryText = readableTextFor(accent);
  const info = validateLookColour(resolved['--color-info'], dark ? '#6aa8ff' : '#2563eb');
  const success = validateLookColour(resolved['--color-success'], dark ? '#4fcf94' : '#16865c');
  const warning = validateLookColour(resolved['--color-warning'], dark ? '#f59e0b' : '#b45309');
  const error = validateLookColour(resolved['--color-error'], dark ? '#ff6b6b' : '#b42318');

  const panelBg = alphaColor(surface, dark ? 0.90 : 0.92, surface);
  const elevatedBg = alphaColor(resolved['--surface-2'] || surface, dark ? 0.95 : 0.97, surface);
  const borderSubtle = resolved['--border-primary'] || alphaColor(fg, dark ? 0.14 : 0.12, '#808080');
  const borderStrong = resolved['--border-secondary'] || alphaColor(fg, dark ? 0.22 : 0.20, '#808080');

  const palette = {
    ...resolved,
    '--accent-primary': accent,
    '--accent-soft': alphaColor(accent, dark ? 0.18 : 0.12, accent),
    '--accent-border': alphaColor(accent, dark ? 0.56 : 0.42, accent),
    '--button-primary-bg': accent,
    '--button-primary-text': buttonPrimaryText,
    '--button-primary-bg-hover': alphaColor(accent, 0.88, accent),
    '--color-info': info,
    '--color-success': success,
    '--color-warning': warning,
    '--color-error': error,
    '--surface-panel': panelBg,
    '--surface-elevated': elevatedBg,
    '--surface-subtle': resolved['--glass-bg-subtle'] || alphaColor(fg, dark ? 0.05 : 0.04, surface),
    '--surface-hover': resolved['--glass-bg-hover'] || alphaColor(fg, dark ? 0.09 : 0.06, surface),
    '--surface-active': resolved['--glass-bg-active'] || alphaColor(fg, dark ? 0.14 : 0.10, surface),
    '--surface-backdrop': resolved['--glass-backdrop'] || 'blur(20px) saturate(1.8)',
    '--border-subtle': borderSubtle,
    '--border-strong': borderStrong,
    '--radius-panel': resolved['--radius-card'] || '16px',
    '--radius-control': resolved['--radius-control'] || '12px',
    '--radius-chip': resolved['--radius-chip'] || '6px',
    '--radius-check': resolved['--radius-check'] || '4px',
    '--radius-pill': resolved['--radius-pill'] || '999px',
    '--font-sans': resolved['--font-primary'] || 'Instrument Sans, system-ui, -apple-system, sans-serif',
    '--font-display': resolved['--font-display'] || 'Instrument Sans, system-ui, -apple-system, sans-serif',
    '--font-mono': resolved['--font-mono'] || 'ui-monospace, SFMono-Regular, Menlo, Consolas, monospace',
    '--shadow-floating': resolved['--elevation-3'] || resolved['--surface-shadow-raised'],
    '--shadow-card': resolved['--elevation-2'] || resolved['--surface-shadow'],
    '--status-active-bg': alphaColor(success, dark ? 0.18 : 0.14, success),
    '--status-active-text': success,
    '--status-danger-bg': alphaColor(error, dark ? 0.18 : 0.12, error),
    '--status-danger-text': error,
    '--code-surface': dark ? alphaColor('#000000', 0.34, '#0d0d0d') : alphaColor(fg, 0.06, '#f4f0e8'),
    '--dot-grid': alphaColor(fg, dark ? 0.13 : 0.11, borderSubtle),
    '--swatch-ring': alphaColor(fg, dark ? 0.28 : 0.22, borderStrong),
    '--media-backdrop': '#0d0d0d',
    '--pdf-backdrop': '#fffdf8',
    '--paper-shadow': '0 1px 2px rgb(40 28 12 / 0.16), 0 18px 48px rgb(40 28 12 / 0.24)',
    '--paper-stack-shadow': '0 1px 2px rgb(40 28 12 / 0.16), 3px 3px 0 -1px #f3eee3, 3px 3px 3px rgb(40 28 12 / 0.2), 0 18px 48px rgb(40 28 12 / 0.3)',
    '--page-shadow': '0 0 0 1px rgb(0 0 0 / 0.1), 0 24px 64px rgb(0 0 0 / 0.34)',
    '--page-background': '#fff',
    '--paper-outline': '#57503f',
  };

  return {
    id: normalized.id,
    scheme,
    palette,
  };
}

/**
 * Resolve optional per-layer / per-actor look overrides (`look_ref`, `accent`, or `theme`)
 * inheriting from the workspace look so every layer is consistent by default yet honours
 * custom looks when configured.
 */
export function resolveLayerLookOverrides(layerSpec, baseResolved, catalog = DEFAULT_LOOK_CATALOG) {
  if (!layerSpec || typeof layerSpec !== 'object') return null;
  const lookRef = typeof layerSpec.look_ref === 'string' && layerSpec.look_ref.trim()
    ? layerSpec.look_ref.trim()
    : null;
  const accent = typeof layerSpec.accent === 'string' && layerSpec.accent.trim()
    ? layerSpec.accent.trim()
    : null;
  const themeObj = layerSpec.theme && typeof layerSpec.theme === 'object' ? layerSpec.theme : null;

  if (!lookRef && !accent && !themeObj) return null;

  const baseScheme = baseResolved?.scheme || 'dark';
  const mergedInput = {
    mode: baseScheme,
    ...(themeObj || {}),
    ...(lookRef ? { look_ref: lookRef } : {}),
    ...(accent ? { accent } : {}),
  };
  const resolved = resolveOverlayLookTokens(mergedInput, catalog);
  const overrideKeys = [
    '--accent-primary',
    '--accent-soft',
    '--accent-border',
    '--button-primary-bg',
    '--button-primary-text',
    '--button-primary-bg-hover',
    '--surface-panel',
    '--surface-elevated',
    '--surface-subtle',
    '--surface-hover',
    '--text-primary',
    '--text-secondary',
    '--border-subtle',
    '--border-strong',
    '--shadow-card',
    '--font-sans',
    '--radius-panel',
    '--radius-control',
  ];

  const overrides = {};
  for (const key of overrideKeys) {
    if (resolved.palette[key]) {
      overrides[key] = resolved.palette[key];
    }
  }
  return {
    lookId: lookRef || resolved.id,
    scheme: resolved.scheme,
    vars: overrides,
  };
}

const CSS_TOKEN_ORDER = [
  '--bg-primary',
  '--bg-surface',
  '--surface-panel',
  '--surface-elevated',
  '--surface-subtle',
  '--surface-hover',
  '--surface-active',
  '--surface-backdrop',
  '--text-primary',
  '--text-secondary',
  '--text-muted',
  '--border-primary',
  '--border-secondary',
  '--border-subtle',
  '--border-strong',
  '--border-focus',
  '--accent-primary',
  '--accent-soft',
  '--accent-border',
  '--button-primary-bg',
  '--button-primary-text',
  '--button-primary-bg-hover',
  '--button-sheen',
  '--button-highlight',
  '--button-shadow',
  '--button-pressed-highlight',
  '--button-pressed-scale',
  '--color-info',
  '--color-success',
  '--color-warning',
  '--color-error',
  '--status-active-bg',
  '--status-active-text',
  '--status-danger-bg',
  '--status-danger-text',
  '--radius-panel',
  '--radius-control',
  '--radius-chip',
  '--radius-check',
  '--radius-pill',
  '--font-primary',
  '--font-sans',
  '--font-display',
  '--font-mono',
  '--shadow-floating',
  '--shadow-card',
  '--focus-ring',
  '--code-surface',
  '--dot-grid',
  '--swatch-ring',
  '--media-backdrop',
  '--pdf-backdrop',
  '--paper-shadow',
  '--paper-stack-shadow',
  '--page-shadow',
  '--page-background',
  '--paper-outline',
];

function serializeTokenBlock(palette) {
  return CSS_TOKEN_ORDER
    .filter((k) => typeof palette[k] === 'string' && palette[k].length > 0)
    .map((k) => `  ${k}: ${palette[k]};`)
    .join('\n');
}

/**
 * Generate canonical CSS custom-property rules for dark default, prefers-color-scheme: light,
 * and explicit [data-look-scheme="light"|"dark"] overrides directly from screen-look tokens.
 */
export function buildOverlayThemeStylesheet() {
  const dark = resolveOverlayLookTokens(CANONICAL_DARK_LOOK);
  const light = resolveOverlayLookTokens(CANONICAL_LIGHT_LOOK);

  return [
    '/* Generated from tools/screen-look/read-data/overlay-look-tokens.js (trillion-black & trillion-light) */',
    ':root,',
    ':root[data-look-scheme="dark"] {',
    serializeTokenBlock(dark.palette),
    '}',
    '',
    '@media (prefers-color-scheme: light) {',
    '  :root:not([data-look-scheme="dark"]) {',
    serializeTokenBlock(light.palette).replace(/^ {2}/gm, '    '),
    '  }',
    '}',
    '',
    ':root[data-look-scheme="light"] {',
    serializeTokenBlock(light.palette),
    '}',
    '',
    '/* Marks follow the system even while the pen is at rest. */',
    ':root {',
    '  --sl-pen-card: #fff;',
    '  --sl-pen-words: #171719;',
    '  --sl-pen-shade: rgba(0, 0, 0, 0.14);',
    '  --sl-pen-near: rgba(0, 0, 0, 0.06);',
    '  --sl-pen-cover: #dcdce1;',
    '  --sl-pen-eye: #5b5b64;',
    '  --sl-lift-shadow: 0 4px 4px rgb(0 0 0 / 23%);',
    '  --sl-ink-btn-shadow: 0 2px 6px rgb(0 0 0 / 15%);',
    '}',
    '@media (prefers-color-scheme: dark) {',
    '  :root {',
    '    --sl-pen-card: #171719;',
    '    --sl-pen-words: #fafafa;',
    '    --sl-pen-shade: rgba(0, 0, 0, 0.42);',
    '    --sl-pen-near: rgba(0, 0, 0, 0.24);',
    '    --sl-pen-cover: #3a3a40;',
    '    --sl-pen-eye: #b5b5be;',
    '  }',
    '}',
    '',
  ].join('\n');
}
