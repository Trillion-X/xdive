// tools/screens/show/coordinator-desk/ActorIdentityBadge.tsx
//
// Canonical xdive dual overlapping identity stack matching `LivingActorAvatar.swift`
// (`ActorIdentityStack`) and `goxdive.com`:
//   [Real Illustrated Character Portrait] ⫘ [Official Provider AI Icon]
//
// Composed strictly from canonical `show-an-ai-as-a-living-face` character SVG
// generator + bundled `read-data/provider-icons.json` DATA + Screen Look CSS custom
// properties (ZERO raw hex/rgba, ZERO green-square letter placeholders, ZERO circular badges).

import React, { useEffect, useId, useMemo, useState } from 'react';
import { characterSvg } from '../../../show-an-ai-as-a-living-face/do-work/generated-shape.mjs';
import providerIconsData from '../../read-data/provider-icons.json';

type ProviderIconEntry = {
  label: string;
  mono: boolean;
  svg: string;
};

const PROVIDER_ICONS = (providerIconsData.icons ?? {}) as Record<string, ProviderIconEntry>;

const EXACT_ALIASES: Record<string, string> = {
  gemini: 'gemini',
  google: 'gemini',
  'google-gemini': 'gemini',
  antigravity: 'antigravity',
  agy: 'antigravity',
  anthropic: 'claude',
  claude: 'claude',
  'claude-code': 'claude',
  claudeagent: 'claude',
  openai: 'openai',
  chatgpt: 'openai',
  codex: 'openai',
  gpt: 'openai',
  cursor: 'cursor',
  'cursor-agent': 'cursor',
  opencode: 'opencode',
  'open-code': 'opencode',
  pi: 'pi',
  'pi-agent': 'pi',
  hermes: 'hermes',
  ollama: 'ollama',
  mlx: 'mlx',
  'apple-mlx': 'mlx',
  qwen: 'qwen',
  qwen3: 'qwen',
  qwen4: 'qwen',
  splash: 'qwen',
};

const TOKEN_ALIASES: Array<[string[], string]> = [
  [['qwen', 'qwen3', 'qwen4', 'qwen2'], 'qwen'],
  [['antigravity', 'agy'], 'antigravity'],
  [['claude', 'anthropic', 'claudeagent', 'sonnet', 'opus', 'haiku'], 'claude'],
  [['openai', 'chatgpt', 'codex', 'gpt'], 'openai'],
  [['gemini', 'google'], 'gemini'],
  [['cursor'], 'cursor'],
  [['opencode'], 'opencode'],
  [['hermes'], 'hermes'],
  [['ollama'], 'ollama'],
  [['mlx'], 'mlx'],
  [['pi'], 'pi'],
];

function matchProviderString(raw?: string | null): string | null {
  if (!raw) return null;
  const cleaned = raw.trim().toLowerCase();
  if (!cleaned) return null;
  if (EXACT_ALIASES[cleaned]) return EXACT_ALIASES[cleaned];
  const slug = cleaned.replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '');
  if (EXACT_ALIASES[slug]) return EXACT_ALIASES[slug];
  if (PROVIDER_ICONS[slug]) return slug;

  const tokens = cleaned.split(/[^a-z0-9]+/).filter(Boolean);
  const tokenSet = new Set(tokens);
  for (const [keys, canonical] of TOKEN_ALIASES) {
    if (keys.some((k) => tokenSet.has(k))) return canonical;
  }
  return null;
}

export function resolveDeskProviderKey(
  actorId?: string | null,
  name?: string | null,
  explicitProvider?: string | null,
): string | null {
  const fromExplicit = matchProviderString(explicitProvider);
  if (fromExplicit) return fromExplicit;
  const fromName = matchProviderString(name);
  if (fromName) return fromName;
  const fromId = matchProviderString(actorId);
  if (fromId) return fromId;
  return null;
}

function namespaceSvgIds(svg: string, suffix: string): string {
  const ids = new Set<string>();
  const idRe = /\bid="([^"]+)"/g;
  let match: RegExpExecArray | null;
  while ((match = idRe.exec(svg)) !== null) {
    if (match[1]) ids.add(match[1]);
  }
  if (ids.size === 0) return svg;
  let out = svg;
  for (const id of ids) {
    const escaped = id.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    const nextId = `${id}-${suffix}`;
    out = out
      .replace(new RegExp(`\\bid="${escaped}"`, 'g'), `id="${nextId}"`)
      .replace(new RegExp(`url\\(#${escaped}\\)`, 'g'), `url(#${nextId})`);
  }
  return out;
}

function useLookScheme(): 'dark' | 'light' {
  const readScheme = (): 'dark' | 'light' => {
    if (typeof document === 'undefined') return 'dark';
    const attr = document.documentElement.dataset.lookScheme;
    if (attr === 'light') return 'light';
    if (attr === 'dark') return 'dark';
    if (typeof window !== 'undefined' && typeof window.matchMedia === 'function') {
      return window.matchMedia('(prefers-color-scheme: light)').matches ? 'light' : 'dark';
    }
    return 'dark';
  };

  const [scheme, setScheme] = useState<'dark' | 'light'>(readScheme);

  useEffect(() => {
    if (typeof document === 'undefined') return;
    setScheme(readScheme());
    const observer = new MutationObserver(() => {
      setScheme(readScheme());
    });
    observer.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ['data-look-scheme'],
    });
    return () => observer.disconnect();
  }, []);

  return scheme;
}

export interface ActorIdentityBadgeProps {
  name: string;
  actorId?: string | null;
  provider?: string | null;
  avatarUrl?: string | null;
  size?: number;
  showProvider?: boolean;
  speaking?: boolean;
}

export function ActorIdentityBadge({
  name,
  actorId,
  provider,
  avatarUrl,
  size = 26,
  showProvider = true,
  speaking = false,
}: ActorIdentityBadgeProps) {
  const rawUid = useId();
  const uid = rawUid.replace(/[^a-zA-Z0-9_-]/g, '');
  const scheme = useLookScheme();

  const characterKey = (name || actorId || 'Coordinator').trim() || 'Coordinator';
  const providerKey = showProvider ? resolveDeskProviderKey(actorId, name, provider) : null;
  const providerIcon = providerKey ? PROVIDER_ICONS[providerKey] ?? null : null;

  const portraitMarkup = useMemo(() => {
    if (avatarUrl) return null;
    const raw = characterSvg({
      actorId: characterKey,
      width: size,
      height: size,
      theme: scheme,
      emotion: speaking ? 'happy' : 'neutral',
      speaking,
    });
    return namespaceSvgIds(raw, `char-${uid}`);
  }, [avatarUrl, characterKey, scheme, size, speaking, uid]);

  const providerMarkup = useMemo(() => {
    if (!providerIcon) return null;
    const iconPx = Math.round(size * 0.54);
    const sized = providerIcon.svg
      .replace(/\bwidth="[^"]*"/, `width="${iconPx}"`)
      .replace(/\bheight="[^"]*"/, `height="${iconPx}"`);
    return namespaceSvgIds(sized, `prov-${uid}`);
  }, [providerIcon, size, uid]);

  const overlapPx = Math.round(size * 0.24);

  return (
    <span
      data-slot="actor-identity-stack"
      data-actor-name={characterKey}
      data-provider-key={providerKey ?? undefined}
      className="relative inline-flex shrink-0 items-center select-none"
      style={{ height: size }}
      aria-hidden="true"
    >
      {/* Left circular portrait matching macOS ActorIdentityStack cleanly (zero circle-inside-square double container) */}
      <span
        data-slot="actor-character-avatar"
        className="relative z-20 inline-flex shrink-0 items-center justify-center overflow-hidden rounded-full border border-[var(--border-secondary)] bg-[var(--bg-surface)]"
        style={{ width: size, height: size }}
      >
        {avatarUrl ? (
          <img
            src={avatarUrl}
            alt=""
            className="h-full w-full object-cover"
            draggable={false}
          />
        ) : portraitMarkup ? (
          <span
            className="flex h-full w-full items-center justify-center [&_svg]:block [&_svg]:h-full [&_svg]:w-full"
            dangerouslySetInnerHTML={{ __html: portraitMarkup }}
          />
        ) : null}
      </span>

      {/* Right overlapped circular provider badge — strictly centered (zero right-shift) */}
      {providerIcon && providerMarkup ? (
        <span
          data-slot="actor-provider-badge"
          title={providerIcon.label}
          className="relative z-10 inline-flex shrink-0 items-center justify-center overflow-hidden rounded-full border border-[var(--border-secondary)] bg-[var(--bg-surface)]"
          style={{
            width: size,
            height: size,
            marginLeft: -overlapPx,
            color: providerIcon.mono ? 'var(--text-primary)' : undefined,
          }}
        >
          <span
            className="inline-flex h-full w-full items-center justify-center [&_svg]:block"
            dangerouslySetInnerHTML={{ __html: providerMarkup }}
          />
        </span>
      ) : null}
    </span>
  );
}
