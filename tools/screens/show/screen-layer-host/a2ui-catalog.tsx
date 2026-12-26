// tools/screens/show/screen-layer-host/a2ui-catalog.tsx
//
// Canonical Level-2 A2UI v0.9 React catalog for xdive Screen-Layer Host,
// registered through the real `createCatalog` primitive from `../a2ui.ts`
// (CopilotKit React A2uiSurface + @a2ui/web_core/v0_9 + Zod 3) and styled
// strictly with `screen-look` CSS tokens.

import React, { useEffect, useMemo, useRef, useState } from 'react';
import { flushSync } from 'react-dom';
import { z } from 'zod';
import { CommonSchemas } from '@a2ui/web_core/v0_9';
import { createCatalog } from '../a2ui.ts';
import type { CatalogDefinitions } from '../vendor/a2ui-renderer/src/react-renderer/create-catalog';
import {
  GENERATED_UI_CATALOG,
  buildDynamicToolsUiRegistrations,
  enableOpenCatalogResolution,
} from './dynamic-ui-catalog.tsx';

export const XDIVE_A2UI_CATALOG_ID = 'urn:xdive:screen-layer:v0.9';

const SourceRefSchema = z.object({
  id: z.string().optional(),
  refId: z.string().optional(),
  label: z.string().optional(),
  title: z.string().optional(),
  path: z.string().optional(),
  url: z.string().optional(),
  excerpt: z.string().optional(),
  kind: z.string().optional(),
  line: z.union([z.number(), z.string()]).optional(),
});

export function waitingForAnswer(status: unknown, chosenId: unknown): boolean {
  return !chosenId && ['', 'pending', 'open'].includes(String(status ?? '').trim().toLowerCase());
}

const DecisionChoiceSchema = z.object({
  id: z.string(),
  label: z.string(),
  kind: z.string().optional(),
  variant: z.string().optional(),
  shortcut: z.string().optional(),
  description: z.string().optional(),
  disabled: z.boolean().optional(),
  metadata: z.record(z.unknown()).optional(),
});

const ActionItemSchema = z.object({
  id: z.string().optional(),
  label: z.string(),
  actionName: z.string().optional(),
  variant: z.string().optional(),
  disabled: z.boolean().optional(),
  context: z.record(z.unknown()).optional(),
});

const KeyValueEntrySchema = z.object({
  key: z.string().optional(),
  label: z.string().optional(),
  value: z.union([z.string(), z.number(), z.boolean()]).optional(),
  tone: z.string().optional(),
});

const TableColumnSchema = z.union([
  z.string(),
  z.object({
    key: z.string(),
    label: z.string().optional(),
    align: z.string().optional(),
  }),
]);

type ResolvedChildEntry = string | { id: string; basePath?: string };

function renderChildList(
  list: unknown,
  renderChild: (id: string, basePath?: string) => React.ReactNode,
): React.ReactNode {
  if (!Array.isArray(list) || list.length === 0) return null;
  return (list as ResolvedChildEntry[]).map((entry, idx) => {
    if (typeof entry === 'string') {
      return <React.Fragment key={`${entry}:${idx}`}>{renderChild(entry)}</React.Fragment>;
    }
    if (entry && typeof entry === 'object' && typeof entry.id === 'string') {
      return (
        <React.Fragment key={`${entry.id}:${entry.basePath ?? idx}`}>
          {renderChild(entry.id, entry.basePath)}
        </React.Fragment>
      );
    }
    return null;
  });
}

function safeImageHref(raw: unknown): string {
  const s = String(raw ?? '').trim();
  if (/^(?:https?:|data:image\/|blob:|\/|\.)/i.test(s)) return s;
  return '';
}

function toText(value: unknown, fallback = ''): string {
  if (value === undefined || value === null) return fallback;
  return String(value);
}

function safeWebHref(raw: unknown): string {
  const s = String(raw ?? '').trim();
  if (/^(?:https?:|\/|\.)/i.test(s)) return s;
  return '';
}

function safeMediaHref(raw: unknown): string {
  const s = String(raw ?? '').trim();
  if (/^(?:https?:|data:(?:image|audio|video|application\/pdf)[/;]|blob:|\/|\.)/i.test(s)) return s;
  return '';
}

function formatClockSeconds(totalSeconds: number, forceHours = false): string {
  const clamped = Math.max(0, Math.floor(Number.isFinite(totalSeconds) ? totalSeconds : 0));
  const hrs = Math.floor(clamped / 3600);
  const mins = Math.floor((clamped % 3600) / 60);
  const secs = clamped % 60;
  const pad = (n: number) => String(n).padStart(2, '0');
  if (hrs > 0 || forceHours) return `${pad(hrs)}:${pad(mins)}:${pad(secs)}`;
  return `${pad(mins)}:${pad(secs)}`;
}

function parseVideoEmbedInfo(
  rawUrl: string,
  startSeconds?: number,
): { provider: 'youtube' | 'vimeo' | 'x' | 'video' | 'link'; embedSrc: string; watchUrl: string; videoId?: string } {
  const safe = safeWebHref(rawUrl);
  if (!safe) return { provider: 'link', embedSrc: '', watchUrl: '' };
  const start = typeof startSeconds === 'number' && startSeconds > 0 ? Math.floor(startSeconds) : 0;
  try {
    const parsed = new URL(safe, 'https://example.invalid');
    const host = parsed.hostname.replace(/^www\./i, '').toLowerCase();
    if (host === 'youtube.com' || host === 'm.youtube.com' || host === 'youtube-nocookie.com') {
      const vid =
        parsed.searchParams.get('v') ||
        (/^\/(?:shorts|embed|live)\/([A-Za-z0-9_-]{6,})/.exec(parsed.pathname)?.[1] ?? '');
      if (vid) {
        const q = start > 0 ? `?start=${start}&rel=0` : '?rel=0';
        return {
          provider: 'youtube',
          embedSrc: `https://www.youtube-nocookie.com/embed/${encodeURIComponent(vid)}${q}`,
          watchUrl: safe,
          videoId: vid,
        };
      }
    }
    if (host === 'youtu.be') {
      const vid = parsed.pathname.replace(/^\/+/, '').split('/')[0] ?? '';
      if (vid) {
        const q = start > 0 ? `?start=${start}&rel=0` : '?rel=0';
        return {
          provider: 'youtube',
          embedSrc: `https://www.youtube-nocookie.com/embed/${encodeURIComponent(vid)}${q}`,
          watchUrl: safe,
          videoId: vid,
        };
      }
    }
    if (host === 'vimeo.com' || host === 'player.vimeo.com') {
      const m = /\/(?:video\/)?(\d+)/.exec(parsed.pathname);
      if (m?.[1]) {
        const hash = start > 0 ? `#t=${start}s` : '';
        return {
          provider: 'vimeo',
          embedSrc: `https://player.vimeo.com/video/${m[1]}${hash}`,
          watchUrl: safe,
          videoId: m[1],
        };
      }
    }
    if (host === 'x.com' || host === 'twitter.com') {
      const m = /\/status\/(\d+)/.exec(parsed.pathname);
      return {
        provider: 'x',
        embedSrc: safe,
        watchUrl: safe,
        ...(m?.[1] ? { videoId: m[1] } : {}),
      };
    }
    if (/\.(?:mp4|webm|mov|m4v)(?:$|\?)/i.test(parsed.pathname)) {
      return { provider: 'video', embedSrc: safe, watchUrl: safe };
    }
  } catch {
    // fall through
  }
  return { provider: 'link', embedSrc: '', watchUrl: safe };
}

function sanitizeSvgMarkup(raw: string): string {
  return raw
    .replace(/<script[\s\S]*?<\/script>/gi, '')
    .replace(/<foreignObject[\s\S]*?<\/foreignObject>/gi, '')
    .replace(/<iframe[\s\S]*?<\/iframe>/gi, '')
    .replace(/\son[a-z]+\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)/gi, '')
    .replace(/(?:xlink:)?href\s*=\s*(?:"\s*javascript:[^"]*"|'\s*javascript:[^']*')/gi, '')
    .replace(/(?:xlink:)?href\s*=\s*(?:"\s*data:text\/html[^"]*"|'\s*data:text\/html[^']*')/gi, '');
}

interface DiffLineRow {
  kind: 'ctx' | 'add' | 'del';
  leftLine: number | null;
  rightLine: number | null;
  text: string;
}

function computeLineDiff(beforeText: string, afterText: string): DiffLineRow[] {
  const a = beforeText ? beforeText.replace(/\r\n/g, '\n').split('\n') : [];
  const b = afterText ? afterText.replace(/\r\n/g, '\n').split('\n') : [];
  const m = a.length;
  const n = b.length;
  const dp: number[][] = Array.from({ length: m + 1 }, () => new Array<number>(n + 1).fill(0));
  for (let i = m - 1; i >= 0; i -= 1) {
    for (let j = n - 1; j >= 0; j -= 1) {
      dp[i]![j] = a[i] === b[j] ? dp[i + 1]![j + 1]! + 1 : Math.max(dp[i + 1]![j]!, dp[i]![j + 1]!);
    }
  }
  const rows: DiffLineRow[] = [];
  let i = 0;
  let j = 0;
  while (i < m && j < n) {
    if (a[i] === b[j]) {
      rows.push({ kind: 'ctx', leftLine: i + 1, rightLine: j + 1, text: a[i]! });
      i += 1;
      j += 1;
    } else if (dp[i + 1]![j]! >= dp[i]![j + 1]!) {
      rows.push({ kind: 'del', leftLine: i + 1, rightLine: null, text: a[i]! });
      i += 1;
    } else {
      rows.push({ kind: 'add', leftLine: null, rightLine: j + 1, text: b[j]! });
      j += 1;
    }
  }
  while (i < m) {
    rows.push({ kind: 'del', leftLine: i + 1, rightLine: null, text: a[i]! });
    i += 1;
  }
  while (j < n) {
    rows.push({ kind: 'add', leftLine: null, rightLine: j + 1, text: b[j]! });
    j += 1;
  }
  return rows;
}

function renderInlineMarkdown(line: string, keyPrefix: string): React.ReactNode[] {
  const nodes: React.ReactNode[] = [];
  const tokenRe = /(`[^`]+`|\*\*[^*]+\*\*|\*[^*]+\*|\[[^\]]+\]\([^)]+\))/g;
  let lastIdx = 0;
  let match: RegExpExecArray | null;
  let tokIdx = 0;
  while ((match = tokenRe.exec(line)) !== null) {
    if (match.index > lastIdx) {
      nodes.push(line.slice(lastIdx, match.index));
    }
    const tok = match[0];
    const key = `${keyPrefix}:${tokIdx++}`;
    if (tok.startsWith('`') && tok.endsWith('`')) {
      nodes.push(<code key={key} className="sl-a2ui-inline-code">{tok.slice(1, -1)}</code>);
    } else if (tok.startsWith('**') && tok.endsWith('**')) {
      nodes.push(<strong key={key}>{tok.slice(2, -2)}</strong>);
    } else if (tok.startsWith('*') && tok.endsWith('*')) {
      nodes.push(<em key={key}>{tok.slice(1, -1)}</em>);
    } else if (tok.startsWith('[')) {
      const lm = /^\[([^\]]+)\]\(([^)]+)\)$/.exec(tok);
      if (lm) {
        const href = safeWebHref(lm[2]);
        nodes.push(
          href ? (
            <a key={key} className="sl-link-anchor" href={href} target="_blank" rel="noopener noreferrer">
              {lm[1]}
            </a>
          ) : (
            <span key={key}>{lm[1]}</span>
          ),
        );
      }
    }
    lastIdx = match.index + tok.length;
  }
  if (lastIdx < line.length) {
    nodes.push(line.slice(lastIdx));
  }
  return nodes;
}

function renderReactMarkdown(source: string): React.ReactNode[] {
  const lines = source.replace(/\r\n/g, '\n').split('\n');
  const blocks: React.ReactNode[] = [];
  let inCode = false;
  let codeLines: string[] = [];
  let listItems: string[] = [];
  let idx = 0;

  const flushList = () => {
    if (listItems.length === 0) return;
    const snap = [...listItems];
    listItems = [];
    blocks.push(
      <ul key={`ul:${idx++}`} className="sl-md-list">
        {snap.map((li, j) => (
          <li key={j}>{renderInlineMarkdown(li, `li:${idx}:${j}`)}</li>
        ))}
      </ul>,
    );
  };

  for (const line of lines) {
    if (line.trim().startsWith('```')) {
      flushList();
      if (!inCode) {
        inCode = true;
        codeLines = [];
      } else {
        blocks.push(
          <pre key={`code:${idx++}`} className="sl-md-code">
            <code>{codeLines.join('\n')}</code>
          </pre>,
        );
        inCode = false;
        codeLines = [];
      }
      continue;
    }
    if (inCode) {
      codeLines.push(line);
      continue;
    }
    const trimmed = line.trim();
    if (!trimmed) {
      flushList();
      continue;
    }
    const hm = /^(#{1,4})\s+(.+)$/.exec(trimmed);
    if (hm) {
      flushList();
      const lvl = hm[1]!.length;
      blocks.push(
        <div key={`h:${idx++}`} className={`sl-md-h sl-a2ui-h${lvl}`} role="heading" aria-level={lvl}>
          {renderInlineMarkdown(hm[2]!, `h:${idx}`)}
        </div>,
      );
      continue;
    }
    const bm = /^[-*]\s+(.+)$/.exec(trimmed);
    if (bm) {
      listItems.push(bm[1]!);
      continue;
    }
    if (trimmed.startsWith('> ')) {
      flushList();
      blocks.push(
        <blockquote key={`q:${idx++}`} className="sl-md-quote">
          {renderInlineMarkdown(trimmed.slice(2), `q:${idx}`)}
        </blockquote>,
      );
      continue;
    }
    flushList();
    blocks.push(
      <p key={`p:${idx++}`} className="sl-md-p">
        {renderInlineMarkdown(trimmed, `p:${idx}`)}
      </p>,
    );
  }
  flushList();
  if (inCode && codeLines.length > 0) {
    blocks.push(
      <pre key={`code:${idx++}`} className="sl-md-code">
        <code>{codeLines.join('\n')}</code>
      </pre>,
    );
  }
  return blocks;
}

// Pure ISO/IEC 18004 QR Code Model 2 (ECC Level L, byte mode, Versions 1..5) encoder
const QR_GF_EXP = new Uint8Array(512);
const QR_GF_LOG = new Uint8Array(256);
(() => {
  let x = 1;
  for (let i = 0; i < 255; i += 1) {
    QR_GF_EXP[i] = x;
    QR_GF_LOG[x] = i;
    x <<= 1;
    if (x & 0x100) x ^= 0x11d;
  }
  for (let i = 255; i < 512; i += 1) {
    QR_GF_EXP[i] = QR_GF_EXP[i - 255]!;
  }
})();

function qrGfMul(a: number, b: number): number {
  if (a === 0 || b === 0) return 0;
  return QR_GF_EXP[QR_GF_LOG[a]! + QR_GF_LOG[b]!]!;
}

function qrRsEncode(data: Uint8Array, ecCount: number): Uint8Array {
  let gen = [1];
  for (let i = 0; i < ecCount; i += 1) {
    const next = new Array<number>(gen.length + 1).fill(0);
    const factor = QR_GF_EXP[i]!;
    for (let j = 0; j < gen.length; j += 1) {
      next[j] = (next[j]! ^ gen[j]!) & 0xff;
      next[j + 1] = (next[j + 1]! ^ qrGfMul(gen[j]!, factor)) & 0xff;
    }
    gen = next;
  }
  const rem = new Uint8Array(ecCount);
  for (let i = 0; i < data.length; i += 1) {
    const lead = data[i]! ^ rem[0]!;
    rem.copyWithin(0, 1);
    rem[ecCount - 1] = 0;
    if (lead !== 0) {
      for (let j = 0; j < ecCount; j += 1) {
        rem[j] = (rem[j]! ^ qrGfMul(gen[j + 1]!, lead)) & 0xff;
      }
    }
  }
  return rem;
}

const QR_VERSIONS_L = [
  { version: 1, size: 21, dataBytes: 19, ecBytes: 7, align: [] as number[] },
  { version: 2, size: 25, dataBytes: 34, ecBytes: 10, align: [6, 18] },
  { version: 3, size: 29, dataBytes: 55, ecBytes: 15, align: [6, 22] },
  { version: 4, size: 33, dataBytes: 80, ecBytes: 20, align: [6, 26] },
  { version: 5, size: 37, dataBytes: 108, ecBytes: 26, align: [6, 30] },
];

function encodeQrMatrix(input: string): boolean[][] {
  const utf8 = new TextEncoder().encode(input || 'https://goxdive.com/');
  const maxBytes = QR_VERSIONS_L[QR_VERSIONS_L.length - 1]!.dataBytes - 2;
  const payload = utf8.length > maxBytes ? utf8.slice(0, maxBytes) : utf8;
  const spec = QR_VERSIONS_L.find((v) => payload.length + 2 <= v.dataBytes) ?? QR_VERSIONS_L[QR_VERSIONS_L.length - 1]!;

  const bits: number[] = [];
  const pushBits = (val: number, count: number) => {
    for (let i = count - 1; i >= 0; i -= 1) bits.push((val >>> i) & 1);
  };
  pushBits(0b0100, 4); // byte mode
  pushBits(payload.length, 8);
  for (const byte of payload) pushBits(byte, 8);
  const totalDataBits = spec.dataBytes * 8;
  const term = Math.min(4, totalDataBits - bits.length);
  pushBits(0, term);
  while (bits.length % 8 !== 0) bits.push(0);
  const data = new Uint8Array(spec.dataBytes);
  let byteIdx = 0;
  for (let i = 0; i < bits.length; i += 8) {
    let b = 0;
    for (let k = 0; k < 8; k += 1) b = (b << 1) | (bits[i + k] ?? 0);
    data[byteIdx++] = b;
  }
  const padBytes = [0xec, 0x11];
  let padIdx = 0;
  while (byteIdx < spec.dataBytes) {
    data[byteIdx++] = padBytes[padIdx % 2]!;
    padIdx += 1;
  }
  const ec = qrRsEncode(data, spec.ecBytes);
  const allBytes = new Uint8Array(data.length + ec.length);
  allBytes.set(data, 0);
  allBytes.set(ec, data.length);

  const n = spec.size;
  const matrix: boolean[][] = Array.from({ length: n }, () => new Array<boolean>(n).fill(false));
  const reserved: boolean[][] = Array.from({ length: n }, () => new Array<boolean>(n).fill(false));

  const setModule = (r: number, c: number, dark: boolean, isFunc = true) => {
    if (r < 0 || c < 0 || r >= n || c >= n) return;
    matrix[r]![c] = dark;
    if (isFunc) reserved[r]![c] = true;
  };

  const placeFinder = (top: number, left: number) => {
    for (let dr = -1; dr <= 7; dr += 1) {
      for (let dc = -1; dc <= 7; dc += 1) {
        const r = top + dr;
        const c = left + dc;
        if (r < 0 || c < 0 || r >= n || c >= n) continue;
        const inOuter = dr >= 0 && dr <= 6 && dc >= 0 && dc <= 6;
        const isBorder = dr === 0 || dr === 6 || dc === 0 || dc === 6;
        const isCenter = dr >= 2 && dr <= 4 && dc >= 2 && dc <= 4;
        setModule(r, c, inOuter && (isBorder || isCenter), true);
      }
    }
  };
  placeFinder(0, 0);
  placeFinder(0, n - 7);
  placeFinder(n - 7, 0);

  for (const ar of spec.align) {
    for (const ac of spec.align) {
      if (reserved[ar]?.[ac]) continue;
      for (let dr = -2; dr <= 2; dr += 1) {
        for (let dc = -2; dc <= 2; dc += 1) {
          const dark = Math.max(Math.abs(dr), Math.abs(dc)) !== 1;
          setModule(ar + dr, ac + dc, dark, true);
        }
      }
    }
  }

  for (let i = 8; i < n - 8; i += 1) {
    if (!reserved[6]![i]) setModule(6, i, i % 2 === 0, true);
    if (!reserved[i]![6]) setModule(i, 6, i % 2 === 0, true);
  }
  setModule(n - 8, 8, true, true); // dark module

  // Reserve format info cells
  for (let i = 0; i <= 8; i += 1) {
    if (i !== 6) {
      reserved[8]![i] = true;
      reserved[i]![8] = true;
    }
  }
  for (let i = 0; i < 8; i += 1) {
    reserved[8]![n - 1 - i] = true;
    reserved[n - 1 - i]![8] = true;
  }

  // Place data + EC bits in zigzag columns (Mask 0: (r + c) % 2 === 0)
  let bitPos = 0;
  const totalBits = allBytes.length * 8;
  let upward = true;
  for (let col = n - 1; col >= 1; col -= 2) {
    if (col === 6) col -= 1;
    for (let step = 0; step < n; step += 1) {
      const r = upward ? n - 1 - step : step;
      for (let dx = 0; dx < 2; dx += 1) {
        const c = col - dx;
        if (reserved[r]![c]) continue;
        let bit = false;
        if (bitPos < totalBits) {
          bit = ((allBytes[bitPos >> 3]! >>> (7 - (bitPos & 7))) & 1) === 1;
          bitPos += 1;
        }
        matrix[r]![c] = (r + c) % 2 === 0 ? !bit : bit;
      }
    }
    upward = !upward;
  }

  // Write 15-bit format info for ECC Level L + Mask 0 (0x77C4)
  const fmt = 0x77c4;
  const fmtBit = (i: number) => ((fmt >>> i) & 1) === 1;
  const topLeftCoords: Array<[number, number]> = [
    [8, 0], [8, 1], [8, 2], [8, 3], [8, 4], [8, 5], [8, 7], [8, 8],
    [7, 8], [5, 8], [4, 8], [3, 8], [2, 8], [1, 8], [0, 8],
  ];
  for (let i = 0; i < 15; i += 1) {
    const dark = fmtBit(14 - i);
    const [r, c] = topLeftCoords[i]!;
    matrix[r]![c] = dark;
  }
  for (let i = 0; i < 7; i += 1) {
    matrix[n - 1 - i]![8] = fmtBit(14 - i);
  }
  for (let i = 0; i < 8; i += 1) {
    matrix[8]![n - 8 + i] = fmtBit(7 - i);
  }

  return matrix;
}

// Pure-React LaTeX-subset -> native MathML renderer (zero external fonts/CDN, zero innerHTML)
const MATH_SYMBOLS: Record<string, string> = {
  alpha: 'α', beta: 'β', gamma: 'γ', delta: 'δ', epsilon: 'ε', theta: 'θ',
  lambda: 'λ', mu: 'μ', pi: 'π', rho: 'ρ', sigma: 'σ', tau: 'τ', phi: 'φ', omega: 'ω',
  Gamma: 'Γ', Delta: 'Δ', Theta: 'Θ', Lambda: 'Λ', Pi: 'Π', Sigma: 'Σ', Phi: 'Φ', Omega: 'Ω',
  sum: '∑', prod: '∏', int: '∫', partial: '∂', nabla: '∇', infty: '∞',
  pm: '±', mp: '∓', times: '×', cdot: '·', div: '÷',
  leq: '≤', le: '≤', geq: '≥', ge: '≥', neq: '≠', ne: '≠', approx: '≈', equiv: '≡',
  to: '→', rightarrow: '→', leftarrow: '←', Rightarrow: '⇒', iff: '⇔',
  in: '∈', notin: '∉', subset: '⊂', cup: '∪', cap: '∩', forall: '∀', exists: '∃',
};

function readMathGroup(src: string, pos: number): [string, number] {
  let i = pos;
  while (i < src.length && src[i] === ' ') i += 1;
  if (src[i] === '{') {
    let depth = 0;
    const start = i + 1;
    while (i < src.length) {
      if (src[i] === '{') depth += 1;
      else if (src[i] === '}') {
        depth -= 1;
        if (depth === 0) return [src.slice(start, i), i + 1];
      }
      i += 1;
    }
    return [src.slice(start), src.length];
  }
  if (src[i] === '\\') {
    const m = /^\\([A-Za-z]+)/.exec(src.slice(i));
    if (m) return [m[0], i + m[0].length];
  }
  return [src[i] ?? '', Math.min(src.length, i + 1)];
}

function renderMathMlExpr(expr: string, keyPrefix = 'm'): React.ReactNode[] {
  const el = React.createElement;
  const out: React.ReactNode[] = [];
  let i = 0;
  let k = 0;

  const parseAtom = (): React.ReactNode | null => {
    while (i < expr.length && expr[i] === ' ') i += 1;
    if (i >= expr.length) return null;
    const ch = expr[i]!;
    if (ch === '{') {
      const [inner, nextPos] = readMathGroup(expr, i);
      i = nextPos;
      return el('mrow', { key: `${keyPrefix}:g${k++}` }, ...renderMathMlExpr(inner, `${keyPrefix}:g${k}`));
    }
    if (ch === '\\') {
      const m = /^\\([A-Za-z]+)/.exec(expr.slice(i));
      if (m) {
        const cmd = m[1]!;
        i += m[0].length;
        if (cmd === 'frac') {
          const [num, p1] = readMathGroup(expr, i);
          const [den, p2] = readMathGroup(expr, p1);
          i = p2;
          return el(
            'mfrac',
            { key: `${keyPrefix}:f${k++}` },
            el('mrow', null, ...renderMathMlExpr(num, `${keyPrefix}:fn${k}`)),
            el('mrow', null, ...renderMathMlExpr(den, `${keyPrefix}:fd${k}`)),
          );
        }
        if (cmd === 'sqrt') {
          const [rad, p1] = readMathGroup(expr, i);
          i = p1;
          return el(
            'msqrt',
            { key: `${keyPrefix}:sq${k++}` },
            el('mrow', null, ...renderMathMlExpr(rad, `${keyPrefix}:sr${k}`)),
          );
        }
        const sym = MATH_SYMBOLS[cmd];
        if (sym) {
          const isOp = '∑∏∫±∓×·÷≤≥≠≈≡→←⇒⇔∈∉⊂∪∩∀∃'.includes(sym);
          return el(isOp ? 'mo' : 'mi', { key: `${keyPrefix}:s${k++}` }, sym);
        }
        return el('mi', { key: `${keyPrefix}:c${k++}` }, cmd);
      }
      i += 1;
      return el('mo', { key: `${keyPrefix}:e${k++}` }, expr[i - 1]);
    }
    if (/[0-9]/.test(ch)) {
      const m = /^[0-9]+(?:\.[0-9]+)?/.exec(expr.slice(i));
      const num = m ? m[0] : ch;
      i += num.length;
      return el('mn', { key: `${keyPrefix}:n${k++}` }, num);
    }
    if (/[A-Za-z]/.test(ch)) {
      i += 1;
      return el('mi', { key: `${keyPrefix}:v${k++}` }, ch);
    }
    i += 1;
    return el('mo', { key: `${keyPrefix}:o${k++}` }, ch);
  };

  while (i < expr.length) {
    const base = parseAtom();
    if (!base) break;
    let node: React.ReactNode = base;
    while (i < expr.length) {
      while (i < expr.length && expr[i] === ' ') i += 1;
      const next = expr[i];
      if (next === '^') {
        const [sup, nextPos] = readMathGroup(expr, i + 1);
        i = nextPos;
        node = el(
          'msup',
          { key: `${keyPrefix}:sup${k++}` },
          node,
          el('mrow', null, ...renderMathMlExpr(sup, `${keyPrefix}:sp${k}`)),
        );
      } else if (next === '_') {
        const [sub, nextPos] = readMathGroup(expr, i + 1);
        i = nextPos;
        node = el(
          'msub',
          { key: `${keyPrefix}:sub${k++}` },
          node,
          el('mrow', null, ...renderMathMlExpr(sub, `${keyPrefix}:sb${k}`)),
        );
      } else {
        break;
      }
    }
    out.push(node);
  }
  return out;
}

const xdiveBuiltinCatalogDefinitions = {
  Card: {
    description: 'Elevated container styled with screen-look surface tokens.',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      subtitle: CommonSchemas.DynamicString.optional(),
      tone: z.string().optional(),
      child: CommonSchemas.ComponentId.optional(),
      children: CommonSchemas.ChildList.optional(),
    }),
  },
  Column: {
    description: 'Vertical flex stack of child components.',
    props: z.object({
      children: CommonSchemas.ChildList.optional(),
      gap: z.union([z.number(), z.string()]).optional(),
    }),
  },
  Row: {
    description: 'Horizontal flex row of child components.',
    props: z.object({
      children: CommonSchemas.ChildList.optional(),
      gap: z.union([z.number(), z.string()]).optional(),
      align: z.string().optional(),
      justify: z.string().optional(),
    }),
  },
  Stack: {
    description: 'Composable flex stack supporting vertical or horizontal layout.',
    props: z.object({
      children: CommonSchemas.ChildList.optional(),
      direction: z.enum(['vertical', 'horizontal']).optional(),
      gap: z.union([z.number(), z.string()]).optional(),
    }),
  },
  Heading: {
    description: 'Section or card heading rendered with display typography.',
    props: z.object({
      text: CommonSchemas.DynamicString.optional(),
      label: CommonSchemas.DynamicString.optional(),
      level: z.number().int().min(1).max(6).optional(),
    }),
  },
  Text: {
    description: 'Body or muted text line bound to literals or data model paths.',
    props: z.object({
      text: CommonSchemas.DynamicValue.optional(),
      value: CommonSchemas.DynamicValue.optional(),
      variant: z.string().optional(),
      muted: z.boolean().optional(),
    }),
  },
  Badge: {
    description: 'Compact pill indicator with optional semantic tone.',
    props: z.object({
      text: CommonSchemas.DynamicString.optional(),
      label: CommonSchemas.DynamicString.optional(),
      tone: z.string().optional(),
    }),
  },
  Metric: {
    description: 'Key metric readout with label, numeric/string value, and optional delta.',
    props: z.object({
      label: CommonSchemas.DynamicString.optional(),
      value: CommonSchemas.DynamicValue.optional(),
      delta: CommonSchemas.DynamicString.optional(),
      unit: CommonSchemas.DynamicString.optional(),
    }),
  },
  Progress: {
    description: 'Determinate progress bar with optional label.',
    props: z.object({
      value: CommonSchemas.DynamicNumber.optional(),
      max: CommonSchemas.DynamicNumber.optional(),
      label: CommonSchemas.DynamicString.optional(),
    }),
  },
  Button: {
    description: 'Interactive button dispatching an A2UI action event.',
    props: z.object({
      label: CommonSchemas.DynamicString.optional(),
      text: CommonSchemas.DynamicString.optional(),
      variant: z.string().optional(),
      disabled: CommonSchemas.DynamicBoolean.optional(),
      action: CommonSchemas.Action.optional(),
      actionName: z.string().optional(),
      context: z.record(z.unknown()).optional(),
    }),
  },
  TextField: {
    description: 'Single-line or multi-line text input with reactive A2UI data binding.',
    props: z.object({
      label: CommonSchemas.DynamicString.optional(),
      value: CommonSchemas.DynamicString.optional(),
      placeholder: CommonSchemas.DynamicString.optional(),
      multiline: z.boolean().optional(),
    }),
  },
  Checkbox: {
    description: 'Boolean checkbox control with reactive A2UI data binding and toggle event.',
    props: z.object({
      label: CommonSchemas.DynamicString.optional(),
      checked: CommonSchemas.DynamicBoolean.optional(),
      value: CommonSchemas.DynamicBoolean.optional(),
    }),
  },
  Slider: {
    description: 'Numeric range slider with live value readout and reactive A2UI binding.',
    props: z.object({
      label: CommonSchemas.DynamicString.optional(),
      value: CommonSchemas.DynamicNumber.optional(),
      min: z.number().optional(),
      max: z.number().optional(),
      step: z.number().optional(),
    }),
  },
  Divider: {
    description: 'Hairline horizontal separator with optional center label.',
    props: z.object({
      label: CommonSchemas.DynamicString.optional(),
    }),
  },
  Image: {
    description: 'Embedded image constrained to card bounds.',
    props: z.object({
      src: CommonSchemas.DynamicString.optional(),
      url: CommonSchemas.DynamicString.optional(),
      alt: CommonSchemas.DynamicString.optional(),
      caption: CommonSchemas.DynamicString.optional(),
    }),
  },
  DecisionCard: {
    description: 'Unified decision & proactive-next-step card with source citations and open DATA choices.',
    props: z.object({
      decisionId: z.string().optional(),
      title: CommonSchemas.DynamicString.optional(),
      summary: CommonSchemas.DynamicString.optional(),
      madeBy: CommonSchemas.DynamicString.optional(),
      workerId: z.string().optional(),
      rulePattern: z.string().optional(),
      status: CommonSchemas.DynamicString.optional(),
      chosenId: CommonSchemas.DynamicString.optional(),
      confidence: CommonSchemas.DynamicNumber.optional(),
      sourceRefs: z.array(SourceRefSchema).optional(),
      choices: z.array(DecisionChoiceSchema).optional(),
      children: CommonSchemas.ChildList.optional(),
    }),
  },
  SourceCitation: {
    description: 'Clickable provenance citation referencing a file, line, URL, or trace.',
    props: z.object({
      refId: z.string().optional(),
      label: CommonSchemas.DynamicString.optional(),
      title: CommonSchemas.DynamicString.optional(),
      path: CommonSchemas.DynamicString.optional(),
      url: CommonSchemas.DynamicString.optional(),
      excerpt: CommonSchemas.DynamicString.optional(),
      kind: z.string().optional(),
      line: z.union([z.number(), z.string()]).optional(),
    }),
  },
  DataTable: {
    description: 'Structured tabular data display.',
    props: z.object({
      caption: CommonSchemas.DynamicString.optional(),
      columns: z.array(TableColumnSchema).optional(),
      rows: z.array(z.union([z.array(z.unknown()), z.record(z.unknown())])).optional(),
      emptyText: CommonSchemas.DynamicString.optional(),
    }),
  },
  DiffView: {
    description: 'Unified or before/after code/text diff preview.',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      filename: CommonSchemas.DynamicString.optional(),
      before: CommonSchemas.DynamicString.optional(),
      after: CommonSchemas.DynamicString.optional(),
      unified: CommonSchemas.DynamicString.optional(),
      hunks: z.array(z.string()).optional(),
    }),
  },
  DraftPreview: {
    description: 'Outbound draft preview (message, email, PR comment, command) before approval.',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      channel: CommonSchemas.DynamicString.optional(),
      to: CommonSchemas.DynamicString.optional(),
      subject: CommonSchemas.DynamicString.optional(),
      body: CommonSchemas.DynamicString.optional(),
      status: CommonSchemas.DynamicString.optional(),
    }),
  },
  CodeBlock: {
    description: 'Monospace code block with language badge and copy button.',
    props: z.object({
      code: CommonSchemas.DynamicString.optional(),
      language: z.string().optional(),
      filename: CommonSchemas.DynamicString.optional(),
      copyable: z.boolean().optional(),
    }),
  },
  KeyValueList: {
    description: 'Compact key-value metadata grid.',
    props: z.object({
      items: z.array(KeyValueEntrySchema).optional(),
      entries: z.array(KeyValueEntrySchema).optional(),
    }),
  },
  ActionBar: {
    description: 'Horizontal action bar hosting buttons or open DATA action entries.',
    props: z.object({
      actions: z.array(ActionItemSchema).optional(),
      children: CommonSchemas.ChildList.optional(),
      align: z.string().optional(),
    }),
  },
  Alert: {
    description: 'Inline status callout banner (info, success, warning, error).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      message: CommonSchemas.DynamicString.optional(),
      text: CommonSchemas.DynamicString.optional(),
      severity: z.string().optional(),
      tone: z.string().optional(),
    }),
  },

  // ------------------------------------------------------------------
  // Screen Layer Realization Ledger Batch A (26 rich interactive kinds)
  // ------------------------------------------------------------------

  VideoEmbed: {
    description: 'Inline YouTube, Vimeo, X, or direct video link player (ledger:item:003).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      url: CommonSchemas.DynamicString.optional(),
      src: CommonSchemas.DynamicString.optional(),
      provider: z.string().optional(),
      startSeconds: z.number().optional(),
      poster: CommonSchemas.DynamicString.optional(),
      caption: CommonSchemas.DynamicString.optional(),
      autoplayInline: z.boolean().optional(),
    }),
  },

  SocialPostCard: {
    description: 'Live card for Tweet/X, Reddit, or Hacker News posts (ledger:item:004).',
    props: z.object({
      platform: z.enum(['x', 'twitter', 'reddit', 'hn', 'social']).optional(),
      title: CommonSchemas.DynamicString.optional(),
      author: CommonSchemas.DynamicString.optional(),
      handle: CommonSchemas.DynamicString.optional(),
      subreddit: CommonSchemas.DynamicString.optional(),
      domain: CommonSchemas.DynamicString.optional(),
      timestamp: CommonSchemas.DynamicString.optional(),
      body: CommonSchemas.DynamicString.optional(),
      text: CommonSchemas.DynamicString.optional(),
      url: CommonSchemas.DynamicString.optional(),
      likes: z.number().optional(),
      replies: z.number().optional(),
      reposts: z.number().optional(),
      points: z.number().optional(),
      tags: z.array(z.string()).optional(),
    }),
  },

  WebFrame: {
    description: 'Live clickable web page inside a sandboxed frame with address bar (ledger:item:005).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      url: CommonSchemas.DynamicString.optional(),
      src: CommonSchemas.DynamicString.optional(),
      height: z.number().optional(),
      allowNavigation: z.boolean().optional(),
    }),
  },

  AudioWaveform: {
    description: 'Playable audio clip with interactive scrubbable SVG waveform (ledger:item:009).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      src: CommonSchemas.DynamicString.optional(),
      url: CommonSchemas.DynamicString.optional(),
      durationSeconds: z.number().optional(),
      peaks: z.array(z.number()).optional(),
      caption: CommonSchemas.DynamicString.optional(),
    }),
  },

  VoiceLineBubble: {
    description: 'Actor voice line as a playable bubble with synced transcript (ledger:item:010).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      speaker: CommonSchemas.DynamicString.optional(),
      madeBy: CommonSchemas.DynamicString.optional(),
      voiceLabel: CommonSchemas.DynamicString.optional(),
      src: CommonSchemas.DynamicString.optional(),
      durationSeconds: z.number().optional(),
      transcript: CommonSchemas.DynamicString.optional(),
      segments: z
        .array(
          z.object({
            start: z.number().optional(),
            end: z.number().optional(),
            text: z.string(),
          }),
        )
        .optional(),
      peaks: z.array(z.number()).optional(),
    }),
  },

  FilePreview: {
    description: 'Multi-type file previewer for PDF pages, docs/markdown, sheets, and code (ledger:item:011).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      filename: CommonSchemas.DynamicString.optional(),
      fileKind: z.enum(['pdf', 'doc', 'markdown', 'sheet', 'code', 'text']).optional(),
      mime: z.string().optional(),
      sizeBytes: z.number().optional(),
      url: CommonSchemas.DynamicString.optional(),
      content: CommonSchemas.DynamicString.optional(),
      language: z.string().optional(),
      pages: z
        .array(
          z.object({
            page: z.number().optional(),
            label: z.string().optional(),
            text: z.string().optional(),
            imageUrl: z.string().optional(),
          }),
        )
        .optional(),
      columns: z.array(z.string()).optional(),
      rows: z.array(z.union([z.array(z.unknown()), z.record(z.unknown())])).optional(),
    }),
  },

  FileByteSlice: {
    description: 'Zero-copy byte-range slice viewer for a Files original (ledger:item:012).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      fileId: z.string().optional(),
      blake3: z.string().optional(),
      filename: CommonSchemas.DynamicString.optional(),
      byteStart: z.number().optional(),
      byteEnd: z.number().optional(),
      totalBytes: z.number().optional(),
      mime: z.string().optional(),
      excerpt: CommonSchemas.DynamicString.optional(),
      hexPreview: CommonSchemas.DynamicString.optional(),
      rangeStepBytes: z.number().optional(),
    }),
  },

  RunnableCode: {
    description: 'Split-pane runnable code block with live output beside it (ledger:item:013).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      filename: CommonSchemas.DynamicString.optional(),
      language: z.string().optional(),
      code: CommonSchemas.DynamicString.optional(),
      stdout: CommonSchemas.DynamicString.optional(),
      stderr: CommonSchemas.DynamicString.optional(),
      exitCode: z.number().optional(),
      durationMs: z.number().optional(),
      status: z.string().optional(),
      editable: z.boolean().optional(),
    }),
  },

  TerminalTail: {
    description: 'Live streaming terminal tail of a running job with search and level filters (ledger:item:014).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      jobId: z.string().optional(),
      command: CommonSchemas.DynamicString.optional(),
      status: z.string().optional(),
      lines: z
        .array(
          z.union([
            z.string(),
            z.object({
              ts: z.string().optional(),
              level: z.string().optional(),
              text: z.string(),
            }),
          ]),
        )
        .optional(),
      follow: z.boolean().optional(),
    }),
  },

  DataChart: {
    description: 'Pure-SVG interactive chart from live rows / SQL results (ledger:item:015).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      subtitle: CommonSchemas.DynamicString.optional(),
      chartType: z.enum(['bar', 'line', 'area', 'sparkline']).optional(),
      sql: CommonSchemas.DynamicString.optional(),
      xKey: z.string().optional(),
      yKey: z.string().optional(),
      unit: CommonSchemas.DynamicString.optional(),
      rows: z.array(z.record(z.unknown())).optional(),
      points: z
        .array(
          z.object({
            label: z.string(),
            value: z.number(),
            note: z.string().optional(),
          }),
        )
        .optional(),
    }),
  },

  EditableTable: {
    description: 'Sortable, filterable, in-place editable list/table card (ledger:item:016).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      caption: CommonSchemas.DynamicString.optional(),
      columns: z
        .array(
          z.union([
            z.string(),
            z.object({
              key: z.string(),
              label: z.string().optional(),
              editable: z.boolean().optional(),
              sortable: z.boolean().optional(),
              align: z.string().optional(),
            }),
          ]),
        )
        .optional(),
      rows: z.array(z.record(z.unknown())).optional(),
      allowAddRow: z.boolean().optional(),
    }),
  },

  PinMap: {
    description: 'Interactive vector coordinate map with zoom, pan, and clickable pins (ledger:item:017).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      regionLabel: CommonSchemas.DynamicString.optional(),
      pins: z
        .array(
          z.object({
            id: z.string().optional(),
            label: z.string(),
            lat: z.number(),
            lng: z.number(),
            note: z.string().optional(),
            tone: z.string().optional(),
          }),
        )
        .optional(),
    }),
  },

  SvgEditor: {
    description: 'Editable sanitized SVG vector canvas with source and stroke controls (ledger:item:020).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      svg: CommonSchemas.DynamicString.optional(),
      viewBox: z.string().optional(),
      editable: z.boolean().optional(),
    }),
  },

  StickyNote: {
    description: 'Editable sticky note with written or spoken provenance and semantic tone (ledger:item:023).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      text: CommonSchemas.DynamicString.optional(),
      content: CommonSchemas.DynamicString.optional(),
      sourceMode: z.enum(['written', 'spoken']).optional(),
      madeBy: CommonSchemas.DynamicString.optional(),
      tone: z.string().optional(),
      tags: z.array(z.string()).optional(),
      pinned: z.boolean().optional(),
    }),
  },

  TimerCard: {
    description: 'Live countdown timer and stopwatch with laps and controls (ledger:item:024).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      mode: z.enum(['countdown', 'stopwatch']).optional(),
      durationSeconds: z.number().optional(),
      initialElapsedSeconds: z.number().optional(),
      autoStart: z.boolean().optional(),
      label: CommonSchemas.DynamicString.optional(),
    }),
  },

  LiveCounter: {
    description: 'Live KPI counter (views, money, tasks done) with target bar and sparkline (ledger:item:025).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      label: CommonSchemas.DynamicString.optional(),
      value: CommonSchemas.DynamicNumber.optional(),
      previousValue: z.number().optional(),
      format: z.enum(['number', 'currency', 'percent', 'compact']).optional(),
      currency: z.string().optional(),
      unit: CommonSchemas.DynamicString.optional(),
      delta: CommonSchemas.DynamicString.optional(),
      target: z.number().optional(),
      history: z.array(z.number()).optional(),
      adjustable: z.boolean().optional(),
    }),
  },

  CalendarSlice: {
    description: 'Time-blocked day/agenda calendar slice with event details (ledger:item:026).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      dateLabel: CommonSchemas.DynamicString.optional(),
      timezone: z.string().optional(),
      events: z
        .array(
          z.object({
            id: z.string().optional(),
            title: z.string(),
            start: z.string(),
            end: z.string().optional(),
            location: z.string().optional(),
            status: z.string().optional(),
            tone: z.string().optional(),
            actor: z.string().optional(),
          }),
        )
        .optional(),
    }),
  },

  CalendarTaskCard: {
    description: 'Interactive task card linked to Calendar Tasks with status and checklist (ledger:item:027).',
    props: z.object({
      taskId: z.string().optional(),
      title: CommonSchemas.DynamicString.optional(),
      status: CommonSchemas.DynamicString.optional(),
      priority: z.string().optional(),
      assignee: CommonSchemas.DynamicString.optional(),
      due: CommonSchemas.DynamicString.optional(),
      notes: CommonSchemas.DynamicString.optional(),
      evidence: CommonSchemas.DynamicString.optional(),
      checklist: z
        .array(
          z.object({
            id: z.string().optional(),
            label: z.string(),
            done: z.boolean().optional(),
          }),
        )
        .optional(),
    }),
  },

  WorkflowRunCard: {
    description: 'Live workflow run card displaying ordered steps, active step, and controls (ledger:item:028).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      workflowName: CommonSchemas.DynamicString.optional(),
      runId: z.string().optional(),
      status: CommonSchemas.DynamicString.optional(),
      madeBy: CommonSchemas.DynamicString.optional(),
      elapsedMs: z.number().optional(),
      steps: z
        .array(
          z.object({
            id: z.string().optional(),
            label: z.string(),
            status: z.string(),
            durationMs: z.number().optional(),
            detail: z.string().optional(),
          }),
        )
        .optional(),
    }),
  },

  DiffCard: {
    description: 'Interactive before/after code or text diff card with unified/split view toggle (ledger:item:029).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      filename: CommonSchemas.DynamicString.optional(),
      before: CommonSchemas.DynamicString.optional(),
      after: CommonSchemas.DynamicString.optional(),
      beforeLabel: CommonSchemas.DynamicString.optional(),
      afterLabel: CommonSchemas.DynamicString.optional(),
      viewMode: z.enum(['unified', 'split']).optional(),
    }),
  },

  ImageCompareSlider: {
    description: 'Before/after visual image comparison slider with clip-path scrub (ledger:item:030).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      beforeSrc: CommonSchemas.DynamicString.optional(),
      afterSrc: CommonSchemas.DynamicString.optional(),
      beforeLabel: CommonSchemas.DynamicString.optional(),
      afterLabel: CommonSchemas.DynamicString.optional(),
      initialPosition: z.number().optional(),
    }),
  },

  VideoCompare: {
    description:
      'Side-by-side contact-synced video comparison wrapping compare-two-movements-side-by-side with shared scrub bar and dual video-frame ink overlays (ledger:use:001).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      pairId: z.string().optional(),
      caption: CommonSchemas.DynamicString.optional(),
      fps: z.number().optional(),
      durationSeconds: z.number().optional(),
      initialDeltaSeconds: z.number().optional(),
      left: z
        .object({
          label: z.string().optional(),
          src: z.string().optional(),
          video: z.string().optional(),
          contactSeconds: z.number().optional(),
          start_s: z.number().optional(),
          mediaId: z.string().optional(),
        })
        .optional(),
      right: z
        .object({
          label: z.string().optional(),
          src: z.string().optional(),
          video: z.string().optional(),
          contactSeconds: z.number().optional(),
          start_s: z.number().optional(),
          mediaId: z.string().optional(),
        })
        .optional(),
      annotations: z
        .object({
          left: z
            .array(
              z.object({
                id: z.string().optional(),
                space: z.string().optional(),
                media_id: z.string().optional(),
                time_ms: z.number().optional(),
                frame_index: z.number().optional(),
                label: z.string().optional(),
                box: z.object({
                  x: z.number(),
                  y: z.number(),
                  width: z.number(),
                  height: z.number(),
                }),
              }),
            )
            .optional(),
          right: z
            .array(
              z.object({
                id: z.string().optional(),
                space: z.string().optional(),
                media_id: z.string().optional(),
                time_ms: z.number().optional(),
                frame_index: z.number().optional(),
                label: z.string().optional(),
                box: z.object({
                  x: z.number(),
                  y: z.number(),
                  width: z.number(),
                  height: z.number(),
                }),
              }),
            )
            .optional(),
        })
        .optional(),
    }),
  },

  SearchResultCard: {
    description: 'Web search result synthesis card with clickable ranked sources (ledger:item:035).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      query: CommonSchemas.DynamicString.optional(),
      summary: CommonSchemas.DynamicString.optional(),
      results: z
        .array(
          z.object({
            title: z.string(),
            url: z.string(),
            snippet: z.string().optional(),
            domain: z.string().optional(),
            publishedAt: z.string().optional(),
          }),
        )
        .optional(),
    }),
  },

  QrHandoffCard: {
    description: 'Scannable SVG QR code card opening an item on a phone (ledger:item:036).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      url: CommonSchemas.DynamicString.optional(),
      itemRef: z.string().optional(),
      caption: CommonSchemas.DynamicString.optional(),
    }),
  },

  EquationCard: {
    description: 'Live MathML equation renderer with inline LaTeX expression editor (ledger:item:039).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      expression: CommonSchemas.DynamicString.optional(),
      latex: CommonSchemas.DynamicString.optional(),
      caption: CommonSchemas.DynamicString.optional(),
      editable: z.boolean().optional(),
    }),
  },

  LiveQueryCard: {
    description: 'Self-refreshing live query item displaying rows and refresh cadence (ledger:item:098).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      query: CommonSchemas.DynamicString.optional(),
      database: CommonSchemas.DynamicString.optional(),
      refreshIntervalSeconds: z.number().optional(),
      lastRefreshedAt: CommonSchemas.DynamicString.optional(),
      status: z.string().optional(),
      columns: z.array(z.string()).optional(),
      rows: z.array(z.record(z.unknown())).optional(),
    }),
  },

  ToolActionButton: {
    description: 'Interactive item button that runs a named tool or workflow with parameters (ledger:item:099).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      label: CommonSchemas.DynamicString.optional(),
      description: CommonSchemas.DynamicString.optional(),
      toolName: CommonSchemas.DynamicString.optional(),
      workflowName: CommonSchemas.DynamicString.optional(),
      status: CommonSchemas.DynamicString.optional(),
      lastOutput: CommonSchemas.DynamicString.optional(),
      params: z
        .array(
          z.object({
            key: z.string(),
            label: z.string().optional(),
            value: z.union([z.string(), z.number(), z.boolean()]).optional(),
            placeholder: z.string().optional(),
          }),
        )
        .optional(),
    }),
  },

  Model3DViewer: {
    description: 'Interactive rotatable 3D model viewer for glTF/USDZ assets and custom meshes (ledger:item:018).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      src: CommonSchemas.DynamicString.optional(),
      format: z.string().optional(),
      yawDeg: z.number().optional(),
      pitchDeg: z.number().optional(),
      zoom: z.number().optional(),
      wireframe: z.boolean().optional(),
      vertices: z.array(z.array(z.number())).optional(),
      faces: z.array(z.array(z.number())).optional(),
    }),
  },

  IsometricScene: {
    description: 'Interactive 2:1 isometric tile and block scene renderer (ledger:item:019).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      gridSize: z.number().optional(),
      rotationQuarter: z.number().optional(),
      tiles: z
        .array(
          z.object({
            id: z.string().optional(),
            x: z.number(),
            y: z.number(),
            z: z.number().optional(),
            height: z.number().optional(),
            label: z.string().optional(),
          }),
        )
        .optional(),
    }),
  },

  AnimatedMediaCard: {
    description: 'GIF and native Lottie JSON animation player with frame controls (ledger:item:021).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      mediaType: z.string().optional(),
      src: CommonSchemas.DynamicString.optional(),
      autoplay: z.boolean().optional(),
      loop: z.boolean().optional(),
      lottie: z.record(z.unknown()).optional(),
    }),
  },

  ActorCharacter: {
    description: 'Expressive actor-agnostic character that walks, points, and reacts on the layer (ledger:item:022).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      actorId: z.string().optional(),
      name: CommonSchemas.DynamicString.optional(),
      state: z.string().optional(),
      facing: z.string().optional(),
      expression: z.string().optional(),
      speech: CommonSchemas.DynamicString.optional(),
      pointTarget: z.record(z.unknown()).optional(),
    }),
  },

  PoseSkeletonOverlay: {
    description: 'Video player with synchronized pose skeleton and joint angle overlays (ledger:item:032).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      src: CommonSchemas.DynamicString.optional(),
      currentTimeSec: z.number().optional(),
      showSkeleton: z.boolean().optional(),
      showAngles: z.boolean().optional(),
      keyframes: z.array(z.record(z.unknown())).optional(),
    }),
  },

  MusicBedCard: {
    description: 'Generated music bed (ACE-Step) item with BPM, key, stem toggles, and synth preview (ledger:item:033).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      prompt: CommonSchemas.DynamicString.optional(),
      bpm: z.number().optional(),
      musicalKey: z.string().optional(),
      durationSec: z.number().optional(),
      src: CommonSchemas.DynamicString.optional(),
      stems: z.array(z.string()).optional(),
      waveform: z.array(z.number()).optional(),
    }),
  },

  ReactionBurst: {
    description: 'Interactive emoji and reaction burst emitter card (ledger:item:037).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      emoji: z.string().optional(),
      count: z.number().optional(),
      palette: z.array(z.string()).optional(),
      bursts: z.array(z.record(z.unknown())).optional(),
    }),
  },

  LiveCameraCard: {
    description: 'Live camera view (face or room) as a placed layer item with mirror and snapshot (ledger:item:040).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      source: z.string().optional(),
      mirrored: z.boolean().optional(),
      active: z.boolean().optional(),
      poster: CommonSchemas.DynamicString.optional(),
    }),
  },

  ActionPreviewCard: {
    description: 'Pre-action click/act target preview showing exact coordinates, actor, verb, and confirm/cancel controls before execution (ledger:use:081).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      previewId: z.string().optional(),
      actorId: z.string().optional(),
      actionVerb: z.string().optional(),
      targetX: z.number().optional(),
      targetY: z.number().optional(),
      targetLabel: CommonSchemas.DynamicString.optional(),
      status: z.string().optional(),
      reason: CommonSchemas.DynamicString.optional(),
      countdownMs: z.number().optional(),
    }),
  },

  SafetyRefusalCard: {
    description: 'Displays a safety-refused action with its exact verbatim refusal words and policy rule id (ledger:use:083).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      refusalWords: CommonSchemas.DynamicString.optional(),
      attemptedAction: CommonSchemas.DynamicString.optional(),
      ruleId: z.string().optional(),
      actorId: z.string().optional(),
      refusedAt: z.string().optional(),
    }),
  },

  KillSwitchCard: {
    description: 'Large interactive emergency stop kill switch item placed on the layer (ledger:use:084).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      engaged: z.boolean().optional(),
      engagedBy: z.string().nullable().optional(),
      engagedAt: z.string().nullable().optional(),
      reason: CommonSchemas.DynamicString.optional(),
      haltedCount: z.number().optional(),
      label: CommonSchemas.DynamicString.optional(),
    }),
  },

  PrivacyMaskRect: {
    description: 'Private screen region mask that redacts underlying items on AI layer views (ledger:use:089).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      label: CommonSchemas.DynamicString.optional(),
      active: z.boolean().optional(),
      maskedForRoles: z.array(z.string()).optional(),
      madeBy: z.string().optional(),
    }),
  },

  BoardGameCard: {
    description: 'Playable Tic-Tac-Toe or Chess match against an AI directly on the layer (ledger:use:097).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      gameType: z.string().optional(),
      board: z.array(z.unknown()).optional(),
      turn: z.string().optional(),
      status: z.string().optional(),
      winner: z.string().nullable().optional(),
      humanActor: z.string().optional(),
      aiActor: z.string().optional(),
      moves: z.array(z.record(z.unknown())).optional(),
    }),
  },

  BrollOrderCard: {
    description: 'Ordered B-roll sequence rail with slot reordering, duration summary, and cut list sync (ledger:use:003).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      sequenceId: z.string().optional(),
      clips: z.array(z.record(z.unknown())).optional(),
      totalDurationS: z.number().optional(),
    }),
  },

  CutFixCard: {
    description: 'Circled video frame defect fix proposal with timestamp, crop bbox, edit op, and apply action (ledger:use:004).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      fixId: z.string().optional(),
      clipItemId: z.string().optional(),
      timeS: z.number().optional(),
      bbox: z.record(z.unknown()).optional(),
      operation: z.string().optional(),
      instruction: CommonSchemas.DynamicString.optional(),
      summary: CommonSchemas.DynamicString.optional(),
      status: z.string().optional(),
    }),
  },

  FormatReferenceCard: {
    description: 'Saved social/Instagram format template pinned beside a draft with beats and guardrails (ledger:use:005).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      formatId: z.string().optional(),
      name: CommonSchemas.DynamicString.optional(),
      surface: z.string().optional(),
      aspectRatio: z.string().optional(),
      beats: z.array(z.string()).optional(),
      rules: z.array(z.string()).optional(),
      draftItemId: z.string().nullable().optional(),
    }),
  },

  ThumbnailVariantCard: {
    description: 'Live interactive thumbnail layout variant with editable headline, focal preview, and winner pick (ledger:use:007).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      variantId: z.string().optional(),
      headline: CommonSchemas.DynamicString.optional(),
      subline: CommonSchemas.DynamicString.optional(),
      badge: CommonSchemas.DynamicString.optional(),
      layout: z.string().optional(),
      imageUrl: z.string().optional(),
      ctrScore: z.number().optional(),
      selected: z.boolean().optional(),
    }),
  },

  TimedCaptionsClipCard: {
    description: 'Video clip player/scrubber with live synced caption overlay and clickable timed cue list (ledger:use:009).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      clipSrc: z.string().optional(),
      durationS: z.number().optional(),
      currentTimeS: z.number().optional(),
      cues: z.array(z.record(z.unknown())).optional(),
    }),
  },

  BuilderTaskLaneCard: {
    description: 'Live task swimlane grouped by builder (human or AI) with status counts and task rows (ledger:use:015).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      boardId: z.string().optional(),
      builder: z.string().optional(),
      tasks: z.array(z.record(z.unknown())).optional(),
      doneCount: z.number().optional(),
      totalCount: z.number().optional(),
    }),
  },

  MarketplaceListingCard: {
    description: 'Marketplace listing preview with rubric breakdown, grade, and publish/revise verdict controls (ledger:use:062).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      listingId: z.string().optional(),
      seller: z.string().optional(),
      category: z.string().optional(),
      priceLabel: z.string().optional(),
      summary: CommonSchemas.DynamicString.optional(),
      ctaLabel: z.string().optional(),
      score: z.number().optional(),
      grade: z.string().optional(),
      verdict: z.string().optional(),
      breakdown: z.array(z.record(z.unknown())).optional(),
      findings: z.array(z.string()).optional(),
    }),
  },

  PricingVariantCard: {
    description: 'Pricing page A/B variant showing tiers, conversion/ARPU metrics, and winner selection (ledger:use:063).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      variantKey: z.string().optional(),
      headline: CommonSchemas.DynamicString.optional(),
      tiers: z.array(z.record(z.unknown())).optional(),
      conversionRatePct: z.number().optional(),
      arpuUsd: z.number().optional(),
      isLeader: z.boolean().optional(),
    }),
  },

  AdDraftCard: {
    description: 'Ad creative draft scored by a model against copy/hook rubrics with flags and CTA preview (ledger:use:064).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      draftId: z.string().optional(),
      channel: z.string().optional(),
      headline: CommonSchemas.DynamicString.optional(),
      primaryText: CommonSchemas.DynamicString.optional(),
      cta: CommonSchemas.DynamicString.optional(),
      score: z.number().optional(),
      scorerModel: z.string().optional(),
      subscores: z.record(z.unknown()).optional(),
      flags: z.array(z.string()).optional(),
    }),
  },

  ContentCalendarBoardCard: {
    description: 'Draggable content calendar board organized into day columns with scheduled posts (ledger:use:065).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      calendarId: z.string().optional(),
      dates: z.array(z.string()).optional(),
      columns: z.record(z.array(z.record(z.unknown()))).optional(),
    }),
  },

  LeadCard: {
    description: 'CRM lead card pinned with stage, deal value, and latest inbound/outbound message (ledger:use:067).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      leadId: z.string().optional(),
      name: CommonSchemas.DynamicString.optional(),
      company: CommonSchemas.DynamicString.optional(),
      stage: z.string().optional(),
      dealValueUsd: z.number().optional(),
      channel: z.string().optional(),
      latestMessage: z.record(z.unknown()).optional(),
      messages: z.array(z.record(z.unknown())).optional(),
    }),
  },

  ContractReviewCard: {
    description: 'Contract clause viewer with AI-highlighted risky clauses, severity badges, and suggested redlines (ledger:use:068).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      contractId: z.string().optional(),
      riskScore: z.number().optional(),
      highRiskCount: z.number().optional(),
      clauses: z.array(z.record(z.unknown())).optional(),
    }),
  },

  CandidateCard: {
    description: 'Hiring candidate scorecard with stage controls and timestamped interview clips (ledger:use:069).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      candidateId: z.string().optional(),
      name: CommonSchemas.DynamicString.optional(),
      role: CommonSchemas.DynamicString.optional(),
      stage: z.string().optional(),
      score: z.number().optional(),
      summary: CommonSchemas.DynamicString.optional(),
      clips: z.array(z.record(z.unknown())).optional(),
    }),
  },

  BookkeepingMatchCard: {
    description: 'Receipt-to-bank-row reconciliation card showing matched/unmatched status and confirm action (ledger:use:070).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      reconciliationId: z.string().optional(),
      matchedCount: z.number().optional(),
      unmatchedCount: z.number().optional(),
      totalMatchedUsd: z.number().optional(),
      matches: z.array(z.record(z.unknown())).optional(),
    }),
  },

  ArticleAnnotatorCard: {
    description: 'Live article reader with inline highlights and margin annotations per paragraph (ledger:use:021).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      articleId: z.string().optional(),
      url: z.string().optional(),
      paragraphs: z.array(z.string()).optional(),
      annotations: z.array(z.record(z.unknown())).optional(),
    }),
  },

  LanguageStudyCard: {
    description: 'Dual-language live captions and interactive vocabulary word cards (ledger:use:022).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      sessionId: z.string().optional(),
      targetLanguage: z.string().optional(),
      nativeLanguage: z.string().optional(),
      captions: z.array(z.record(z.unknown())).optional(),
      words: z.array(z.record(z.unknown())).optional(),
    }),
  },

  MathStepBoardCard: {
    description: 'Voice-driven step-by-step math equation derivation board with rule labels (ledger:use:023).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      sessionId: z.string().optional(),
      problemSpoken: CommonSchemas.DynamicString.optional(),
      problemEquation: CommonSchemas.DynamicString.optional(),
      steps: z.array(z.record(z.unknown())).optional(),
    }),
  },

  LectureKeypointsCard: {
    description: 'Paused video lecture key-points stack with clickable timestamps and concept tags (ledger:use:024).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      lectureId: z.string().optional(),
      videoItemId: z.string().optional(),
      pausedAtS: z.number().optional(),
      keyPoints: z.array(z.record(z.unknown())).optional(),
    }),
  },

  BookCompanionCard: {
    description: 'Book page companion displaying chapter excerpt, pinned characters, and margin notes (ledger:use:025).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      bookId: z.string().optional(),
      chapter: z.string().optional(),
      pageNumber: z.number().optional(),
      excerpt: CommonSchemas.DynamicString.optional(),
      characters: z.array(z.record(z.unknown())).optional(),
      notes: z.array(z.record(z.unknown())).optional(),
    }),
  },

  CodeArrowExplainerCard: {
    description: 'Line-numbered code walkthrough with visual arrow callouts to each explained line (ledger:use:026).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      explainerId: z.string().optional(),
      filename: z.string().optional(),
      language: z.string().optional(),
      lines: z.array(z.string()).optional(),
      arrows: z.array(z.record(z.unknown())).optional(),
    }),
  },

  SwingPoseCard: {
    description: 'Tennis swing pose skeleton SVG overlay with measured joint angles and coaching cues (ledger:use:027).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      swingId: z.string().optional(),
      stroke: z.string().optional(),
      phase: z.string().optional(),
      videoUrl: z.string().optional(),
      joints: z.record(z.record(z.number())).optional(),
      bones: z.array(z.array(z.string())).optional(),
      angles: z.array(z.record(z.unknown())).optional(),
      cues: z.array(z.record(z.unknown())).optional(),
    }),
  },

  HistoryTimelineCard: {
    description: 'Chronological historical timeline with placed images and geographic coordinates (ledger:use:028).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      timelineId: z.string().optional(),
      events: z.array(z.record(z.unknown())).optional(),
    }),
  },

  FlashcardDeckCard: {
    description: 'Interactive flip-card study deck generated from user notes with spaced-repetition rating buttons (ledger:use:029).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      deckId: z.string().optional(),
      cards: z.array(z.record(z.unknown())).optional(),
      activeIndex: z.number().optional(),
    }),
  },

  HomeworkHintCard: {
    description: 'Socratic homework coach with drawn diagram hints that strictly withholds the final answer (ledger:use:030).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      sessionId: z.string().optional(),
      subject: z.string().optional(),
      problem: CommonSchemas.DynamicString.optional(),
      answerWithheld: z.boolean().optional(),
      revealedLevel: z.number().optional(),
      hints: z.array(z.record(z.unknown())).optional(),
    }),
  },

  TripPlannerCard: {
    description: 'Unified trip board combining route stops, flight choices, hotel picks, and total cost (ledger:use:031).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      tripId: z.string().optional(),
      destination: z.string().optional(),
      dates: z.string().optional(),
      stops: z.array(z.record(z.unknown())).optional(),
      flights: z.array(z.record(z.unknown())).optional(),
      hotels: z.array(z.record(z.unknown())).optional(),
      estimatedTotalUsd: z.number().optional(),
    }),
  },

  ProductCompareCard: {
    description: 'Side-by-side 3-product shopping comparison grid with spec matrix and best-value badges (ledger:use:032).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      compareId: z.string().optional(),
      products: z.array(z.record(z.unknown())).optional(),
      specKeys: z.array(z.string()).optional(),
      bestValueId: z.string().nullable().optional(),
      topRatedId: z.string().nullable().optional(),
    }),
  },

  RecipeStepsCard: {
    description: 'Interactive cooking recipe checklist with per-step countdown timer badges (ledger:use:033).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      recipeId: z.string().optional(),
      servings: z.number().optional(),
      steps: z.array(z.record(z.unknown())).optional(),
    }),
  },

  BudgetAccountsCard: {
    description: 'Live personal account counters, net worth summary, and category budget progress bars (ledger:use:034).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      netWorthUsd: z.number().optional(),
      totalSpentUsd: z.number().optional(),
      totalLimitUsd: z.number().optional(),
      accounts: z.array(z.record(z.unknown())).optional(),
      budgets: z.array(z.record(z.unknown())).optional(),
    }),
  },

  MeetingScheduleCard: {
    description: 'Draggable day calendar schedule showing snapped meeting slots and overlap conflicts (ledger:use:035).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      scheduleId: z.string().optional(),
      date: z.string().optional(),
      meetings: z.array(z.record(z.unknown())).optional(),
      conflicts: z.array(z.array(z.string())).optional(),
    }),
  },

  PhotoMomentCard: {
    description: 'AI-found photo moment card with match score, metadata tags, and runner-up picks (ledger:use:036).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      query: z.string().optional(),
      photoId: z.string().optional(),
      src: z.string().optional(),
      date: z.string().optional(),
      location: z.string().optional(),
      caption: CommonSchemas.DynamicString.optional(),
      people: z.array(z.string()).optional(),
      tags: z.array(z.string()).optional(),
      matchScore: z.number().optional(),
      matchedTerms: z.array(z.string()).optional(),
      runnersUp: z.array(z.record(z.unknown())).optional(),
    }),
  },

  RoomLayoutCard: {
    description: 'Scaled SVG floorplan canvas with placed furniture footprints and overlap warnings (ledger:use:037).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      layoutId: z.string().optional(),
      roomName: z.string().optional(),
      widthFt: z.number().optional(),
      depthFt: z.number().optional(),
      furniture: z.array(z.record(z.unknown())).optional(),
      overlaps: z.array(z.record(z.unknown())).optional(),
      outOfBounds: z.array(z.string()).optional(),
      coveragePct: z.number().optional(),
    }),
  },

  HealthMetricsCard: {
    description: 'Sleep duration and training load SVG charts with rolling averages and readiness score (ledger:use:038).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      healthId: z.string().optional(),
      days: z.array(z.record(z.unknown())).optional(),
      avgSleepHours: z.number().optional(),
      sleepGoalHours: z.number().optional(),
      totalTrainingMin: z.number().optional(),
      trainingGoalMin: z.number().optional(),
      readinessScore: z.number().optional(),
    }),
  },

  MessageReplyApprovalCard: {
    description: 'Incoming message paired with an editable AI draft reply gated by explicit human approval (ledger:use:039).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      draftId: z.string().optional(),
      sender: z.string().optional(),
      channel: z.string().optional(),
      incomingText: CommonSchemas.DynamicString.optional(),
      draftReply: CommonSchemas.DynamicString.optional(),
      status: z.string().optional(),
      sent: z.boolean().optional(),
    }),
  },

  ContextualReminderCard: {
    description: 'Context-triggered sticky reminder card showing why it surfaced now with done/snooze controls (ledger:use:040).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      reminderId: z.string().optional(),
      text: CommonSchemas.DynamicString.optional(),
      triggerKind: z.string().optional(),
      triggerValue: z.string().optional(),
      triggeredReason: z.string().optional(),
      status: z.string().optional(),
    }),
  },

  MeetingNotesBoardCard: {
    description: 'Shared meeting notes on one layer tagged by author with per-author filter pills (ledger:use:041).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      meetingId: z.string().optional(),
      authors: z.array(z.string()).optional(),
      notes: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  RemoteCoachingCard: {
    description: 'Remote screen coaching session card showing coach/client details and addressed callout cues (ledger:use:042).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      sessionId: z.string().optional(),
      coachName: z.string().optional(),
      clientName: z.string().optional(),
      clientLayerPath: z.string().optional(),
      cues: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  ClassroomBroadcastCard: {
    description: 'Teacher drawing canvas fanned out simultaneously across student screen layers with live SVG preview (ledger:use:043).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      classroomId: z.string().optional(),
      teacher: z.string().optional(),
      studentCount: z.number().optional(),
      students: z.array(z.string()).optional(),
      strokes: z.array(z.record(z.string(), z.unknown())).optional(),
      lastFanoutCount: z.number().optional(),
    }),
  },

  SupportSpotlightCard: {
    description: 'Customer support spotlight guide pointing at the exact target button without remote clicking (ledger:use:044).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      ticketId: z.string().optional(),
      agentName: z.string().optional(),
      customerName: z.string().optional(),
      allowRemoteClick: z.boolean().optional(),
      currentStepIndex: z.number().optional(),
      steps: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  RemotePhoneHelperCard: {
    description: 'Large-print remote phone walkthrough helper with numbered tap beacons for parents (ledger:use:045).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      sessionId: z.string().optional(),
      parentName: z.string().optional(),
      helperName: z.string().optional(),
      goal: z.string().optional(),
      largePrint: z.boolean().optional(),
      activeStep: z.number().optional(),
      steps: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  TeamBrainstormCard: {
    description: 'Shared team brainstorm where people and AIs add ideas and vote live on a sorted leaderboard (ledger:use:046).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      boardId: z.string().optional(),
      prompt: z.string().optional(),
      ideas: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  SalesDemoDeckCard: {
    description: 'Interactive sales pitch deck paired with live pinned KPI telemetry counters (ledger:use:047).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      demoId: z.string().optional(),
      activeSlide: z.number().optional(),
      slides: z.array(z.record(z.string(), z.unknown())).optional(),
      metrics: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  InterviewTimelineCard: {
    description: 'Interview live notes and chronological Q&A answer timeline with signal tags (ledger:use:048).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      interviewId: z.string().optional(),
      candidateName: z.string().optional(),
      role: z.string().optional(),
      entries: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  CoeditDocumentCard: {
    description: 'Shared document editor displaying unified visible cursors from both people and AIs (ledger:use:049).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      docId: z.string().optional(),
      revision: z.number().optional(),
      lines: z.array(z.string()).optional(),
      cursors: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  SharedLayerShowcaseCard: {
    description: 'Show-and-tell share card for publishing one layer by link with scope, counts and view counter (ledger:use:050).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      token: z.string().optional(),
      shareUrl: z.string().optional(),
      sourceLayerPath: z.string().optional(),
      scope: z.string().optional(),
      itemCount: z.number().optional(),
      markCount: z.number().optional(),
      views: z.number().optional(),
      previewTitles: z.array(z.string()).optional(),
    }),
  },

  ApiDocsExplainerCard: {
    description: 'Inline API endpoint explainer overlay with parameter annotations, curl snippet and try-it preview (ledger:use:018).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      docId: z.string().optional(),
      method: z.string().optional(),
      endpoint: z.string().optional(),
      docsUrl: z.string().optional(),
      summary: z.string().optional(),
      params: z.array(z.record(z.string(), z.unknown())).optional(),
      sampleRequest: z.record(z.string(), z.unknown()).optional(),
      sampleResponse: z.record(z.string(), z.unknown()).optional(),
      curlSnippet: z.string().optional(),
      tryCount: z.number().optional(),
      lastStatus: z.number().optional(),
    }),
  },

  DesignReviewPinsCard: {
    description: 'Figma frame design review card with numbered spatial comment pins and resolution controls (ledger:use:019).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      reviewId: z.string().optional(),
      frameName: z.string().optional(),
      figmaUrl: z.string().optional(),
      openCount: z.number().optional(),
      comments: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  PairCodeEditorCard: {
    description: 'Pair programming code buffer with two or more live actor cursors and edited-line highlights (ledger:use:020).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      sessionId: z.string().optional(),
      filename: z.string().optional(),
      language: z.string().optional(),
      revision: z.number().optional(),
      lines: z.array(z.string()).optional(),
      cursors: z.array(z.record(z.string(), z.unknown())).optional(),
      editedLines: z.array(z.number()).optional(),
    }),
  },

  VoicePointerAssistCard: {
    description: 'Motor-accessibility voice plus finger-pointer control card replacing mouse input (ledger:use:072).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      sessionId: z.string().optional(),
      pointer: z.record(z.string(), z.unknown()).optional(),
      dwellMs: z.number().optional(),
      lastAction: z.string().optional(),
      commands: z.array(z.record(z.string(), z.unknown())).optional(),
      history: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  GuidedTapBeaconCard: {
    description: 'High-clarity one-step-at-a-time AI tap guide designed for older users (ledger:use:075).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      guideId: z.string().optional(),
      oneStepAtATime: z.boolean().optional(),
      largeTargetPx: z.number().optional(),
      currentIndex: z.number().optional(),
      steps: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  KidsCharacterGuideCard: {
    description: 'Friendly character-led step-by-step quest guide with star rewards for kids (ledger:use:077).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      guideId: z.string().optional(),
      characterId: z.string().optional(),
      characterName: z.string().optional(),
      characterBadge: z.string().optional(),
      cheerMessage: z.string().optional(),
      starsEarned: z.number().optional(),
      currentIndex: z.number().optional(),
      steps: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  LiveTranslatedSubtitlesCard: {
    description: 'Live translated subtitle overlay attached to any video item on the layer (ledger:use:078).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      subId: z.string().optional(),
      videoItemId: z.string().optional(),
      sourceLang: z.string().optional(),
      targetLang: z.string().optional(),
      availableLanguages: z.array(z.record(z.string(), z.unknown())).optional(),
      cues: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  SignLanguageOverlayCard: {
    description: 'Camera item paired with recognised sign-language glosses, confidence badges and live transcript (ledger:use:079).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      overlayId: z.string().optional(),
      cameraLabel: z.string().optional(),
      signerName: z.string().optional(),
      recognisedSigns: z.array(z.record(z.string(), z.unknown())).optional(),
      transcript: z.string().optional(),
      latestSign: z.record(z.string(), z.unknown()).nullable().optional(),
    }),
  },

  WatchBuilderStreamCard: {
    description: 'Public "Watch Lisa Build It" live build stream page card with viewer count and live step feed (ledger:use:094).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      streamId: z.string().optional(),
      builderName: z.string().optional(),
      projectTitle: z.string().optional(),
      public: z.boolean().optional(),
      publicUrl: z.string().optional(),
      status: z.string().optional(),
      viewers: z.number().optional(),
      events: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  ViralTweetRebuilderCard: {
    description: 'One-click live demo mode rebuilding a viral tweet stage by stage on screen with zero global input (ledger:use:096).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      demoId: z.string().optional(),
      tweetAuthor: z.string().optional(),
      tweetText: z.string().optional(),
      tweetUrl: z.string().optional(),
      globalInput: z.boolean().optional(),
      currentStage: z.number().optional(),
      stages: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  PhoneToMacRelayCard: {
    description: 'Point on the phone and relay the mapped coordinate and action onto the Mac layer (ledger:use:051).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      relayId: z.string().optional(),
      phoneName: z.string().optional(),
      macName: z.string().optional(),
      macLayerPath: z.string().optional(),
      viewportWidth: z.number().optional(),
      viewportHeight: z.number().optional(),
      events: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  MacToPhoneMirrorCard: {
    description: 'Point on the Mac inside an iPhone Mirroring frame to trigger mapped phone actions (ledger:use:052).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      mirrorId: z.string().optional(),
      phoneName: z.string().optional(),
      transport: z.string().optional(),
      globalInput: z.boolean().optional(),
      taps: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  WatchAiGlanceCard: {
    description: 'Glanceable Apple Watch status roster showing what every AI and human actor is doing right now (ledger:use:053).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      glanceId: z.string().optional(),
      watchName: z.string().optional(),
      actors: z.array(z.record(z.string(), z.unknown())).optional(),
      pendingApprovals: z.number().optional(),
    }),
  },

  RemoteMacMirrorCard: {
    description: 'Live scaled Screen Sharing mirror of another Mac steered directly from this layer (ledger:use:054).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      remoteId: z.string().optional(),
      remoteMacName: z.string().optional(),
      scale: z.number().optional(),
      steerMode: z.string().optional(),
      commands: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  CameraPhotoDropCard: {
    description: 'Camera photo dropped straight onto the layer with hash identity and callout pins (ledger:use:055).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      photoId: z.string().optional(),
      sourceDevice: z.string().optional(),
      caption: z.string().optional(),
      contentHash: z.string().optional(),
      widthPx: z.number().optional(),
      heightPx: z.number().optional(),
      annotations: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  WalkingVoiceLayerCard: {
    description: 'Speak while walking and materialize the organized layer automatically on sit-down (ledger:use:056).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      sessionId: z.string().optional(),
      speaker: z.string().optional(),
      status: z.string().optional(),
      targetLayerPath: z.string().optional(),
      utterances: z.array(z.record(z.string(), z.unknown())).optional(),
      materializedCount: z.number().optional(),
    }),
  },

  IpadSurfaceHandoffCard: {
    description: 'Move a Mac layer onto an iPad Apple Pencil drawing surface and sync strokes back (ledger:use:057).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      handoffId: z.string().optional(),
      sourceLayerPath: z.string().optional(),
      ipadName: z.string().optional(),
      syncedBack: z.boolean().optional(),
      carriedItemCount: z.number().optional(),
      strokes: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  ProjectorWallCanvasCard: {
    description: 'High-contrast wall-scale projector canvas with pinned presentation zones (ledger:use:058).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      wallId: z.string().optional(),
      projectorName: z.string().optional(),
      aspectRatio: z.string().optional(),
      fontScale: z.number().optional(),
      highContrast: z.boolean().optional(),
      pinnedItems: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  CarAudioBriefCard: {
    description: 'Distraction-free car audio-only item queue read aloud with hands-free controls (ledger:use:059).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      briefId: z.string().optional(),
      vehicleName: z.string().optional(),
      audioOnly: z.boolean().optional(),
      wpm: z.number().optional(),
      currentIndex: z.number().optional(),
      paused: z.boolean().optional(),
      queue: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  SilentHeadphoneCommandCard: {
    description: 'Headphones silent mouthed-command detector placing items onto the active layer (ledger:use:060).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      sessionId: z.string().optional(),
      headphoneModel: z.string().optional(),
      audibleVoiceRequired: z.boolean().optional(),
      dispatched: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  LiveSourceFinderCard: {
    description: 'Streams matching sources and tweets live while the person speaks (ledger:talk:002).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      finderId: z.string().optional(),
      topic: z.string().optional(),
      transcriptChunks: z.array(z.string()).optional(),
      sources: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  DraftSourceShelfCard: {
    description: 'Places found sources and tweets beside the active draft, each as its own linked item (ledger:talk:003).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      shelfId: z.string().optional(),
      draftItemId: z.string().optional(),
      layerPath: z.string().optional(),
      placedSources: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  InPlaceDraftEditorCard: {
    description: 'Draft stored as a real screen-kind row edited in place by the AI with version history (ledger:talk:004).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      draftId: z.string().optional(),
      version: z.number().optional(),
      body: z.string().optional(),
      lastEditor: z.string().optional(),
      revisions: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  VoiceCopyCritiqueCard: {
    description: 'On-demand critique checking draft copy against the person voice and copy rules (ledger:talk:005).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      critiqueId: z.string().optional(),
      draftId: z.string().optional(),
      score: z.number().optional(),
      passed: z.boolean().optional(),
      findings: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  ContentWorkflowDraftCard: {
    description: 'Binds draft words directly to workflow:make-one-piece-of-content-from-audience-to-publish (ledger:talk:006).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      bindingId: z.string().optional(),
      workflowId: z.string().optional(),
      runId: z.string().optional(),
      audience: z.string().optional(),
      hook: z.string().optional(),
      scriptPreview: z.string().optional(),
      packagingTitle: z.string().optional(),
    }),
  },

  SingleLayerEditorialDeskCard: {
    description: 'Unified single-layer editorial desk keeping draft, sources and critique together with zero context switching (ledger:talk:007).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      deskId: z.string().optional(),
      layerPath: z.string().optional(),
      contextSwitches: z.number().optional(),
      draftItemId: z.string().optional(),
      sourceItemIds: z.array(z.string()).optional(),
      critiqueItemId: z.string().optional(),
    }),
  },

  MissingSourceNoticeCard: {
    description: 'Refuses to invent missing citations and explicitly flags unverified claims in the draft (ledger:talk:010).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      checkId: z.string().optional(),
      fabricatedCount: z.number().optional(),
      neverInvent: z.boolean().optional(),
      verifiedClaims: z.array(z.record(z.string(), z.unknown())).optional(),
      missingClaims: z.array(z.record(z.string(), z.unknown())).optional(),
      annotatedDraft: z.string().optional(),
    }),
  },

  TalkEditorDemoRunnerCard: {
    description: 'One-click talk-to-your-editor demo script with zero global keyboard or mouse input (ledger:talk:011).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      demoId: z.string().optional(),
      oneClick: z.boolean().optional(),
      globalInput: z.boolean().optional(),
      currentStage: z.number().optional(),
      stages: z.array(z.record(z.string(), z.unknown())).optional(),
      layerPath: z.string().optional(),
    }),
  },

  ClonedVoiceExplainerCard: {
    description: 'Character explainer driven by an owner-consented cloned voice profile walking through the product (ledger:use:095).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      explainerId: z.string().optional(),
      characterName: z.string().optional(),
      voiceProfile: z.string().optional(),
      consentVerified: z.boolean().optional(),
      activeChapterIndex: z.number().optional(),
      chapters: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  OpenSourcePointSpeakDemoCard: {
    description: 'Flagship open-source demo: point and speak and the screen fills with live items (ledger:use:100).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      demoId: z.string().optional(),
      openSource: z.boolean().optional(),
      globalInput: z.boolean().optional(),
      placedCount: z.number().optional(),
      events: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  AttentionRegionCaptureCard: {
    description: 'Captures pixels strictly under an addressed mark region for circle-to-explain (ledger:attention:006).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      captureId: z.string().optional(),
      markId: z.string().optional(),
      captureOwner: z.string().optional(),
      pixelDigest: z.string().optional(),
      bounds: z.record(z.string(), z.unknown()).optional(),
      globalInput: z.boolean().optional(),
    }),
  },

  AttentionRegionAnswerCard: {
    description: 'Model answer routed through route-model-calls for a captured mark region and question (ledger:attention:007).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      answerId: z.string().optional(),
      captureId: z.string().optional(),
      routeOwner: z.string().optional(),
      modelRoute: z.string().optional(),
      question: CommonSchemas.DynamicString.optional(),
      answerText: CommonSchemas.DynamicString.optional(),
      pixelDigest: z.string().optional(),
      latencyMs: z.number().optional(),
    }),
  },

  AttentionAnswerCard: {
    description: 'Answer card placed beside the addressed mark on the same layer (ledger:attention:008).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      cardId: z.string().optional(),
      markId: z.string().optional(),
      question: CommonSchemas.DynamicString.optional(),
      answerText: CommonSchemas.DynamicString.optional(),
      layerPath: z.string().optional(),
      besideMark: z.boolean().optional(),
      linkKind: z.string().optional(),
    }),
  },

  CircleToExplainDemoCard: {
    description: 'One-click, zero-global-input demo script for circle-to-explain (ledger:attention:015).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      demoId: z.string().optional(),
      oneClick: z.boolean().optional(),
      globalInput: z.boolean().optional(),
      currentStage: z.number().optional(),
      stages: z.array(z.record(z.string(), z.unknown())).optional(),
      answerItemId: z.string().optional(),
    }),
  },

  CameraHandWatchCard: {
    description: 'Live camera watching hand or plate pose over a bounded frame ring buffer (ledger:game:001).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      watchId: z.string().optional(),
      targetKind: z.string().optional(),
      ownerTool: z.string().optional(),
      frameCount: z.number().optional(),
      latestAngleDeg: z.number().optional(),
      latestConfidence: z.number().optional(),
      globalInput: z.boolean().optional(),
    }),
  },

  CameraFrameCalibrationCard: {
    description: 'Mandatory camera frame calibration gate enforced before any steering control fires (ledger:game:002).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      calibrationId: z.string().optional(),
      ownerTool: z.string().optional(),
      calibrated: z.boolean().optional(),
      cornerCount: z.number().optional(),
      reprojectionErrorPx: z.number().optional(),
      deadzoneDeg: z.number().optional(),
    }),
  },

  GameSteeringDispatchCard: {
    description: 'Calibration-gated, target-window-scoped steering input dispatch (ledger:game:005).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      steerId: z.string().optional(),
      ownerTool: z.string().optional(),
      targetWindowId: z.string().optional(),
      targetApp: z.string().optional(),
      calibrated: z.boolean().optional(),
      globalInput: z.boolean().optional(),
      latestSteer: z.number().optional(),
      dispatchCount: z.number().optional(),
    }),
  },

  AiOpponentGameCard: {
    description: 'Play a game against an AI opponent reusing the exact same steering control loop (ledger:game:008).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      matchId: z.string().optional(),
      mode: z.string().optional(),
      reusesSteeringLoop: z.boolean().optional(),
      actorParity: z.boolean().optional(),
      ticks: z.number().optional(),
      humanScore: z.number().optional(),
      aiScore: z.number().optional(),
      humanSteer: z.number().optional(),
      aiSteer: z.number().optional(),
    }),
  },

  GameWindowFollowGuardCard: {
    description: 'Target game window movement guard keeping steering inputs strictly inside the moved window (ledger:game:010).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      guardId: z.string().optional(),
      targetWindowId: z.string().optional(),
      bounds: z.record(z.string(), z.unknown()).optional(),
      moveCount: z.number().optional(),
      deliveredCount: z.number().optional(),
      leakedCount: z.number().optional(),
      globalInput: z.boolean().optional(),
    }),
  },

  CameraGameDemoCard: {
    description: 'One-click, fixture-target-only, zero-global-input demo script for camera game control (ledger:game:012).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      demoId: z.string().optional(),
      oneClick: z.boolean().optional(),
      fixtureTargetOnly: z.boolean().optional(),
      globalInput: z.boolean().optional(),
      currentStage: z.number().optional(),
      stages: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  ImproveOfferUpstreamCard: {
    description: 'Packages any screen recipe edit into an offer-changes fork envelope preserving provenance (ledger:improve:004).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      offerId: z.string().optional(),
      offerTool: z.string().optional(),
      sourceItemId: z.string().optional(),
      forkId: z.string().optional(),
      everyUserAFork: z.boolean().optional(),
      status: z.string().optional(),
      patchCount: z.number().optional(),
      summary: CommonSchemas.DynamicString.optional(),
    }),
  },

  ImproveBoxDemoCard: {
    description: 'One-click, zero-global-input demo script for the Improve Box edit/revert/offer flow (ledger:improve:008).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      demoId: z.string().optional(),
      oneClick: z.boolean().optional(),
      globalInput: z.boolean().optional(),
      currentStage: z.number().optional(),
      stages: z.array(z.record(z.string(), z.unknown())).optional(),
      offerId: z.string().optional(),
    }),
  },

  MacWindowMirrorCard: {
    description: 'Live, scaled, freely placed mirror of any window on the Mac (ledger:item:006).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      mirrorId: z.string().optional(),
      appName: z.string().optional(),
      windowId: z.string().optional(),
      scale: z.number().optional(),
      frameSeq: z.number().optional(),
      fps: z.number().optional(),
      freePlacement: z.boolean().optional(),
    }),
  },

  IphoneMirrorItemCard: {
    description: 'Live iPhone Mirroring screen placed as a first-class item on the layer (ledger:item:007).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      mirrorId: z.string().optional(),
      deviceName: z.string().optional(),
      transport: z.string().optional(),
      orientation: z.string().optional(),
      scale: z.number().optional(),
      frameSeq: z.number().optional(),
      globalInput: z.boolean().optional(),
    }),
  },

  OtherMacMirrorItemCard: {
    description: 'Live Screen Sharing mirror of another Mac placed as an item on the layer (ledger:item:008).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      mirrorId: z.string().optional(),
      hostName: z.string().optional(),
      protocol: z.string().optional(),
      displayIndex: z.number().optional(),
      scale: z.number().optional(),
      frameSeq: z.number().optional(),
    }),
  },

  RemoteMacLayerPlaceCard: {
    description: 'Places a layer onto another Mac screen from this Mac preserving canonical rows (ledger:item:076).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      placementId: z.string().optional(),
      sourceHost: z.string().optional(),
      targetHost: z.string().optional(),
      layerPath: z.string().optional(),
      itemCount: z.number().optional(),
      revision: z.number().optional(),
      ackState: z.string().optional(),
    }),
  },

  WallProjectorLayerCard: {
    description: 'Projects a layer onto a wall projector with keystone calibration and high-contrast scale (ledger:item:077).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      projectionId: z.string().optional(),
      projectorDisplayId: z.string().optional(),
      aspectRatio: z.string().optional(),
      keystoneDeg: z.number().optional(),
      fontScale: z.number().optional(),
      projectedItemCount: z.number().optional(),
      mode: z.string().optional(),
    }),
  },

  MultiDeviceLayerSyncCard: {
    description: 'Sends the exact same layer as canonical rows to Mac, phone, and Watch with live delta convergence (ledger:item:072).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      syncId: z.string().optional(),
      layerPath: z.string().optional(),
      transportMode: z.string().optional(),
      revision: z.number().optional(),
      surfaces: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  WatchHapticAlertCard: {
    description: 'AI-needs-you Watch haptic tap dispatch matching trillion-apps WatchFeel.swift feel-moments (ledger:item:084).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      alertId: z.string().optional(),
      aiActor: z.string().optional(),
      momentId: z.string().optional(),
      feelName: z.string().optional(),
      urgency: z.string().optional(),
      repeatGapMs: z.number().optional(),
      throttledCount: z.number().optional(),
      acknowledged: z.boolean().optional(),
      hardwareGate: z.string().optional(),
    }),
  },

  SwingCoachingCuesCard: {
    description: 'Playing swing timeline with time-synced visual cues and voiced cue bank drawn on the layer (ledger:use:010).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      sessionId: z.string().optional(),
      clipTitle: z.string().optional(),
      playing: z.boolean().optional(),
      currentTimeMs: z.number().optional(),
      durationMs: z.number().optional(),
      playbackRate: z.number().optional(),
      activeCues: z.array(z.record(z.string(), z.unknown())).optional(),
      totalCues: z.number().optional(),
    }),
  },

  ItemKindRegistryCard: {
    description: 'Canonical open-DATA placed-item kind rows and live A2UI renderer coverage audit (item-kind-data-rows).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      totalKinds: z.number().optional(),
      a2uiBackedCount: z.number().optional(),
      duplicateCount: z.number().optional(),
      misownedCount: z.number().optional(),
      sampleKinds: z.array(z.string()).optional(),
    }),
  },

  GauntletCaseDrawCard: {
    description: 'Formula-engine 810 numeric draw + 7 non-numeric axes draw + live screen-layer code cases (gauntlet-case-draw).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      runId: z.string().optional(),
      numericCasesTotal: z.number().optional(),
      nonNumericAxesCount: z.number().optional(),
      nonNumericCasesCount: z.number().optional(),
      codeCasesPassed: z.number().optional(),
      codeCasesTotal: z.number().optional(),
      results: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  ReferenceBenchmarkCard: {
    description: 'Measured side-by-side comparison of exponential.at genUI vs tools/screens/show/a2ui.ts (ledger:reference:001).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      subject: z.string().optional(),
      baseline: z.string().optional(),
      adoptionDecision: z.string().optional(),
      dependencyAdded: z.boolean().optional(),
      dimensions: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  UiSurfaceReferencesCard: {
    description: 'Mobbin and 21st.dev reference loop recorded for overlay controls, layer panel, and item picker (mobbin-21st-references).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      surfaceCount: z.number().optional(),
      surfaces: z.array(z.record(z.string(), z.unknown())).optional(),
    }),
  },

  CanvasCameraAuditCard: {
    description: 'Single graph-canvas camera architecture audit, with one question the person answers (graph-canvas-camera-question).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      cameraModule: z.string().optional(),
      singleCameraVerified: z.boolean().optional(),
      awaitingHumanConfirmation: z.boolean().optional(),
      question: CommonSchemas.DynamicString.optional(),
      consumers: z.array(z.string()).optional(),
    }),
  },

  HybridSyncEmbedCard: {
    description: 'Local-compute + Tailscale P2P / optional cloud relay sync and @trillion/xdive-embed SDK bridge surface (v80-19).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      embedPackage: z.string().optional(),
      activeTransport: z.string().optional(),
      heavyComputeLocalOnly: z.boolean().optional(),
      cloudGuardStatusCode: z.number().optional(),
      waitingOn: z.string().optional(),
    }),
  },
};

const BUILTIN_COMPONENT_NAMES = new Set<string>(Object.keys(xdiveBuiltinCatalogDefinitions));
const dynamicToolsUiBundle = buildDynamicToolsUiRegistrations(BUILTIN_COMPONENT_NAMES);

export const xdiveCatalogDefinitions: CatalogDefinitions = {
  ...xdiveBuiltinCatalogDefinitions,
  ...dynamicToolsUiBundle.definitions,
};

export const XDIVE_A2UI_COMPONENT_NAMES = Object.freeze(Object.keys(xdiveCatalogDefinitions));

export const XDIVE_UI_CATALOG_META = Object.freeze({
  catalogId: XDIVE_A2UI_CATALOG_ID,
  source: GENERATED_UI_CATALOG.source,
  stats: GENERATED_UI_CATALOG.stats,
  controls: GENERATED_UI_CATALOG.controls,
  builtinCount: BUILTIN_COMPONENT_NAMES.size,
  toolsUiRegisteredCount: dynamicToolsUiBundle.toolsUiRegisteredCount,
  declaredPropsRegisteredCount: dynamicToolsUiBundle.declaredPropsRegisteredCount,
  totalRegisteredCount: XDIVE_A2UI_COMPONENT_NAMES.length,
});

export function resolveCatalogComponentName(rawType: string): string {
  const trimmed = String(rawType ?? '').trim();
  if (!trimmed) return 'Card';
  if (trimmed in xdiveCatalogDefinitions) return trimmed;
  const directAlias = dynamicToolsUiBundle.aliasIndex.get(trimmed);
  if (directAlias) return directAlias;
  const normalized = trimmed.toLowerCase().replace(/[^a-z0-9]/g, '');
  const normAlias = dynamicToolsUiBundle.aliasIndex.get(normalized);
  if (normAlias) return normAlias;
  // Open catalog: never crush unknown/future component names down to a closed enum!
  return trimmed;
}

export { GENERATED_UI_CATALOG };

const xdiveBuiltinCatalogRenderers = {
    Card: ({ props, children }) => {
      const tone = props.tone ? ` is-tone-${props.tone}` : '';
      return (
        <div className={`sl-a2ui-card${tone}`} data-a2ui-component="Card">
          {props.title ? <div className="sl-a2ui-card-title">{toText(props.title)}</div> : null}
          {props.subtitle ? <div className="sl-a2ui-muted">{toText(props.subtitle)}</div> : null}
          {props.child ? children(props.child) : null}
          {renderChildList(props.children, children)}
        </div>
      );
    },

    Column: ({ props, children }) => (
      <div
        className="sl-a2ui-col"
        data-a2ui-component="Column"
        style={props.gap !== undefined ? { gap: typeof props.gap === 'number' ? `${props.gap}px` : props.gap } : undefined}
      >
        {renderChildList(props.children, children)}
      </div>
    ),

    Row: ({ props, children }) => (
      <div
        className="sl-a2ui-row"
        data-a2ui-component="Row"
        style={{
          ...(props.gap !== undefined ? { gap: typeof props.gap === 'number' ? `${props.gap}px` : props.gap } : {}),
          ...(props.align ? { alignItems: props.align } : {}),
          ...(props.justify ? { justifyContent: props.justify } : {}),
        }}
      >
        {renderChildList(props.children, children)}
      </div>
    ),

    Stack: ({ props, children }) => {
      const cls = props.direction === 'horizontal' ? 'sl-a2ui-row' : 'sl-a2ui-col';
      return (
        <div
          className={cls}
          data-a2ui-component="Stack"
          style={props.gap !== undefined ? { gap: typeof props.gap === 'number' ? `${props.gap}px` : props.gap } : undefined}
        >
          {renderChildList(props.children, children)}
        </div>
      );
    },

    Heading: ({ props }) => {
      const text = toText(props.text ?? props.label ?? '');
      const lvl = props.level ?? 3;
      const cls = `sl-a2ui-heading sl-a2ui-h${lvl}`;
      return (
        <div className={cls} role="heading" aria-level={lvl} data-a2ui-component="Heading">
          {text}
        </div>
      );
    },

    Text: ({ props }) => {
      const text = toText(props.text ?? props.value ?? '');
      const isMuted = props.muted || props.variant === 'muted' || props.variant === 'caption';
      return (
        <div
          className={isMuted ? 'sl-a2ui-muted' : 'sl-a2ui-text'}
          data-a2ui-component="Text"
        >
          {text}
        </div>
      );
    },

    Badge: ({ props }) => {
      const tone = props.tone ? ` is-tone-${props.tone}` : '';
      return (
        <span className={`sl-a2ui-badge${tone}`} data-a2ui-component="Badge">
          {toText(props.text ?? props.label ?? '')}
        </span>
      );
    },

    Metric: ({ props }) => (
      <div className="sl-a2ui-metric" data-a2ui-component="Metric">
        {props.label ? <div className="sl-a2ui-metric-label">{toText(props.label)}</div> : null}
        <div className="sl-a2ui-metric-row">
          <div className="sl-a2ui-metric-value">
            {toText(props.value ?? '')}
            {props.unit ? <span className="sl-a2ui-metric-unit">{toText(props.unit)}</span> : null}
          </div>
          {props.delta ? <span className="sl-a2ui-badge">{toText(props.delta)}</span> : null}
        </div>
      </div>
    ),

    Progress: ({ props }) => {
      const rawVal = Number(props.value ?? 0);
      const max = Number(props.max ?? 100) || 100;
      const pct = Math.max(0, Math.min(100, (rawVal / max) * 100));
      return (
        <div className="sl-a2ui-col" data-a2ui-component="Progress">
          {props.label ? <div className="sl-a2ui-muted">{toText(props.label)}</div> : null}
          <div className="sl-a2ui-progress" role="progressbar" aria-valuenow={rawVal} aria-valuemax={max}>
            <div className="sl-a2ui-progress-fill" style={{ width: `${pct}%` }} />
          </div>
        </div>
      );
    },

    Button: ({ props, dispatch }) => {
      const label = toText(props.label ?? props.text ?? 'Action');
      const variant = props.variant ? ` is-variant-${props.variant}` : '';
      return (
        <button
          type="button"
          className={`sl-a2ui-btn${variant}`}
          data-a2ui-component="Button"
          data-no-drag="true"
          disabled={Boolean(props.disabled)}
          onClick={(e) => {
            e.stopPropagation();
            if (typeof props.action === 'function') {
              (props.action as () => void)();
            } else {
              dispatch?.({
                event: {
                  name: props.actionName || 'click',
                  context: { label, ...(props.context ?? {}) },
                },
              });
            }
          }}
        >
          {label}
        </button>
      );
    },

    TextField: ({ props, dispatch }) => {
      const boundValue = toText(props.value ?? '');
      const [localVal, setLocalVal] = useState(boundValue);
      const setter = (props as Record<string, unknown>).setValue as ((v: string) => void) | undefined;
      const displayed = props.value !== undefined ? boundValue : localVal;

      const handleChange = (next: string) => {
        setLocalVal(next);
        setter?.(next);
        dispatch?.({ event: { name: 'input', context: { value: next, label: props.label ?? '' } } });
      };

      return (
        <label className="sl-a2ui-field" data-a2ui-component="TextField" data-no-drag="true">
          {props.label ? <span className="sl-a2ui-field-label">{toText(props.label)}</span> : null}
          {props.multiline ? (
            <textarea
              className="sl-a2ui-input sl-a2ui-textarea"
              value={displayed}
              placeholder={toText(props.placeholder ?? '')}
              onChange={(e) => handleChange(e.target.value)}
            />
          ) : (
            <input
              type="text"
              className="sl-a2ui-input"
              value={displayed}
              placeholder={toText(props.placeholder ?? '')}
              onChange={(e) => handleChange(e.target.value)}
            />
          )}
        </label>
      );
    },

    Checkbox: ({ props, dispatch }) => {
      const initial = Boolean(props.checked ?? props.value ?? false);
      const [localChecked, setLocalChecked] = useState(initial);
      const isBound = props.checked !== undefined || props.value !== undefined;
      const checked = isBound ? initial : localChecked;
      const setChecked = (props as Record<string, unknown>).setChecked as ((v: boolean) => void) | undefined;
      const setValue = (props as Record<string, unknown>).setValue as ((v: boolean) => void) | undefined;

      return (
        <label className="sl-a2ui-check" data-a2ui-component="Checkbox" data-no-drag="true">
          <input
            type="checkbox"
            checked={checked}
            onChange={(e) => {
              const next = e.target.checked;
              setLocalChecked(next);
              setChecked?.(next);
              setValue?.(next);
              dispatch?.({ event: { name: 'toggle', context: { checked: next, label: props.label ?? '' } } });
            }}
          />
          <span>{toText(props.label ?? '')}</span>
        </label>
      );
    },

    Slider: ({ props, dispatch }) => {
      const initial = Number(props.value ?? 50);
      const [localNum, setLocalNum] = useState(initial);
      const val = props.value !== undefined ? initial : localNum;
      const setValue = (props as Record<string, unknown>).setValue as ((v: number) => void) | undefined;

      return (
        <label className="sl-a2ui-field" data-a2ui-component="Slider" data-no-drag="true">
          <span className="sl-a2ui-field-label">
            {toText(props.label ?? 'Value')}: {val}
          </span>
          <input
            type="range"
            min={props.min ?? 0}
            max={props.max ?? 100}
            step={props.step ?? 1}
            value={val}
            onChange={(e) => {
              const num = Number(e.target.value);
              setLocalNum(num);
              setValue?.(num);
              dispatch?.({ event: { name: 'slide', context: { value: num, label: props.label ?? '' } } });
            }}
          />
        </label>
      );
    },

    Divider: ({ props }) => (
      <div className="sl-a2ui-divider-wrap" data-a2ui-component="Divider">
        <hr className="sl-a2ui-divider" />
        {props.label ? <span className="sl-a2ui-muted">{toText(props.label)}</span> : null}
      </div>
    ),

    Image: ({ props }) => {
      const src = safeImageHref(props.src ?? props.url ?? '');
      return (
        <figure className="sl-a2ui-figure" data-a2ui-component="Image">
          {src ? <img className="sl-a2ui-img" src={src} alt={toText(props.alt ?? '')} /> : null}
          {props.caption ? <figcaption className="sl-a2ui-muted">{toText(props.caption)}</figcaption> : null}
        </figure>
      );
    },

    DecisionCard: ({ props, children, dispatch }) => {
      const decisionId = props.decisionId || 'decision:inline';
      const status = toText(props.status ?? 'pending');
      const isResolved = !waitingForAnswer(status, props.chosenId);
      const choices = Array.isArray(props.choices) ? props.choices : [];
      const sourceRefs = Array.isArray(props.sourceRefs) ? props.sourceRefs : [];

      const rawMaker = toText(props.madeBy || props.workerId || '').trim();
      const friendlyMaker = (() => {
        if (!rawMaker) return '';
        if (/\s/.test(rawMaker) && !/^(?:present:|actor:|worker[:_-]|t3-|cli:|mcp[:_-])/i.test(rawMaker)) {
          return rawMaker;
        }
        const machine = /^(?:present:|actor:|worker[:_-]|t3-|cli:|mcp[:_-])/i.test(rawMaker)
          || /[-_:][0-9a-f]{6,}$/i.test(rawMaker)
          || /^[a-z0-9]+(?:[-_:][a-z0-9]+)+$/i.test(rawMaker);
        if (!machine) return rawMaker;
        let cleaned = rawMaker
          .replace(/^(?:present:|actor:|worker[:_-]|t3-|cli:|mcp[:_-]|agent[:_-]|subagent[:_-])+/i, '')
          .replace(/[-_:][0-9a-f]{6,}$/i, '');
        if (cleaned.includes(':')) {
          const parts = cleaned.split(':').filter(Boolean);
          cleaned = parts[parts.length - 1] ?? cleaned;
        }
        cleaned = cleaned.replace(/[-_]+/g, ' ').trim();
        return cleaned ? cleaned.replace(/\b[a-z]/g, (ch) => ch.toUpperCase()) : rawMaker;
      })();

      const statusLabel = isResolved
        ? status.replace(/[-_]+/g, ' ').replace(/\b[a-z]/g, (ch) => ch.toUpperCase())
        : 'Needs you';

      const subtitleParts: string[] = [];
      if (friendlyMaker) subtitleParts.push(friendlyMaker);
      subtitleParts.push(statusLabel);
      if (typeof props.confidence === 'number') {
        subtitleParts.push(`${Math.round(props.confidence * 100)}%`);
      }

      return (
        <div
          className={`sl-a2ui-decision${isResolved ? ' is-resolved' : ''}`}
          data-a2ui-component="DecisionCard"
          data-decision-id={decisionId}
          data-decision-status={status}
          data-no-drag="true"
        >
          <div className="sl-a2ui-decision-head">
            <div className="sl-a2ui-card-title">{toText(props.title ?? 'Decision Required')}</div>
            <div className={`sl-a2ui-decision-subtitle${isResolved ? ' is-resolved' : ''}`}>
              <span className="sl-a2ui-decision-dot" aria-hidden="true" />
              <span>{subtitleParts.join(' · ')}</span>
            </div>
          </div>

          {props.summary ? <div className="sl-a2ui-text">{toText(props.summary)}</div> : null}

          {renderChildList(props.children, children)}

          {sourceRefs.length > 0 ? (
            <div className="sl-a2ui-citations" data-testid="decision-source-refs">
              {sourceRefs.map((ref, idx) => {
                const label = ref.label || ref.title || ref.path || ref.url || `source:${idx + 1}`;
                return (
                  <button
                    key={`${ref.id ?? ref.refId ?? label}:${idx}`}
                    type="button"
                    className="sl-a2ui-citation"
                    data-a2ui-component="SourceCitation"
                    onClick={(e) => {
                      e.stopPropagation();
                      dispatch?.({
                        event: {
                          name: 'source:open',
                          context: { decision_id: decisionId, ...ref },
                        },
                      });
                    }}
                  >
                    <span className="sl-a2ui-citation-label">{label}</span>
                    {ref.line !== undefined ? <span className="sl-a2ui-muted">:{ref.line}</span> : null}
                  </button>
                );
              })}
            </div>
          ) : null}

          {choices.length > 0 ? (
            <div className="sl-a2ui-decision-choices" data-testid="decision-choices">
              {choices.map((choice) => {
                const isChosen = props.chosenId === choice.id;
                const variant = choice.variant || (choice.kind === 'approve' ? 'primary' : 'secondary');
                return (
                  <button
                    key={choice.id}
                    type="button"
                    className={`sl-a2ui-btn is-variant-${variant}${isChosen ? ' is-chosen' : ''}`}
                    data-decision-choice={choice.id}
                    data-decision-kind={choice.kind ?? choice.id}
                    disabled={Boolean(choice.disabled)}
                    onClick={(e) => {
                      e.stopPropagation();
                      dispatch?.({
                        event: {
                          name: 'decision:respond',
                          context: {
                            decision_id: decisionId,
                            choice_id: choice.id,
                            choice_label: choice.label,
                            choice_kind: choice.kind ?? choice.id,
                            worker_id: props.workerId ?? null,
                            rule_pattern: props.rulePattern ?? null,
                            modality: 'click',
                          },
                        },
                      });
                    }}
                  >
                    <span>{choice.label}</span>
                    {choice.shortcut ? <span className="sl-a2ui-kbd">{choice.shortcut}</span> : null}
                  </button>
                );
              })}
            </div>
          ) : null}
        </div>
      );
    },

    SourceCitation: ({ props, dispatch }) => {
      const label = toText(props.label ?? props.title ?? props.path ?? props.url ?? 'Source');
      return (
        <button
          type="button"
          className="sl-a2ui-citation"
          data-a2ui-component="SourceCitation"
          data-no-drag="true"
          onClick={(e) => {
            e.stopPropagation();
            dispatch?.({
              event: {
                name: 'source:open',
                context: {
                  ref_id: props.refId ?? null,
                  label,
                  path: props.path ?? null,
                  url: props.url ?? null,
                  line: props.line ?? null,
                },
              },
            });
          }}
        >
          <span className="sl-a2ui-citation-label">{label}</span>
          {props.line !== undefined ? <span className="sl-a2ui-muted">:{props.line}</span> : null}
          {props.excerpt ? <span className="sl-a2ui-citation-excerpt">{toText(props.excerpt)}</span> : null}
        </button>
      );
    },

    DataTable: ({ props }) => {
      const rawCols = Array.isArray(props.columns) ? props.columns : [];
      const cols = rawCols.map((c) =>
        typeof c === 'string' ? { key: c, label: c } : { key: c.key, label: c.label ?? c.key },
      );
      const rows = Array.isArray(props.rows) ? props.rows : [];
      return (
        <div className="sl-a2ui-table-wrap" data-a2ui-component="DataTable" data-no-drag="true">
          {props.caption ? <div className="sl-a2ui-muted">{toText(props.caption)}</div> : null}
          <table className="sl-a2ui-table">
            {cols.length > 0 ? (
              <thead>
                <tr>
                  {cols.map((c) => (
                    <th key={c.key}>{c.label}</th>
                  ))}
                </tr>
              </thead>
            ) : null}
            <tbody>
              {rows.length === 0 ? (
                <tr>
                  <td colSpan={Math.max(1, cols.length)} className="sl-a2ui-muted">
                    {toText(props.emptyText ?? 'No rows')}
                  </td>
                </tr>
              ) : (
                rows.map((row, rIdx) => (
                  <tr key={rIdx}>
                    {Array.isArray(row)
                      ? row.map((cell, cIdx) => <td key={cIdx}>{toText(cell)}</td>)
                      : cols.map((c) => <td key={c.key}>{toText((row as Record<string, unknown>)[c.key])}</td>)}
                  </tr>
                ))
              )}
            </tbody>
          </table>
        </div>
      );
    },

    DiffView: ({ props }) => {
      const lines: string[] = [];
      if (props.unified) {
        lines.push(...toText(props.unified).split('\n'));
      } else if (Array.isArray(props.hunks) && props.hunks.length > 0) {
        for (const h of props.hunks) lines.push(...String(h).split('\n'));
      } else {
        if (props.before) {
          for (const l of toText(props.before).split('\n')) lines.push(`- ${l}`);
        }
        if (props.after) {
          for (const l of toText(props.after).split('\n')) lines.push(`+ ${l}`);
        }
      }
      return (
        <div className="sl-a2ui-diff" data-a2ui-component="DiffView" data-no-drag="true">
          {props.title || props.filename ? (
            <div className="sl-a2ui-diff-head">
              {toText(props.title ?? props.filename ?? 'Diff')}
            </div>
          ) : null}
          <pre className="sl-code-pre">
            {lines.map((line, i) => {
              const cls = line.startsWith('+')
                ? 'sl-diff-add'
                : line.startsWith('-')
                  ? 'sl-diff-del'
                  : 'sl-diff-ctx';
              return (
                <div key={i} className={cls}>
                  {line}
                </div>
              );
            })}
          </pre>
        </div>
      );
    },

    DraftPreview: ({ props }) => (
      <div className="sl-a2ui-draft" data-a2ui-component="DraftPreview" data-no-drag="true">
        <div className="sl-a2ui-row">
          {props.title ? <div className="sl-a2ui-card-title">{toText(props.title)}</div> : null}
          {props.channel ? <span className="sl-a2ui-badge">{toText(props.channel)}</span> : null}
          {props.status ? <span className="sl-a2ui-badge">{toText(props.status)}</span> : null}
        </div>
        {props.to ? <div className="sl-a2ui-muted">To: {toText(props.to)}</div> : null}
        {props.subject ? <div className="sl-a2ui-text">Subject: {toText(props.subject)}</div> : null}
        {props.body ? <pre className="sl-a2ui-draft-body">{toText(props.body)}</pre> : null}
      </div>
    ),

    CodeBlock: ({ props }) => {
      const code = toText(props.code ?? '');
      const [copied, setCopied] = useState(false);
      return (
        <div className="sl-code-wrap sl-a2ui-code" data-a2ui-component="CodeBlock" data-no-drag="true">
          <div className="sl-code-bar">
            <span className="sl-code-lang">{props.filename || props.language || 'code'}</span>
            {props.copyable !== false ? (
              <button
                type="button"
                className="sl-mini-btn"
                onClick={(e) => {
                  e.stopPropagation();
                  navigator.clipboard?.writeText(code).catch(() => {});
                  setCopied(true);
                  setTimeout(() => setCopied(false), 1200);
                }}
              >
                {copied ? 'Copied' : 'Copy'}
              </button>
            ) : null}
          </div>
          <pre className="sl-code-pre">
            <code>{code}</code>
          </pre>
        </div>
      );
    },

    KeyValueList: ({ props }) => {
      const list = Array.isArray(props.items)
        ? props.items
        : Array.isArray(props.entries)
          ? props.entries
          : [];
      return (
        <dl className="sl-a2ui-kv" data-a2ui-component="KeyValueList" data-no-drag="true">
          {list.map((entry, idx) => (
            <div className="sl-a2ui-kv-row" key={`${entry.key ?? entry.label ?? idx}:${idx}`}>
              <dt className="sl-a2ui-muted">{entry.label ?? entry.key ?? ''}</dt>
              <dd className="sl-a2ui-text">{toText(entry.value ?? '')}</dd>
            </div>
          ))}
        </dl>
      );
    },

    ActionBar: ({ props, children, dispatch }) => {
      const actions = Array.isArray(props.actions) ? props.actions : [];
      return (
        <div
          className="sl-a2ui-row sl-a2ui-action-bar"
          data-a2ui-component="ActionBar"
          data-no-drag="true"
          style={props.align ? { justifyContent: props.align } : undefined}
        >
          {actions.map((act, idx) => (
            <button
              key={`${act.id ?? act.label}:${idx}`}
              type="button"
              className={`sl-a2ui-btn${act.variant ? ` is-variant-${act.variant}` : ''}`}
              disabled={Boolean(act.disabled)}
              onClick={(e) => {
                e.stopPropagation();
                dispatch?.({
                  event: {
                    name: act.actionName || act.id || 'action',
                    context: { id: act.id ?? null, label: act.label, ...(act.context ?? {}) },
                  },
                });
              }}
            >
              {act.label}
            </button>
          ))}
          {renderChildList(props.children, children)}
        </div>
      );
    },

    Alert: ({ props }) => {
      const tone = props.severity || props.tone || 'info';
      return (
        <div className={`sl-a2ui-alert is-tone-${tone}`} role="status" data-a2ui-component="Alert">
          {props.title ? <div className="sl-a2ui-alert-title">{toText(props.title)}</div> : null}
          <div className="sl-a2ui-text">{toText(props.message ?? props.text ?? '')}</div>
        </div>
      );
    },

    // ------------------------------------------------------------------
    // Screen Layer Realization Ledger Batch A (26 rich interactive kinds)
    // ------------------------------------------------------------------

    VideoEmbed: ({ props, dispatch }) => {
      const rawUrl = toText(props.url ?? props.src ?? '');
      const info = useMemo(() => parseVideoEmbedInfo(rawUrl, props.startSeconds), [rawUrl, props.startSeconds]);
      const [playingInline, setPlayingInline] = useState(Boolean(props.autoplayInline ?? false));
      const providerLabel = (props.provider || info.provider || 'video').toUpperCase();

      return (
        <div
          className="sl-a2ui-widget sl-a2ui-video-embed"
          data-a2ui-component="VideoEmbed"
          data-provider={info.provider}
          data-embed-src={info.embedSrc}
          data-no-drag="true"
        >
          <div className="sl-a2ui-widget-head">
            <div className="sl-a2ui-card-title">{toText(props.title ?? 'Video Link')}</div>
            <div className="sl-a2ui-row">
              <span className="sl-a2ui-badge is-tone-info">{providerLabel}</span>
              {info.watchUrl ? (
                <button
                  type="button"
                  className="sl-mini-btn"
                  onClick={(e) => {
                    e.stopPropagation();
                    dispatch?.({
                      event: {
                        name: 'video-embed:open',
                        context: { url: info.watchUrl, provider: info.provider, videoId: info.videoId ?? null },
                      },
                    });
                  }}
                >
                  Open
                </button>
              ) : null}
            </div>
          </div>

          {info.provider === 'video' && info.embedSrc ? (
            <video className="sl-a2ui-embed-video" src={info.embedSrc} poster={safeImageHref(props.poster)} controls playsInline />
          ) : (info.provider === 'youtube' || info.provider === 'vimeo') && info.embedSrc ? (
            playingInline ? (
              <div className="sl-a2ui-embed-aspect">
                <iframe
                  className="sl-a2ui-embed-frame"
                  src={info.embedSrc}
                  title={toText(props.title ?? `${providerLabel} Video`)}
                  sandbox="allow-scripts allow-same-origin allow-presentation"
                  allow="accelerometer; autoplay; clipboard-write; encrypted-media; gyroscope; picture-in-picture"
                  allowFullScreen
                />
              </div>
            ) : (
              <div className="sl-a2ui-embed-placeholder">
                <div className="sl-a2ui-muted sl-a2ui-mono">{info.embedSrc}</div>
                <button
                  type="button"
                  className="sl-a2ui-btn"
                  onClick={(e) => {
                    e.stopPropagation();
                    setPlayingInline(true);
                    dispatch?.({
                      event: { name: 'video-embed:play', context: { url: info.watchUrl, embedSrc: info.embedSrc, provider: info.provider } },
                    });
                  }}
                >
                  Play Inline
                </button>
              </div>
            )
          ) : (
            <div className="sl-a2ui-embed-x-card">
              <div className="sl-a2ui-text">
                {info.provider === 'x' ? `X Video Post${info.videoId ? ` #${info.videoId}` : ''}` : 'Inline Video Link'}
              </div>
              {info.watchUrl ? (
                <a className="sl-link-anchor" href={info.watchUrl} target="_blank" rel="noopener noreferrer">
                  {info.watchUrl}
                </a>
              ) : null}
              <button
                type="button"
                className="sl-a2ui-btn is-variant-secondary"
                onClick={(e) => {
                  e.stopPropagation();
                  dispatch?.({
                    event: { name: 'video-embed:play', context: { url: info.watchUrl, provider: info.provider } },
                  });
                }}
              >
                Play in Player
              </button>
            </div>
          )}

          {props.caption ? <div className="sl-a2ui-muted">{toText(props.caption)}</div> : null}
        </div>
      );
    },

    SocialPostCard: ({ props, dispatch }) => {
      const platform = (props.platform ?? 'x').toLowerCase();
      const platformBadge =
        platform === 'hn' ? 'Hacker News' : platform === 'reddit' ? 'Reddit' : platform === 'x' || platform === 'twitter' ? 'X' : 'Post';
      const author = toText(props.author ?? 'Unknown');
      const initials = author
        .split(/\s+/)
        .filter(Boolean)
        .slice(0, 2)
        .map((s) => s[0]!.toUpperCase())
        .join('') || 'U';
      const [liked, setLiked] = useState(false);
      const [bookmarked, setBookmarked] = useState(false);
      const baseVotes = typeof props.points === 'number' ? props.points : typeof props.likes === 'number' ? props.likes : 0;
      const voteCount = baseVotes + (liked ? 1 : 0);
      const href = safeWebHref(props.url);

      return (
        <article className="sl-a2ui-widget sl-a2ui-social" data-a2ui-component="SocialPostCard" data-platform={platform} data-no-drag="true">
          <div className="sl-a2ui-widget-head">
            <div className="sl-a2ui-social-author">
              <span className="sl-a2ui-avatar" aria-hidden="true">{initials}</span>
              <div className="sl-a2ui-social-meta">
                <div className="sl-a2ui-social-name">{author}</div>
                <div className="sl-a2ui-muted">
                  {[props.handle ? toText(props.handle) : '', props.subreddit ? `r/${toText(props.subreddit)}` : '', props.domain ? toText(props.domain) : '', props.timestamp ? toText(props.timestamp) : '']
                    .filter(Boolean)
                    .join(' · ')}
                </div>
              </div>
            </div>
            <span className="sl-a2ui-badge is-tone-info">{platformBadge}</span>
          </div>

          {props.title ? <div className="sl-a2ui-card-title">{toText(props.title)}</div> : null}
          {props.body || props.text ? <div className="sl-a2ui-text">{toText(props.body ?? props.text)}</div> : null}

          {Array.isArray(props.tags) && props.tags.length > 0 ? (
            <div className="sl-a2ui-row">
              {props.tags.map((t, idx) => (
                <span key={`${t}:${idx}`} className="sl-a2ui-badge">{t}</span>
              ))}
            </div>
          ) : null}

          <div className="sl-a2ui-social-actions">
            <button
              type="button"
              className={`sl-mini-btn${liked ? ' is-active' : ''}`}
              onClick={(e) => {
                e.stopPropagation();
                const next = !liked;
                setLiked(next);
                dispatch?.({ event: { name: 'social:vote', context: { platform, liked: next, url: href } } });
              }}
            >
              {platform === 'hn' || platform === 'reddit' ? '▲' : '♥'} {voteCount}
            </button>
            {typeof props.replies === 'number' ? <span className="sl-a2ui-muted">{props.replies} replies</span> : null}
            {typeof props.reposts === 'number' ? <span className="sl-a2ui-muted">{props.reposts} reposts</span> : null}
            <button
              type="button"
              className={`sl-mini-btn${bookmarked ? ' is-active' : ''}`}
              onClick={(e) => {
                e.stopPropagation();
                const next = !bookmarked;
                setBookmarked(next);
                dispatch?.({ event: { name: 'social:bookmark', context: { platform, bookmarked: next, url: href } } });
              }}
            >
              {bookmarked ? 'Saved' : 'Save'}
            </button>
            {href ? (
              <a className="sl-link-anchor" href={href} target="_blank" rel="noopener noreferrer">
                Open thread
              </a>
            ) : null}
          </div>
        </article>
      );
    },

    WebFrame: ({ props, dispatch }) => {
      const initialUrl = safeWebHref(props.url ?? props.src ?? '');
      const [inputUrl, setInputUrl] = useState(initialUrl);
      const [activeUrl, setActiveUrl] = useState(initialUrl);
      const [reloadNonce, setReloadNonce] = useState(0);

      const navigate = (raw: string) => {
        const safe = safeWebHref(raw);
        if (!safe) return;
        setActiveUrl(safe);
        setInputUrl(safe);
        dispatch?.({ event: { name: 'web-frame:navigate', context: { url: safe } } });
      };

      return (
        <div className="sl-a2ui-widget sl-a2ui-webframe" data-a2ui-component="WebFrame" data-no-drag="true">
          <form
            className="sl-a2ui-webframe-bar"
            onSubmit={(e) => {
              e.preventDefault();
              e.stopPropagation();
              navigate(inputUrl);
            }}
          >
            <input
              type="text"
              className="sl-a2ui-input sl-a2ui-webframe-url"
              value={inputUrl}
              readOnly={props.allowNavigation === false}
              aria-label="Web frame address"
              onChange={(e) => setInputUrl(e.target.value)}
            />
            {props.allowNavigation !== false ? (
              <button type="submit" className="sl-mini-btn">Go</button>
            ) : null}
            <button
              type="button"
              className="sl-mini-btn"
              onClick={(e) => {
                e.stopPropagation();
                setReloadNonce((n) => n + 1);
                dispatch?.({ event: { name: 'web-frame:reload', context: { url: activeUrl } } });
              }}
            >
              Reload
            </button>
          </form>
          {activeUrl ? (
            <iframe
              key={`${activeUrl}:${reloadNonce}`}
              className="sl-a2ui-webframe-iframe"
              src={activeUrl}
              title={toText(props.title ?? activeUrl)}
              sandbox="allow-scripts allow-forms allow-popups"
              referrerPolicy="no-referrer"
              style={props.height ? { minHeight: `${props.height}px` } : undefined}
            />
          ) : (
            <div className="sl-a2ui-alert is-tone-warning">Enter a valid https:// or relative URL to load.</div>
          )}
        </div>
      );
    },

    AudioWaveform: ({ props, dispatch }) => {
      const audioRef = useRef<HTMLAudioElement | null>(null);
      const src = safeMediaHref(props.src ?? props.url ?? '');
      const duration = Math.max(1, Number(props.durationSeconds ?? 30));
      const peaks = useMemo(() => {
        if (Array.isArray(props.peaks) && props.peaks.length > 0) {
          return props.peaks.map((p) => Math.max(0.08, Math.min(1, Number(p) || 0.2)));
        }
        return Array.from({ length: 36 }, (_, i) => 0.22 + 0.68 * Math.abs(Math.sin((i + 1) * 0.47)));
      }, [props.peaks]);

      const [playing, setPlaying] = useState(false);
      const [currentTime, setCurrentTime] = useState(0);
      const [rate, setRate] = useState(1);
      const ratio = Math.max(0, Math.min(1, currentTime / duration));

      const togglePlay = () => {
        const next = !playing;
        setPlaying(next);
        const el = audioRef.current;
        if (el && src) {
          el.playbackRate = rate;
          if (next) {
            void el.play().catch(() => {});
          } else {
            el.pause();
          }
        }
        dispatch?.({ event: { name: next ? 'audio:play' : 'audio:pause', context: { src, currentTime, rate } } });
      };

      const seekToRatio = (r: number) => {
        const clamped = Math.max(0, Math.min(1, r));
        const targetTime = clamped * duration;
        setCurrentTime(targetTime);
        if (audioRef.current && src && Number.isFinite(audioRef.current.duration) && audioRef.current.duration > 0) {
          audioRef.current.currentTime = clamped * audioRef.current.duration;
        }
        dispatch?.({ event: { name: 'audio:seek', context: { src, seconds: Number(targetTime.toFixed(2)), ratio: clamped } } });
      };

      const cycleRate = () => {
        const rates = [1, 1.25, 1.5, 2];
        const next = rates[(rates.indexOf(rate) + 1) % rates.length]!;
        setRate(next);
        if (audioRef.current) audioRef.current.playbackRate = next;
      };

      return (
        <div className="sl-a2ui-widget sl-a2ui-waveform" data-a2ui-component="AudioWaveform" data-no-drag="true">
          {src ? (
            <audio
              ref={audioRef}
              src={src}
              preload="metadata"
              onTimeUpdate={(e) => setCurrentTime(e.currentTarget.currentTime)}
              onEnded={() => setPlaying(false)}
            />
          ) : null}
          <div className="sl-a2ui-widget-head">
            <div className="sl-a2ui-card-title">{toText(props.title ?? 'Audio Clip')}</div>
            <div className="sl-a2ui-row">
              <span className="sl-a2ui-muted sl-a2ui-mono">
                {formatClockSeconds(currentTime)} / {formatClockSeconds(duration)}
              </span>
              <button type="button" className="sl-mini-btn" onClick={(e) => { e.stopPropagation(); cycleRate(); }}>
                {rate}x
              </button>
            </div>
          </div>

          <div className="sl-a2ui-waveform-row">
            <button
              type="button"
              className="sl-a2ui-btn sl-a2ui-play-btn"
              aria-label={playing ? 'Pause audio' : 'Play audio'}
              onClick={(e) => {
                e.stopPropagation();
                togglePlay();
              }}
            >
              {playing ? 'Pause' : 'Play'}
            </button>
            <svg
              className="sl-a2ui-waveform-svg"
              viewBox={`0 0 ${peaks.length * 8} 44`}
              preserveAspectRatio="none"
              role="slider"
              aria-label="Audio waveform scrubber"
              aria-valuemin={0}
              aria-valuemax={Math.round(duration)}
              aria-valuenow={Math.round(currentTime)}
              onClick={(e) => {
                e.stopPropagation();
                const rect = e.currentTarget.getBoundingClientRect();
                if (rect.width > 0) seekToRatio((e.clientX - rect.left) / rect.width);
              }}
            >
              {peaks.map((p, idx) => {
                const barH = Math.max(4, p * 38);
                const y = (44 - barH) / 2;
                const active = idx / peaks.length <= ratio;
                return (
                  <rect
                    key={idx}
                    x={idx * 8 + 1}
                    y={y}
                    width={5}
                    height={barH}
                    rx={2}
                    className={active ? 'sl-a2ui-wave-bar is-played' : 'sl-a2ui-wave-bar'}
                  />
                );
              })}
            </svg>
          </div>
          {props.caption ? <div className="sl-a2ui-muted">{toText(props.caption)}</div> : null}
        </div>
      );
    },

    VoiceLineBubble: ({ props, dispatch }) => {
      const audioRef = useRef<HTMLAudioElement | null>(null);
      const src = safeMediaHref(props.src ?? '');
      const speaker = toText(props.speaker ?? props.madeBy ?? 'Actor');
      const duration = Math.max(1, Number(props.durationSeconds ?? 8));
      const segments = Array.isArray(props.segments) ? props.segments : [];
      const fullTranscript =
        toText(props.transcript ?? '') || segments.map((s) => s.text).join(' ');
      const [playing, setPlaying] = useState(false);
      const [activeSegIdx, setActiveSegIdx] = useState(0);
      const [copied, setCopied] = useState(false);
      const peaks = Array.isArray(props.peaks) && props.peaks.length > 0
        ? props.peaks
        : [0.3, 0.7, 0.5, 0.9, 0.6, 0.85, 0.4, 0.75, 0.55, 0.95, 0.45, 0.65, 0.35, 0.7, 0.5, 0.3];

      return (
        <div className="sl-a2ui-widget sl-a2ui-voiceline" data-a2ui-component="VoiceLineBubble" data-no-drag="true">
          {src ? (
            <audio ref={audioRef} src={src} preload="metadata" onEnded={() => setPlaying(false)} />
          ) : null}
          <div className="sl-a2ui-widget-head">
            <div className="sl-a2ui-row">
              <span className="sl-a2ui-badge is-tone-info">{speaker}</span>
              {props.voiceLabel ? <span className="sl-a2ui-muted">{toText(props.voiceLabel)}</span> : null}
            </div>
            <span className="sl-a2ui-muted sl-a2ui-mono">{formatClockSeconds(duration)}</span>
          </div>

          {src ? (
            <div className="sl-a2ui-voiceline-pill">
              <button
                type="button"
                className="sl-a2ui-btn sl-a2ui-play-btn"
                onClick={(e) => {
                  e.stopPropagation();
                  const next = !playing;
                  setPlaying(next);
                  if (audioRef.current) {
                    if (next) void audioRef.current.play().catch(() => {});
                    else audioRef.current.pause();
                  }
                  dispatch?.({ event: { name: 'voice-line:play', context: { speaker, playing: next, src } } });
                }}
              >
                {playing ? 'Pause' : 'Play'}
              </button>
              <svg className="sl-a2ui-waveform-svg sl-a2ui-voiceline-wave" viewBox={`0 0 ${peaks.length * 8} 28`} preserveAspectRatio="none">
                {peaks.map((p, idx) => {
                  const h = Math.max(4, Math.min(1, Number(p) || 0.3) * 24);
                  return (
                    <rect
                      key={idx}
                      x={idx * 8 + 1}
                      y={(28 - h) / 2}
                      width={5}
                      height={h}
                      rx={2}
                      className={playing ? 'sl-a2ui-wave-bar is-played' : 'sl-a2ui-wave-bar'}
                    />
                  );
                })}
              </svg>
              <button
                type="button"
                className="sl-mini-btn"
                onClick={(e) => {
                  e.stopPropagation();
                  navigator.clipboard?.writeText(fullTranscript).catch(() => {});
                  setCopied(true);
                  setTimeout(() => setCopied(false), 1200);
                }}
              >
                {copied ? 'Copied' : 'Copy'}
              </button>
            </div>
          ) : null}

          {segments.length > 0 ? (
            <div className="sl-a2ui-voiceline-segments">
              {segments.map((seg, idx) => (
                <button
                  key={idx}
                  type="button"
                  className={`sl-a2ui-voiceline-seg${idx === activeSegIdx ? ' is-active' : ''}`}
                  onClick={(e) => {
                    e.stopPropagation();
                    setActiveSegIdx(idx);
                    if (audioRef.current && typeof seg.start === 'number') {
                      audioRef.current.currentTime = seg.start;
                    }
                    dispatch?.({
                      event: { name: 'voice-line:seek', context: { speaker, segmentIndex: idx, start: seg.start ?? 0 } },
                    });
                  }}
                >
                  {typeof seg.start === 'number' ? (
                    <span className="sl-a2ui-muted sl-a2ui-mono">{formatClockSeconds(seg.start)}</span>
                  ) : null}
                  <span>{seg.text}</span>
                </button>
              ))}
            </div>
          ) : fullTranscript ? (
            <div className="sl-a2ui-text">{fullTranscript}</div>
          ) : null}
        </div>
      );
    },

    FilePreview: ({ props, dispatch }) => {
      const fileKind = props.fileKind ?? 'doc';
      const filename = toText(props.filename ?? props.title ?? 'Untitled file');
      const pages = Array.isArray(props.pages) ? props.pages : [];
      const [pageIdx, setPageIdx] = useState(0);
      const [sheetFilter, setSheetFilter] = useState('');
      const content = toText(props.content ?? '');
      const url = safeMediaHref(props.url ?? '');
      const cols = Array.isArray(props.columns) ? props.columns : [];
      const rows = Array.isArray(props.rows) ? props.rows : [];
      const filteredRows = sheetFilter.trim()
        ? rows.filter((r) => JSON.stringify(r).toLowerCase().includes(sheetFilter.trim().toLowerCase()))
        : rows;

      const sizeLabel =
        typeof props.sizeBytes === 'number'
          ? props.sizeBytes >= 1024 * 1024
            ? `${(props.sizeBytes / (1024 * 1024)).toFixed(1)} MB`
            : `${Math.max(1, Math.round(props.sizeBytes / 1024))} KB`
          : null;

      return (
        <div className="sl-a2ui-widget sl-a2ui-file-preview" data-a2ui-component="FilePreview" data-file-kind={fileKind} data-no-drag="true">
          <div className="sl-a2ui-widget-head">
            <div className="sl-a2ui-card-title">{filename}</div>
            <div className="sl-a2ui-row">
              <span className="sl-a2ui-badge is-tone-info">{fileKind.toUpperCase()}</span>
              {sizeLabel ? <span className="sl-a2ui-muted">{sizeLabel}</span> : null}
              <button
                type="button"
                className="sl-mini-btn"
                onClick={(e) => {
                  e.stopPropagation();
                  dispatch?.({ event: { name: 'file:open', context: { filename, fileKind, url } } });
                }}
              >
                Open
              </button>
            </div>
          </div>

          {fileKind === 'pdf' ? (
            <div className="sl-a2ui-col">
              {pages.length > 0 ? (
                <>
                  <div className="sl-a2ui-row">
                    <button
                      type="button"
                      className="sl-mini-btn"
                      disabled={pageIdx <= 0}
                      onClick={(e) => {
                        e.stopPropagation();
                        setPageIdx((p) => Math.max(0, p - 1));
                      }}
                    >
                      Prev
                    </button>
                    <span className="sl-a2ui-muted sl-a2ui-mono">
                      Page {pageIdx + 1} / {pages.length}
                    </span>
                    <button
                      type="button"
                      className="sl-mini-btn"
                      disabled={pageIdx >= pages.length - 1}
                      onClick={(e) => {
                        e.stopPropagation();
                        setPageIdx((p) => Math.min(pages.length - 1, p + 1));
                      }}
                    >
                      Next
                    </button>
                  </div>
                  <div className="sl-a2ui-pdf-page">
                    {pages[pageIdx]?.imageUrl && safeImageHref(pages[pageIdx]!.imageUrl) ? (
                      <img className="sl-a2ui-img" src={safeImageHref(pages[pageIdx]!.imageUrl)} alt={`Page ${pageIdx + 1}`} />
                    ) : null}
                    <div className="sl-a2ui-text">{pages[pageIdx]?.text ?? `Page ${pageIdx + 1}`}</div>
                  </div>
                </>
              ) : url ? (
                <iframe className="sl-media-pdf sl-a2ui-pdf-frame" src={url} title={filename} />
              ) : (
                <div className="sl-a2ui-text">{content || 'PDF preview ready.'}</div>
              )}
            </div>
          ) : fileKind === 'sheet' ? (
            <div className="sl-a2ui-col">
              <input
                type="text"
                className="sl-a2ui-input"
                placeholder="Filter rows…"
                value={sheetFilter}
                onChange={(e) => setSheetFilter(e.target.value)}
              />
              <div className="sl-a2ui-table-wrap">
                <table className="sl-a2ui-table">
                  {cols.length > 0 ? (
                    <thead>
                      <tr>
                        {cols.map((c) => <th key={c}>{c}</th>)}
                      </tr>
                    </thead>
                  ) : null}
                  <tbody>
                    {filteredRows.map((row, rIdx) => (
                      <tr key={rIdx}>
                        {Array.isArray(row)
                          ? row.map((cell, cIdx) => <td key={cIdx}>{toText(cell)}</td>)
                          : cols.map((c) => <td key={c}>{toText((row as Record<string, unknown>)[c])}</td>)}
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            </div>
          ) : fileKind === 'code' ? (
            <div className="sl-code-wrap sl-a2ui-code">
              <div className="sl-code-bar">
                <span className="sl-code-lang">{props.language || props.mime || 'code'}</span>
              </div>
              <pre className="sl-code-pre">
                {content.split('\n').map((line, i) => (
                  <div key={i} className="sl-a2ui-code-line">
                    <span className="sl-a2ui-line-no">{i + 1}</span>
                    <span>{line}</span>
                  </div>
                ))}
              </pre>
            </div>
          ) : (
            <div className="sl-a2ui-markdown-view">{renderReactMarkdown(content)}</div>
          )}
        </div>
      );
    },

    FileByteSlice: ({ props, dispatch }) => {
      const start = Math.max(0, Number(props.byteStart ?? 0));
      const end = Math.max(start, Number(props.byteEnd ?? start + 4096));
      const total = Math.max(end, Number(props.totalBytes ?? end)) || 1;
      const step = Math.max(256, Number(props.rangeStepBytes ?? Math.max(1024, end - start)));
      const [mode, setMode] = useState<'utf8' | 'hex'>('utf8');
      const excerpt = toText(props.excerpt ?? '');
      const hexPreview = useMemo(() => {
        if (props.hexPreview) return toText(props.hexPreview);
        const bytes = new TextEncoder().encode(excerpt.slice(0, 64));
        return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join(' ');
      }, [props.hexPreview, excerpt]);
      const leftPct = (start / total) * 100;
      const widthPct = Math.max(2, ((end - start) / total) * 100);

      const requestSlice = (nextStart: number) => {
        const clampedStart = Math.max(0, Math.min(total - 1, nextStart));
        const clampedEnd = Math.min(total, clampedStart + step);
        dispatch?.({
          event: {
            name: 'files:read-range',
            context: {
              fileId: props.fileId ?? null,
              blake3: props.blake3 ?? null,
              filename: props.filename ?? null,
              byteStart: clampedStart,
              byteEnd: clampedEnd,
            },
          },
        });
      };

      return (
        <div className="sl-a2ui-widget sl-a2ui-byte-slice" data-a2ui-component="FileByteSlice" data-no-drag="true">
          <div className="sl-a2ui-widget-head">
            <div className="sl-a2ui-card-title">{toText(props.filename ?? props.title ?? 'Files Byte Slice')}</div>
            <span className="sl-a2ui-badge is-tone-success">Zero-copy range</span>
          </div>

          <div className="sl-a2ui-row">
            <span className="sl-a2ui-muted sl-a2ui-mono">
              bytes {start}..{end} / {total}
            </span>
            {props.blake3 ? (
              <span className="sl-a2ui-badge sl-a2ui-mono">blake3:{props.blake3.slice(0, 12)}</span>
            ) : null}
          </div>

          <div className="sl-a2ui-range-track" aria-label="Slice position in original file">
            <div
              className="sl-a2ui-range-window"
              style={{ left: `${leftPct}%`, width: `${Math.min(100 - leftPct, widthPct)}%` }}
            />
          </div>

          <div className="sl-a2ui-row">
            <button
              type="button"
              className={`sl-mini-btn${mode === 'utf8' ? ' is-active' : ''}`}
              onClick={(e) => { e.stopPropagation(); setMode('utf8'); }}
            >
              UTF-8
            </button>
            <button
              type="button"
              className={`sl-mini-btn${mode === 'hex' ? ' is-active' : ''}`}
              onClick={(e) => { e.stopPropagation(); setMode('hex'); }}
            >
              Hex
            </button>
            <button
              type="button"
              className="sl-mini-btn"
              disabled={start <= 0}
              onClick={(e) => { e.stopPropagation(); requestSlice(start - step); }}
            >
              Prev range
            </button>
            <button
              type="button"
              className="sl-mini-btn"
              disabled={end >= total}
              onClick={(e) => { e.stopPropagation(); requestSlice(end); }}
            >
              Next range
            </button>
          </div>

          <pre className="sl-code-pre">{mode === 'hex' ? hexPreview || '(empty)' : excerpt || '(empty slice)'}</pre>
        </div>
      );
    },

    RunnableCode: ({ props, dispatch }) => {
      const [code, setCode] = useState(toText(props.code ?? ''));
      const [localStatus, setLocalStatus] = useState(toText(props.status ?? 'idle'));
      const [cleared, setCleared] = useState(false);
      const language = props.language || 'python';
      const stdout = cleared ? '' : toText(props.stdout ?? '');
      const stderr = cleared ? '' : toText(props.stderr ?? '');

      return (
        <div className="sl-a2ui-widget sl-a2ui-runnable" data-a2ui-component="RunnableCode" data-no-drag="true">
          <div className="sl-a2ui-widget-head">
            <div className="sl-a2ui-row">
              <div className="sl-a2ui-card-title">{toText(props.filename ?? props.title ?? 'Runnable Code')}</div>
              <span className="sl-a2ui-badge">{language}</span>
              <span className={`sl-a2ui-badge is-tone-${localStatus === 'failed' ? 'error' : localStatus === 'running' ? 'warning' : 'success'}`}>
                {localStatus}
              </span>
            </div>
            <div className="sl-a2ui-row">
              <button
                type="button"
                className="sl-a2ui-btn"
                onClick={(e) => {
                  e.stopPropagation();
                  setCleared(false);
                  setLocalStatus('running');
                  dispatch?.({
                    event: {
                      name: 'code:run',
                      context: { code, language, filename: props.filename ?? null },
                    },
                  });
                }}
              >
                Run
              </button>
              <button
                type="button"
                className="sl-mini-btn"
                onClick={(e) => {
                  e.stopPropagation();
                  setCleared(true);
                }}
              >
                Clear
              </button>
            </div>
          </div>

          <div className="sl-a2ui-split-pane">
            <div className="sl-a2ui-split-col">
              <div className="sl-a2ui-pane-label">Source</div>
              {props.editable !== false ? (
                <textarea
                  className="sl-a2ui-input sl-a2ui-code-editor"
                  value={code}
                  aria-label="Code source editor"
                  spellCheck={false}
                  onChange={(e) => setCode(e.target.value)}
                />
              ) : (
                <pre className="sl-code-pre"><code>{code}</code></pre>
              )}
            </div>
            <div className="sl-a2ui-split-col">
              <div className="sl-a2ui-pane-label">
                Output
                {typeof props.exitCode === 'number' ? ` · exit ${props.exitCode}` : ''}
                {typeof props.durationMs === 'number' ? ` · ${props.durationMs}ms` : ''}
              </div>
              <pre className="sl-code-pre sl-a2ui-run-output">
                {stdout ? <div className="sl-a2ui-stdout">{stdout}</div> : null}
                {stderr ? <div className="sl-diff-del">{stderr}</div> : null}
                {!stdout && !stderr ? <span className="sl-a2ui-muted">Click Run to execute…</span> : null}
              </pre>
            </div>
          </div>
        </div>
      );
    },

    TerminalTail: ({ props, dispatch }) => {
      const [filter, setFilter] = useState('');
      const [level, setLevel] = useState<'all' | 'info' | 'warn' | 'error'>('all');
      const [following, setFollowing] = useState(props.follow !== false);
      const rawLines = Array.isArray(props.lines) ? props.lines : [];
      const normalized = rawLines.map((entry, idx) =>
        typeof entry === 'string'
          ? { idx: idx + 1, ts: '', level: 'info', text: entry }
          : { idx: idx + 1, ts: entry.ts ?? '', level: (entry.level ?? 'info').toLowerCase(), text: entry.text },
      );
      const visible = normalized.filter((row) => {
        if (level !== 'all' && row.level !== level) return false;
        if (filter.trim() && !row.text.toLowerCase().includes(filter.trim().toLowerCase())) return false;
        return true;
      });
      const status = toText(props.status ?? 'running');

      return (
        <div className="sl-a2ui-widget sl-a2ui-terminal" data-a2ui-component="TerminalTail" data-no-drag="true">
          <div className="sl-a2ui-widget-head">
            <div className="sl-a2ui-row">
              <div className="sl-a2ui-card-title">{toText(props.title ?? 'Terminal Tail')}</div>
              <span className={`sl-a2ui-badge is-tone-${status === 'failed' ? 'error' : status === 'succeeded' ? 'success' : 'warning'}`}>
                {status}
              </span>
            </div>
            <div className="sl-a2ui-row">
              <button
                type="button"
                className={`sl-mini-btn${following ? ' is-active' : ''}`}
                onClick={(e) => { e.stopPropagation(); setFollowing((f) => !f); }}
              >
                {following ? 'Following' : 'Paused'}
              </button>
              <button
                type="button"
                className="sl-mini-btn"
                onClick={(e) => {
                  e.stopPropagation();
                  dispatch?.({ event: { name: 'terminal:stop', context: { jobId: props.jobId ?? null } } });
                }}
              >
                Stop
              </button>
            </div>
          </div>

          {props.command ? <div className="sl-a2ui-muted sl-a2ui-mono">$ {toText(props.command)}</div> : null}

          <div className="sl-a2ui-row">
            <input
              type="text"
              className="sl-a2ui-input sl-a2ui-flex-1"
              placeholder="Filter log lines…"
              value={filter}
              onChange={(e) => setFilter(e.target.value)}
            />
            {(['all', 'info', 'warn', 'error'] as const).map((lv) => (
              <button
                key={lv}
                type="button"
                className={`sl-mini-btn${level === lv ? ' is-active' : ''}`}
                onClick={(e) => { e.stopPropagation(); setLevel(lv); }}
              >
                {lv}
              </button>
            ))}
          </div>

          <pre className="sl-code-pre sl-a2ui-terminal-log">
            {visible.length === 0 ? (
              <span className="sl-a2ui-muted">No matching log lines.</span>
            ) : (
              visible.map((line) => (
                <div key={line.idx} className={`sl-a2ui-term-line is-level-${line.level}`}>
                  <span className="sl-a2ui-line-no">{line.idx}</span>
                  {line.ts ? <span className="sl-a2ui-muted">{line.ts} </span> : null}
                  <span>{line.text}</span>
                </div>
              ))
            )}
          </pre>
        </div>
      );
    },

    DataChart: ({ props, dispatch }) => {
      const [mode, setMode] = useState<'bar' | 'line' | 'area' | 'sparkline'>(props.chartType ?? 'bar');
      const [showSql, setShowSql] = useState(false);
      const [selectedIdx, setSelectedIdx] = useState<number | null>(null);

      const dataPoints = useMemo(() => {
        if (Array.isArray(props.points) && props.points.length > 0) {
          return props.points.map((p) => ({ label: p.label, value: Number(p.value) || 0, note: p.note }));
        }
        const rows = Array.isArray(props.rows) ? props.rows : [];
        if (rows.length === 0) return [];
        const firstKeys = Object.keys(rows[0] ?? {});
        const xKey = props.xKey || firstKeys[0] || 'label';
        const yKey =
          props.yKey ||
          firstKeys.find((k) => k !== xKey && typeof rows[0]?.[k] === 'number') ||
          firstKeys[1] ||
          'value';
        return rows.map((row, idx) => ({
          label: toText(row[xKey] ?? `#${idx + 1}`),
          value: Number(row[yKey] ?? 0) || 0,
          note: undefined,
        }));
      }, [props.points, props.rows, props.xKey, props.yKey]);

      const maxVal = Math.max(1, ...dataPoints.map((d) => Math.abs(d.value)));
      const chartW = 360;
      const chartH = mode === 'sparkline' ? 76 : 150;
      const padX = 18;
      const padY = 16;
      const plotW = chartW - padX * 2;
      const plotH = chartH - padY * 2;

      const coords = dataPoints.map((d, idx) => {
        const x = dataPoints.length === 1 ? padX + plotW / 2 : padX + (idx / (dataPoints.length - 1)) * plotW;
        const y = padY + plotH - (Math.max(0, d.value) / maxVal) * plotH;
        return { x, y, ...d };
      });
      const polyPoints = coords.map((c) => `${c.x.toFixed(1)},${c.y.toFixed(1)}`).join(' ');
      const areaPath =
        coords.length > 0
          ? `M ${coords[0]!.x.toFixed(1)} ${(padY + plotH).toFixed(1)} ` +
            coords.map((c) => `L ${c.x.toFixed(1)} ${c.y.toFixed(1)}`).join(' ') +
            ` L ${coords[coords.length - 1]!.x.toFixed(1)} ${(padY + plotH).toFixed(1)} Z`
          : '';
      const activePoint = selectedIdx !== null ? dataPoints[selectedIdx] : null;

      return (
        <div className="sl-a2ui-widget sl-a2ui-chart" data-a2ui-component="DataChart" data-chart-type={mode} data-no-drag="true">
          <div className="sl-a2ui-widget-head">
            <div>
              <div className="sl-a2ui-card-title">{toText(props.title ?? 'Chart')}</div>
              {props.subtitle ? <div className="sl-a2ui-muted">{toText(props.subtitle)}</div> : null}
            </div>
            <div className="sl-a2ui-row">
              {(['bar', 'line', 'area'] as const).map((ct) => (
                <button
                  key={ct}
                  type="button"
                  className={`sl-mini-btn${mode === ct ? ' is-active' : ''}`}
                  onClick={(e) => { e.stopPropagation(); setMode(ct); }}
                >
                  {ct}
                </button>
              ))}
              {props.sql ? (
                <button
                  type="button"
                  className={`sl-mini-btn${showSql ? ' is-active' : ''}`}
                  onClick={(e) => { e.stopPropagation(); setShowSql((s) => !s); }}
                >
                  SQL
                </button>
              ) : null}
            </div>
          </div>

          {showSql && props.sql ? <pre className="sl-code-pre">{toText(props.sql)}</pre> : null}

          <svg className="sl-a2ui-chart-svg" viewBox={`0 0 ${chartW} ${chartH}`} role="img" aria-label={toText(props.title ?? 'Data chart')}>
            <line x1={padX} y1={padY + plotH} x2={chartW - padX} y2={padY + plotH} className="sl-a2ui-chart-axis" />
            <line x1={padX} y1={padY} x2={chartW - padX} y2={padY} className="sl-a2ui-chart-grid" />
            {mode === 'bar'
              ? dataPoints.map((d, idx) => {
                  const slotW = plotW / Math.max(1, dataPoints.length);
                  const barW = Math.max(8, slotW * 0.62);
                  const barH = Math.max(2, (Math.max(0, d.value) / maxVal) * plotH);
                  const x = padX + idx * slotW + (slotW - barW) / 2;
                  const y = padY + plotH - barH;
                  return (
                    <rect
                      key={`${d.label}:${idx}`}
                      x={x}
                      y={y}
                      width={barW}
                      height={barH}
                      rx={3}
                      className={`sl-a2ui-chart-bar${selectedIdx === idx ? ' is-selected' : ''}`}
                      onClick={(e) => {
                        e.stopPropagation();
                        setSelectedIdx(idx);
                        dispatch?.({ event: { name: 'chart:select-point', context: { index: idx, ...d } } });
                      }}
                    />
                  );
                })
              : (
                <>
                  {mode === 'area' && areaPath ? <path d={areaPath} className="sl-a2ui-chart-area" /> : null}
                  {polyPoints ? <polyline points={polyPoints} className="sl-a2ui-chart-line" fill="none" /> : null}
                  {coords.map((c, idx) => (
                    <circle
                      key={`${c.label}:${idx}`}
                      cx={c.x}
                      cy={c.y}
                      r={selectedIdx === idx ? 5 : 3.5}
                      className="sl-a2ui-chart-dot"
                      onClick={(e) => {
                        e.stopPropagation();
                        setSelectedIdx(idx);
                        dispatch?.({ event: { name: 'chart:select-point', context: { index: idx, label: c.label, value: c.value } } });
                      }}
                    />
                  ))}
                </>
              )}
          </svg>

          <div className="sl-a2ui-chart-labels">
            {dataPoints.map((d, idx) => (
              <span key={`${d.label}:${idx}`} className="sl-a2ui-muted">{d.label}</span>
            ))}
          </div>

          {activePoint ? (
            <div className="sl-a2ui-muted">
              Selected: <strong>{activePoint.label}</strong> = {activePoint.value}
              {props.unit ? ` ${toText(props.unit)}` : ''}
            </div>
          ) : null}
        </div>
      );
    },

    EditableTable: ({ props, dispatch }) => {
      const cols = useMemo(() => {
        const rawCols = Array.isArray(props.columns) ? props.columns : [];
        if (rawCols.length > 0) {
          return rawCols.map((c) =>
            typeof c === 'string'
              ? { key: c, label: c, editable: true, sortable: true }
              : { key: c.key, label: c.label ?? c.key, editable: c.editable !== false, sortable: c.sortable !== false },
          );
        }
        const firstRow = Array.isArray(props.rows) && props.rows[0] ? props.rows[0] : {};
        return Object.keys(firstRow).map((k) => ({ key: k, label: k, editable: true, sortable: true }));
      }, [props.columns, props.rows]);

      const [rows, setRows] = useState<Array<Record<string, unknown>>>(() =>
        Array.isArray(props.rows) ? props.rows.map((r) => ({ ...r })) : [],
      );
      const [filter, setFilter] = useState('');
      const [sortKey, setSortKey] = useState<string | null>(null);
      const [sortDir, setSortDir] = useState<'asc' | 'desc'>('asc');
      const [editing, setEditing] = useState<{ rIdx: number; colKey: string; draft: string } | null>(null);

      const indexedRows = rows
        .map((row, origIdx) => ({ row, origIdx }))
        .filter(({ row }) =>
          !filter.trim() ||
          cols.some((c) => toText(row[c.key]).toLowerCase().includes(filter.trim().toLowerCase())),
        );

      if (sortKey) {
        indexedRows.sort((a, b) => {
          const av = toText(a.row[sortKey]);
          const bv = toText(b.row[sortKey]);
          const an = Number(av);
          const bn = Number(bv);
          const cmp = Number.isFinite(an) && Number.isFinite(bn) && av !== '' && bv !== ''
            ? an - bn
            : av.localeCompare(bv);
          return sortDir === 'asc' ? cmp : -cmp;
        });
      }

      const commitEdit = () => {
        if (!editing) return;
        const { rIdx, colKey, draft } = editing;
        const prev = rows[rIdx]?.[colKey];
        setRows((cur) => cur.map((r, i) => (i === rIdx ? { ...r, [colKey]: draft } : r)));
        setEditing(null);
        dispatch?.({
          event: { name: 'table:cell-edit', context: { rowIndex: rIdx, columnKey: colKey, previousValue: prev, value: draft } },
        });
      };

      const addRow = () => {
        const blank: Record<string, unknown> = {};
        for (const c of cols) blank[c.key] = '';
        setRows((cur) => [...cur, blank]);
        dispatch?.({ event: { name: 'table:add-row', context: { rowIndex: rows.length } } });
      };

      return (
        <div className="sl-a2ui-widget sl-a2ui-editable-table" data-a2ui-component="EditableTable" data-no-drag="true">
          <div className="sl-a2ui-widget-head">
            <div>
              <div className="sl-a2ui-card-title">{toText(props.title ?? 'Editable Table')}</div>
              {props.caption ? <div className="sl-a2ui-muted">{toText(props.caption)}</div> : null}
            </div>
            <div className="sl-a2ui-row">
              <input
                type="text"
                className="sl-a2ui-input"
                placeholder="Search…"
                value={filter}
                onChange={(e) => setFilter(e.target.value)}
              />
              {props.allowAddRow !== false ? (
                <button type="button" className="sl-mini-btn" onClick={(e) => { e.stopPropagation(); addRow(); }}>
                  + Row
                </button>
              ) : null}
            </div>
          </div>

          <div className="sl-a2ui-table-wrap">
            <table className="sl-a2ui-table">
              <thead>
                <tr>
                  {cols.map((c) => (
                    <th key={c.key}>
                      <button
                        type="button"
                        className="sl-a2ui-sort-btn"
                        onClick={(e) => {
                          e.stopPropagation();
                          if (!c.sortable) return;
                          if (sortKey === c.key) setSortDir((d) => (d === 'asc' ? 'desc' : 'asc'));
                          else {
                            setSortKey(c.key);
                            setSortDir('asc');
                          }
                        }}
                      >
                        {c.label}
                        {sortKey === c.key ? (sortDir === 'asc' ? ' ↑' : ' ↓') : ''}
                      </button>
                    </th>
                  ))}
                </tr>
              </thead>
              <tbody>
                {indexedRows.map(({ row, origIdx }) => (
                  <tr key={origIdx}>
                    {cols.map((c) => {
                      const isEditing = editing?.rIdx === origIdx && editing?.colKey === c.key;
                      const val = toText(row[c.key]);
                      return (
                        <td key={c.key} className={c.editable ? 'sl-a2ui-cell-editable' : undefined}>
                          {isEditing ? (
                            <input
                              type="text"
                              className="sl-a2ui-input sl-a2ui-cell-input"
                              autoFocus
                              value={editing.draft}
                              onChange={(e) => setEditing({ rIdx: origIdx, colKey: c.key, draft: e.target.value })}
                              onBlur={commitEdit}
                              onKeyDown={(e) => {
                                if (e.key === 'Enter') commitEdit();
                                if (e.key === 'Escape') setEditing(null);
                              }}
                            />
                          ) : (
                            <button
                              type="button"
                              className="sl-a2ui-cell-btn"
                              onClick={(e) => {
                                e.stopPropagation();
                                if (c.editable) setEditing({ rIdx: origIdx, colKey: c.key, draft: val });
                              }}
                            >
                              {val || '—'}
                            </button>
                          )}
                        </td>
                      );
                    })}
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </div>
      );
    },

    PinMap: ({ props, dispatch }) => {
      const pins = Array.isArray(props.pins) ? props.pins : [];
      const [selectedIdx, setSelectedIdx] = useState(0);
      const [zoom, setZoom] = useState(1);

      const projected = useMemo(() => {
        if (pins.length === 0) return [];
        const lats = pins.map((p) => p.lat);
        const lngs = pins.map((p) => p.lng);
        const minLat = Math.min(...lats) - 0.5;
        const maxLat = Math.max(...lats) + 0.5;
        const minLng = Math.min(...lngs) - 0.5;
        const maxLng = Math.max(...lngs) + 0.5;
        const spanLat = Math.max(0.01, maxLat - minLat);
        const spanLng = Math.max(0.01, maxLng - minLng);
        return pins.map((p, idx) => ({
          ...p,
          id: p.id || `pin:${idx}`,
          cx: 36 + ((p.lng - minLng) / spanLng) * 288,
          cy: 154 - ((p.lat - minLat) / spanLat) * 128,
        }));
      }, [pins]);

      const activePin = projected[selectedIdx] ?? null;

      return (
        <div className="sl-a2ui-widget sl-a2ui-pinmap" data-a2ui-component="PinMap" data-no-drag="true">
          <div className="sl-a2ui-widget-head">
            <div>
              <div className="sl-a2ui-card-title">{toText(props.title ?? 'Map')}</div>
              {props.regionLabel ? <div className="sl-a2ui-muted">{toText(props.regionLabel)}</div> : null}
            </div>
            <div className="sl-a2ui-row">
              <button type="button" className="sl-mini-btn" onClick={(e) => { e.stopPropagation(); setZoom((z) => Math.max(0.75, +(z - 0.25).toFixed(2))); }}>−</button>
              <span className="sl-a2ui-muted sl-a2ui-mono">{Math.round(zoom * 100)}%</span>
              <button type="button" className="sl-mini-btn" onClick={(e) => { e.stopPropagation(); setZoom((z) => Math.min(2.5, +(z + 0.25).toFixed(2))); }}>+</button>
            </div>
          </div>

          <div className="sl-a2ui-map-stage">
            <svg className="sl-a2ui-map-svg" viewBox="0 0 360 180" role="img" aria-label={toText(props.title ?? 'Pin map')}>
              <g transform={`translate(${180 * (1 - zoom)}, ${90 * (1 - zoom)}) scale(${zoom})`}>
                {[30, 60, 90, 120, 150].map((y) => (
                  <line key={`h:${y}`} x1={0} y1={y} x2={360} y2={y} className="sl-a2ui-chart-grid" />
                ))}
                {[60, 120, 180, 240, 300].map((x) => (
                  <line key={`v:${x}`} x1={x} y1={0} x2={x} y2={180} className="sl-a2ui-chart-grid" />
                ))}
                {projected.map((pin, idx) => (
                  <g
                    key={pin.id}
                    className={`sl-a2ui-map-pin${idx === selectedIdx ? ' is-selected' : ''}`}
                    transform={`translate(${pin.cx}, ${pin.cy})`}
                    onClick={(e) => {
                      e.stopPropagation();
                      setSelectedIdx(idx);
                      dispatch?.({
                        event: { name: 'map:select-pin', context: { id: pin.id, label: pin.label, lat: pin.lat, lng: pin.lng } },
                      });
                    }}
                  >
                    <circle r={idx === selectedIdx ? 8 : 6} className="sl-a2ui-map-pin-dot" />
                    <text x={11} y={4} className="sl-a2ui-map-pin-label">{pin.label}</text>
                  </g>
                ))}
              </g>
            </svg>
          </div>

          {activePin ? (
            <div className="sl-a2ui-map-detail">
              <strong>{activePin.label}</strong>
              <span className="sl-a2ui-muted sl-a2ui-mono">
                {activePin.lat.toFixed(4)}, {activePin.lng.toFixed(4)}
              </span>
              {activePin.note ? <span className="sl-a2ui-muted"> · {activePin.note}</span> : null}
            </div>
          ) : null}
        </div>
      );
    },

    SvgEditor: ({ props, dispatch }) => {
      const defaultSvg =
        '<svg viewBox="0 0 240 120" xmlns="http://www.w3.org/2000/svg"><rect x="16" y="18" width="90" height="84" rx="12" fill="none" stroke="currentColor" stroke-width="2.5"/><circle cx="172" cy="60" r="36" fill="none" stroke="var(--accent-primary)" stroke-width="2.5"/></svg>';
      const [svgSrc, setSvgSrc] = useState(toText(props.svg ?? defaultSvg));
      const [showSource, setShowSource] = useState(false);
      const safeSvg = useMemo(() => sanitizeSvgMarkup(svgSrc), [svgSrc]);

      const appendCircle = () => {
        const idx = (svgSrc.match(/<circle/g)?.length ?? 0) + 1;
        const cx = 40 + ((idx * 37) % 170);
        const cy = 32 + ((idx * 23) % 60);
        const next = svgSrc.includes('</svg>')
          ? svgSrc.replace(
              '</svg>',
              `<circle cx="${cx}" cy="${cy}" r="14" fill="none" stroke="var(--color-info)" stroke-width="2"/></svg>`,
            )
          : svgSrc;
        setSvgSrc(next);
        dispatch?.({ event: { name: 'svg:update', context: { svg: next } } });
      };

      return (
        <div className="sl-a2ui-widget sl-a2ui-svg-editor" data-a2ui-component="SvgEditor" data-no-drag="true">
          <div className="sl-a2ui-widget-head">
            <div className="sl-a2ui-card-title">{toText(props.title ?? 'SVG Vector')}</div>
            <div className="sl-a2ui-row">
              {props.editable !== false ? (
                <>
                  <button type="button" className="sl-mini-btn" onClick={(e) => { e.stopPropagation(); appendCircle(); }}>
                    + Shape
                  </button>
                  <button
                    type="button"
                    className={`sl-mini-btn${showSource ? ' is-active' : ''}`}
                    onClick={(e) => { e.stopPropagation(); setShowSource((s) => !s); }}
                  >
                    {showSource ? 'Hide SVG' : 'Edit SVG'}
                  </button>
                </>
              ) : null}
            </div>
          </div>

          <div
            className="sl-a2ui-svg-canvas"
            // Safe: sanitized via sanitizeSvgMarkup (strips script, foreignObject, iframe, on* handlers, javascript: URIs)
            dangerouslySetInnerHTML={{ __html: safeSvg }}
          />

          {showSource ? (
            <textarea
              className="sl-a2ui-input sl-a2ui-code-editor"
              aria-label="SVG vector source"
              value={svgSrc}
              spellCheck={false}
              onChange={(e) => {
                setSvgSrc(e.target.value);
                dispatch?.({ event: { name: 'svg:update', context: { svg: e.target.value } } });
              }}
            />
          ) : null}
        </div>
      );
    },

    StickyNote: ({ props, dispatch }) => {
      const [body, setBody] = useState(toText(props.text ?? props.content ?? ''));
      const [pinned, setPinned] = useState(Boolean(props.pinned));
      const tone = props.tone || 'warning';
      const sourceMode = props.sourceMode ?? 'written';

      return (
        <div className={`sl-a2ui-widget sl-a2ui-sticky is-tone-${tone}`} data-a2ui-component="StickyNote" data-source-mode={sourceMode} data-no-drag="true">
          <div className="sl-a2ui-widget-head">
            <div className="sl-a2ui-row">
              <span className="sl-a2ui-badge is-tone-info">{sourceMode === 'spoken' ? 'Spoken note' : 'Written note'}</span>
              {props.madeBy ? <span className="sl-a2ui-muted">{toText(props.madeBy)}</span> : null}
            </div>
            <button
              type="button"
              className={`sl-mini-btn${pinned ? ' is-active' : ''}`}
              onClick={(e) => {
                e.stopPropagation();
                const next = !pinned;
                setPinned(next);
                dispatch?.({ event: { name: 'sticky-note:pin', context: { pinned: next } } });
              }}
            >
              {pinned ? 'Pinned' : 'Pin'}
            </button>
          </div>
          {props.title ? <div className="sl-a2ui-card-title">{toText(props.title)}</div> : null}
          <textarea
            className="sl-a2ui-sticky-input"
            aria-label="Sticky note text"
            value={body}
            placeholder="Write or dictate a note…"
            onChange={(e) => {
              setBody(e.target.value);
              dispatch?.({ event: { name: 'sticky-note:update', context: { text: e.target.value, sourceMode } } });
            }}
          />
          {Array.isArray(props.tags) && props.tags.length > 0 ? (
            <div className="sl-a2ui-row">
              {props.tags.map((tag, idx) => (
                <span key={`${tag}:${idx}`} className="sl-a2ui-badge">#{tag}</span>
              ))}
            </div>
          ) : null}
        </div>
      );
    },

    TimerCard: ({ props, dispatch }) => {
      const mode = props.mode ?? 'countdown';
      const duration = Math.max(1, Number(props.durationSeconds ?? 300));
      const [elapsed, setElapsed] = useState(Math.max(0, Number(props.initialElapsedSeconds ?? 0)));
      const [running, setRunning] = useState(Boolean(props.autoStart));
      const [laps, setLaps] = useState<number[]>([]);

      useEffect(() => {
        if (!running) return undefined;
        const id = window.setInterval(() => {
          setElapsed((prev) => {
            const next = prev + 1;
            if (mode === 'countdown' && next >= duration) {
              setRunning(false);
              dispatch?.({ event: { name: 'timer:complete', context: { mode, durationSeconds: duration } } });
              return duration;
            }
            return next;
          });
        }, 1000);
        return () => window.clearInterval(id);
      }, [running, mode, duration, dispatch]);

      const displayedSec = mode === 'countdown' ? Math.max(0, duration - elapsed) : elapsed;
      const pct = mode === 'countdown' ? Math.max(0, Math.min(100, ((duration - elapsed) / duration) * 100)) : 100;

      return (
        <div className="sl-a2ui-widget sl-a2ui-timer" data-a2ui-component="TimerCard" data-timer-mode={mode} data-no-drag="true">
          <div className="sl-a2ui-widget-head">
            <div className="sl-a2ui-card-title">{toText(props.title ?? props.label ?? (mode === 'countdown' ? 'Countdown' : 'Stopwatch'))}</div>
            <span className="sl-a2ui-badge">{mode}</span>
          </div>
          <div className="sl-a2ui-timer-clock" data-testid="timer-readout">
            {formatClockSeconds(displayedSec, duration >= 3600 || elapsed >= 3600)}
          </div>
          {mode === 'countdown' ? (
            <div className="sl-a2ui-progress">
              <div className="sl-a2ui-progress-fill" style={{ width: `${pct}%` }} />
            </div>
          ) : null}
          <div className="sl-a2ui-row">
            <button
              type="button"
              className="sl-a2ui-btn"
              onClick={(e) => {
                e.stopPropagation();
                setRunning((r) => !r);
              }}
            >
              {running ? 'Pause' : 'Start'}
            </button>
            <button
              type="button"
              className="sl-mini-btn"
              onClick={(e) => {
                e.stopPropagation();
                setRunning(false);
                setElapsed(0);
                setLaps([]);
              }}
            >
              Reset
            </button>
            {mode === 'stopwatch' ? (
              <button
                type="button"
                className="sl-mini-btn"
                onClick={(e) => {
                  e.stopPropagation();
                  setLaps((prev) => [...prev, elapsed]);
                  dispatch?.({ event: { name: 'timer:lap', context: { lapNumber: laps.length + 1, seconds: elapsed } } });
                }}
              >
                Lap
              </button>
            ) : null}
          </div>
          {laps.length > 0 ? (
            <div className="sl-a2ui-timer-laps">
              {laps.map((l, idx) => (
                <div key={idx} className="sl-a2ui-muted sl-a2ui-mono">
                  Lap {idx + 1}: {formatClockSeconds(l)}
                </div>
              ))}
            </div>
          ) : null}
        </div>
      );
    },

    LiveCounter: ({ props, dispatch }) => {
      const [val, setVal] = useState(Number(props.value ?? 0));
      const fmt = props.format ?? 'number';
      const formatted = useMemo(() => {
        if (fmt === 'currency') {
          try {
            return new Intl.NumberFormat('en-US', { style: 'currency', currency: props.currency || 'USD', maximumFractionDigits: 0 }).format(val);
          } catch {
            return `$${val.toLocaleString('en-US')}`;
          }
        }
        if (fmt === 'percent') return `${val}%`;
        if (fmt === 'compact') {
          if (Math.abs(val) >= 1_000_000) return `${(val / 1_000_000).toFixed(1)}M`;
          if (Math.abs(val) >= 1_000) return `${(val / 1_000).toFixed(1)}K`;
        }
        return val.toLocaleString('en-US');
      }, [val, fmt, props.currency]);

      const history = Array.isArray(props.history) && props.history.length > 1 ? props.history : [];
      const hMax = Math.max(1, ...history);
      const hMin = Math.min(0, ...history);
      const hSpan = Math.max(1, hMax - hMin);
      const sparkPts = history
        .map((n, i) => `${(i / (history.length - 1)) * 180},${34 - ((n - hMin) / hSpan) * 28}`)
        .join(' ');
      const targetPct = typeof props.target === 'number' && props.target > 0 ? Math.min(100, Math.max(0, (val / props.target) * 100)) : null;

      return (
        <div className="sl-a2ui-widget sl-a2ui-counter" data-a2ui-component="LiveCounter" data-no-drag="true">
          <div className="sl-a2ui-widget-head">
            <div className="sl-a2ui-muted">{toText(props.label ?? props.title ?? 'Live Counter')}</div>
            {props.delta ? <span className="sl-a2ui-badge is-tone-success">{toText(props.delta)}</span> : null}
          </div>
          <div className="sl-a2ui-counter-value">
            {formatted}
            {props.unit ? <span className="sl-a2ui-metric-unit">{toText(props.unit)}</span> : null}
          </div>
          {sparkPts ? (
            <svg className="sl-a2ui-sparkline" viewBox="0 0 180 38" preserveAspectRatio="none">
              <polyline points={sparkPts} fill="none" className="sl-a2ui-chart-line" />
            </svg>
          ) : null}
          {targetPct !== null ? (
            <div className="sl-a2ui-col">
              <div className="sl-a2ui-progress">
                <div className="sl-a2ui-progress-fill" style={{ width: `${targetPct}%` }} />
              </div>
              <div className="sl-a2ui-muted">{Math.round(targetPct)}% of target ({props.target})</div>
            </div>
          ) : null}
          <div className="sl-a2ui-row">
            {props.adjustable !== false ? (
              <>
                <button
                  type="button"
                  className="sl-mini-btn"
                  onClick={(e) => {
                    e.stopPropagation();
                    const next = val - 1;
                    setVal(next);
                    dispatch?.({ event: { name: 'counter:adjust', context: { value: next, delta: -1 } } });
                  }}
                >
                  −1
                </button>
                <button
                  type="button"
                  className="sl-mini-btn"
                  onClick={(e) => {
                    e.stopPropagation();
                    const next = val + 1;
                    setVal(next);
                    dispatch?.({ event: { name: 'counter:adjust', context: { value: next, delta: 1 } } });
                  }}
                >
                  +1
                </button>
              </>
            ) : null}
            <button
              type="button"
              className="sl-mini-btn"
              onClick={(e) => {
                e.stopPropagation();
                dispatch?.({ event: { name: 'counter:refresh', context: { label: props.label ?? props.title ?? '' } } });
              }}
            >
              Refresh
            </button>
          </div>
        </div>
      );
    },

    CalendarSlice: ({ props, dispatch }) => {
      const events = Array.isArray(props.events) ? props.events : [];
      const [selectedId, setSelectedId] = useState<string | null>(events[0]?.id ?? null);

      return (
        <div className="sl-a2ui-widget sl-a2ui-calendar" data-a2ui-component="CalendarSlice" data-no-drag="true">
          <div className="sl-a2ui-widget-head">
            <div>
              <div className="sl-a2ui-card-title">{toText(props.title ?? 'Calendar')}</div>
              <div className="sl-a2ui-muted">
                {[props.dateLabel ? toText(props.dateLabel) : '', props.timezone ?? ''].filter(Boolean).join(' · ')}
              </div>
            </div>
            <span className="sl-a2ui-badge">{events.length} events</span>
          </div>
          <div className="sl-a2ui-cal-list">
            {events.map((ev, idx) => {
              const evId = ev.id || `ev:${idx}`;
              const isSelected = selectedId === evId;
              const tone = ev.tone || 'info';
              return (
                <button
                  key={evId}
                  type="button"
                  className={`sl-a2ui-cal-event is-tone-${tone}${isSelected ? ' is-selected' : ''}`}
                  onClick={(e) => {
                    e.stopPropagation();
                    setSelectedId(evId);
                    dispatch?.({
                      event: { name: 'calendar:select-event', context: { id: evId, title: ev.title, start: ev.start } },
                    });
                  }}
                >
                  <div className="sl-a2ui-cal-time sl-a2ui-mono">
                    {ev.start}{ev.end ? `–${ev.end}` : ''}
                  </div>
                  <div className="sl-a2ui-cal-body">
                    <div className="sl-a2ui-cal-title">{ev.title}</div>
                    <div className="sl-a2ui-muted">
                      {[ev.location, ev.actor, ev.status].filter(Boolean).join(' · ')}
                    </div>
                  </div>
                </button>
              );
            })}
          </div>
        </div>
      );
    },

    CalendarTaskCard: ({ props, dispatch }) => {
      const [status, setStatus] = useState(toText(props.status ?? 'To do'));
      const [steps, setSteps] = useState(() =>
        Array.isArray(props.checklist)
          ? props.checklist.map((c, idx) => ({ id: c.id || `step:${idx}`, label: c.label, done: Boolean(c.done) }))
          : [],
      );
      const doneCount = steps.filter((s) => s.done).length;
      const pct = steps.length > 0 ? (doneCount / steps.length) * 100 : 0;

      return (
        <div className="sl-a2ui-widget sl-a2ui-task-card" data-a2ui-component="CalendarTaskCard" data-task-id={props.taskId ?? ''} data-no-drag="true">
          <div className="sl-a2ui-widget-head">
            <div className="sl-a2ui-card-title">{toText(props.title ?? 'Calendar Task')}</div>
            {props.priority ? <span className="sl-a2ui-badge is-tone-warning">{props.priority}</span> : null}
          </div>

          <div className="sl-a2ui-row">
            <select
              className="sl-select"
              aria-label="Task status"
              value={status}
              onChange={(e) => {
                const next = e.target.value;
                setStatus(next);
                dispatch?.({
                  event: { name: 'calendar-task:update-status', context: { taskId: props.taskId ?? null, status: next } },
                });
              }}
            >
              {['To do', 'In progress', 'Landed, not live', 'Done'].map((st) => (
                <option key={st} value={st}>{st}</option>
              ))}
            </select>
            {props.assignee ? <span className="sl-a2ui-badge">{props.assignee}</span> : null}
            {props.due ? <span className="sl-a2ui-muted sl-a2ui-mono">Due {props.due}</span> : null}
          </div>

          {props.notes ? <div className="sl-a2ui-text">{toText(props.notes)}</div> : null}

          {steps.length > 0 ? (
            <div className="sl-a2ui-col">
              <div className="sl-a2ui-progress">
                <div className="sl-a2ui-progress-fill" style={{ width: `${pct}%` }} />
              </div>
              <div className="sl-a2ui-checklist">
                {steps.map((step, idx) => (
                  <button
                    key={step.id}
                    type="button"
                    role="checkbox"
                    aria-checked={step.done}
                    className={`sl-a2ui-check-btn${step.done ? ' is-checked' : ''}`}
                    onClick={(e) => {
                      e.stopPropagation();
                      const checked = !step.done;
                      setSteps((cur) => cur.map((s, i) => (i === idx ? { ...s, done: checked } : s)));
                      dispatch?.({
                        event: {
                          name: 'calendar-task:toggle-step',
                          context: { taskId: props.taskId ?? null, stepId: step.id, done: checked },
                        },
                      });
                    }}
                  >
                    <span className="sl-a2ui-check-box" aria-hidden="true">{step.done ? '✓' : ''}</span>
                    <span className={step.done ? 'sl-a2ui-done-text' : undefined}>{step.label}</span>
                  </button>
                ))}
              </div>
            </div>
          ) : null}

          {props.taskId ? <div className="sl-a2ui-muted sl-a2ui-mono">{props.taskId}</div> : null}
        </div>
      );
    },

    WorkflowRunCard: ({ props, dispatch }) => {
      const steps = Array.isArray(props.steps) ? props.steps : [];
      const [expandedIdx, setExpandedIdx] = useState<number | null>(null);
      const status = toText(props.status ?? 'running');
      const doneCount = steps.filter((s) => s.status === 'done' || s.status === 'succeeded' || s.status === 'passed').length;
      const pct = steps.length > 0 ? (doneCount / steps.length) * 100 : 0;

      return (
        <div className="sl-a2ui-widget sl-a2ui-workflow-run" data-a2ui-component="WorkflowRunCard" data-run-id={props.runId ?? ''} data-no-drag="true">
          <div className="sl-a2ui-widget-head">
            <div>
              <div className="sl-a2ui-card-title">{toText(props.workflowName ?? props.title ?? 'Workflow Run')}</div>
              <div className="sl-a2ui-muted sl-a2ui-mono">
                {[props.runId ?? '', typeof props.elapsedMs === 'number' ? `${props.elapsedMs}ms` : ''].filter(Boolean).join(' · ')}
              </div>
            </div>
            <span className={`sl-a2ui-badge is-tone-${status === 'failed' ? 'error' : status === 'succeeded' || status === 'done' ? 'success' : 'warning'}`}>
              {status}
            </span>
          </div>

          <div className="sl-a2ui-progress">
            <div className="sl-a2ui-progress-fill" style={{ width: `${pct}%` }} />
          </div>

          <ol className="sl-a2ui-run-steps">
            {steps.map((step, idx) => {
              const st = step.status.toLowerCase();
              const isOpen = expandedIdx === idx;
              return (
                <li key={step.id || idx} className={`sl-a2ui-run-step is-status-${st}`}>
                  <button
                    type="button"
                    className="sl-a2ui-run-step-btn"
                    onClick={(e) => {
                      e.stopPropagation();
                      setExpandedIdx(isOpen ? null : idx);
                    }}
                  >
                    <span className="sl-a2ui-run-dot" />
                    <span className="sl-a2ui-flex-1">{step.label}</span>
                    <span className="sl-a2ui-badge">{step.status}</span>
                    {typeof step.durationMs === 'number' ? (
                      <span className="sl-a2ui-muted sl-a2ui-mono">{step.durationMs}ms</span>
                    ) : null}
                  </button>
                  {isOpen && step.detail ? <div className="sl-a2ui-muted sl-a2ui-step-detail">{step.detail}</div> : null}
                </li>
              );
            })}
          </ol>

          <div className="sl-a2ui-row">
            {(['pause', 'retry', 'cancel'] as const).map((act) => (
              <button
                key={act}
                type="button"
                className="sl-mini-btn"
                onClick={(e) => {
                  e.stopPropagation();
                  dispatch?.({ event: { name: 'workflow-run:action', context: { runId: props.runId ?? null, action: act } } });
                }}
              >
                {act[0]!.toUpperCase() + act.slice(1)}
              </button>
            ))}
          </div>
        </div>
      );
    },

    DiffCard: ({ props, dispatch }) => {
      const [mode, setMode] = useState<'unified' | 'split'>(props.viewMode ?? 'split');
      const before = toText(props.before ?? '');
      const after = toText(props.after ?? '');
      const diffRows = useMemo(() => computeLineDiff(before, after), [before, after]);
      const added = diffRows.filter((r) => r.kind === 'add').length;
      const removed = diffRows.filter((r) => r.kind === 'del').length;

      return (
        <div className="sl-a2ui-widget sl-a2ui-diffcard" data-a2ui-component="DiffCard" data-diff-mode={mode} data-no-drag="true">
          <div className="sl-a2ui-widget-head">
            <div className="sl-a2ui-row">
              <div className="sl-a2ui-card-title">{toText(props.filename ?? props.title ?? 'Diff')}</div>
              <span className="sl-a2ui-badge is-tone-success">+{added}</span>
              <span className="sl-a2ui-badge is-tone-error">−{removed}</span>
            </div>
            <div className="sl-a2ui-row">
              <button
                type="button"
                className={`sl-mini-btn${mode === 'unified' ? ' is-active' : ''}`}
                onClick={(e) => { e.stopPropagation(); setMode('unified'); }}
              >
                Unified
              </button>
              <button
                type="button"
                className={`sl-mini-btn${mode === 'split' ? ' is-active' : ''}`}
                onClick={(e) => { e.stopPropagation(); setMode('split'); }}
              >
                Split
              </button>
            </div>
          </div>

          {mode === 'unified' ? (
            <pre className="sl-code-pre">
              {diffRows.map((row, idx) => (
                <div key={idx} className={row.kind === 'add' ? 'sl-diff-add' : row.kind === 'del' ? 'sl-diff-del' : 'sl-diff-ctx'}>
                  <span className="sl-a2ui-line-no">{row.leftLine ?? ''}</span>
                  <span className="sl-a2ui-line-no">{row.rightLine ?? ''}</span>
                  <span>{row.kind === 'add' ? '+ ' : row.kind === 'del' ? '- ' : '  '}{row.text}</span>
                </div>
              ))}
            </pre>
          ) : (
            <div className="sl-a2ui-split-pane">
              <div className="sl-a2ui-split-col">
                <div className="sl-a2ui-pane-label">{toText(props.beforeLabel ?? 'Before')}</div>
                <pre className="sl-code-pre">
                  {diffRows
                    .filter((r) => r.kind !== 'add')
                    .map((row, idx) => (
                      <div key={idx} className={row.kind === 'del' ? 'sl-diff-del' : 'sl-diff-ctx'}>
                        <span className="sl-a2ui-line-no">{row.leftLine ?? ''}</span>
                        <span>{row.text}</span>
                      </div>
                    ))}
                </pre>
              </div>
              <div className="sl-a2ui-split-col">
                <div className="sl-a2ui-pane-label">{toText(props.afterLabel ?? 'After')}</div>
                <pre className="sl-code-pre">
                  {diffRows
                    .filter((r) => r.kind !== 'del')
                    .map((row, idx) => (
                      <div key={idx} className={row.kind === 'add' ? 'sl-diff-add' : 'sl-diff-ctx'}>
                        <span className="sl-a2ui-line-no">{row.rightLine ?? ''}</span>
                        <span>{row.text}</span>
                      </div>
                    ))}
                </pre>
              </div>
            </div>
          )}

          <div className="sl-a2ui-row">
            <button
              type="button"
              className="sl-a2ui-btn"
              onClick={(e) => {
                e.stopPropagation();
                dispatch?.({ event: { name: 'diff:accept', context: { filename: props.filename ?? null, added, removed } } });
              }}
            >
              Accept diff
            </button>
          </div>
        </div>
      );
    },

    ImageCompareSlider: ({ props, dispatch }) => {
      const [pos, setPos] = useState(Math.max(0, Math.min(100, Number(props.initialPosition ?? 50))));
      const beforeSrc = safeImageHref(props.beforeSrc ?? '');
      const afterSrc = safeImageHref(props.afterSrc ?? '');
      const beforeLabel = toText(props.beforeLabel ?? 'Before');
      const afterLabel = toText(props.afterLabel ?? 'After');

      return (
        <div className="sl-a2ui-widget sl-a2ui-img-compare" data-a2ui-component="ImageCompareSlider" data-no-drag="true">
          <div className="sl-a2ui-widget-head">
            <div className="sl-a2ui-card-title">{toText(props.title ?? 'Before / After')}</div>
            <span className="sl-a2ui-muted sl-a2ui-mono">{pos}%</span>
          </div>
          <div className="sl-a2ui-compare-stage">
            {afterSrc ? (
              <img className="sl-a2ui-compare-img" src={afterSrc} alt={afterLabel} draggable={false} />
            ) : (
              <div className="sl-a2ui-compare-fallback">{afterLabel}</div>
            )}
            <div className="sl-a2ui-compare-before" style={{ clipPath: `inset(0 ${100 - pos}% 0 0)` }}>
              {beforeSrc ? (
                <img className="sl-a2ui-compare-img" src={beforeSrc} alt={beforeLabel} draggable={false} />
              ) : (
                <div className="sl-a2ui-compare-fallback">{beforeLabel}</div>
              )}
            </div>
            <div className="sl-a2ui-compare-divider" style={{ left: `${pos}%` }} />
            <span className="sl-a2ui-compare-tag is-left">{beforeLabel}</span>
            <span className="sl-a2ui-compare-tag is-right">{afterLabel}</span>
          </div>
          <input
            type="range"
            className="sl-a2ui-compare-slider"
            aria-label="Before and after comparison position"
            min={0}
            max={100}
            value={pos}
            onChange={(e) => {
              const next = Number(e.target.value);
              setPos(next);
              dispatch?.({ event: { name: 'image-compare:scrub', context: { position: next } } });
            }}
          />
        </div>
      );
    },

    VideoCompare: ({ props, dispatch }) => {
      const leftRef = useRef<HTMLVideoElement | null>(null);
      const rightRef = useRef<HTMLVideoElement | null>(null);
      const pairId = String(props.pairId ?? 'pair:default');
      const fps = Math.max(1, Number(props.fps ?? 60));
      const leftSpec = (props.left ?? {}) as Record<string, unknown>;
      const rightSpec = (props.right ?? {}) as Record<string, unknown>;
      const leftContact = Number(leftSpec.contactSeconds ?? leftSpec.start_s ?? 0);
      const rightContact = Number(rightSpec.contactSeconds ?? rightSpec.start_s ?? 0);
      const leftLabel = toText(leftSpec.label ?? 'Reference');
      const rightLabel = toText(rightSpec.label ?? 'Comparison');
      const leftSrc = safeMediaHref(String(leftSpec.src ?? leftSpec.video ?? ''));
      const rightSrc = safeMediaHref(String(rightSpec.src ?? rightSpec.video ?? ''));
      const span = Math.max(1, Number(props.durationSeconds ?? 2));
      const [deltaS, setDeltaS] = useState(Number(props.initialDeltaSeconds ?? 0));
      const [playing, setPlaying] = useState(false);

      const initialLeftAnns = Array.isArray(props.annotations?.left) ? props.annotations.left : [];
      const initialRightAnns = Array.isArray(props.annotations?.right) ? props.annotations.right : [];
      const [leftAnns, setLeftAnns] = useState(initialLeftAnns);
      const [rightAnns, setRightAnns] = useState(initialRightAnns);

      const leftTime = Math.max(0, Number((leftContact + deltaS).toFixed(3)));
      const rightTime = Math.max(0, Number((rightContact + deltaS).toFixed(3)));
      const leftFrame = Math.round(leftTime * fps);
      const rightFrame = Math.round(rightTime * fps);

      const applySyncedTime = (nextDelta: number) => {
        setDeltaS(nextDelta);
        const lt = Math.max(0, leftContact + nextDelta);
        const rt = Math.max(0, rightContact + nextDelta);
        if (leftRef.current) {
          try {
            leftRef.current.currentTime = lt;
          } catch {
            // ignore before metadata load
          }
        }
        if (rightRef.current) {
          try {
            rightRef.current.currentTime = rt;
          } catch {
            // ignore before metadata load
          }
        }
        dispatch?.({
          event: {
            name: 'video-compare:scrub',
            context: {
              pairId,
              deltaSeconds: nextDelta,
              leftTime,
              rightTime,
              leftFrame: Math.round(lt * fps),
              rightFrame: Math.round(rt * fps),
            },
          },
        });
      };

      const togglePlayBoth = () => {
        const next = !playing;
        setPlaying(next);
        if (next) {
          applySyncedTime(deltaS);
          void leftRef.current?.play().catch(() => {});
          void rightRef.current?.play().catch(() => {});
        } else {
          leftRef.current?.pause();
          rightRef.current?.pause();
        }
        dispatch?.({
          event: {
            name: 'video-compare:play',
            context: { pairId, playing: next, leftTime, rightTime },
          },
        });
      };

      const addInkMark = (side: 'left' | 'right', e: React.MouseEvent<SVGSVGElement>) => {
        e.stopPropagation();
        const rect = e.currentTarget.getBoundingClientRect();
        const relX = rect.width > 0 ? Math.round(((e.clientX - rect.left) / rect.width) * 320) : 120;
        const relY = rect.height > 0 ? Math.round(((e.clientY - rect.top) / rect.height) * 180) : 80;
        const tMs = Math.round((side === 'left' ? leftTime : rightTime) * 1000);
        const ann = {
          id: `vmark:${side}:${Date.now()}`,
          space: 'video_frame',
          media_id: String((side === 'left' ? leftSpec.mediaId : rightSpec.mediaId) ?? `${pairId}:${side}`),
          time_ms: tMs,
          frame_index: side === 'left' ? leftFrame : rightFrame,
          label: `${side} @ ${tMs}ms`,
          box: { x: Math.max(0, relX - 24), y: Math.max(0, relY - 18), width: 48, height: 36 },
        };
        if (side === 'left') setLeftAnns((cur) => [...cur, ann]);
        else setRightAnns((cur) => [...cur, ann]);
        dispatch?.({ event: { name: 'video-compare:mark', context: { pairId, side, region: ann } } });
      };

      const renderSide = (
        side: 'left' | 'right',
        label: string,
        src: string,
        startS: number,
        curTime: number,
        curFrame: number,
        videoRef: React.MutableRefObject<HTMLVideoElement | null>,
        anns: typeof leftAnns,
      ) => (
        <figure
          className="sl-a2ui-vc-pane"
          data-side-by-side-video={side}
          data-start-s={String(startS)}
          data-synced-time={curTime.toFixed(3)}
          data-synced-frame={String(curFrame)}
        >
          <div className="sl-a2ui-vc-stage">
            {src ? (
              <video
                ref={videoRef}
                className="sl-a2ui-vc-video"
                src={`${src}#t=${startS}`}
                muted
                playsInline
                preload="metadata"
              />
            ) : (
              <div className="sl-a2ui-compare-fallback">
                <span>{label}</span>
                <span className="sl-a2ui-mono">{curTime.toFixed(2)}s · f{curFrame}</span>
              </div>
            )}
            <svg
              className="sl-a2ui-vc-ink"
              viewBox="0 0 320 180"
              data-video-ink-side={side}
              onClick={(e) => addInkMark(side, e)}
            >
              {anns.map((ann, idx) => (
                <g key={ann.id ?? `${side}:${idx}`} data-video-frame-region={ann.space ?? 'video_frame'}>
                  <rect
                    className="sl-a2ui-vc-ink-box"
                    x={ann.box.x}
                    y={ann.box.y}
                    width={ann.box.width}
                    height={ann.box.height}
                    rx={4}
                  />
                  {ann.label ? (
                    <text className="sl-a2ui-vc-ink-label" x={ann.box.x} y={Math.max(12, ann.box.y - 4)}>
                      {ann.label}
                    </text>
                  ) : null}
                </g>
              ))}
            </svg>
          </div>
          <figcaption className="sl-a2ui-vc-caption">
            <span>{label}</span>
            <span className="sl-a2ui-muted sl-a2ui-mono">
              contact {startS.toFixed(2)}s · now {curTime.toFixed(2)}s (f{curFrame})
            </span>
          </figcaption>
        </figure>
      );

      return (
        <div
          className="sl-a2ui-widget sl-a2ui-video-compare"
          data-a2ui-component="VideoCompare"
          data-side-by-side={pairId}
          data-contact-delta={deltaS.toFixed(3)}
          data-no-drag="true"
        >
          <div className="sl-a2ui-widget-head">
            <div className="sl-a2ui-card-title">{toText(props.title ?? 'Contact-Synced Video Comparison')}</div>
            <span className="sl-a2ui-badge is-tone-info sl-a2ui-mono">
              {deltaS >= 0 ? `+${deltaS.toFixed(2)}s` : `${deltaS.toFixed(2)}s`} @ {fps}fps
            </span>
          </div>

          <div className="sl-a2ui-vc-grid">
            {renderSide('left', leftLabel, leftSrc, leftContact, leftTime, leftFrame, leftRef, leftAnns)}
            {renderSide('right', rightLabel, rightSrc, rightContact, rightTime, rightFrame, rightRef, rightAnns)}
          </div>

          <div className="sl-a2ui-vc-controls">
            <button
              type="button"
              className="sl-a2ui-btn"
              data-side-by-side-play={pairId}
              onClick={(e) => {
                e.stopPropagation();
                togglePlayBoth();
              }}
            >
              {playing ? 'Pause both' : 'Play both'}
            </button>
            <button
              type="button"
              className="sl-mini-btn"
              data-testid="video-compare-contact-btn"
              onClick={(e) => {
                e.stopPropagation();
                applySyncedTime(0);
              }}
            >
              Contact (0.00s)
            </button>
            <input
              type="range"
              className="sl-a2ui-compare-slider"
              data-testid="video-compare-scrub"
              aria-label="Contact-synced timeline offset"
              min={-span}
              max={span}
              step={0.05}
              value={deltaS}
              onChange={(e) => applySyncedTime(Number(e.target.value))}
            />
          </div>

          {props.caption ? <div className="sl-a2ui-muted">{toText(props.caption)}</div> : null}
        </div>
      );
    },

    SearchResultCard: ({ props, dispatch }) => {
      const results = Array.isArray(props.results) ? props.results : [];
      const [filter, setFilter] = useState('');
      const visible = filter.trim()
        ? results.filter((r) => `${r.title} ${r.snippet ?? ''} ${r.domain ?? ''}`.toLowerCase().includes(filter.trim().toLowerCase()))
        : results;

      return (
        <div className="sl-a2ui-widget sl-a2ui-search" data-a2ui-component="SearchResultCard" data-no-drag="true">
          <div className="sl-a2ui-widget-head">
            <div className="sl-a2ui-card-title">{toText(props.query ?? props.title ?? 'Search Results')}</div>
            <span className="sl-a2ui-badge is-tone-info">{results.length} sources</span>
          </div>
          {props.summary ? <div className="sl-a2ui-text">{toText(props.summary)}</div> : null}
          {results.length > 2 ? (
            <input
              type="text"
              className="sl-a2ui-input"
              placeholder="Filter sources…"
              value={filter}
              onChange={(e) => setFilter(e.target.value)}
            />
          ) : null}
          <div className="sl-a2ui-search-list">
            {visible.map((r, idx) => {
              const href = safeWebHref(r.url);
              let domain = r.domain || '';
              if (!domain && href) {
                try {
                  domain = new URL(href).hostname;
                } catch {
                  domain = href;
                }
              }
              return (
                <div key={`${r.url}:${idx}`} className="sl-a2ui-search-item">
                  <div className="sl-a2ui-row">
                    <span className="sl-a2ui-badge">[{idx + 1}]</span>
                    {href ? (
                      <a
                        className="sl-link-anchor"
                        href={href}
                        target="_blank"
                        rel="noopener noreferrer"
                        onClick={() =>
                          dispatch?.({
                            event: { name: 'search-result:open-source', context: { title: r.title, url: href, rank: idx + 1 } },
                          })
                        }
                      >
                        {r.title}
                      </a>
                    ) : (
                      <strong>{r.title}</strong>
                    )}
                  </div>
                  <div className="sl-a2ui-muted">
                    {[domain, r.publishedAt ?? ''].filter(Boolean).join(' · ')}
                  </div>
                  {r.snippet ? <div className="sl-a2ui-text">{r.snippet}</div> : null}
                </div>
              );
            })}
          </div>
        </div>
      );
    },

    QrHandoffCard: ({ props, dispatch }) => {
      const targetUrl = toText(props.url ?? 'https://goxdive.com/');
      const matrix = useMemo(() => encodeQrMatrix(targetUrl), [targetUrl]);
      const quiet = 2;
      const size = matrix.length + quiet * 2;
      const [copied, setCopied] = useState(false);

      return (
        <div className="sl-a2ui-widget sl-a2ui-qr" data-a2ui-component="QrHandoffCard" data-no-drag="true">
          <div className="sl-a2ui-widget-head">
            <div className="sl-a2ui-card-title">{toText(props.title ?? 'Open on Phone')}</div>
            <span className="sl-a2ui-badge">{matrix.length}×{matrix.length}</span>
          </div>
          <div className="sl-a2ui-qr-frame">
            <svg
              className="sl-a2ui-qr-svg"
              viewBox={`0 0 ${size} ${size}`}
              shapeRendering="crispEdges"
              role="img"
              aria-label={`QR code for ${targetUrl}`}
            >
              <rect x={0} y={0} width={size} height={size} className="sl-a2ui-qr-bg" />
              {matrix.map((row, r) =>
                row.map((dark, c) =>
                  dark ? (
                    <rect key={`${r}:${c}`} x={c + quiet} y={r + quiet} width={1} height={1} className="sl-a2ui-qr-fg" />
                  ) : null,
                ),
              )}
            </svg>
          </div>
          <div className="sl-a2ui-muted sl-a2ui-mono sl-a2ui-qr-url">{targetUrl}</div>
          {props.caption ? <div className="sl-a2ui-muted">{toText(props.caption)}</div> : null}
          <div className="sl-a2ui-row">
            <button
              type="button"
              className="sl-a2ui-btn is-variant-secondary"
              onClick={(e) => {
                e.stopPropagation();
                navigator.clipboard?.writeText(targetUrl).catch(() => {});
                setCopied(true);
                setTimeout(() => setCopied(false), 1200);
                dispatch?.({ event: { name: 'qr:copy', context: { url: targetUrl, itemRef: props.itemRef ?? null } } });
              }}
            >
              {copied ? 'Copied link' : 'Copy link'}
            </button>
          </div>
        </div>
      );
    },

    EquationCard: ({ props, dispatch }) => {
      const [expr, setExpr] = useState(toText(props.expression ?? props.latex ?? 'E = m c^2'));
      const [editing, setEditing] = useState(false);

      return (
        <div className="sl-a2ui-widget sl-a2ui-equation" data-a2ui-component="EquationCard" data-no-drag="true">
          <div className="sl-a2ui-widget-head">
            <div className="sl-a2ui-card-title">{toText(props.title ?? 'Equation')}</div>
            {props.editable !== false ? (
              <button
                type="button"
                className={`sl-mini-btn${editing ? ' is-active' : ''}`}
                onClick={(e) => { e.stopPropagation(); setEditing((v) => !v); }}
              >
                {editing ? 'Done' : 'Edit'}
              </button>
            ) : null}
          </div>
          <div className="sl-a2ui-equation-stage" data-testid="equation-mathml">
            {React.createElement(
              'math',
              { xmlns: 'http://www.w3.org/1998/Math/MathML', display: 'block', className: 'sl-a2ui-math' },
              ...renderMathMlExpr(expr, 'eq'),
            )}
          </div>
          {editing ? (
            <input
              type="text"
              className="sl-a2ui-input sl-a2ui-mono"
              aria-label="Equation expression"
              value={expr}
              onChange={(e) => {
                setExpr(e.target.value);
                dispatch?.({ event: { name: 'equation:update', context: { expression: e.target.value } } });
              }}
            />
          ) : null}
          {props.caption ? <div className="sl-a2ui-muted">{toText(props.caption)}</div> : null}
        </div>
      );
    },

    LiveQueryCard: ({ props, dispatch }) => {
      const intervalSec = Math.max(0, Number(props.refreshIntervalSeconds ?? 30));
      const [autoRefresh, setAutoRefresh] = useState(intervalSec > 0);
      const [ticks, setTicks] = useState(0);
      const rows = Array.isArray(props.rows) ? props.rows : [];
      const cols =
        Array.isArray(props.columns) && props.columns.length > 0
          ? props.columns
          : rows[0]
            ? Object.keys(rows[0])
            : [];

      useEffect(() => {
        if (!autoRefresh || intervalSec <= 0) return undefined;
        const id = window.setInterval(() => {
          setTicks((t) => t + 1);
          dispatch?.({
            event: {
              name: 'live-query:refresh',
              context: { query: props.query ?? '', database: props.database ?? null, automatic: true },
            },
          });
        }, intervalSec * 1000);
        return () => window.clearInterval(id);
      }, [autoRefresh, intervalSec, props.query, props.database, dispatch]);

      return (
        <div className="sl-a2ui-widget sl-a2ui-live-query" data-a2ui-component="LiveQueryCard" data-no-drag="true">
          <div className="sl-a2ui-widget-head">
            <div>
              <div className="sl-a2ui-card-title">{toText(props.title ?? 'Live Query')}</div>
              <div className="sl-a2ui-muted sl-a2ui-mono">
                {[props.database ?? '', intervalSec > 0 ? `every ${intervalSec}s` : 'manual', `${rows.length} rows`].filter(Boolean).join(' · ')}
              </div>
            </div>
            <div className="sl-a2ui-row">
              {intervalSec > 0 ? (
                <button
                  type="button"
                  className={`sl-mini-btn${autoRefresh ? ' is-active' : ''}`}
                  onClick={(e) => { e.stopPropagation(); setAutoRefresh((v) => !v); }}
                >
                  {autoRefresh ? 'Auto' : 'Paused'}
                </button>
              ) : null}
              <button
                type="button"
                className="sl-mini-btn"
                onClick={(e) => {
                  e.stopPropagation();
                  setTicks((t) => t + 1);
                  dispatch?.({
                    event: {
                      name: 'live-query:refresh',
                      context: { query: props.query ?? '', database: props.database ?? null, automatic: false },
                    },
                  });
                }}
              >
                Refresh
              </button>
            </div>
          </div>

          {props.query ? <pre className="sl-code-pre">{toText(props.query)}</pre> : null}

          <div className="sl-a2ui-table-wrap">
            <table className="sl-a2ui-table">
              {cols.length > 0 ? (
                <thead>
                  <tr>
                    {cols.map((c) => <th key={c}>{c}</th>)}
                  </tr>
                </thead>
              ) : null}
              <tbody>
                {rows.length === 0 ? (
                  <tr>
                    <td colSpan={Math.max(1, cols.length)} className="sl-a2ui-muted">No rows returned.</td>
                  </tr>
                ) : (
                  rows.map((row, idx) => (
                    <tr key={idx}>
                      {cols.map((c) => <td key={c}>{toText(row[c])}</td>)}
                    </tr>
                  ))
                )}
              </tbody>
            </table>
          </div>

          <div className="sl-a2ui-muted">
            {props.lastRefreshedAt ? `Last refreshed: ${toText(props.lastRefreshedAt)}` : `Refreshes: ${ticks}`}
          </div>
        </div>
      );
    },

    ToolActionButton: ({ props, dispatch }) => {
      const paramDefs = Array.isArray(props.params) ? props.params : [];
      const [paramValues, setParamValues] = useState<Record<string, string>>(() => {
        const init: Record<string, string> = {};
        for (const p of paramDefs) init[p.key] = toText(p.value ?? '');
        return init;
      });
      const [runState, setRunState] = useState(toText(props.status ?? 'idle'));
      const targetName = toText(props.toolName ?? props.workflowName ?? 'tool:action');

      return (
        <div className="sl-a2ui-widget sl-a2ui-tool-action" data-a2ui-component="ToolActionButton" data-no-drag="true">
          <div className="sl-a2ui-widget-head">
            <div>
              <div className="sl-a2ui-card-title">{toText(props.title ?? props.label ?? targetName)}</div>
              <div className="sl-a2ui-muted sl-a2ui-mono">{targetName}</div>
            </div>
            <span className={`sl-a2ui-badge is-tone-${runState === 'failed' ? 'error' : runState === 'running' ? 'warning' : 'success'}`}>
              {runState}
            </span>
          </div>

          {props.description ? <div className="sl-a2ui-text">{toText(props.description)}</div> : null}

          {paramDefs.length > 0 ? (
            <div className="sl-a2ui-col">
              {paramDefs.map((p) => (
                <label key={p.key} className="sl-a2ui-field">
                  <span className="sl-a2ui-muted">{p.label || p.key}</span>
                  <input
                    type="text"
                    className="sl-a2ui-input"
                    value={paramValues[p.key] ?? ''}
                    placeholder={p.placeholder ?? ''}
                    onChange={(e) => setParamValues((cur) => ({ ...cur, [p.key]: e.target.value }))}
                  />
                </label>
              ))}
            </div>
          ) : null}

          <button
            type="button"
            className="sl-a2ui-btn"
            onClick={(e) => {
              e.stopPropagation();
              setRunState('running');
              dispatch?.({
                event: {
                  name: 'tool:run',
                  context: {
                    tool: props.toolName ?? null,
                    workflow: props.workflowName ?? null,
                    params: paramValues,
                  },
                },
              });
            }}
          >
            {toText(props.label ?? `Run ${targetName}`)}
          </button>

          {props.lastOutput ? <pre className="sl-code-pre">{toText(props.lastOutput)}</pre> : null}
        </div>
      );
    },

  Model3DViewer: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const [yaw, setYaw] = React.useState<number>(Number(props.yawDeg ?? 35));
    const [pitch, setPitch] = React.useState<number>(Number(props.pitchDeg ?? 22));
    const [zoom, setZoom] = React.useState<number>(Number(props.zoom ?? 1));
    const [wireframe, setWireframe] = React.useState<boolean>(Boolean(props.wireframe ?? false));
    const dragRef = React.useRef<{ x: number; y: number; yaw: number; pitch: number } | null>(null);

    const vertices: [number, number, number][] = Array.isArray(props.vertices) && props.vertices.length >= 3
      ? (props.vertices as number[][]).map((v) => [Number(v[0] ?? 0), Number(v[1] ?? 0), Number(v[2] ?? 0)])
      : [
          [-1, -1, -1], [1, -1, -1], [1, 1, -1], [-1, 1, -1],
          [-1, -1, 1], [1, -1, 1], [1, 1, 1], [-1, 1, 1],
        ];
    const faces: number[][] = Array.isArray(props.faces) && props.faces.length > 0
      ? (props.faces as number[][])
      : [
          [0, 1, 2, 3], [4, 5, 6, 7],
          [0, 1, 5, 4], [2, 3, 7, 6],
          [0, 3, 7, 4], [1, 2, 6, 5],
        ];

    const radY = (yaw * Math.PI) / 180;
    const radX = (pitch * Math.PI) / 180;
    const cosY = Math.cos(radY), sinY = Math.sin(radY);
    const cosX = Math.cos(radX), sinX = Math.sin(radX);
    const projected = vertices.map(([x, y, z]) => {
      const rx = x * cosY - z * sinY;
      const rz = x * sinY + z * cosY;
      const ry = y * cosX - rz * sinX;
      const rz2 = y * sinX + rz * cosX;
      const persp = (130 * zoom) / (4.2 - rz2 * 0.55);
      return { x: 160 + rx * persp, y: 100 - ry * persp, z: rz2 };
    });

    const sortedFaces = faces
      .map((idxs, fi) => {
        const pts = idxs.map((i) => projected[i]).filter(Boolean);
        const avgZ = pts.reduce((acc, p) => acc + p.z, 0) / Math.max(1, pts.length);
        return { fi, pts, avgZ };
      })
      .sort((a, b) => a.avgZ - b.avgZ);

    const fmt = String(props.format || (String(props.src ?? '').toLowerCase().endsWith('.usdz') ? 'USDZ' : 'glTF'));

    return (
      <div className="sl-a2ui-col" data-testid="model-3d-viewer" data-yaw={Math.round(yaw)} data-pitch={Math.round(pitch)} data-wireframe={wireframe ? 'true' : 'false'}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? '3D Model')}</div>
          <span className="sl-a2ui-badge is-tone-info">{fmt}</span>
        </div>
        <div className="sl-a2ui-stage-box">
          <svg
            viewBox="0 0 320 200"
            className="sl-a2ui-stage-svg"
            data-no-drag="true"
            onPointerDown={(e) => {
              e.stopPropagation();
              dragRef.current = { x: e.clientX, y: e.clientY, yaw, pitch };
            }}
            onPointerMove={(e) => {
              if (!dragRef.current) return;
              e.stopPropagation();
              setYaw(dragRef.current.yaw + (e.clientX - dragRef.current.x) * 0.8);
              setPitch(Math.max(-85, Math.min(85, dragRef.current.pitch + (e.clientY - dragRef.current.y) * 0.6)));
            }}
            onPointerUp={() => { dragRef.current = null; }}
          >
            {sortedFaces.map(({ fi, pts }) => (
              <polygon
                key={fi}
                className={`sl-a2ui-3d-face${wireframe ? ' is-wireframe' : ''}`}
                points={pts.map((p) => `${p.x.toFixed(1)},${p.y.toFixed(1)}`).join(' ')}
              />
            ))}
          </svg>
        </div>
        <div className="sl-a2ui-row">
          <button type="button" className="sl-a2ui-btn" data-testid="model-3d-rotate-btn" onClick={() => { const next = (yaw + 45) % 360; flushSync(() => setYaw(next)); dispatch?.({ event: { name: 'model3d:rotate', context: { yawDeg: next, pitchDeg: pitch } } }); }}>Rotate +45°</button>
          <button type="button" className="sl-a2ui-btn" onClick={() => { setYaw(0); setPitch(0); }}>Front</button>
          <button type="button" className="sl-a2ui-btn" onClick={() => { setYaw(35); setPitch(25); }}>Iso</button>
          <button type="button" className="sl-a2ui-btn" onClick={() => setWireframe((w) => !w)}>{wireframe ? 'Solid' : 'Wireframe'}</button>
          <button type="button" className="sl-a2ui-btn" onClick={() => setZoom((z0) => Math.min(1.8, Number((z0 + 0.15).toFixed(2))))}>+</button>
        </div>
      </div>
    );
  },

  IsometricScene: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const [rot, setRot] = React.useState<number>(Number(props.rotationQuarter ?? 0) % 4);
    const [selectedIdx, setSelectedIdx] = React.useState<number | null>(null);
    const gridSize = Math.max(2, Math.min(8, Number(props.gridSize ?? 4)));
    const tiles = (Array.isArray(props.tiles) && props.tiles.length > 0
      ? props.tiles
      : [
          { id: 't0', x: 0, y: 0, z: 0, height: 1, label: 'Hub' },
          { id: 't1', x: 1, y: 0, z: 0, height: 2, label: 'API' },
          { id: 't2', x: 0, y: 1, z: 0, height: 1.5, label: 'DB' },
          { id: 't3', x: 1, y: 1, z: 0, height: 0.6, label: 'Edge' },
        ]) as Array<{ id?: string; x: number; y: number; z?: number; height?: number; label?: string }>;

    const tw = 46;
    const th = 23;
    const rotateCoord = (gx: number, gy: number): [number, number] => {
      const m = gridSize - 1;
      if (rot === 1) return [m - gy, gx];
      if (rot === 2) return [m - gx, m - gy];
      if (rot === 3) return [gy, m - gx];
      return [gx, gy];
    };

    const rendered = tiles
      .map((tile, idx) => {
        const [rx, ry] = rotateCoord(Number(tile.x ?? 0), Number(tile.y ?? 0));
        const z = Number(tile.z ?? 0);
        const h = Math.max(0.2, Number(tile.height ?? 1)) * 18;
        const sx = 160 + (rx - ry) * (tw / 2);
        const sy = 88 + (rx + ry) * (th / 2) - z * 18;
        return { tile, idx, rx, ry, sx, sy, h };
      })
      .sort((a, b) => (a.rx + a.ry) - (b.rx + b.ry));

    return (
      <div className="sl-a2ui-col" data-testid="isometric-scene" data-rotation={rot} data-tile-count={rendered.length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Isometric Scene')}</div>
          <button type="button" className="sl-a2ui-btn" data-testid="iso-rotate-btn" onClick={() => flushSync(() => setRot((r) => (r + 1) % 4))}>
            Rotate 90°
          </button>
        </div>
        <div className="sl-a2ui-stage-box">
          <svg viewBox="0 0 320 200" className="sl-a2ui-stage-svg" data-no-drag="true">
            {rendered.map(({ tile, idx, sx, sy, h }) => {
              const topPts = `${sx},${sy - h - th / 2} ${sx + tw / 2},${sy - h} ${sx},${sy - h + th / 2} ${sx - tw / 2},${sy - h}`;
              const leftPts = `${sx - tw / 2},${sy - h} ${sx},${sy - h + th / 2} ${sx},${sy + th / 2} ${sx - tw / 2},${sy}`;
              const rightPts = `${sx + tw / 2},${sy - h} ${sx},${sy - h + th / 2} ${sx},${sy + th / 2} ${sx + tw / 2},${sy}`;
              return (
                <g
                  key={tile.id ?? idx}
                  className={`sl-a2ui-iso-tile${selectedIdx === idx ? ' is-selected' : ''}`}
                  data-tile-id={tile.id ?? String(idx)}
                  onClick={() => {
                    setSelectedIdx(idx);
                    dispatch?.({ event: { name: 'isometric:select', context: { tile } } });
                  }}
                >
                  <polygon className="sl-a2ui-iso-left" points={leftPts} />
                  <polygon className="sl-a2ui-iso-right" points={rightPts} />
                  <polygon className="sl-a2ui-iso-top" points={topPts} />
                  {tile.label ? (
                    <text className="sl-a2ui-iso-label" x={sx} y={sy - h + 3}>{tile.label}</text>
                  ) : null}
                </g>
              );
            })}
          </svg>
        </div>
      </div>
    );
  },

  AnimatedMediaCard: ({ props }: { props: Record<string, unknown> }) => {
    const lottie = (props.lottie && typeof props.lottie === 'object' ? props.lottie : null) as Record<string, unknown> | null;
    const isLottie = Boolean(lottie) || String(props.mediaType ?? '').toLowerCase() === 'lottie';
    const ip = Number(lottie?.ip ?? 0);
    const op = Math.max(ip + 1, Number(lottie?.op ?? 60));
    const fr = Math.max(1, Number(lottie?.fr ?? 30));
    const [playing, setPlaying] = React.useState<boolean>(Boolean(props.autoplay ?? true));
    const [frame, setFrame] = React.useState<number>(ip);
    const loop = Boolean(props.loop ?? true);

    React.useEffect(() => {
      if (!isLottie || !playing) return;
      const timer = window.setInterval(() => {
        setFrame((f) => {
          const next = f + 1;
          if (next >= op) return loop ? ip : op;
          return next;
        });
      }, Math.max(16, Math.round(1000 / fr)));
      return () => window.clearInterval(timer);
    }, [isLottie, playing, ip, op, fr, loop]);

    const progress = (frame - ip) / Math.max(1, op - ip);
    const layers = Array.isArray(lottie?.layers) ? (lottie?.layers as Array<Record<string, unknown>>) : [];

    return (
      <div className="sl-a2ui-col" data-testid="animated-media-card" data-media-type={isLottie ? 'lottie' : 'gif'} data-playing={playing ? 'true' : 'false'}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? (isLottie ? 'Lottie Animation' : 'GIF Animation'))}</div>
          <span className="sl-a2ui-badge is-tone-info">{isLottie ? `Lottie · f${Math.round(frame)}/${Math.round(op)}` : 'GIF'}</span>
        </div>
        <div className="sl-a2ui-stage-box">
          {isLottie ? (
            <svg viewBox={`0 0 ${Number(lottie?.w ?? 240)} ${Number(lottie?.h ?? 160)}`} className="sl-a2ui-stage-svg">
              {(layers.length > 0 ? layers : [{ nm: 'pulse', ty: 4 }]).map((layer, idx) => {
                const w = Number(lottie?.w ?? 240);
                const h = Number(lottie?.h ?? 160);
                const cx = w * 0.2 + w * 0.6 * ((progress + idx * 0.25) % 1);
                const cy = h * 0.5 + Math.sin((progress + idx * 0.3) * Math.PI * 2) * (h * 0.22);
                const r = 14 + Math.abs(Math.cos(progress * Math.PI * 2)) * 10;
                return (
                  <circle
                    key={String(layer.nm ?? idx)}
                    className="sl-a2ui-lottie-shape"
                    cx={cx.toFixed(1)}
                    cy={cy.toFixed(1)}
                    r={r.toFixed(1)}
                  />
                );
              })}
            </svg>
          ) : (
            <img className="sl-media-image" src={String(props.src ?? '')} alt={toText(props.title ?? 'GIF')} />
          )}
        </div>
        <div className="sl-a2ui-row">
          <button type="button" className="sl-a2ui-btn" data-testid="anim-toggle-btn" onClick={() => setPlaying((p) => !p)}>
            {playing ? 'Pause' : 'Play'}
          </button>
          {isLottie ? (
            <input
              type="range"
              min={ip}
              max={op}
              value={Math.round(frame)}
              onChange={(e) => setFrame(Number(e.target.value))}
            />
          ) : null}
        </div>
      </div>
    );
  },

  ActorCharacter: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const [charState, setCharState] = React.useState<string>(String(props.state ?? 'idle'));
    const [expression, setExpression] = React.useState<string>(String(props.expression ?? 'focused'));
    const actorName = toText(props.name ?? props.title ?? props.actorId ?? 'Actor');
    const facing = String(props.facing ?? 'right');
    const pt = props.pointTarget && typeof props.pointTarget === 'object' ? (props.pointTarget as Record<string, unknown>) : null;
    const angleRad = ((Number(pt?.angleDeg ?? (facing === 'left' ? 180 : 0)) * Math.PI) / 180);
    const px2 = 80 + Math.cos(angleRad) * 44;
    const py2 = 52 + Math.sin(angleRad) * 32;

    const triggerAct = (action: string, expr?: string) => {
      setCharState(action);
      if (expr) setExpression(expr);
      dispatch?.({ event: { name: 'character:action', context: { action, expression: expr ?? expression, actorId: props.actorId ?? null } } });
    };

    return (
      <div className="sl-a2ui-col" data-testid="actor-character" data-character-state={charState} data-facing={facing} data-expression={expression}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{actorName}</div>
          <span className="sl-a2ui-badge is-tone-info">{charState}</span>
        </div>
        <div className="sl-a2ui-char-stage">
          {props.speech ? <div className="sl-a2ui-char-bubble">{toText(props.speech)}</div> : null}
          <svg viewBox="0 0 160 96" width="160" height="96">
            <rect className="sl-a2ui-char-body" x="56" y="22" width="48" height="48" rx="14" />
            <circle className="sl-a2ui-char-eye" cx={facing === 'left' ? 68 : 74} cy="42" r="4" />
            <circle className="sl-a2ui-char-eye" cx={facing === 'left' ? 84 : 90} cy="42" r="4" />
            {charState === 'point' ? (
              <line className="sl-a2ui-char-pointer" x1="80" y1="52" x2={px2.toFixed(1)} y2={py2.toFixed(1)} />
            ) : null}
          </svg>
          <div className="sl-a2ui-muted">{expression}</div>
        </div>
        <div className="sl-a2ui-row">
          <button type="button" className="sl-a2ui-btn" onClick={() => triggerAct('walk')}>Walk</button>
          <button type="button" className="sl-a2ui-btn" onClick={() => triggerAct('point')}>Point</button>
          <button type="button" className="sl-a2ui-btn" onClick={() => triggerAct('react', 'excited')}>React</button>
        </div>
      </div>
    );
  },

  PoseSkeletonOverlay: ({ props }: { props: Record<string, unknown> }) => {
    const keyframes = (Array.isArray(props.keyframes) ? props.keyframes : []) as Array<{
      timeSec?: number;
      joints?: Array<{ name: string; x: number; y: number; confidence?: number }>;
      bones?: Array<[string, string]>;
      angles?: Array<{ label: string; deg: number; x: number; y: number }>;
    }>;
    const [showSkeleton, setShowSkeleton] = React.useState<boolean>(Boolean(props.showSkeleton ?? true));
    const [showAngles, setShowAngles] = React.useState<boolean>(Boolean(props.showAngles ?? true));
    const [timeSec, setTimeSec] = React.useState<number>(Number(props.currentTimeSec ?? 0));

    const activeFrame = React.useMemo(() => {
      if (keyframes.length === 0) return null;
      return keyframes.reduce((best, cur) =>
        Math.abs(Number(cur.timeSec ?? 0) - timeSec) < Math.abs(Number(best.timeSec ?? 0) - timeSec) ? cur : best,
      );
    }, [keyframes, timeSec]);

    const jointsByName = new Map<string, { name: string; x: number; y: number }>();
    for (const j of activeFrame?.joints ?? []) {
      jointsByName.set(j.name, j);
    }
    const maxSec = Math.max(1, ...keyframes.map((k) => Number(k.timeSec ?? 0)));

    return (
      <div className="sl-a2ui-col" data-testid="pose-skeleton-overlay" data-skeleton={showSkeleton ? 'on' : 'off'} data-joint-count={(activeFrame?.joints ?? []).length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Pose Skeleton')}</div>
          <span className="sl-a2ui-badge is-tone-success">{timeSec.toFixed(2)}s</span>
        </div>
        <div className="sl-a2ui-pose-wrap">
          {props.src ? (
            <video
              className="sl-a2ui-pose-video"
              src={String(props.src)}
              controls
              playsInline
              onTimeUpdate={(e) => setTimeSec(e.currentTarget.currentTime)}
            />
          ) : null}
          {showSkeleton && activeFrame ? (
            <svg viewBox="0 0 100 100" preserveAspectRatio="none" className="sl-a2ui-pose-svg">
              {(activeFrame.bones ?? []).map(([a, b], idx) => {
                const ja = jointsByName.get(a);
                const jb = jointsByName.get(b);
                if (!ja || !jb) return null;
                return <line key={idx} className="sl-a2ui-pose-bone" x1={ja.x * 100} y1={ja.y * 100} x2={jb.x * 100} y2={jb.y * 100} />;
              })}
              {(activeFrame.joints ?? []).map((j) => (
                <circle key={j.name} className="sl-a2ui-pose-joint" cx={j.x * 100} cy={j.y * 100} r="2.2" />
              ))}
              {showAngles
                ? (activeFrame.angles ?? []).map((ang, idx) => (
                    <text key={idx} className="sl-a2ui-pose-angle" x={ang.x * 100} y={ang.y * 100}>
                      {ang.label} {Math.round(ang.deg)}°
                    </text>
                  ))
                : null}
            </svg>
          ) : null}
        </div>
        <div className="sl-a2ui-row">
          <button type="button" className="sl-a2ui-btn" onClick={() => setShowSkeleton((s) => !s)}>{showSkeleton ? 'Hide Skeleton' : 'Show Skeleton'}</button>
          <button type="button" className="sl-a2ui-btn" onClick={() => setShowAngles((s) => !s)}>{showAngles ? 'Hide Angles' : 'Show Angles'}</button>
          <input type="range" min={0} max={maxSec} step={0.05} value={timeSec} onChange={(e) => setTimeSec(Number(e.target.value))} />
        </div>
      </div>
    );
  },

  MusicBedCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const stems = Array.isArray(props.stems) && props.stems.length > 0 ? (props.stems as string[]) : ['drums', 'bass', 'pad', 'lead'];
    const [mutedStems, setMutedStems] = React.useState<Record<string, boolean>>({});
    const [playing, setPlaying] = React.useState<boolean>(false);
    const bars = Array.isArray(props.waveform) && props.waveform.length > 0
      ? (props.waveform as number[])
      : [0.25, 0.55, 0.8, 0.45, 0.9, 0.65, 0.4, 0.75, 0.95, 0.5, 0.7, 0.35];

    const toggleStem = (stem: string) => {
      setMutedStems((cur) => ({ ...cur, [stem]: !cur[stem] }));
    };

    return (
      <div className="sl-a2ui-col" data-testid="music-bed-card" data-playing={playing ? 'true' : 'false'}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'ACE-Step Music Bed')}</div>
          <span className="sl-a2ui-badge is-tone-info">{Number(props.bpm ?? 112)} BPM · {String(props.musicalKey ?? 'A minor')}</span>
        </div>
        {props.prompt ? <div className="sl-a2ui-muted">{toText(props.prompt)}</div> : null}
        <div className="sl-a2ui-music-bars">
          {bars.map((val, idx) => (
            <div key={idx} className="sl-a2ui-music-bar" style={{ height: `${Math.max(12, Math.min(100, Math.round(Number(val) * 100)))}%` }} />
          ))}
        </div>
        {props.src ? <audio className="sl-media-audio" src={String(props.src)} controls /> : null}
        <div className="sl-a2ui-stems-row">
          <button
            type="button"
            className="sl-a2ui-btn"
            data-testid="music-bed-play-btn"
            onClick={() => {
              const next = !playing;
              setPlaying(next);
              dispatch?.({ event: { name: 'music-bed:toggle', context: { playing: next, mutedStems } } });
            }}
          >
            {playing ? 'Stop Bed' : 'Play Bed'}
          </button>
          {stems.map((stem) => (
            <button
              key={stem}
              type="button"
              className="sl-a2ui-btn"
              data-stem={stem}
              data-muted={mutedStems[stem] ? 'true' : 'false'}
              onClick={() => toggleStem(stem)}
            >
              {mutedStems[stem] ? `Muted: ${stem}` : stem}
            </button>
          ))}
        </div>
      </div>
    );
  },

  ReactionBurst: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const palette = Array.isArray(props.palette) && props.palette.length > 0 ? (props.palette as string[]) : ['🎉', '🔥', '👏', '⚡'];
    const [lastEmoji, setLastEmoji] = React.useState<string>(String(props.emoji ?? palette[0] ?? '🎉'));
    const [burstCount, setBurstCount] = React.useState<number>(Array.isArray(props.bursts) ? props.bursts.length : 0);

    const fire = (emoji: string) => {
      setLastEmoji(emoji);
      setBurstCount((c) => c + 1);
      if (typeof window !== 'undefined' && window.xdiveLayerBridge?.triggerReactionBurst) {
        window.xdiveLayerBridge.triggerReactionBurst({ emoji, count: Number(props.count ?? 12) });
      }
      dispatch?.({ event: { name: 'reaction:burst', context: { emoji } } });
    };

    return (
      <div className="sl-a2ui-col" data-testid="reaction-burst-card" data-last-emoji={lastEmoji} data-burst-count={burstCount}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Reaction Burst')}</div>
          <span className="sl-a2ui-badge is-tone-success">{lastEmoji} × {burstCount}</span>
        </div>
        <div className="sl-a2ui-row">
          {palette.map((em) => (
            <button key={em} type="button" className="sl-a2ui-btn" data-burst-emoji={em} onClick={() => fire(em)}>
              {em} Burst
            </button>
          ))}
        </div>
      </div>
    );
  },

  LiveCameraCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const [source, setSource] = React.useState<string>(String(props.source ?? 'face'));
    const [mirrored, setMirrored] = React.useState<boolean>(Boolean(props.mirrored ?? true));
    const [active, setActive] = React.useState<boolean>(Boolean(props.active ?? true));
    const [streamReady, setStreamReady] = React.useState<boolean>(false);
    const videoRef = React.useRef<HTMLVideoElement | null>(null);

    React.useEffect(() => {
      if (!active || typeof navigator === 'undefined' || !navigator.mediaDevices?.getUserMedia) {
        setStreamReady(false);
        return;
      }
      let cancelled = false;
      let stream: MediaStream | null = null;
      navigator.mediaDevices
        .getUserMedia({ video: { facingMode: source === 'room' ? 'environment' : 'user' }, audio: false })
        .then((s) => {
          if (cancelled) {
            s.getTracks().forEach((t) => t.stop());
            return;
          }
          stream = s;
          if (videoRef.current) {
            videoRef.current.srcObject = s;
          }
          setStreamReady(true);
        })
        .catch(() => {
          if (!cancelled) setStreamReady(false);
        });
      return () => {
        cancelled = true;
        stream?.getTracks().forEach((t) => t.stop());
      };
    }, [active, source]);

    return (
      <div className="sl-a2ui-col" data-testid="live-camera-card" data-source={source} data-mirrored={mirrored ? 'true' : 'false'} data-active={active ? 'true' : 'false'}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? `Live Camera (${source})`)}</div>
          <span className={`sl-a2ui-badge is-tone-${active ? 'success' : 'warning'}`}>{active ? (streamReady ? 'Live' : 'Standby') : 'Paused'}</span>
        </div>
        <div className="sl-a2ui-cam-wrap">
          {streamReady ? (
            <video ref={videoRef} autoPlay playsInline muted className={`sl-a2ui-cam-video${mirrored ? ' is-mirrored' : ''}`} />
          ) : (
            <div className="sl-a2ui-cam-fallback">
              <div>Camera source: {source}</div>
              <div className="sl-a2ui-muted">{active ? 'Waiting for browser camera stream' : 'Camera paused'}</div>
            </div>
          )}
        </div>
        <div className="sl-a2ui-row">
          <button type="button" className="sl-a2ui-btn" onClick={() => setSource((s) => (s === 'face' ? 'room' : 'face'))}>
            Source: {source}
          </button>
          <button type="button" className="sl-a2ui-btn" onClick={() => setMirrored((m) => !m)}>
            {mirrored ? 'Unmirror' : 'Mirror'}
          </button>
          <button type="button" className="sl-a2ui-btn" onClick={() => setActive((a) => !a)}>
            {active ? 'Pause' : 'Resume'}
          </button>
          <button type="button" className="sl-a2ui-btn" onClick={() => dispatch?.({ event: { name: 'camera:snapshot', context: { source, mirrored } } })}>
            Snapshot
          </button>
        </div>
      </div>
    );
  },

  ActionPreviewCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const [status, setStatus] = React.useState<string>(String(props.status ?? 'pending'));
    React.useEffect(() => {
      if (typeof props.status === 'string') setStatus(props.status);
    }, [props.status]);
    const verb = String(props.actionVerb ?? 'click');
    const label = toText(props.targetLabel ?? props.title ?? 'Target');
    const actorId = String(props.actorId ?? props.madeBy ?? 'actor:ai');
    const tx = Number(props.targetX ?? 0);
    const ty = Number(props.targetY ?? 0);

    const resolve = (dec: 'confirmed' | 'cancelled') => {
      setStatus(dec);
      dispatch?.({ event: { name: 'safety:action-preview:resolve', context: { previewId: props.previewId, decision: dec } } });
    };

    return (
      <div className="sl-a2ui-col sl-a2ui-action-preview" data-testid="action-preview-card" data-status={status} data-action-verb={verb}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">About to {verb}: {label}</div>
          <span className={`sl-a2ui-badge is-tone-${status === 'pending' ? 'warning' : status === 'confirmed' ? 'success' : 'error'}`}>{status}</span>
        </div>
        <div className="sl-a2ui-reticle-row">
          <span className="sl-a2ui-reticle-dot" aria-hidden="true" />
          <span className="sl-a2ui-muted">{actorId} → ({Math.round(tx)}, {Math.round(ty)})</span>
        </div>
        {props.reason ? <div className="sl-a2ui-muted">{toText(props.reason)}</div> : null}
        <div className="sl-a2ui-row">
          <button type="button" className="sl-a2ui-btn" data-testid="action-preview-confirm" disabled={status !== 'pending'} onClick={() => resolve('confirmed')}>
            Allow {verb}
          </button>
          <button type="button" className="sl-a2ui-btn" data-testid="action-preview-cancel" disabled={status !== 'pending'} onClick={() => resolve('cancelled')}>
            Cancel
          </button>
        </div>
      </div>
    );
  },

  SafetyRefusalCard: ({ props }: { props: Record<string, unknown> }) => {
    const words = toText(props.refusalWords ?? '');
    const attempted = toText(props.attemptedAction ?? 'Blocked action');
    const ruleId = String(props.ruleId ?? 'safety:policy');
    const actorId = String(props.actorId ?? props.madeBy ?? 'actor:ai');
    return (
      <div className="sl-a2ui-col sl-a2ui-safety-refusal" data-testid="safety-refusal-card" data-rule-id={ruleId}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">Safety Refused</div>
          <span className="sl-a2ui-badge is-tone-error">{ruleId}</span>
        </div>
        <div className="sl-a2ui-muted">Blocked: {attempted} ({actorId})</div>
        <blockquote className="sl-a2ui-refusal-quote" data-testid="safety-refusal-words">{words}</blockquote>
      </div>
    );
  },

  KillSwitchCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const [engaged, setEngaged] = React.useState<boolean>(Boolean(props.engaged ?? false));
    React.useEffect(() => {
      if (typeof props.engaged === 'boolean') setEngaged(props.engaged);
    }, [props.engaged]);

    const toggle = () => {
      const nextAction = engaged ? 'reset' : 'engage';
      setEngaged(!engaged);
      if (typeof fetch === 'function') {
        void fetch('/api/safety/kill-switch', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ action: nextAction, reason: engaged ? '' : 'Kill switch hit in UI' }),
        }).catch(() => {});
      }
      dispatch?.({ event: { name: 'safety:kill-switch', context: { action: nextAction } } });
    };

    return (
      <div className={`sl-a2ui-col sl-a2ui-kill-switch${engaged ? ' is-engaged' : ''}`} data-testid="kill-switch-card" data-engaged={engaged ? 'true' : 'false'}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Kill Switch')}</div>
          <span className={`sl-a2ui-badge is-tone-${engaged ? 'error' : 'success'}`}>{engaged ? 'ENGAGED' : 'ARMED'}</span>
        </div>
        <button
          type="button"
          className={`sl-a2ui-kill-btn${engaged ? ' is-engaged' : ''}`}
          data-testid="kill-switch-btn"
          onClick={toggle}
        >
          {engaged ? 'STOPPED — TAP TO RESET' : 'STOP ALL AIS'}
        </button>
        {props.reason ? <div className="sl-a2ui-muted">{toText(props.reason)}</div> : null}
      </div>
    );
  },

  PrivacyMaskRect: ({ props }: { props: Record<string, unknown> }) => {
    const active = props.active !== false;
    const label = toText(props.label ?? props.title ?? 'Private Area');
    const roles = Array.isArray(props.maskedForRoles) ? (props.maskedForRoles as string[]).join(', ') : 'ai';
    return (
      <div className={`sl-a2ui-privacy-mask${active ? ' is-active' : ''}`} data-testid="privacy-mask-rect" data-active={active ? 'true' : 'false'}>
        <div className="sl-a2ui-privacy-scrim">
          <span className="sl-a2ui-badge is-tone-warning">Masked for {roles}</span>
          <div className="sl-a2ui-card-title">{label}</div>
          <div className="sl-a2ui-muted">Hidden from AI layer snapshots</div>
        </div>
      </div>
    );
  },

  BoardGameCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const gameType = String(props.gameType ?? 'tic-tac-toe').toLowerCase();
    const status = String(props.status ?? 'playing');
    const turn = String(props.turn ?? (gameType === 'chess' ? 'white' : 'X'));
    const winner = props.winner ? String(props.winner) : null;
    const [selectedSq, setSelectedSq] = React.useState<string | null>(null);

    if (gameType === 'chess') {
      const board = Array.isArray(props.board) ? (props.board as string[][]) : [];
      const files = ['a', 'b', 'c', 'd', 'e', 'f', 'g', 'h'];
      return (
        <div className="sl-a2ui-col" data-testid="board-game-card" data-game-type="chess" data-status={status} data-turn={turn}>
          <div className="sl-a2ui-widget-head">
            <div className="sl-a2ui-card-title">{toText(props.title ?? 'Chess vs AI')}</div>
            <span className="sl-a2ui-badge is-tone-info">{winner ? `Winner: ${winner}` : `${status} · ${turn}`}</span>
          </div>
          <div className="sl-a2ui-chess-grid" data-testid="chess-board-grid">
            {board.map((row, rIdx) =>
              (Array.isArray(row) ? row : []).map((cell, cIdx) => {
                const sq = `${files[cIdx] ?? 'a'}${8 - rIdx}`;
                const dark = (rIdx + cIdx) % 2 === 1;
                const isSel = selectedSq === sq;
                return (
                  <button
                    key={sq}
                    type="button"
                    className={`sl-a2ui-chess-cell${dark ? ' is-dark' : ''}${isSel ? ' is-selected' : ''}`}
                    data-square={sq}
                    onClick={() => {
                      if (!selectedSq) {
                        if (cell) setSelectedSq(sq);
                      } else if (selectedSq === sq) {
                        setSelectedSq(null);
                      } else {
                        dispatch?.({ event: { name: 'board-game:move', context: { from: selectedSq, to: sq } } });
                        setSelectedSq(null);
                      }
                    }}
                  >
                    {cell || ''}
                  </button>
                );
              }),
            )}
          </div>
        </div>
      );
    }

    const cells = Array.isArray(props.board) ? (props.board as string[]) : ['', '', '', '', '', '', '', '', ''];
    return (
      <div className="sl-a2ui-col" data-testid="board-game-card" data-game-type="tic-tac-toe" data-status={status} data-turn={turn}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Tic-Tac-Toe vs AI')}</div>
          <span className="sl-a2ui-badge is-tone-info">{winner ? `Winner: ${winner}` : `${status} · ${turn}`}</span>
        </div>
        <div className="sl-a2ui-ttt-grid" data-testid="ttt-board-grid">
          {cells.map((val, idx) => (
            <button
              key={idx}
              type="button"
              className="sl-a2ui-ttt-cell"
              data-cell-index={idx}
              disabled={Boolean(val) || status !== 'playing'}
              onClick={() => dispatch?.({ event: { name: 'board-game:move', context: { cell: idx } } })}
            >
              {val || ''}
            </button>
          ))}
        </div>
      </div>
    );
  },

  BrollOrderCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const initialClips = Array.isArray(props.clips) ? (props.clips as Array<Record<string, unknown>>) : [];
    const [clips, setClips] = React.useState<Array<Record<string, unknown>>>(initialClips);
    React.useEffect(() => {
      if (Array.isArray(props.clips)) setClips(props.clips as Array<Record<string, unknown>>);
    }, [props.clips]);

    const moveClip = (idx: number, delta: number) => {
      const target = idx + delta;
      if (target < 0 || target >= clips.length) return;
      const next = [...clips];
      const [moved] = next.splice(idx, 1);
      next.splice(target, 0, moved!);
      setClips(next);
      const order = next.map((c) => String(c.item_id ?? c.id ?? ''));
      if (typeof fetch === 'function' && props.sequenceId) {
        void fetch('/api/flows/broll-order/reorder', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ sequence_id: props.sequenceId, order }),
        }).catch(() => {});
      }
      dispatch?.({ event: { name: 'broll:reorder', context: { sequenceId: props.sequenceId, order } } });
    };

    const totalS = clips.reduce((acc, c) => acc + Number(c.duration_s ?? 0), 0);
    return (
      <div className="sl-a2ui-col sl-a2ui-broll-card" data-testid="broll-order-card" data-clip-count={clips.length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'B-Roll Sequence')}</div>
          <span className="sl-a2ui-badge is-tone-info">{clips.length} clips · {totalS.toFixed(1)}s</span>
        </div>
        <div className="sl-a2ui-broll-strip" data-testid="broll-strip">
          {clips.map((clip, idx) => (
            <div key={String(clip.item_id ?? clip.id ?? idx)} className="sl-a2ui-broll-slot" data-testid="broll-slot" data-order={idx + 1}>
              <div className="sl-a2ui-broll-slot-head">
                <span className="sl-a2ui-badge is-tone-success">#{idx + 1}</span>
                <span className="sl-a2ui-mono">{Number(clip.duration_s ?? 0).toFixed(1)}s</span>
              </div>
              <div className="sl-a2ui-broll-label">{toText(clip.title ?? clip.label ?? `Clip ${idx + 1}`)}</div>
              <div className="sl-a2ui-row">
                <button type="button" className="sl-a2ui-btn" disabled={idx === 0} onClick={() => moveClip(idx, -1)}>←</button>
                <button type="button" className="sl-a2ui-btn" disabled={idx === clips.length - 1} onClick={() => moveClip(idx, 1)}>→</button>
              </div>
            </div>
          ))}
        </div>
      </div>
    );
  },

  CutFixCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const [status, setStatus] = React.useState<string>(String(props.status ?? 'proposed'));
    React.useEffect(() => {
      if (typeof props.status === 'string') setStatus(props.status);
    }, [props.status]);
    const fixId = String(props.fixId ?? '');
    const timeS = Number(props.timeS ?? 0);
    const op = String(props.operation ?? 'reframe_box');
    const apply = () => {
      setStatus('applied');
      if (typeof fetch === 'function' && fixId) {
        void fetch(`/api/flows/cut-review/${encodeURIComponent(fixId)}/apply`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ actor: 'actor:ui' }),
        }).catch(() => {});
      }
      dispatch?.({ event: { name: 'cut-fix:apply', context: { fixId, operation: op } } });
    };
    return (
      <div className="sl-a2ui-col sl-a2ui-cut-fix" data-testid="cut-fix-card" data-status={status} data-operation={op}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Circled Frame Fix')}</div>
          <span className={`sl-a2ui-badge is-tone-${status === 'applied' ? 'success' : 'warning'}`}>@{timeS.toFixed(2)}s · {status}</span>
        </div>
        <div className="sl-a2ui-muted">Op: <span className="sl-a2ui-inline-code">{op}</span></div>
        <div className="sl-a2ui-text">{toText(props.instruction ?? props.summary ?? '')}</div>
        {props.summary ? <div className="sl-a2ui-muted">{toText(props.summary)}</div> : null}
        <div className="sl-a2ui-row">
          <button type="button" className="sl-a2ui-btn" data-testid="cut-fix-apply-btn" disabled={status === 'applied'} onClick={apply}>
            {status === 'applied' ? 'Fix Applied' : 'Apply Frame Fix'}
          </button>
        </div>
      </div>
    );
  },

  FormatReferenceCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const beats = Array.isArray(props.beats) ? (props.beats as string[]) : [];
    const rules = Array.isArray(props.rules) ? (props.rules as string[]) : [];
    return (
      <div className="sl-a2ui-col sl-a2ui-format-ref" data-testid="format-reference-card" data-format-id={String(props.formatId ?? '')}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.name ?? props.title ?? 'Saved Format')}</div>
          <span className="sl-a2ui-badge is-tone-info">{String(props.surface ?? 'post')} · {String(props.aspectRatio ?? '4:5')}</span>
        </div>
        <ol className="sl-a2ui-format-beats">
          {beats.map((b, i) => (
            <li key={i}>{b}</li>
          ))}
        </ol>
        {rules.length > 0 ? (
          <div className="sl-a2ui-format-rules">
            {rules.map((r, i) => (
              <span key={i} className="sl-a2ui-badge">{r}</span>
            ))}
          </div>
        ) : null}
        <div className="sl-a2ui-row">
          <button type="button" className="sl-a2ui-btn" onClick={() => dispatch?.({ event: { name: 'format:apply', context: { formatId: props.formatId, draftItemId: props.draftItemId } } })}>
            Pin Beats to Draft
          </button>
        </div>
      </div>
    );
  },

  ThumbnailVariantCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const [headline, setHeadline] = React.useState<string>(toText(props.headline ?? props.title ?? 'THUMBNAIL'));
    const [selected, setSelected] = React.useState<boolean>(Boolean(props.selected ?? false));
    React.useEffect(() => {
      if (props.headline !== undefined) setHeadline(toText(props.headline));
    }, [props.headline]);
    React.useEffect(() => {
      if (typeof props.selected === 'boolean') setSelected(props.selected);
    }, [props.selected]);

    const ctr = Number(props.ctrScore ?? 0);
    return (
      <div
        className={`sl-a2ui-col sl-a2ui-thumb-card${selected ? ' is-selected' : ''}`}
        data-testid="thumbnail-variant-card"
        data-variant-id={String(props.variantId ?? '')}
        data-selected={selected ? 'true' : 'false'}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Variant')}</div>
          <span className={`sl-a2ui-badge is-tone-${selected ? 'success' : 'info'}`}>
            {selected ? 'Winner' : String(props.layout ?? '16:9')}{ctr > 0 ? ` · CTR ${ctr.toFixed(1)}%` : ''}
          </span>
        </div>
        <div className="sl-a2ui-thumb-canvas">
          {props.badge ? <span className="sl-a2ui-badge is-tone-warning sl-a2ui-thumb-pill">{toText(props.badge)}</span> : null}
          <div className="sl-a2ui-thumb-headline" data-testid="thumbnail-headline">{headline}</div>
          {props.subline ? <div className="sl-a2ui-muted">{toText(props.subline)}</div> : null}
        </div>
        <div className="sl-a2ui-row">
          <input
            type="text"
            className="sl-a2ui-input sl-a2ui-flex-1"
            value={headline}
            aria-label="Thumbnail headline"
            onChange={(e) => setHeadline(e.target.value)}
          />
          <button
            type="button"
            className="sl-a2ui-btn"
            data-testid="thumbnail-select-btn"
            onClick={() => {
              setSelected(true);
              dispatch?.({ event: { name: 'thumbnail:select', context: { variantId: props.variantId, headline } } });
            }}
          >
            {selected ? 'Selected' : 'Pick'}
          </button>
        </div>
      </div>
    );
  },

  TimedCaptionsClipCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const cues = Array.isArray(props.cues) ? (props.cues as Array<Record<string, unknown>>) : [];
    const durationS = Math.max(1, Number(props.durationS ?? 30));
    const [timeS, setTimeS] = React.useState<number>(Number(props.currentTimeS ?? 0));
    React.useEffect(() => {
      if (typeof props.currentTimeS === 'number') setTimeS(props.currentTimeS);
    }, [props.currentTimeS]);

    const activeIdx = cues.findIndex((c) => timeS >= Number(c.start_s ?? 0) && timeS <= Number(c.end_s ?? 0));
    const activeCue = activeIdx >= 0 ? cues[activeIdx] : cues[0] ?? null;

    const seek = (nextT: number) => {
      setTimeS(nextT);
      dispatch?.({ event: { name: 'captions:seek', context: { timeS: nextT } } });
    };

    return (
      <div className="sl-a2ui-col sl-a2ui-timed-captions" data-testid="timed-captions-clip-card" data-current-time={timeS.toFixed(2)}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Timed Clip Captions')}</div>
          <span className="sl-a2ui-badge is-tone-info sl-a2ui-mono">{timeS.toFixed(1)}s / {durationS.toFixed(1)}s</span>
        </div>
        <div className="sl-a2ui-caption-stage" data-testid="active-caption-overlay">
          <div className="sl-a2ui-caption-live-text">{activeCue ? toText(activeCue.text) : 'No caption at playhead'}</div>
        </div>
        <input
          type="range"
          className="sl-a2ui-slider"
          min={0}
          max={durationS}
          step={0.1}
          value={timeS}
          aria-label="Clip playhead"
          onChange={(e) => seek(Number(e.target.value))}
        />
        <div className="sl-a2ui-cue-list" data-testid="timed-cue-list">
          {cues.map((cue, idx) => {
            const isActive = idx === activeIdx;
            return (
              <button
                key={idx}
                type="button"
                className={`sl-a2ui-cue-row${isActive ? ' is-active' : ''}`}
                data-testid="timed-cue-row"
                data-active={isActive ? 'true' : 'false'}
                onClick={() => seek(Number(cue.start_s ?? 0))}
              >
                <span className="sl-a2ui-mono">{Number(cue.start_s ?? 0).toFixed(1)}s–{Number(cue.end_s ?? 0).toFixed(1)}s</span>
                <span className="sl-a2ui-flex-1">{toText(cue.text)}</span>
              </button>
            );
          })}
        </div>
      </div>
    );
  },

  BuilderTaskLaneCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const tasks = Array.isArray(props.tasks) ? (props.tasks as Array<Record<string, unknown>>) : [];
    const builder = String(props.builder ?? 'unassigned');
    const doneCount = Number(props.doneCount ?? tasks.filter((t) => String(t.status ?? '').toLowerCase() === 'done').length);
    const totalCount = Number(props.totalCount ?? tasks.length);
    return (
      <div className="sl-a2ui-col sl-a2ui-builder-lane" data-testid="builder-task-lane-card" data-builder={builder} data-task-count={totalCount}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? builder)}</div>
          <span className="sl-a2ui-badge is-tone-info">{doneCount}/{totalCount} Done</span>
        </div>
        <div className="sl-a2ui-lane-rows">
          {tasks.map((task, idx) => {
            const st = String(task.status ?? 'To do');
            const tone = st.toLowerCase() === 'done' ? 'success' : st.toLowerCase().includes('progress') ? 'warning' : 'info';
            return (
              <div key={String(task.id ?? idx)} className="sl-a2ui-lane-task" data-testid="builder-task-row" data-status={st}>
                <div className="sl-a2ui-lane-task-title">{toText(task.title ?? task.id)}</div>
                <div className="sl-a2ui-widget-head">
                  <span className={`sl-a2ui-badge is-tone-${tone}`}>{st}</span>
                  <button
                    type="button"
                    className="sl-a2ui-btn"
                    onClick={() => dispatch?.({ event: { name: 'builder-task:advance', context: { boardId: props.boardId, taskId: task.id, builder } } })}
                  >
                    Next
                  </button>
                </div>
              </div>
            );
          })}
        </div>
      </div>
    );
  },

  MarketplaceListingCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const [verdict, setVerdict] = React.useState<string>(String(props.verdict ?? 'pending'));
    React.useEffect(() => {
      if (typeof props.verdict === 'string') setVerdict(props.verdict);
    }, [props.verdict]);
    const score = Number(props.score ?? 0);
    const grade = String(props.grade ?? 'B');
    const breakdown = Array.isArray(props.breakdown) ? (props.breakdown as Array<Record<string, unknown>>) : [];
    const tone = verdict === 'approved' ? 'success' : verdict === 'rejected' ? 'error' : 'warning';

    return (
      <div className="sl-a2ui-col sl-a2ui-listing-card" data-testid="marketplace-listing-card" data-grade={grade} data-verdict={verdict}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Marketplace Listing')}</div>
          <span className={`sl-a2ui-badge is-tone-${tone}`}>{grade} · {Math.round(score)}/100 · {verdict}</span>
        </div>
        <div className="sl-a2ui-widget-head">
          <span className="sl-a2ui-muted">{String(props.seller ?? 'maker')} · {String(props.category ?? 'Tool')}</span>
          <span className="sl-a2ui-badge is-tone-info">{String(props.priceLabel ?? 'Free')}</span>
        </div>
        {props.summary ? <div className="sl-a2ui-text">{toText(props.summary)}</div> : null}
        <div className="sl-a2ui-rubric-list">
          {breakdown.map((row, idx) => (
            <div key={idx} className="sl-a2ui-rubric-row">
              <span>{toText(row.label ?? row.id)}</span>
              <span className="sl-a2ui-mono">{Number(row.earned ?? 0)}/{Number(row.weight ?? 0)}</span>
            </div>
          ))}
        </div>
        <div className="sl-a2ui-row">
          <button
            type="button"
            className="sl-a2ui-btn"
            data-testid="listing-approve-btn"
            onClick={() => {
              setVerdict('approved');
              dispatch?.({ event: { name: 'marketplace:judge', context: { listingId: props.listingId, verdict: 'approved' } } });
            }}
          >
            Approve
          </button>
          <button
            type="button"
            className="sl-a2ui-btn"
            data-testid="listing-revise-btn"
            onClick={() => {
              setVerdict('revise');
              dispatch?.({ event: { name: 'marketplace:judge', context: { listingId: props.listingId, verdict: 'revise' } } });
            }}
          >
            Request Changes
          </button>
        </div>
      </div>
    );
  },

  PricingVariantCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const tiers = Array.isArray(props.tiers) ? (props.tiers as Array<Record<string, unknown>>) : [];
    const variantKey = String(props.variantKey ?? 'A');
    const isLeader = Boolean(props.isLeader ?? false);
    return (
      <div className={`sl-a2ui-col sl-a2ui-pricing-card${isLeader ? ' is-leader' : ''}`} data-testid="pricing-variant-card" data-variant={variantKey} data-leader={isLeader ? 'true' : 'false'}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? `Variant ${variantKey}`)}</div>
          <span className={`sl-a2ui-badge is-tone-${isLeader ? 'success' : 'info'}`}>
            {isLeader ? 'Leader' : `Variant ${variantKey}`} · {Number(props.conversionRatePct ?? 0).toFixed(1)}% CVR · ${Number(props.arpuUsd ?? 0).toFixed(0)} ARPU
          </span>
        </div>
        {props.headline ? <div className="sl-a2ui-muted">{toText(props.headline)}</div> : null}
        <div className="sl-a2ui-tier-grid">
          {tiers.map((tier, idx) => (
            <div key={idx} className={`sl-a2ui-tier-box${tier.highlighted ? ' is-highlighted' : ''}`} data-testid="pricing-tier-box">
              <div className="sl-a2ui-card-title">{toText(tier.name ?? `Tier ${idx + 1}`)}</div>
              <div className="sl-a2ui-tier-price">{toText(tier.price ?? '$0')}<span className="sl-a2ui-muted">{toText(tier.cadence ?? '/mo')}</span></div>
              <ul className="sl-a2ui-tier-features">
                {(Array.isArray(tier.features) ? (tier.features as string[]) : []).map((f, j) => (
                  <li key={j}>{f}</li>
                ))}
              </ul>
            </div>
          ))}
        </div>
        <button type="button" className="sl-a2ui-btn" onClick={() => dispatch?.({ event: { name: 'pricing:promote', context: { variantKey } } })}>
          Ship Variant {variantKey}
        </button>
      </div>
    );
  },

  AdDraftCard: ({ props }: { props: Record<string, unknown> }) => {
    const score = Number(props.score ?? 0);
    const flags = Array.isArray(props.flags) ? (props.flags as string[]) : [];
    const subscores = props.subscores && typeof props.subscores === 'object' ? (props.subscores as Record<string, unknown>) : {};
    const tone = score >= 80 ? 'success' : score >= 60 ? 'warning' : 'error';
    return (
      <div className="sl-a2ui-col sl-a2ui-ad-draft" data-testid="ad-draft-card" data-score={Math.round(score)}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.headline ?? props.title ?? 'Ad Draft')}</div>
          <span className={`sl-a2ui-badge is-tone-${tone}`}>{Math.round(score)}/100</span>
        </div>
        <div className="sl-a2ui-muted">{String(props.channel ?? 'meta')} · scored by {String(props.scorerModel ?? 'rubric-v1')}</div>
        <div className="sl-a2ui-text">{toText(props.primaryText ?? '')}</div>
        <div className="sl-a2ui-row">
          <span className="sl-a2ui-badge is-tone-info">CTA: {toText(props.cta ?? 'Learn More')}</span>
        </div>
        <div className="sl-a2ui-rubric-list">
          {Object.entries(subscores).map(([k, v]) => (
            <div key={k} className="sl-a2ui-rubric-row">
              <span>{k}</span>
              <span className="sl-a2ui-mono">{String(v)}</span>
            </div>
          ))}
        </div>
        {flags.length > 0 ? (
          <div className="sl-a2ui-alert is-tone-warning">
            <div className="sl-a2ui-alert-title">Rubric Flags</div>
            <div>{flags.join(' · ')}</div>
          </div>
        ) : null}
      </div>
    );
  },

  ContentCalendarBoardCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const dates = Array.isArray(props.dates) ? (props.dates as string[]) : [];
    const columns = props.columns && typeof props.columns === 'object' ? (props.columns as Record<string, Array<Record<string, unknown>>>) : {};
    return (
      <div className="sl-a2ui-col sl-a2ui-cal-board" data-testid="content-calendar-board-card" data-column-count={dates.length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Content Calendar')}</div>
          <span className="sl-a2ui-badge is-tone-info">{dates.length} days</span>
        </div>
        <div className="sl-a2ui-cal-cols">
          {dates.map((dt) => {
            const entries = Array.isArray(columns[dt]) ? columns[dt]! : [];
            return (
              <div key={dt} className="sl-a2ui-cal-col" data-testid="calendar-day-col" data-date={dt}>
                <div className="sl-a2ui-cal-col-head">
                  <span className="sl-a2ui-mono">{dt}</span>
                  <span className="sl-a2ui-badge">{entries.length}</span>
                </div>
                {entries.map((entry, idx) => (
                  <div key={String(entry.item_id ?? idx)} className="sl-a2ui-cal-entry" data-testid="calendar-post-entry">
                    <div className="sl-a2ui-lane-task-title">{toText(entry.title ?? 'Post')}</div>
                    <div className="sl-a2ui-muted">{String(entry.channel ?? 'social')} · {String(entry.status ?? 'scheduled')}</div>
                    {dates.length > 1 ? (
                      <button
                        type="button"
                        className="sl-a2ui-btn"
                        onClick={() => {
                          const nextDate = dates[(dates.indexOf(dt) + 1) % dates.length];
                          dispatch?.({ event: { name: 'calendar:reschedule', context: { calendarId: props.calendarId, itemId: entry.item_id, targetDate: nextDate } } });
                        }}
                      >
                        Move Day →
                      </button>
                    ) : null}
                  </div>
                ))}
              </div>
            );
          })}
        </div>
      </div>
    );
  },

  LeadCard: ({ props }: { props: Record<string, unknown> }) => {
    const latest = props.latestMessage && typeof props.latestMessage === 'object' ? (props.latestMessage as Record<string, unknown>) : null;
    const msgs = Array.isArray(props.messages) ? (props.messages as Array<Record<string, unknown>>) : [];
    const val = Number(props.dealValueUsd ?? 0);
    return (
      <div className="sl-a2ui-col sl-a2ui-lead-card" data-testid="lead-card" data-stage={String(props.stage ?? 'new')} data-message-count={msgs.length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.name ?? props.title ?? 'Lead')}</div>
          <span className="sl-a2ui-badge is-tone-info">{String(props.stage ?? 'qualified')}</span>
        </div>
        <div className="sl-a2ui-widget-head">
          <span className="sl-a2ui-muted">{toText(props.company ?? '')} · {String(props.channel ?? 'dm')}</span>
          {val > 0 ? <span className="sl-a2ui-badge is-tone-success">${val.toLocaleString('en-US')}</span> : null}
        </div>
        {latest ? (
          <div className="sl-a2ui-lead-msg" data-testid="lead-latest-message">
            <div className="sl-a2ui-muted">{String(latest.direction ?? 'inbound')} · {String(latest.sender ?? 'lead')} · {String(latest.timestamp ?? '')}</div>
            <div className="sl-a2ui-text">{toText(latest.text ?? '')}</div>
          </div>
        ) : (
          <div className="sl-a2ui-muted">No messages yet</div>
        )}
      </div>
    );
  },

  ContractReviewCard: ({ props }: { props: Record<string, unknown> }) => {
    const clauses = Array.isArray(props.clauses) ? (props.clauses as Array<Record<string, unknown>>) : [];
    const highCount = Number(props.highRiskCount ?? 0);
    return (
      <div className="sl-a2ui-col sl-a2ui-contract-card" data-testid="contract-review-card" data-high-risk-count={highCount}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Contract Review')}</div>
          <span className={`sl-a2ui-badge is-tone-${highCount > 0 ? 'error' : 'success'}`}>
            {highCount} high risk · Score {Number(props.riskScore ?? 0)}
          </span>
        </div>
        <div className="sl-a2ui-clause-list">
          {clauses.map((cl, idx) => {
            const sev = String(cl.severity ?? 'none');
            const isRisky = sev !== 'none' && sev !== 'safe';
            return (
              <div
                key={String(cl.id ?? idx)}
                className={`sl-a2ui-clause-box${isRisky ? ` is-risk-${sev}` : ''}`}
                data-testid={isRisky ? 'risky-clause' : 'safe-clause'}
                data-severity={sev}
              >
                <div className="sl-a2ui-widget-head">
                  <span className="sl-a2ui-card-title">{toText(cl.heading ?? `Clause ${idx + 1}`)}</span>
                  {isRisky ? <span className={`sl-a2ui-badge is-tone-${sev === 'high' ? 'error' : 'warning'}`}>{sev.toUpperCase()} · {String(cl.risk_label ?? cl.risk_id ?? 'Risk')}</span> : <span className="sl-a2ui-badge is-tone-success">OK</span>}
                </div>
                <div className="sl-a2ui-text">{toText(cl.text ?? '')}</div>
                {isRisky && cl.explanation ? <div className="sl-a2ui-muted">Why: {toText(cl.explanation)}</div> : null}
                {isRisky && cl.suggested_redline ? <div className="sl-a2ui-redline">Redline: {toText(cl.suggested_redline)}</div> : null}
              </div>
            );
          })}
        </div>
      </div>
    );
  },

  CandidateCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const [stage, setStage] = React.useState<string>(String(props.stage ?? 'screening'));
    React.useEffect(() => {
      if (typeof props.stage === 'string') setStage(props.stage);
    }, [props.stage]);
    const clips = Array.isArray(props.clips) ? (props.clips as Array<Record<string, unknown>>) : [];
    return (
      <div className="sl-a2ui-col sl-a2ui-candidate-card" data-testid="candidate-card" data-stage={stage} data-clip-count={clips.length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.name ?? props.title ?? 'Candidate')}</div>
          <span className="sl-a2ui-badge is-tone-info">{stage}{props.score ? ` · ${Number(props.score).toFixed(1)}/5` : ''}</span>
        </div>
        <div className="sl-a2ui-muted">{toText(props.role ?? 'Role')}</div>
        {props.summary ? <div className="sl-a2ui-text">{toText(props.summary)}</div> : null}
        <div className="sl-a2ui-clip-list">
          {clips.map((clip, idx) => (
            <div key={String(clip.id ?? idx)} className="sl-a2ui-interview-clip" data-testid="candidate-interview-clip">
              <div className="sl-a2ui-widget-head">
                <span className="sl-a2ui-lane-task-title">{toText(clip.title ?? `Clip ${idx + 1}`)}</span>
                <span className="sl-a2ui-mono">{String(clip.timestamp ?? '00:00')}</span>
              </div>
              {clip.quote ? <div className="sl-a2ui-muted">“{toText(clip.quote)}”</div> : null}
            </div>
          ))}
        </div>
        <div className="sl-a2ui-row">
          <button
            type="button"
            className="sl-a2ui-btn"
            onClick={() => {
              setStage('onsite');
              dispatch?.({ event: { name: 'candidate:stage', context: { candidateId: props.candidateId, stage: 'onsite' } } });
            }}
          >
            Advance
          </button>
          <button
            type="button"
            className="sl-a2ui-btn"
            onClick={() => {
              setStage('offer');
              dispatch?.({ event: { name: 'candidate:stage', context: { candidateId: props.candidateId, stage: 'offer' } } });
            }}
          >
            Offer
          </button>
        </div>
      </div>
    );
  },

  BookkeepingMatchCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const matches = Array.isArray(props.matches) ? (props.matches as Array<Record<string, unknown>>) : [];
    const matchedCount = Number(props.matchedCount ?? 0);
    const unmatchedCount = Number(props.unmatchedCount ?? 0);
    const totalUsd = Number(props.totalMatchedUsd ?? 0);
    return (
      <div className="sl-a2ui-col sl-a2ui-bookkeeping-card" data-testid="bookkeeping-match-card" data-matched-count={matchedCount} data-unmatched-count={unmatchedCount}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Receipt ↔ Bank Reconciliation')}</div>
          <span className="sl-a2ui-badge is-tone-success">{matchedCount} matched · ${totalUsd.toFixed(2)}</span>
        </div>
        <div className="sl-a2ui-match-list">
          {matches.map((m, idx) => {
            const st = String(m.status ?? 'unmatched');
            const tone = st === 'confirmed' || st === 'matched' ? 'success' : 'warning';
            return (
              <div key={String(m.receipt_id ?? idx)} className="sl-a2ui-match-row" data-testid="bookkeeping-match-row" data-status={st}>
                <div className="sl-a2ui-widget-head">
                  <span className="sl-a2ui-lane-task-title">{toText(m.merchant ?? 'Receipt')} (${Number(m.receipt_amount ?? 0).toFixed(2)})</span>
                  <span className={`sl-a2ui-badge is-tone-${tone}`}>{st}{m.confidence ? ` · ${Math.round(Number(m.confidence) * 100)}%` : ''}</span>
                </div>
                <div className="sl-a2ui-muted">
                  {m.bank_row_id ? `Bank: ${toText(m.bank_description ?? m.bank_row_id)} ($${Number(m.bank_amount ?? 0).toFixed(2)})` : 'No matching bank row'}
                </div>
                {st === 'matched' ? (
                  <button
                    type="button"
                    className="sl-a2ui-btn"
                    onClick={() => dispatch?.({ event: { name: 'bookkeeping:confirm', context: { reconciliationId: props.reconciliationId, receiptId: m.receipt_id } } })}
                  >
                    Confirm Match
                  </button>
                ) : null}
              </div>
            );
          })}
        </div>
      </div>
    );
  },

  ArticleAnnotatorCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const paragraphs = Array.isArray(props.paragraphs) ? (props.paragraphs as string[]) : [];
    const annotations = Array.isArray(props.annotations) ? (props.annotations as Array<Record<string, unknown>>) : [];
    return (
      <div className="sl-a2ui-col sl-a2ui-article-card" data-testid="article-annotator-card" data-annotation-count={annotations.length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Annotated Article')}</div>
          <span className="sl-a2ui-badge is-tone-info">{annotations.length} notes</span>
        </div>
        <div className="sl-a2ui-article-body">
          {paragraphs.map((para, idx) => {
            const pNotes = annotations.filter((a) => Number(a.paragraph_index ?? -1) === idx);
            return (
              <div key={idx} className={`sl-a2ui-article-para${pNotes.length ? ' is-annotated' : ''}`} data-testid="article-paragraph">
                <div className="sl-a2ui-text">{para}</div>
                {pNotes.map((ann, j) => (
                  <div key={String(ann.id ?? j)} className="sl-a2ui-margin-note" data-testid="article-margin-note">
                    <span className="sl-a2ui-badge is-tone-warning">{String(ann.tag ?? 'insight')}</span>
                    <span className="sl-a2ui-muted">{toText(ann.note ?? '')}</span>
                  </div>
                ))}
                <button
                  type="button"
                  className="sl-a2ui-btn"
                  onClick={() => dispatch?.({ event: { name: 'article:highlight', context: { articleId: props.articleId, paragraphIndex: idx } } })}
                >
                  Annotate ¶{idx + 1}
                </button>
              </div>
            );
          })}
        </div>
      </div>
    );
  },

  LanguageStudyCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const captions = Array.isArray(props.captions) ? (props.captions as Array<Record<string, unknown>>) : [];
    const words = Array.isArray(props.words) ? (props.words as Array<Record<string, unknown>>) : [];
    return (
      <div className="sl-a2ui-col sl-a2ui-lang-card" data-testid="language-study-card" data-word-count={words.length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Language Study')}</div>
          <span className="sl-a2ui-badge is-tone-info">
            {String(props.targetLanguage ?? 'Target')} → {String(props.nativeLanguage ?? 'Native')}
          </span>
        </div>
        <div className="sl-a2ui-lang-captions">
          {captions.map((cap, idx) => (
            <div key={String(cap.id ?? idx)} className="sl-a2ui-lang-cap-row" data-testid="language-caption-row">
              <div className="sl-a2ui-lane-task-title">{toText(cap.target_text ?? '')}</div>
              {cap.phonetic ? <div className="sl-a2ui-mono sl-a2ui-muted">{toText(cap.phonetic)}</div> : null}
              <div className="sl-a2ui-text">{toText(cap.native_text ?? '')}</div>
            </div>
          ))}
        </div>
        <div className="sl-a2ui-word-grid">
          {words.map((w, idx) => (
            <button
              key={String(w.id ?? idx)}
              type="button"
              className="sl-a2ui-word-chip"
              data-testid="language-word-card"
              onClick={() => dispatch?.({ event: { name: 'language:word-select', context: { sessionId: props.sessionId, word: w.word } } })}
            >
              <strong>{toText(w.word ?? '')}</strong>
              <span className="sl-a2ui-muted">{toText(w.meaning ?? '')}</span>
            </button>
          ))}
        </div>
      </div>
    );
  },

  MathStepBoardCard: ({ props }: { props: Record<string, unknown> }) => {
    const steps = Array.isArray(props.steps) ? (props.steps as Array<Record<string, unknown>>) : [];
    return (
      <div className="sl-a2ui-col sl-a2ui-math-card" data-testid="math-step-board-card" data-step-count={steps.length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Voice Math')}</div>
          <span className="sl-a2ui-badge is-tone-info">{steps.length} steps</span>
        </div>
        {props.problemSpoken ? <div className="sl-a2ui-muted">Spoken: “{toText(props.problemSpoken)}”</div> : null}
        <div className="sl-a2ui-math-steps">
          {steps.map((st, idx) => (
            <div key={idx} className="sl-a2ui-math-step" data-testid="math-step-row">
              <span className="sl-a2ui-badge is-tone-info">Step {String(st.index ?? idx + 1)}</span>
              <span className="sl-a2ui-math-eq">{toText(st.equation ?? '')}</span>
              <span className="sl-a2ui-muted">{toText(st.rule ?? '')}</span>
            </div>
          ))}
        </div>
      </div>
    );
  },

  LectureKeypointsCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const points = Array.isArray(props.keyPoints) ? (props.keyPoints as Array<Record<string, unknown>>) : [];
    const pausedAtS = Number(props.pausedAtS ?? 0);
    return (
      <div className="sl-a2ui-col sl-a2ui-lecture-card" data-testid="lecture-keypoints-card" data-point-count={points.length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Lecture Key Points')}</div>
          <span className="sl-a2ui-badge is-tone-warning sl-a2ui-mono">Paused @ {pausedAtS.toFixed(0)}s</span>
        </div>
        <div className="sl-a2ui-lane-rows">
          {points.map((pt, idx) => (
            <button
              key={String(pt.id ?? idx)}
              type="button"
              className="sl-a2ui-cue-row"
              data-testid="lecture-keypoint-row"
              onClick={() => dispatch?.({ event: { name: 'lecture:jump', context: { lectureId: props.lectureId, timeS: pt.time_s } } })}
            >
              <span className="sl-a2ui-mono">{String(pt.timestamp ?? '00:00')}</span>
              <span className="sl-a2ui-flex-1">
                <strong>{toText(pt.heading ?? '')}</strong> — {toText(pt.summary ?? '')}
              </span>
            </button>
          ))}
        </div>
      </div>
    );
  },

  BookCompanionCard: ({ props }: { props: Record<string, unknown> }) => {
    const characters = Array.isArray(props.characters) ? (props.characters as Array<Record<string, unknown>>) : [];
    const notes = Array.isArray(props.notes) ? (props.notes as Array<Record<string, unknown>>) : [];
    return (
      <div className="sl-a2ui-col sl-a2ui-book-card" data-testid="book-companion-card" data-page={String(props.pageNumber ?? 1)}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Book Companion')}</div>
          <span className="sl-a2ui-badge is-tone-info">{String(props.chapter ?? 'Ch. 1')} · p.{String(props.pageNumber ?? 1)}</span>
        </div>
        {props.excerpt ? <div className="sl-a2ui-book-excerpt">“{toText(props.excerpt)}”</div> : null}
        <div className="sl-a2ui-format-rules">
          {characters.map((c, idx) => (
            <span key={String(c.id ?? idx)} className="sl-a2ui-badge is-tone-success" data-testid="book-character-chip">
              {toText(c.name ?? '')} ({String(c.role ?? 'Role')})
            </span>
          ))}
        </div>
        <div className="sl-a2ui-lane-rows">
          {notes.map((n, idx) => (
            <div key={String(n.id ?? idx)} className="sl-a2ui-lane-task" data-testid="book-margin-note">
              <div className="sl-a2ui-muted">p.{String(n.page ?? props.pageNumber ?? 1)}{n.quote ? ` · “${toText(n.quote)}”` : ''}</div>
              <div className="sl-a2ui-text">{toText(n.note ?? '')}</div>
            </div>
          ))}
        </div>
      </div>
    );
  },

  CodeArrowExplainerCard: ({ props }: { props: Record<string, unknown> }) => {
    const lines = Array.isArray(props.lines) ? (props.lines as string[]) : [];
    const arrows = Array.isArray(props.arrows) ? (props.arrows as Array<Record<string, unknown>>) : [];
    const byLine = new Map<number, Record<string, unknown>>();
    for (const ar of arrows) byLine.set(Number(ar.line ?? 0), ar);
    return (
      <div className="sl-a2ui-col sl-a2ui-code-arrow-card" data-testid="code-arrow-explainer-card" data-arrow-count={arrows.length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.filename ?? props.title ?? 'Code Walkthrough')}</div>
          <span className="sl-a2ui-badge is-tone-info">{String(props.language ?? 'code')} · {arrows.length} arrows</span>
        </div>
        <div className="sl-a2ui-code-arrow-rows">
          {lines.map((ln, idx) => {
            const lineNo = idx + 1;
            const callout = byLine.get(lineNo);
            return (
              <div key={lineNo} className={`sl-a2ui-code-arrow-line${callout ? ' has-arrow' : ''}`} data-testid="code-arrow-row">
                <span className="sl-a2ui-line-no">{lineNo}</span>
                <code className="sl-a2ui-code-arrow-src">{ln || ' '}</code>
                {callout ? (
                  <span className="sl-a2ui-code-arrow-callout" data-testid="code-line-callout">
                    ← {toText(callout.explanation ?? callout.label ?? '')}
                  </span>
                ) : null}
              </div>
            );
          })}
        </div>
      </div>
    );
  },

  SwingPoseCard: ({ props }: { props: Record<string, unknown> }) => {
    const joints = (props.joints && typeof props.joints === 'object' ? props.joints : {}) as Record<string, { x: number; y: number }>;
    const bones = Array.isArray(props.bones) ? (props.bones as string[][]) : [];
    const angles = Array.isArray(props.angles) ? (props.angles as Array<Record<string, unknown>>) : [];
    const cues = Array.isArray(props.cues) ? (props.cues as Array<Record<string, unknown>>) : [];
    return (
      <div className="sl-a2ui-col sl-a2ui-swing-card" data-testid="swing-pose-card" data-stroke={String(props.stroke ?? 'forehand')}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Tennis Swing Pose')}</div>
          <span className="sl-a2ui-badge is-tone-info">{String(props.stroke ?? 'forehand')} · {String(props.phase ?? 'contact')}</span>
        </div>
        <div className="sl-a2ui-pose-stage">
          <svg viewBox="0 0 100 100" className="sl-a2ui-pose-svg" data-testid="swing-pose-svg">
            {bones.map(([a, b], idx) => {
              const pa = joints[a];
              const pb = joints[b];
              if (!pa || !pb) return null;
              return <line key={idx} x1={pa.x} y1={pa.y} x2={pb.x} y2={pb.y} className="sl-a2ui-pose-bone" />;
            })}
            {Object.entries(joints).map(([name, pt]) => (
              <circle key={name} cx={pt.x} cy={pt.y} r="2.2" className="sl-a2ui-pose-joint" />
            ))}
          </svg>
        </div>
        <div className="sl-a2ui-rubric-list">
          {angles.map((ang, idx) => (
            <div key={idx} className="sl-a2ui-rubric-row" data-testid="swing-angle-row">
              <span>{toText(ang.label ?? ang.metric ?? '')}</span>
              <span className={`sl-a2ui-badge is-tone-${ang.status === 'optimal' ? 'success' : 'warning'} sl-a2ui-mono`}>
                {Number(ang.value ?? 0).toFixed(1)}° ({String(ang.status ?? 'ok')})
              </span>
            </div>
          ))}
        </div>
        {cues.map((c, idx) => (
          <div key={idx} className="sl-a2ui-alert is-tone-warning" data-testid="swing-coaching-cue">
            <strong>{toText(c.label ?? 'Cue')}:</strong> {toText(c.cue ?? '')}
          </div>
        ))}
      </div>
    );
  },

  HistoryTimelineCard: ({ props }: { props: Record<string, unknown> }) => {
    const events = Array.isArray(props.events) ? (props.events as Array<Record<string, unknown>>) : [];
    return (
      <div className="sl-a2ui-col sl-a2ui-history-card" data-testid="history-timeline-card" data-event-count={events.length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'History Timeline')}</div>
          <span className="sl-a2ui-badge is-tone-info">{events.length} events</span>
        </div>
        <div className="sl-a2ui-broll-strip">
          {events.map((ev, idx) => (
            <div key={String(ev.id ?? idx)} className="sl-a2ui-broll-slot" data-testid="history-event-node">
              <span className="sl-a2ui-badge is-tone-info sl-a2ui-mono">{String(ev.date_label ?? ev.year ?? '')}</span>
              <div className="sl-a2ui-lane-task-title">{toText(ev.title ?? '')}</div>
              {ev.place ? <div className="sl-a2ui-muted">{toText(ev.place)}</div> : null}
              {ev.summary ? <div className="sl-a2ui-text">{toText(ev.summary)}</div> : null}
            </div>
          ))}
        </div>
      </div>
    );
  },

  FlashcardDeckCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const cards = Array.isArray(props.cards) ? (props.cards as Array<Record<string, unknown>>) : [];
    const [idx, setIdx] = React.useState<number>(Number(props.activeIndex ?? 0));
    const [flipped, setFlipped] = React.useState<boolean>(false);
    const active = cards[idx] ?? cards[0] ?? null;
    const rate = (rating: string) => {
      if (!active) return;
      dispatch?.({ event: { name: 'flashcard:review', context: { deckId: props.deckId, cardId: active.id, rating } } });
      setFlipped(false);
      if (cards.length > 1) setIdx((idx + 1) % cards.length);
    };
    return (
      <div className="sl-a2ui-col sl-a2ui-flashcard-deck" data-testid="flashcard-deck-card" data-card-count={cards.length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Flashcards')}</div>
          <span className="sl-a2ui-badge is-tone-info sl-a2ui-mono">{cards.length ? `${idx + 1}/${cards.length}` : '0/0'}</span>
        </div>
        {active ? (
          <>
            <button
              type="button"
              className="sl-a2ui-flashcard-face"
              data-testid="flashcard-active-face"
              onClick={() => setFlipped(!flipped)}
            >
              <div className="sl-a2ui-muted">{flipped ? 'Back (tap to flip)' : 'Front (tap to flip)'}</div>
              <div className="sl-a2ui-flashcard-text">{toText(flipped ? active.back : active.front)}</div>
            </button>
            <div className="sl-a2ui-row">
              {(['again', 'hard', 'good', 'easy'] as const).map((r) => (
                <button key={r} type="button" className="sl-a2ui-btn" onClick={() => rate(r)}>
                  {r}
                </button>
              ))}
            </div>
          </>
        ) : (
          <div className="sl-a2ui-muted">No flashcards extracted yet.</div>
        )}
      </div>
    );
  },

  HomeworkHintCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const hints = Array.isArray(props.hints) ? (props.hints as Array<Record<string, unknown>>) : [];
    const revealed = hints.filter((h) => Boolean(h.revealed));
    return (
      <div className="sl-a2ui-col sl-a2ui-homework-card" data-testid="homework-hint-card" data-answer-withheld={String(Boolean(props.answerWithheld ?? true))}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Homework Hints')}</div>
          <span className="sl-a2ui-badge is-tone-success">Answer Withheld</span>
        </div>
        <div className="sl-a2ui-lane-task">
          <div className="sl-a2ui-muted">Problem ({String(props.subject ?? 'study')})</div>
          <div className="sl-a2ui-lane-task-title">{toText(props.problem ?? '')}</div>
        </div>
        <div className="sl-a2ui-lane-rows">
          {revealed.map((h, idx) => (
            <div key={idx} className="sl-a2ui-hint-step" data-testid="homework-hint-step">
              <span className="sl-a2ui-badge is-tone-info">Hint {String(h.level ?? idx + 1)} · {String(h.diagram ?? 'guide')}</span>
              <div className="sl-a2ui-text">{toText(h.prompt ?? '')}</div>
            </div>
          ))}
        </div>
        {revealed.length < hints.length ? (
          <button
            type="button"
            className="sl-a2ui-btn"
            data-testid="homework-next-hint-btn"
            onClick={() => dispatch?.({ event: { name: 'homework:next-hint', context: { sessionId: props.sessionId } } })}
          >
            Draw Next Hint ({revealed.length}/{hints.length})
          </button>
        ) : null}
      </div>
    );
  },

  TripPlannerCard: ({ props }: { props: Record<string, unknown> }) => {
    const flights = Array.isArray(props.flights) ? (props.flights as Array<Record<string, unknown>>) : [];
    const hotels = Array.isArray(props.hotels) ? (props.hotels as Array<Record<string, unknown>>) : [];
    const total = Number(props.estimatedTotalUsd ?? 0);
    return (
      <div className="sl-a2ui-col sl-a2ui-trip-card" data-testid="trip-planner-card" data-total-usd={total}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Trip Planner')}</div>
          <span className="sl-a2ui-badge is-tone-success sl-a2ui-mono">Est. ${total.toLocaleString('en-US')}</span>
        </div>
        {props.dates ? <div className="sl-a2ui-muted">{String(props.destination ?? '')} · {String(props.dates)}</div> : null}
        <div className="sl-a2ui-split-pane">
          <div className="sl-a2ui-split-col">
            <div className="sl-a2ui-pane-label">Flights ({flights.length})</div>
            {flights.map((f, idx) => (
              <div key={String(f.id ?? idx)} className="sl-a2ui-lane-task" data-testid="trip-flight-row">
                <div className="sl-a2ui-lane-task-title">{toText(f.carrier ?? '')} · {toText(f.route ?? '')}</div>
                <div className="sl-a2ui-muted">{String(f.depart ?? '')} → {String(f.arrive ?? '')} · ${Number(f.price_usd ?? 0).toFixed(0)}</div>
              </div>
            ))}
          </div>
          <div className="sl-a2ui-split-col">
            <div className="sl-a2ui-pane-label">Hotels ({hotels.length})</div>
            {hotels.map((h, idx) => (
              <div key={String(h.id ?? idx)} className="sl-a2ui-lane-task" data-testid="trip-hotel-row">
                <div className="sl-a2ui-lane-task-title">{toText(h.name ?? '')} (★{String(h.rating ?? 4.5)})</div>
                <div className="sl-a2ui-muted">{String(h.nights ?? 1)} nights · ${Number(h.total_usd ?? 0).toFixed(0)} total</div>
              </div>
            ))}
          </div>
        </div>
      </div>
    );
  },

  ProductCompareCard: ({ props }: { props: Record<string, unknown> }) => {
    const products = Array.isArray(props.products) ? (props.products as Array<Record<string, unknown>>) : [];
    const specKeys = Array.isArray(props.specKeys) ? (props.specKeys as string[]) : [];
    const bestValueId = String(props.bestValueId ?? '');
    const topRatedId = String(props.topRatedId ?? '');
    return (
      <div className="sl-a2ui-col sl-a2ui-shop-card" data-testid="product-compare-card" data-product-count={products.length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Product Comparison')}</div>
          <span className="sl-a2ui-badge is-tone-info">{products.length} side-by-side</span>
        </div>
        <div className="sl-a2ui-tier-grid">
          {products.map((p, idx) => {
            const pid = String(p.id ?? idx);
            const isBest = pid === bestValueId;
            const isTop = pid === topRatedId;
            const specs = (p.specs && typeof p.specs === 'object' ? p.specs : {}) as Record<string, unknown>;
            return (
              <div key={pid} className={`sl-a2ui-tier-box${isBest ? ' is-highlighted' : ''}`} data-testid="product-compare-col">
                <div className="sl-a2ui-widget-head">
                  <span className="sl-a2ui-card-title">{toText(p.name ?? '')}</span>
                  {isBest ? <span className="sl-a2ui-badge is-tone-success">Best Value</span> : isTop ? <span className="sl-a2ui-badge is-tone-info">Top Rated</span> : null}
                </div>
                <div className="sl-a2ui-tier-price">${Number(p.price_usd ?? 0).toFixed(2)}</div>
                <div className="sl-a2ui-muted">★ {Number(p.rating ?? 0).toFixed(1)}</div>
                {specKeys.map((k) => (
                  <div key={k} className="sl-a2ui-rubric-row">
                    <span>{k}</span>
                    <span className="sl-a2ui-mono">{String(specs[k] ?? '—')}</span>
                  </div>
                ))}
              </div>
            );
          })}
        </div>
      </div>
    );
  },

  RecipeStepsCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const steps = Array.isArray(props.steps) ? (props.steps as Array<Record<string, unknown>>) : [];
    return (
      <div className="sl-a2ui-col sl-a2ui-recipe-card" data-testid="recipe-steps-card" data-step-count={steps.length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Recipe')}</div>
          <span className="sl-a2ui-badge is-tone-info">{String(props.servings ?? 2)} servings</span>
        </div>
        <div className="sl-a2ui-lane-rows">
          {steps.map((st, idx) => {
            const done = Boolean(st.done);
            const durS = Number(st.duration_s ?? 0);
            return (
              <div key={idx} className="sl-a2ui-lane-task" data-testid="recipe-step-row" data-done={done ? 'true' : 'false'}>
                <div className="sl-a2ui-widget-head">
                  <button
                    type="button"
                    className={`sl-a2ui-check-btn${done ? ' is-checked' : ''}`}
                    onClick={() => dispatch?.({ event: { name: 'recipe:toggle-step', context: { recipeId: props.recipeId, stepIndex: st.index } } })}
                  >
                    <span className="sl-a2ui-check-box">{done ? '✓' : ''}</span>
                    <span className={done ? 'sl-a2ui-done-text' : ''}>{toText(st.instruction ?? '')}</span>
                  </button>
                  {durS > 0 ? <span className="sl-a2ui-badge is-tone-warning sl-a2ui-mono">{Math.round(durS / 60)}m ({durS}s)</span> : null}
                </div>
              </div>
            );
          })}
        </div>
      </div>
    );
  },

  BudgetAccountsCard: ({ props }: { props: Record<string, unknown> }) => {
    const accounts = Array.isArray(props.accounts) ? (props.accounts as Array<Record<string, unknown>>) : [];
    const budgets = Array.isArray(props.budgets) ? (props.budgets as Array<Record<string, unknown>>) : [];
    const netWorth = Number(props.netWorthUsd ?? 0);
    return (
      <div className="sl-a2ui-col sl-a2ui-budget-card" data-testid="budget-accounts-card" data-net-worth={netWorth}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Live Budgets')}</div>
          <span className="sl-a2ui-badge is-tone-success sl-a2ui-mono">Net ${netWorth.toLocaleString('en-US')}</span>
        </div>
        <div className="sl-a2ui-tier-grid">
          {accounts.map((a, idx) => (
            <div key={String(a.id ?? idx)} className="sl-a2ui-lane-task" data-testid="budget-account-counter">
              <span className="sl-a2ui-muted">{toText(a.name ?? '')} ({String(a.kind ?? '')})</span>
              <span className="sl-a2ui-tier-price">${Number(a.balance_usd ?? 0).toLocaleString('en-US')}</span>
            </div>
          ))}
        </div>
        <div className="sl-a2ui-lane-rows">
          {budgets.map((b, idx) => {
            const pct = Math.min(100, Math.max(0, Number(b.pct_used ?? 0)));
            const st = String(b.status ?? 'ok');
            return (
              <div key={idx} className="sl-a2ui-lane-task" data-testid="budget-category-row" data-status={st}>
                <div className="sl-a2ui-widget-head">
                  <span>{toText(b.category ?? '')}</span>
                  <span className="sl-a2ui-mono">${Number(b.spent_usd ?? 0).toFixed(0)} / ${Number(b.limit_usd ?? 0).toFixed(0)} ({pct.toFixed(0)}%)</span>
                </div>
                <div className="sl-a2ui-range-track">
                  <div className={`sl-a2ui-budget-fill is-status-${st}`} style={{ width: `${pct}%` }} />
                </div>
              </div>
            );
          })}
        </div>
      </div>
    );
  },

  MeetingScheduleCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const meetings = Array.isArray(props.meetings) ? (props.meetings as Array<Record<string, unknown>>) : [];
    const conflicts = Array.isArray(props.conflicts) ? (props.conflicts as string[][]) : [];
    return (
      <div className="sl-a2ui-col sl-a2ui-meeting-card" data-testid="meeting-schedule-card" data-conflict-count={conflicts.length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Day Schedule')}</div>
          <span className={`sl-a2ui-badge is-tone-${conflicts.length ? 'error' : 'success'}`}>
            {conflicts.length ? `${conflicts.length} conflict(s)` : `${meetings.length} meetings`}
          </span>
        </div>
        <div className="sl-a2ui-lane-rows">
          {meetings.map((m, idx) => (
            <div key={String(m.id ?? idx)} className="sl-a2ui-lane-task" data-testid="meeting-slot-row" data-start={String(m.start_time ?? '')}>
              <div className="sl-a2ui-widget-head">
                <span className="sl-a2ui-mono">{String(m.start_time ?? '')}–{String(m.end_time ?? '')}</span>
                <span className="sl-a2ui-lane-task-title">{toText(m.title ?? '')}</span>
                <button
                  type="button"
                  className="sl-a2ui-btn"
                  onClick={() => dispatch?.({ event: { name: 'calendar:move-meeting', context: { scheduleId: props.scheduleId, meetingId: m.id } } })}
                >
                  Move +30m
                </button>
              </div>
            </div>
          ))}
        </div>
      </div>
    );
  },

  PhotoMomentCard: ({ props }: { props: Record<string, unknown> }) => {
    const terms = Array.isArray(props.matchedTerms) ? (props.matchedTerms as string[]) : [];
    const runners = Array.isArray(props.runnersUp) ? (props.runnersUp as Array<Record<string, unknown>>) : [];
    return (
      <div className="sl-a2ui-col sl-a2ui-photo-moment" data-testid="photo-moment-card" data-photo-id={String(props.photoId ?? '')}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Photo Moment')}</div>
          <span className="sl-a2ui-badge is-tone-success sl-a2ui-mono">{Math.round(Number(props.matchScore ?? 0) * 100)}% match</span>
        </div>
        <div className="sl-a2ui-muted">{String(props.date ?? '')} · {String(props.location ?? '')}</div>
        {props.caption ? <div className="sl-a2ui-text">{toText(props.caption)}</div> : null}
        <div className="sl-a2ui-format-rules">
          {terms.map((t) => (
            <span key={t} className="sl-a2ui-badge is-tone-info">#{t}</span>
          ))}
        </div>
        {runners.length > 0 ? <div className="sl-a2ui-muted">Also matched: {runners.map((r) => String(r.title ?? '')).join(', ')}</div> : null}
      </div>
    );
  },

  RoomLayoutCard: ({ props }: { props: Record<string, unknown> }) => {
    const w = Math.max(1, Number(props.widthFt ?? 14));
    const d = Math.max(1, Number(props.depthFt ?? 12));
    const furniture = Array.isArray(props.furniture) ? (props.furniture as Array<Record<string, unknown>>) : [];
    const overlaps = Array.isArray(props.overlaps) ? (props.overlaps as Array<Record<string, unknown>>) : [];
    const cov = Number(props.coveragePct ?? 0);
    return (
      <div className="sl-a2ui-col sl-a2ui-room-card" data-testid="room-layout-card" data-overlap-count={overlaps.length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Room Layout')}</div>
          <span className={`sl-a2ui-badge is-tone-${overlaps.length ? 'error' : 'success'} sl-a2ui-mono`}>
            {w}×{d}ft · {cov.toFixed(0)}% filled
          </span>
        </div>
        <div className="sl-a2ui-room-stage">
          <svg viewBox={`0 0 ${w} ${d}`} className="sl-a2ui-room-svg" data-testid="room-layout-svg">
            <rect x="0" y="0" width={w} height={d} className="sl-a2ui-room-floor" />
            {furniture.map((f, idx) => (
              <g key={String(f.id ?? idx)} data-testid="room-furniture-item">
                <rect
                  x={Number(f.x_ft ?? 0)}
                  y={Number(f.y_ft ?? 0)}
                  width={Number(f.width_ft ?? 2)}
                  height={Number(f.depth_ft ?? 2)}
                  rx="0.2"
                  className="sl-a2ui-room-furn"
                />
                <text
                  x={Number(f.x_ft ?? 0) + Number(f.width_ft ?? 2) / 2}
                  y={Number(f.y_ft ?? 0) + Number(f.depth_ft ?? 2) / 2}
                  textAnchor="middle"
                  dominantBaseline="central"
                  className="sl-a2ui-room-furn-label"
                >
                  {String(f.label ?? '')}
                </text>
              </g>
            ))}
          </svg>
        </div>
        {overlaps.length > 0 ? (
          <div className="sl-a2ui-alert is-tone-warning" data-testid="room-overlap-alert">
            {overlaps.map((o) => String(o.label ?? '')).join(' · ')}
          </div>
        ) : null}
      </div>
    );
  },

  HealthMetricsCard: ({ props }: { props: Record<string, unknown> }) => {
    const days = Array.isArray(props.days) ? (props.days as Array<Record<string, unknown>>) : [];
    const avgSleep = Number(props.avgSleepHours ?? 0);
    const totalTrain = Number(props.totalTrainingMin ?? 0);
    const readiness = Number(props.readinessScore ?? 0);
    const maxSleep = Math.max(10, ...days.map((d) => Number(d.sleep_hours ?? 0)));
    return (
      <div className="sl-a2ui-col sl-a2ui-health-card" data-testid="health-metrics-card" data-readiness={Math.round(readiness)}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Sleep & Training')}</div>
          <span className="sl-a2ui-badge is-tone-success sl-a2ui-mono">Readiness {Math.round(readiness)}/100</span>
        </div>
        <div className="sl-a2ui-muted">Avg Sleep: {avgSleep.toFixed(1)}h · Training: {totalTrain} min</div>
        <svg viewBox="0 0 280 96" className="sl-a2ui-chart-svg" data-testid="health-sleep-svg">
          {days.map((d, idx) => {
            const barW = Math.max(12, Math.floor(240 / Math.max(1, days.length)) - 6);
            const x = 16 + idx * (barW + 6);
            const h = Math.max(6, (Number(d.sleep_hours ?? 0) / maxSleep) * 70);
            return <rect key={idx} x={x} y={84 - h} width={barW} height={h} rx="3" className="sl-a2ui-chart-bar" />;
          })}
        </svg>
      </div>
    );
  },

  MessageReplyApprovalCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const [status, setStatus] = React.useState<string>(String(props.status ?? 'pending'));
    const [reply, setReply] = React.useState<string>(String(props.draftReply ?? ''));
    React.useEffect(() => {
      if (typeof props.status === 'string') setStatus(props.status);
      if (typeof props.draftReply === 'string') setReply(props.draftReply);
    }, [props.status, props.draftReply]);
    const tone = status === 'approved' ? 'success' : status === 'dismissed' ? 'error' : 'warning';
    return (
      <div className="sl-a2ui-col sl-a2ui-reply-approval" data-testid="message-reply-approval-card" data-status={status}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Draft Reply')}</div>
          <span className={`sl-a2ui-badge is-tone-${tone}`}>{status}</span>
        </div>
        <div className="sl-a2ui-lead-msg">
          <div className="sl-a2ui-muted">{String(props.sender ?? 'Contact')} · {String(props.channel ?? 'Message')}</div>
          <div className="sl-a2ui-text">{toText(props.incomingText ?? '')}</div>
        </div>
        <textarea
          className="sl-a2ui-input sl-a2ui-reply-editor"
          value={reply}
          aria-label="Draft reply"
          onChange={(e) => setReply(e.target.value)}
        />
        <div className="sl-a2ui-row">
          <button
            type="button"
            className="sl-a2ui-btn"
            data-testid="reply-approve-btn"
            onClick={() => {
              setStatus('approved');
              dispatch?.({ event: { name: 'message-reply:decide', context: { draftId: props.draftId, decision: 'approve', editedReply: reply } } });
            }}
          >
            Approve & Send
          </button>
          <button
            type="button"
            className="sl-a2ui-btn"
            data-testid="reply-dismiss-btn"
            onClick={() => {
              setStatus('dismissed');
              dispatch?.({ event: { name: 'message-reply:decide', context: { draftId: props.draftId, decision: 'dismiss' } } });
            }}
          >
            Dismiss
          </button>
        </div>
      </div>
    );
  },

  ContextualReminderCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const [status, setStatus] = React.useState<string>(String(props.status ?? 'triggered'));
    return (
      <div className="sl-a2ui-col sl-a2ui-sticky is-tone-warning" data-testid="contextual-reminder-card" data-status={status}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Reminder')}</div>
          <span className="sl-a2ui-badge is-tone-warning">{String(props.triggerKind ?? 'context')}</span>
        </div>
        <div className="sl-a2ui-text">{toText(props.text ?? '')}</div>
        {props.triggeredReason ? <div className="sl-a2ui-muted" data-testid="reminder-trigger-reason">Why now: {toText(props.triggeredReason)}</div> : null}
        <button
          type="button"
          className="sl-a2ui-btn"
          onClick={() => {
            setStatus('done');
            dispatch?.({ event: { name: 'reminder:done', context: { reminderId: props.reminderId } } });
          }}
        >
          Mark Done
        </button>
      </div>
    );
  },

  MeetingNotesBoardCard: ({ props }: { props: Record<string, unknown> }) => {
    const notes = Array.isArray(props.notes) ? (props.notes as Array<Record<string, unknown>>) : [];
    const authors = Array.isArray(props.authors) ? (props.authors as string[]) : [];
    const [filterAuthor, setFilterAuthor] = React.useState<string>('all');
    const visible = filterAuthor === 'all' ? notes : notes.filter((n) => String(n.author ?? '') === filterAuthor);
    return (
      <div className="sl-a2ui-col" data-testid="meeting-notes-board-card">
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Meeting Notes')}</div>
          <span className="sl-a2ui-badge is-tone-info">{notes.length} notes · {authors.length} authors</span>
        </div>
        <div className="sl-a2ui-author-pills">
          <button
            type="button"
            className={`sl-a2ui-author-pill ${filterAuthor === 'all' ? 'is-active' : ''}`}
            onClick={() => setFilterAuthor('all')}
          >
            All
          </button>
          {authors.map((a) => (
            <button
              key={a}
              type="button"
              className={`sl-a2ui-author-pill ${filterAuthor === a ? 'is-active' : ''}`}
              data-testid="meeting-author-pill"
              onClick={() => setFilterAuthor(a)}
            >
              {a}
            </button>
          ))}
        </div>
        <div className="sl-a2ui-col">
          {visible.map((n, idx) => (
            <div key={String(n.id ?? idx)} className="sl-a2ui-lead-msg" data-testid="meeting-note-row">
              <div className="sl-a2ui-row">
                <span className={`sl-a2ui-badge is-tone-${String(n.tone ?? 'info')}`}>{String(n.author ?? 'actor')}</span>
                <span className="sl-a2ui-muted">{String(n.tag ?? 'note')}</span>
              </div>
              <div className="sl-a2ui-text">{toText(n.text ?? '')}</div>
            </div>
          ))}
        </div>
      </div>
    );
  },

  RemoteCoachingCard: ({ props }: { props: Record<string, unknown> }) => {
    const cues = Array.isArray(props.cues) ? (props.cues as Array<Record<string, unknown>>) : [];
    return (
      <div className="sl-a2ui-col" data-testid="remote-coaching-card">
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Remote Coaching')}</div>
          <span className="sl-a2ui-badge is-tone-success">Live · {String(props.clientLayerPath ?? '/client/screen')}</span>
        </div>
        <div className="sl-a2ui-muted">
          Coach: {String(props.coachName ?? 'Coach')} → Client: {String(props.clientName ?? 'Client')}
        </div>
        <div className="sl-a2ui-col">
          {cues.map((c, idx) => (
            <div key={String(c.id ?? idx)} className="sl-a2ui-hint-step" data-testid="coaching-cue-row">
              <div className="sl-a2ui-row">
                <span className="sl-a2ui-badge is-tone-info">{String(c.kind ?? 'arrow')}</span>
                <span className="sl-a2ui-text">{toText(c.label ?? '')}</span>
                <span className="sl-a2ui-muted sl-a2ui-mono">({Math.round(Number(c.target_x ?? 0))}, {Math.round(Number(c.target_y ?? 0))})</span>
              </div>
            </div>
          ))}
        </div>
      </div>
    );
  },

  ClassroomBroadcastCard: ({ props }: { props: Record<string, unknown> }) => {
    const strokes = Array.isArray(props.strokes) ? (props.strokes as Array<Record<string, unknown>>) : [];
    const studentCount = Number(props.studentCount ?? 0);
    const lastFanout = Number(props.lastFanoutCount ?? 0);
    return (
      <div className="sl-a2ui-col" data-testid="classroom-broadcast-card" data-students={studentCount}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Classroom Broadcast')}</div>
          <span className="sl-a2ui-badge is-tone-success" data-testid="classroom-fanout-badge">
            {studentCount} screens · {lastFanout} synced
          </span>
        </div>
        <div className="sl-a2ui-broadcast-stage">
          <svg viewBox="0 0 320 140" className="sl-a2ui-broadcast-svg" data-testid="classroom-broadcast-svg">
            {strokes.map((st, idx) => {
              const pts = Array.isArray(st.points) ? (st.points as Array<Record<string, unknown>>) : [];
              const d = pts
                .map((p, i) => `${i === 0 ? 'M' : 'L'} ${Number(p.x ?? 0)} ${Number(p.y ?? 0)}`)
                .join(' ');
              return <path key={String(st.id ?? idx)} d={d} className="sl-a2ui-broadcast-stroke" />;
            })}
          </svg>
        </div>
        <div className="sl-a2ui-muted">Teacher: {String(props.teacher ?? 'actor:teacher')} · Strokes broadcast: {strokes.length}</div>
      </div>
    );
  },

  SupportSpotlightCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const steps = Array.isArray(props.steps) ? (props.steps as Array<Record<string, unknown>>) : [];
    const curIdx = Number(props.currentStepIndex ?? 0);
    const active = steps[curIdx];
    return (
      <div className="sl-a2ui-col" data-testid="support-spotlight-card" data-remote-click={String(Boolean(props.allowRemoteClick))}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Support Spotlight')}</div>
          <span className="sl-a2ui-badge is-tone-warning">Pointer Only · No Remote Click</span>
        </div>
        {active ? (
          <div className="sl-a2ui-large-step" data-testid="support-active-step">
            <div className="sl-a2ui-large-step-title">Tap: {toText(active.button_label ?? '')}</div>
            <div className="sl-a2ui-text">{toText(active.instruction ?? '')}</div>
            <button
              type="button"
              className="sl-a2ui-btn"
              onClick={() => dispatch?.({ event: { name: 'support-spotlight:confirm', context: { ticketId: props.ticketId } } })}
            >
              I Tapped This Button
            </button>
          </div>
        ) : (
          <div className="sl-a2ui-alert is-tone-success">All support steps confirmed.</div>
        )}
      </div>
    );
  },

  RemotePhoneHelperCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const steps = Array.isArray(props.steps) ? (props.steps as Array<Record<string, unknown>>) : [];
    const activeIdx = Number(props.activeStep ?? 0);
    const active = steps[activeIdx];
    return (
      <div className="sl-a2ui-col" data-testid="remote-phone-helper-card">
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Phone Helper')}</div>
          <span className="sl-a2ui-badge is-tone-info">Large Print</span>
        </div>
        <div className="sl-a2ui-muted">Goal: {toText(props.goal ?? '')} · Helper: {String(props.helperName ?? 'Helper')}</div>
        <div className="sl-a2ui-phone-stage">
          <div className="sl-a2ui-phone-frame">
            {steps.map((s, idx) => (
              <span
                key={idx}
                className={`sl-a2ui-pin-dot ${s.done ? 'is-resolved' : ''}`}
                style={{ left: `${Number(s.x_pct ?? 50)}%`, top: `${Number(s.y_pct ?? 50)}%` }}
                data-testid="phone-step-pin"
              >
                {String(s.number ?? idx + 1)}
              </span>
            ))}
          </div>
        </div>
        {active ? (
          <div className="sl-a2ui-large-step">
            <div className="sl-a2ui-large-step-title">Step {String(active.number)}: {toText(active.label ?? '')}</div>
            <div className="sl-a2ui-text">{toText(active.hint ?? '')}</div>
            <button
              type="button"
              className="sl-a2ui-btn sl-a2ui-large-btn"
              onClick={() => dispatch?.({ event: { name: 'phone-help:step', context: { sessionId: props.sessionId } } })}
            >
              Done — Next Step
            </button>
          </div>
        ) : (
          <div className="sl-a2ui-alert is-tone-success">All done! Great work!</div>
        )}
      </div>
    );
  },

  TeamBrainstormCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const ideas = Array.isArray(props.ideas) ? (props.ideas as Array<Record<string, unknown>>) : [];
    return (
      <div className="sl-a2ui-col" data-testid="team-brainstorm-card">
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Team Brainstorm')}</div>
          <span className="sl-a2ui-badge is-tone-info">{ideas.length} ideas</span>
        </div>
        <div className="sl-a2ui-col">
          {ideas.map((idea, idx) => (
            <div key={String(idea.id ?? idx)} className="sl-a2ui-lead-msg" data-testid="brainstorm-idea-row">
              <div className="sl-a2ui-widget-head">
                <span className="sl-a2ui-badge is-tone-info">{String(idea.made_by ?? 'actor')}</span>
                <button
                  type="button"
                  className="sl-a2ui-btn"
                  data-testid="brainstorm-vote-btn"
                  onClick={() =>
                    dispatch?.({ event: { name: 'brainstorm:vote', context: { boardId: props.boardId, ideaId: idea.id, delta: 1 } } })
                  }
                >
                  ▲ {Number(idea.score ?? 0)}
                </button>
              </div>
              <div className="sl-a2ui-text">{toText(idea.text ?? '')}</div>
            </div>
          ))}
        </div>
      </div>
    );
  },

  SalesDemoDeckCard: ({ props }: { props: Record<string, unknown> }) => {
    const slides = Array.isArray(props.slides) ? (props.slides as Array<Record<string, unknown>>) : [];
    const metrics = Array.isArray(props.metrics) ? (props.metrics as Array<Record<string, unknown>>) : [];
    const [slideIdx, setSlideIdx] = React.useState<number>(Number(props.activeSlide ?? 0));
    const current = slides[Math.max(0, Math.min(slides.length - 1, slideIdx))];
    return (
      <div className="sl-a2ui-col" data-testid="sales-demo-deck-card">
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Sales Demo')}</div>
          <span className="sl-a2ui-badge is-tone-success">Live Telemetry</span>
        </div>
        {current ? (
          <div className="sl-a2ui-large-step" data-testid="sales-demo-slide">
            <div className="sl-a2ui-card-title">{toText(current.headline ?? '')}</div>
            {(Array.isArray(current.bullets) ? current.bullets : []).map((b, i) => (
              <div key={i} className="sl-a2ui-text">• {toText(b)}</div>
            ))}
          </div>
        ) : null}
        <div className="sl-a2ui-author-pills">
          {metrics.map((m, idx) => (
            <span key={String(m.id ?? idx)} className="sl-a2ui-badge is-tone-info sl-a2ui-mono" data-testid="sales-live-kpi">
              {String(m.label ?? 'KPI')}: {String(m.prefix ?? '')}{String(m.value ?? 0)}{String(m.unit ?? '')}
            </span>
          ))}
        </div>
        {slides.length > 1 ? (
          <div className="sl-a2ui-row">
            <button type="button" className="sl-a2ui-btn" onClick={() => setSlideIdx((s) => Math.max(0, s - 1))}>Prev</button>
            <span className="sl-a2ui-muted">{slideIdx + 1} / {slides.length}</span>
            <button type="button" className="sl-a2ui-btn" onClick={() => setSlideIdx((s) => Math.min(slides.length - 1, s + 1))}>Next</button>
          </div>
        ) : null}
      </div>
    );
  },

  InterviewTimelineCard: ({ props }: { props: Record<string, unknown> }) => {
    const entries = Array.isArray(props.entries) ? (props.entries as Array<Record<string, unknown>>) : [];
    return (
      <div className="sl-a2ui-col" data-testid="interview-timeline-card">
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Interview Timeline')}</div>
          <span className="sl-a2ui-badge is-tone-info">{String(props.role ?? 'Role')} · {entries.length} Q&As</span>
        </div>
        <div className="sl-a2ui-col">
          {entries.map((e, idx) => (
            <div key={String(e.id ?? idx)} className="sl-a2ui-lead-msg" data-testid="interview-entry-row">
              <div className="sl-a2ui-row">
                <span className="sl-a2ui-badge is-tone-info sl-a2ui-mono">{Number(e.timestamp_s ?? 0)}s</span>
                <span className="sl-a2ui-badge is-tone-success">{String(e.signal ?? 'insight')}</span>
              </div>
              <div className="sl-a2ui-text"><strong>Q:</strong> {toText(e.question ?? '')}</div>
              <div className="sl-a2ui-text"><strong>A:</strong> {toText(e.answer_summary ?? '')}</div>
              {e.note ? <div className="sl-a2ui-muted">Note: {toText(e.note)}</div> : null}
            </div>
          ))}
        </div>
      </div>
    );
  },

  CoeditDocumentCard: ({ props }: { props: Record<string, unknown> }) => {
    const lines = Array.isArray(props.lines) ? (props.lines as string[]) : [];
    const cursors = Array.isArray(props.cursors) ? (props.cursors as Array<Record<string, unknown>>) : [];
    return (
      <div className="sl-a2ui-col" data-testid="coedit-document-card" data-revision={Number(props.revision ?? 1)}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Shared Document')}</div>
          <span className="sl-a2ui-badge is-tone-info sl-a2ui-mono">rev {Number(props.revision ?? 1)}</span>
        </div>
        <div className="sl-a2ui-cursor-bar">
          {cursors.map((c, idx) => (
            <span key={String(c.actor ?? idx)} className={`sl-a2ui-badge is-tone-${String(c.tone ?? 'info')}`} data-testid="coedit-cursor-badge">
              {String(c.label ?? c.actor ?? 'actor')} @ L{Number(c.line ?? 1)}:{Number(c.col ?? 0)}
            </span>
          ))}
        </div>
        <div className="sl-a2ui-doc-lines">
          {lines.map((ln, idx) => (
            <div key={idx} className="sl-a2ui-doc-line" data-testid="coedit-doc-line">
              <span className="sl-a2ui-doc-lineno">{idx + 1}</span>
              <span className="sl-a2ui-text">{ln}</span>
            </div>
          ))}
        </div>
      </div>
    );
  },

  SharedLayerShowcaseCard: ({ props }: { props: Record<string, unknown> }) => {
    const previews = Array.isArray(props.previewTitles) ? (props.previewTitles as string[]) : [];
    return (
      <div className="sl-a2ui-col" data-testid="shared-layer-showcase-card" data-token={String(props.token ?? '')}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Shared Layer')}</div>
          <span className="sl-a2ui-badge is-tone-success">{String(props.scope ?? 'view')} · {Number(props.views ?? 0)} views</span>
        </div>
        <div className="sl-a2ui-code-arrow-callout sl-a2ui-mono" data-testid="shared-layer-url">
          {String(props.shareUrl ?? '')}
        </div>
        <div className="sl-a2ui-muted">
          Source: {String(props.sourceLayerPath ?? '/')} · {Number(props.itemCount ?? 0)} items · {Number(props.markCount ?? 0)} marks
        </div>
        {previews.length > 0 ? (
          <div className="sl-a2ui-author-pills">
            {previews.map((t, i) => (
              <span key={i} className="sl-a2ui-badge is-tone-info">{t}</span>
            ))}
          </div>
        ) : null}
      </div>
    );
  },

  ApiDocsExplainerCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const params = Array.isArray(props.params) ? (props.params as Array<Record<string, unknown>>) : [];
    return (
      <div className="sl-a2ui-col" data-testid="api-docs-explainer-card">
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title sl-a2ui-mono">{String(props.method ?? 'POST')} {String(props.endpoint ?? '')}</div>
          <span className="sl-a2ui-badge is-tone-info">Runs: {Number(props.tryCount ?? 0)}</span>
        </div>
        {props.summary ? <div className="sl-a2ui-text">{toText(props.summary)}</div> : null}
        <div className="sl-a2ui-col">
          {params.map((p, idx) => (
            <div key={idx} className="sl-a2ui-hint-step" data-testid="api-doc-param">
              <div className="sl-a2ui-row">
                <span className="sl-a2ui-mono"><strong>{String(p.name ?? '')}</strong></span>
                <span className="sl-a2ui-badge is-tone-info">{String(p.type ?? 'string')}</span>
                {p.required ? <span className="sl-a2ui-badge is-tone-warning">required</span> : null}
              </div>
              <div className="sl-a2ui-muted">{toText(p.explanation ?? '')}</div>
            </div>
          ))}
        </div>
        {props.curlSnippet ? <pre className="sl-a2ui-doc-lines">{String(props.curlSnippet)}</pre> : null}
        <button
          type="button"
          className="sl-a2ui-btn"
          onClick={() => dispatch?.({ event: { name: 'api-docs:try', context: { docId: props.docId } } })}
        >
          Try Live Example
        </button>
      </div>
    );
  },

  DesignReviewPinsCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const comments = Array.isArray(props.comments) ? (props.comments as Array<Record<string, unknown>>) : [];
    return (
      <div className="sl-a2ui-col" data-testid="design-review-pins-card">
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Design Review')}</div>
          <span className="sl-a2ui-badge is-tone-warning">{Number(props.openCount ?? 0)} open</span>
        </div>
        <div className="sl-a2ui-figma-stage">
          <div className="sl-a2ui-phone-frame">
            {comments.map((c, idx) => (
              <span
                key={String(c.id ?? idx)}
                className={`sl-a2ui-pin-dot ${c.status === 'resolved' ? 'is-resolved' : ''}`}
                style={{ left: `${Number(c.x_pct ?? 50)}%`, top: `${Number(c.y_pct ?? 50)}%` }}
                data-testid="figma-comment-pin"
              >
                {String(c.number ?? idx + 1)}
              </span>
            ))}
          </div>
        </div>
        <div className="sl-a2ui-col">
          {comments.map((c, idx) => (
            <div key={String(c.id ?? idx)} className="sl-a2ui-lead-msg" data-testid="figma-comment-row">
              <div className="sl-a2ui-widget-head">
                <span className="sl-a2ui-badge is-tone-info">#{String(c.number ?? idx + 1)} · {String(c.author ?? '')}</span>
                <button
                  type="button"
                  className="sl-a2ui-btn"
                  onClick={() =>
                    dispatch?.({ event: { name: 'design-review:resolve', context: { reviewId: props.reviewId, commentId: c.id } } })
                  }
                >
                  {c.status === 'resolved' ? 'Resolved' : 'Resolve'}
                </button>
              </div>
              <div className="sl-a2ui-text">{toText(c.text ?? '')}</div>
            </div>
          ))}
        </div>
      </div>
    );
  },

  PairCodeEditorCard: ({ props }: { props: Record<string, unknown> }) => {
    const lines = Array.isArray(props.lines) ? (props.lines as string[]) : [];
    const cursors = Array.isArray(props.cursors) ? (props.cursors as Array<Record<string, unknown>>) : [];
    const edited = new Set(Array.isArray(props.editedLines) ? (props.editedLines as number[]) : []);
    return (
      <div className="sl-a2ui-col" data-testid="pair-code-editor-card">
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title sl-a2ui-mono">{String(props.filename ?? 'file.ts')}</div>
          <span className="sl-a2ui-badge is-tone-success">{cursors.length} live cursors</span>
        </div>
        <div className="sl-a2ui-cursor-bar">
          {cursors.map((c, idx) => (
            <span key={String(c.actor ?? idx)} className={`sl-a2ui-badge is-tone-${String(c.tone ?? 'info')}`} data-testid="pair-cursor-badge">
              {String(c.label ?? c.actor ?? 'dev')} · L{Number(c.line ?? 1)}:{Number(c.col ?? 0)}
            </span>
          ))}
        </div>
        <div className="sl-a2ui-doc-lines">
          {lines.map((ln, idx) => (
            <div key={idx} className={`sl-a2ui-doc-line ${edited.has(idx + 1) ? 'is-edited' : ''}`} data-testid="pair-code-line">
              <span className="sl-a2ui-doc-lineno">{idx + 1}</span>
              <span>{ln}</span>
            </div>
          ))}
        </div>
      </div>
    );
  },

  VoicePointerAssistCard: ({ props }: { props: Record<string, unknown> }) => {
    const pointer = (props.pointer && typeof props.pointer === 'object' ? props.pointer : { x: 0, y: 0 }) as Record<string, unknown>;
    const history = Array.isArray(props.history) ? (props.history as Array<Record<string, unknown>>) : [];
    const commands = Array.isArray(props.commands) ? (props.commands as Array<Record<string, unknown>>) : [];
    return (
      <div className="sl-a2ui-col" data-testid="voice-pointer-assist-card">
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Voice + Finger Pointer')}</div>
          <span className="sl-a2ui-badge is-tone-success sl-a2ui-mono" data-testid="voice-pointer-coords">
            ({Math.round(Number(pointer.x ?? 0))}, {Math.round(Number(pointer.y ?? 0))})
          </span>
        </div>
        <div className="sl-a2ui-author-pills">
          {commands.slice(0, 6).map((c, idx) => (
            <span key={idx} className="sl-a2ui-badge is-tone-info">"{String(c.phrase ?? '')}"</span>
          ))}
        </div>
        <div className="sl-a2ui-col">
          {history.map((h, idx) => (
            <div key={String(h.id ?? idx)} className="sl-a2ui-hint-step" data-testid="voice-pointer-history-row">
              <div className="sl-a2ui-text">"{toText(h.utterance ?? '')}" → <strong>{String(h.action ?? '')}</strong></div>
            </div>
          ))}
        </div>
      </div>
    );
  },

  GuidedTapBeaconCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const steps = Array.isArray(props.steps) ? (props.steps as Array<Record<string, unknown>>) : [];
    const curIdx = Number(props.currentIndex ?? 0);
    const active = steps[curIdx];
    return (
      <div className="sl-a2ui-col" data-testid="guided-tap-beacon-card">
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Step-by-Step Guide')}</div>
          <span className="sl-a2ui-badge is-tone-info">Step {Math.min(curIdx + 1, Math.max(1, steps.length))} of {steps.length}</span>
        </div>
        {active ? (
          <div className="sl-a2ui-large-step" data-testid="guided-tap-current">
            <div className="sl-a2ui-large-step-title">Tap "{toText(active.button_name ?? '')}"</div>
            <div className="sl-a2ui-text">{toText(active.plain_instruction ?? '')}</div>
            <button
              type="button"
              className="sl-a2ui-btn sl-a2ui-large-btn"
              onClick={() => dispatch?.({ event: { name: 'guided-tap:confirm', context: { guideId: props.guideId } } })}
            >
              I Tapped It — Next
            </button>
          </div>
        ) : (
          <div className="sl-a2ui-alert is-tone-success">You finished every step!</div>
        )}
      </div>
    );
  },

  KidsCharacterGuideCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const steps = Array.isArray(props.steps) ? (props.steps as Array<Record<string, unknown>>) : [];
    const curIdx = Number(props.currentIndex ?? 0);
    const stars = Number(props.starsEarned ?? 0);
    const active = steps[curIdx];
    return (
      <div className="sl-a2ui-col" data-testid="kids-character-guide-card" data-stars={stars}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{String(props.characterName ?? 'Guide')} · {toText(props.title ?? 'Quest')}</div>
          <span className="sl-a2ui-badge is-tone-warning" data-testid="kids-stars-badge">★ {stars} / {steps.length}</span>
        </div>
        {active ? (
          <div className="sl-a2ui-large-step">
            <div className="sl-a2ui-large-step-title">Quest Step {String(active.index)}: {toText(active.prompt ?? '')}</div>
            <div className="sl-a2ui-muted">Hint: {toText(active.hint ?? '')}</div>
            <button
              type="button"
              className="sl-a2ui-btn sl-a2ui-large-btn"
              onClick={() => dispatch?.({ event: { name: 'kids-guide:complete', context: { guideId: props.guideId } } })}
            >
              I Did It! Earn ★
            </button>
          </div>
        ) : (
          <div className="sl-a2ui-alert is-tone-success">{toText(props.cheerMessage ?? 'Quest Complete!')}</div>
        )}
      </div>
    );
  },

  LiveTranslatedSubtitlesCard: ({ props }: { props: Record<string, unknown> }) => {
    const cues = Array.isArray(props.cues) ? (props.cues as Array<Record<string, unknown>>) : [];
    const latest = cues[cues.length - 1];
    return (
      <div className="sl-a2ui-col" data-testid="live-translated-subtitles-card">
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Live Subtitles')}</div>
          <span className="sl-a2ui-badge is-tone-info sl-a2ui-mono">
            {String(props.sourceLang ?? 'ja')} → {String(props.targetLang ?? 'en')}
          </span>
        </div>
        {latest ? (
          <div className="sl-a2ui-subtitle-bar" data-testid="live-subtitle-latest">
            <div className="sl-a2ui-subtitle-target">{toText(latest.translated_text ?? '')}</div>
            <div className="sl-a2ui-muted">{toText(latest.source_text ?? '')}</div>
          </div>
        ) : null}
        <div className="sl-a2ui-muted">Total translated cues: {cues.length}</div>
      </div>
    );
  },

  SignLanguageOverlayCard: ({ props }: { props: Record<string, unknown> }) => {
    const signs = Array.isArray(props.recognisedSigns) ? (props.recognisedSigns as Array<Record<string, unknown>>) : [];
    const latest = (props.latestSign && typeof props.latestSign === 'object' ? props.latestSign : null) as Record<string, unknown> | null;
    return (
      <div className="sl-a2ui-col" data-testid="sign-language-overlay-card">
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Sign Language Overlay')}</div>
          <span className="sl-a2ui-badge is-tone-success">{String(props.cameraLabel ?? 'Camera')}</span>
        </div>
        {latest ? (
          <div className="sl-a2ui-subtitle-bar" data-testid="sign-latest-gloss">
            <div className="sl-a2ui-sign-gloss">{String(latest.gloss ?? '')} → {toText(latest.english ?? '')}</div>
            <div className="sl-a2ui-muted">Confidence: {Math.round(Number(latest.confidence ?? 0) * 100)}%</div>
          </div>
        ) : null}
        <div className="sl-a2ui-text" data-testid="sign-transcript">{toText(props.transcript ?? '')}</div>
        <div className="sl-a2ui-muted">Recognised signs: {signs.length}</div>
      </div>
    );
  },

  WatchBuilderStreamCard: ({ props }: { props: Record<string, unknown> }) => {
    const events = Array.isArray(props.events) ? (props.events as Array<Record<string, unknown>>) : [];
    return (
      <div className="sl-a2ui-col" data-testid="watch-builder-stream-card">
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Watch Build Stream')}</div>
          <span className="sl-a2ui-badge is-tone-success" data-testid="watch-stream-viewers">
            LIVE · {Number(props.viewers ?? 1)} watching
          </span>
        </div>
        <div className="sl-a2ui-code-arrow-callout sl-a2ui-mono">{String(props.publicUrl ?? '')}</div>
        <div className="sl-a2ui-col">
          {events.map((ev, idx) => (
            <div key={String(ev.id ?? idx)} className="sl-a2ui-hint-step" data-testid="watch-stream-event-row">
              <div className="sl-a2ui-row">
                <span className="sl-a2ui-badge is-tone-info">{String(ev.kind ?? 'code')}</span>
                <span className="sl-a2ui-text">{toText(ev.summary ?? '')}</span>
              </div>
            </div>
          ))}
        </div>
      </div>
    );
  },

  ViralTweetRebuilderCard: ({ props, dispatch }: { props: Record<string, unknown>; dispatch?: (a: unknown) => void }) => {
    const stages = Array.isArray(props.stages) ? (props.stages as Array<Record<string, unknown>>) : [];
    const curStage = Number(props.currentStage ?? 0);
    return (
      <div className="sl-a2ui-col" data-testid="viral-tweet-rebuilder-card" data-global-input={String(Boolean(props.globalInput))}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Viral Tweet Live Rebuild')}</div>
          <span className="sl-a2ui-badge is-tone-info">{curStage}/{stages.length} stages</span>
        </div>
        <div className="sl-a2ui-tweet-quote">
          <div className="sl-a2ui-muted">{String(props.tweetAuthor ?? '@builder')}</div>
          <div className="sl-a2ui-text">{toText(props.tweetText ?? '')}</div>
        </div>
        <div className="sl-a2ui-col">
          {stages.map((st, idx) => (
            <div key={idx} className="sl-a2ui-row" data-testid="viral-tweet-stage-row">
              <span className={`sl-a2ui-badge is-tone-${st.done ? 'success' : 'info'}`}>{st.done ? '✓' : '…'}</span>
              <span className="sl-a2ui-text">{toText(st.label ?? '')}</span>
            </div>
          ))}
        </div>
        <button
          type="button"
          className="sl-a2ui-btn"
          onClick={() => dispatch?.({ event: { name: 'viral-tweet:advance', context: { demoId: props.demoId } } })}
        >
          Advance Live Demo Stage
        </button>
      </div>
    );
  },

  PhoneToMacRelayCard: ({ props }: { props: Record<string, unknown> }) => {
    const events = Array.isArray(props.events) ? (props.events as Array<Record<string, unknown>>) : [];
    return (
      <div className="sl-a2ui-col" data-testid="phone-to-mac-relay-card" data-events={events.length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Phone → Mac Relay')}</div>
          <span className="sl-a2ui-badge is-tone-info">
            {String(props.phoneName ?? 'iPhone')} → {String(props.macName ?? 'Mac')}
          </span>
        </div>
        <div className="sl-a2ui-muted sl-a2ui-mono">
          Target layer: {String(props.macLayerPath ?? '/')} · {Number(props.viewportWidth ?? 1440)}×{Number(props.viewportHeight ?? 900)}
        </div>
        <div className="sl-a2ui-col">
          {events.map((ev, idx) => (
            <div key={String(ev.id ?? idx)} className="sl-a2ui-hint-step" data-testid="phone-mac-relay-event">
              <div className="sl-a2ui-row">
                <span className="sl-a2ui-badge is-tone-success">{String(ev.action ?? 'click')}</span>
                <span className="sl-a2ui-mono">
                  ({Math.round(Number(ev.mac_x ?? 0))}, {Math.round(Number(ev.mac_y ?? 0))})
                </span>
                <span className="sl-a2ui-text">{toText(ev.label ?? '')}</span>
              </div>
            </div>
          ))}
        </div>
      </div>
    );
  },

  MacToPhoneMirrorCard: ({ props }: { props: Record<string, unknown> }) => {
    const taps = Array.isArray(props.taps) ? (props.taps as Array<Record<string, unknown>>) : [];
    return (
      <div
        className="sl-a2ui-col"
        data-testid="mac-to-phone-mirror-card"
        data-global-input={String(Boolean(props.globalInput))}
        data-taps={taps.length}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'iPhone Mirroring')}</div>
          <span className="sl-a2ui-badge is-tone-info">{String(props.transport ?? 'iphone-mirroring')}</span>
        </div>
        <div className="sl-a2ui-phone-frame" data-testid="mac-phone-mirror-stage">
          {taps.map((tap, idx) => (
            <span
              key={String(tap.id ?? idx)}
              className="sl-a2ui-pin-dot"
              data-testid="mac-phone-mirror-tap"
              style={{ left: `${Number(tap.x_pct ?? 50)}%`, top: `${Number(tap.y_pct ?? 50)}%` }}
              title={toText(tap.label ?? 'Tap')}
            >
              {idx + 1}
            </span>
          ))}
        </div>
        <div className="sl-a2ui-muted">
          Device: {String(props.phoneName ?? 'iPhone')} · Mirrored taps: {taps.length}
        </div>
      </div>
    );
  },

  WatchAiGlanceCard: ({ props }: { props: Record<string, unknown> }) => {
    const actors = Array.isArray(props.actors) ? (props.actors as Array<Record<string, unknown>>) : [];
    const pending = Number(props.pendingApprovals ?? 0);
    return (
      <div className="sl-a2ui-col sl-a2ui-watch-bezel" data-testid="watch-ai-glance-card" data-actors={actors.length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Watch Glance')}</div>
          <span className={`sl-a2ui-badge is-tone-${pending > 0 ? 'warning' : 'success'}`}>
            {pending > 0 ? `${pending} need tap` : 'All clear'}
          </span>
        </div>
        <div className="sl-a2ui-col">
          {actors.map((act, idx) => (
            <div key={String(act.actor ?? idx)} className="sl-a2ui-row sl-a2ui-watch-row" data-testid="watch-actor-row">
              <span className="sl-a2ui-badge is-tone-info">{String(act.name ?? act.actor ?? 'AI')}</span>
              <span className="sl-a2ui-text">{toText(act.task ?? 'Idle')}</span>
              <span className="sl-a2ui-muted sl-a2ui-mono">{String(act.status ?? 'working')}</span>
            </div>
          ))}
        </div>
      </div>
    );
  },

  RemoteMacMirrorCard: ({ props }: { props: Record<string, unknown> }) => {
    const cmds = Array.isArray(props.commands) ? (props.commands as Array<Record<string, unknown>>) : [];
    return (
      <div className="sl-a2ui-col" data-testid="remote-mac-mirror-card" data-commands={cmds.length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Remote Mac Screen')}</div>
          <span className="sl-a2ui-badge is-tone-info">
            {String(props.remoteMacName ?? 'Other Mac')} · {Math.round(Number(props.scale ?? 0.75) * 100)}%
          </span>
        </div>
        <div className="sl-a2ui-remote-screen" data-testid="remote-mac-stage">
          {cmds.map((c, idx) => (
            <div key={String(c.id ?? idx)} className="sl-a2ui-row" data-testid="remote-mac-command-row">
              <span className="sl-a2ui-badge is-tone-success">{String(c.mode ?? 'pointer')}</span>
              <span className="sl-a2ui-text">{toText(c.summary ?? '')}</span>
            </div>
          ))}
        </div>
      </div>
    );
  },

  CameraPhotoDropCard: ({ props }: { props: Record<string, unknown> }) => {
    const anns = Array.isArray(props.annotations) ? (props.annotations as Array<Record<string, unknown>>) : [];
    return (
      <div className="sl-a2ui-col" data-testid="camera-photo-drop-card" data-annotations={anns.length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Camera Photo')}</div>
          <span className="sl-a2ui-badge is-tone-info">{String(props.sourceDevice ?? 'iphone-camera')}</span>
        </div>
        <div className="sl-a2ui-photo-frame" data-testid="camera-photo-frame">
          <div className="sl-a2ui-text">{toText(props.caption ?? 'Captured photo on layer')}</div>
          <div className="sl-a2ui-muted sl-a2ui-mono">
            {Number(props.widthPx ?? 1200)}×{Number(props.heightPx ?? 900)} · hash {String(props.contentHash ?? '').slice(0, 12)}
          </div>
          {anns.map((ann, idx) => (
            <span
              key={String(ann.id ?? idx)}
              className="sl-a2ui-pin-dot"
              data-testid="camera-photo-pin"
              style={{ left: `${Number(ann.x_pct ?? 50)}%`, top: `${Number(ann.y_pct ?? 50)}%` }}
              title={toText(ann.note ?? '')}
            >
              {idx + 1}
            </span>
          ))}
        </div>
      </div>
    );
  },

  WalkingVoiceLayerCard: ({ props }: { props: Record<string, unknown> }) => {
    const utterances = Array.isArray(props.utterances) ? (props.utterances as Array<Record<string, unknown>>) : [];
    return (
      <div
        className="sl-a2ui-col"
        data-testid="walking-voice-layer-card"
        data-status={String(props.status ?? 'walking')}
        data-materialized={Number(props.materializedCount ?? 0)}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Walking Voice Capture')}</div>
          <span className={`sl-a2ui-badge is-tone-${props.status === 'materialized' ? 'success' : 'info'}`}>
            {String(props.status ?? 'walking')} · {Number(props.materializedCount ?? 0)} placed
          </span>
        </div>
        <div className="sl-a2ui-col">
          {utterances.map((u, idx) => (
            <div key={String(u.id ?? idx)} className="sl-a2ui-hint-step" data-testid="walking-utterance-row">
              <div className="sl-a2ui-row">
                <span className="sl-a2ui-badge is-tone-info">{String(u.kind ?? 'sticky-note')}</span>
                <span className="sl-a2ui-text">{toText(u.text ?? '')}</span>
              </div>
            </div>
          ))}
        </div>
      </div>
    );
  },

  IpadSurfaceHandoffCard: ({ props }: { props: Record<string, unknown> }) => {
    const strokes = Array.isArray(props.strokes) ? (props.strokes as Array<Record<string, unknown>>) : [];
    return (
      <div
        className="sl-a2ui-col"
        data-testid="ipad-surface-handoff-card"
        data-synced-back={String(Boolean(props.syncedBack))}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'iPad Drawing Surface')}</div>
          <span className={`sl-a2ui-badge is-tone-${props.syncedBack ? 'success' : 'info'}`}>
            {String(props.ipadName ?? 'iPad Pro')} · {props.syncedBack ? 'Synced to Mac' : 'Drawing Live'}
          </span>
        </div>
        <svg className="sl-a2ui-broadcast-svg" viewBox="0 0 320 120" data-testid="ipad-pencil-svg">
          {strokes.map((st, idx) => {
            const pts = Array.isArray(st.points)
              ? (st.points as Array<Record<string, unknown>>)
                  .map((p) => `${Number(p.x ?? 0)},${Number(p.y ?? 0)}`)
                  .join(' ')
              : '';
            return pts ? <polyline key={String(st.id ?? idx)} points={pts} className="sl-a2ui-broadcast-stroke" /> : null;
          })}
        </svg>
        <div className="sl-a2ui-muted">
          Carried items: {Number(props.carriedItemCount ?? 0)} · Pencil strokes: {strokes.length}
        </div>
      </div>
    );
  },

  ProjectorWallCanvasCard: ({ props }: { props: Record<string, unknown> }) => {
    const pinned = Array.isArray(props.pinnedItems) ? (props.pinnedItems as Array<Record<string, unknown>>) : [];
    return (
      <div
        className="sl-a2ui-col sl-a2ui-wall-canvas"
        data-testid="projector-wall-canvas-card"
        data-high-contrast={String(Boolean(props.highContrast))}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Projector Wall Canvas')}</div>
          <span className="sl-a2ui-badge is-tone-info">
            {String(props.aspectRatio ?? '16:9')} · {Number(props.fontScale ?? 1.5)}× scale
          </span>
        </div>
        <div className="sl-a2ui-wall-grid">
          {pinned.map((item, idx) => (
            <div key={String(item.id ?? idx)} className="sl-a2ui-large-step" data-testid="projector-wall-zone">
              <div className="sl-a2ui-muted">{String(item.zone ?? `Zone ${idx + 1}`)}</div>
              <div className="sl-a2ui-large-step-title">{toText(item.title ?? '')}</div>
            </div>
          ))}
        </div>
      </div>
    );
  },

  CarAudioBriefCard: ({ props }: { props: Record<string, unknown> }) => {
    const queue = Array.isArray(props.queue) ? (props.queue as Array<Record<string, unknown>>) : [];
    const curIdx = Number(props.currentIndex ?? 0);
    const active = queue[curIdx];
    return (
      <div
        className="sl-a2ui-col"
        data-testid="car-audio-brief-card"
        data-audio-only={String(Boolean(props.audioOnly))}
        data-queue-len={queue.length}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Car Audio Brief')}</div>
          <span className="sl-a2ui-badge is-tone-success">
            {props.paused ? 'Paused' : 'Reading Aloud'} · {Number(props.wpm ?? 165)} WPM
          </span>
        </div>
        {active ? (
          <div className="sl-a2ui-large-step" data-testid="car-audio-now-playing">
            <div className="sl-a2ui-muted">Item {curIdx + 1} of {queue.length}</div>
            <div className="sl-a2ui-large-step-title">{toText(active.title ?? '')}</div>
            <div className="sl-a2ui-text">{toText(active.spoken_text ?? '')}</div>
          </div>
        ) : null}
      </div>
    );
  },

  SilentHeadphoneCommandCard: ({ props }: { props: Record<string, unknown> }) => {
    const dispatched = Array.isArray(props.dispatched) ? (props.dispatched as Array<Record<string, unknown>>) : [];
    return (
      <div
        className="sl-a2ui-col"
        data-testid="silent-headphone-command-card"
        data-audible-required={String(Boolean(props.audibleVoiceRequired))}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Silent Mouthed Commands')}</div>
          <span className="sl-a2ui-badge is-tone-info">{String(props.headphoneModel ?? 'AirPods IMU')}</span>
        </div>
        <div className="sl-a2ui-col">
          {dispatched.map((cmd, idx) => (
            <div key={String(cmd.id ?? idx)} className="sl-a2ui-hint-step" data-testid="silent-command-row">
              <div className="sl-a2ui-row">
                <span className="sl-a2ui-badge is-tone-success sl-a2ui-mono">{String(cmd.token ?? '')}</span>
                <span className="sl-a2ui-text">{toText(cmd.label ?? '')}</span>
                <span className="sl-a2ui-muted">{Math.round(Number(cmd.confidence ?? 0.95) * 100)}%</span>
              </div>
            </div>
          ))}
        </div>
      </div>
    );
  },

  LiveSourceFinderCard: ({ props }: { props: Record<string, unknown> }) => {
    const sources = Array.isArray(props.sources) ? (props.sources as Array<Record<string, unknown>>) : [];
    const chunks = Array.isArray(props.transcriptChunks) ? (props.transcriptChunks as string[]) : [];
    return (
      <div className="sl-a2ui-col" data-testid="talk-live-sources-card" data-sources={sources.length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Live Sources While Speaking')}</div>
          <span className="sl-a2ui-badge is-tone-info">{sources.length} matched</span>
        </div>
        {chunks.length > 0 ? (
          <div className="sl-a2ui-tweet-quote" data-testid="talk-live-transcript">
            <div className="sl-a2ui-text">{chunks[chunks.length - 1]}</div>
          </div>
        ) : null}
        <div className="sl-a2ui-col">
          {sources.map((src, idx) => (
            <div key={String(src.id ?? idx)} className="sl-a2ui-hint-step" data-testid="talk-live-source-row">
              <div className="sl-a2ui-row">
                <span className="sl-a2ui-badge is-tone-success">{String(src.kind ?? 'tweet')}</span>
                <span className="sl-a2ui-text">{toText(src.title ?? '')}</span>
              </div>
              <div className="sl-a2ui-muted">{toText(src.snippet ?? '')}</div>
            </div>
          ))}
        </div>
      </div>
    );
  },

  DraftSourceShelfCard: ({ props }: { props: Record<string, unknown> }) => {
    const placed = Array.isArray(props.placedSources) ? (props.placedSources as Array<Record<string, unknown>>) : [];
    return (
      <div className="sl-a2ui-col" data-testid="talk-source-shelf-card" data-placed-count={placed.length}>
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Sources Beside Draft')}</div>
          <span className="sl-a2ui-badge is-tone-success">{placed.length} placed items</span>
        </div>
        <div className="sl-a2ui-col">
          {placed.map((src, idx) => (
            <div key={String(src.item_id ?? idx)} className="sl-a2ui-row" data-testid="talk-placed-source-row">
              <span className="sl-a2ui-badge is-tone-info">{String(src.kind ?? 'source')}</span>
              <span className="sl-a2ui-text">{toText(src.title ?? '')}</span>
              <span className="sl-a2ui-muted sl-a2ui-mono">{String(src.item_id ?? '')}</span>
            </div>
          ))}
        </div>
      </div>
    );
  },

  InPlaceDraftEditorCard: ({ props }: { props: Record<string, unknown> }) => {
    const revisions = Array.isArray(props.revisions) ? (props.revisions as Array<Record<string, unknown>>) : [];
    return (
      <div
        className="sl-a2ui-col"
        data-testid="talk-draft-row-card"
        data-version={Number(props.version ?? 1)}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Live Draft Row')}</div>
          <span className="sl-a2ui-badge is-tone-info">
            v{Number(props.version ?? 1)} · {String(props.lastEditor ?? 'actor:person')}
          </span>
        </div>
        <div className="sl-a2ui-doc-lines" data-testid="talk-draft-body">
          {String(props.body ?? '')
            .split('\n')
            .map((line, idx) => (
              <div key={idx} className="sl-a2ui-doc-line">
                <span className="sl-a2ui-doc-lineno">{idx + 1}</span>
                <span>{line}</span>
              </div>
            ))}
        </div>
        <div className="sl-a2ui-muted">In-place revisions: {revisions.length}</div>
      </div>
    );
  },

  VoiceCopyCritiqueCard: ({ props }: { props: Record<string, unknown> }) => {
    const findings = Array.isArray(props.findings) ? (props.findings as Array<Record<string, unknown>>) : [];
    const passed = Boolean(props.passed);
    return (
      <div
        className="sl-a2ui-col"
        data-testid="talk-voice-critique-card"
        data-passed={String(passed)}
        data-score={Number(props.score ?? 0)}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Voice & Copy Critique')}</div>
          <span className={`sl-a2ui-badge is-tone-${passed ? 'success' : 'warning'}`}>
            Score {Number(props.score ?? 0)}/100
          </span>
        </div>
        <div className="sl-a2ui-col">
          {findings.map((f, idx) => (
            <div key={String(f.rule_id ?? idx)} className="sl-a2ui-hint-step" data-testid="talk-critique-finding">
              <div className="sl-a2ui-row">
                <span className={`sl-a2ui-badge is-tone-${f.ok ? 'success' : 'warning'}`}>
                  {f.ok ? 'PASS' : 'FIX'}
                </span>
                <span className="sl-a2ui-text">{toText(f.label ?? '')}</span>
              </div>
              {f.detail ? <div className="sl-a2ui-muted">{toText(f.detail)}</div> : null}
            </div>
          ))}
        </div>
      </div>
    );
  },

  ContentWorkflowDraftCard: ({ props }: { props: Record<string, unknown> }) => {
    return (
      <div
        className="sl-a2ui-col"
        data-testid="talk-content-workflow-card"
        data-workflow-id={String(props.workflowId ?? '')}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Content Workflow Provenance')}</div>
          <span className="sl-a2ui-badge is-tone-success sl-a2ui-mono">{String(props.runId ?? 'run')}</span>
        </div>
        <div className="sl-a2ui-muted sl-a2ui-mono">{String(props.workflowId ?? '')}</div>
        <div className="sl-a2ui-tweet-quote">
          <div className="sl-a2ui-muted">Hook · Audience: {toText(props.audience ?? '')}</div>
          <div className="sl-a2ui-text" data-testid="talk-workflow-hook">{toText(props.hook ?? '')}</div>
        </div>
        <div className="sl-a2ui-text">{toText(props.scriptPreview ?? '')}</div>
      </div>
    );
  },

  SingleLayerEditorialDeskCard: ({ props }: { props: Record<string, unknown> }) => {
    const srcIds = Array.isArray(props.sourceItemIds) ? (props.sourceItemIds as string[]) : [];
    return (
      <div
        className="sl-a2ui-col"
        data-testid="talk-unified-layer-card"
        data-context-switches={Number(props.contextSwitches ?? 0)}
        data-layer-path={String(props.layerPath ?? '')}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Single-Layer Editorial Desk')}</div>
          <span className="sl-a2ui-badge is-tone-success">0 context switches</span>
        </div>
        <div className="sl-a2ui-muted sl-a2ui-mono">Layer: {String(props.layerPath ?? '/')}</div>
        <div className="sl-a2ui-row">
          <span className="sl-a2ui-badge is-tone-info">Draft: {String(props.draftItemId ?? '')}</span>
          <span className="sl-a2ui-badge is-tone-info">Sources: {srcIds.length}</span>
          <span className="sl-a2ui-badge is-tone-success">Critique: {String(props.critiqueItemId ?? '')}</span>
        </div>
      </div>
    );
  },

  MissingSourceNoticeCard: ({ props }: { props: Record<string, unknown> }) => {
    const missing = Array.isArray(props.missingClaims) ? (props.missingClaims as Array<Record<string, unknown>>) : [];
    const verified = Array.isArray(props.verifiedClaims) ? (props.verifiedClaims as Array<Record<string, unknown>>) : [];
    return (
      <div
        className="sl-a2ui-col"
        data-testid="talk-missing-source-card"
        data-fabricated={Number(props.fabricatedCount ?? 0)}
        data-missing={missing.length}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Source Grounding Guard')}</div>
          <span className="sl-a2ui-badge is-tone-warning">
            {missing.length} not found · {Number(props.fabricatedCount ?? 0)} invented
          </span>
        </div>
        <div className="sl-a2ui-col">
          {missing.map((m, idx) => (
            <div key={idx} className="sl-a2ui-alert is-tone-warning" data-testid="missing-source-row">
              Not found: {toText(m.claim ?? '')} — {toText(m.notice ?? '[SOURCE NOT FOUND — UNVERIFIED]')}
            </div>
          ))}
        </div>
        <div className="sl-a2ui-muted">Verified citations: {verified.length}</div>
      </div>
    );
  },

  TalkEditorDemoRunnerCard: ({ props }: { props: Record<string, unknown> }) => {
    const stages = Array.isArray(props.stages) ? (props.stages as Array<Record<string, unknown>>) : [];
    const cur = Number(props.currentStage ?? 0);
    return (
      <div
        className="sl-a2ui-col"
        data-testid="talk-editor-demo-card"
        data-one-click={String(Boolean(props.oneClick))}
        data-global-input={String(Boolean(props.globalInput))}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Talk-to-Your-Editor Demo')}</div>
          <span className="sl-a2ui-badge is-tone-success">{cur}/{stages.length} stages</span>
        </div>
        <div className="sl-a2ui-col">
          {stages.map((st, idx) => (
            <div key={idx} className="sl-a2ui-row" data-testid="talk-demo-stage-row">
              <span className={`sl-a2ui-badge is-tone-${st.done ? 'success' : 'info'}`}>{st.done ? '✓' : '…'}</span>
              <span className="sl-a2ui-text">{toText(st.label ?? '')}</span>
            </div>
          ))}
        </div>
      </div>
    );
  },

  ClonedVoiceExplainerCard: ({ props }: { props: Record<string, unknown> }) => {
    const chapters = Array.isArray(props.chapters) ? (props.chapters as Array<Record<string, unknown>>) : [];
    const curIdx = Number(props.activeChapterIndex ?? 0);
    const active = chapters[curIdx];
    return (
      <div
        className="sl-a2ui-col"
        data-testid="cloned-voice-explainer-card"
        data-consent-verified={String(Boolean(props.consentVerified))}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Product Voice Explainer')}</div>
          <span className="sl-a2ui-badge is-tone-success">
            {String(props.characterName ?? 'Founder Guide')} · {String(props.voiceProfile ?? 'owner-cloned-v1')}
          </span>
        </div>
        {active ? (
          <div className="sl-a2ui-subtitle-bar" data-testid="cloned-voice-active-cue">
            <div className="sl-a2ui-subtitle-target">{toText(active.title ?? '')}</div>
            <div className="sl-a2ui-text">{toText(active.spoken_line ?? '')}</div>
          </div>
        ) : null}
        <div className="sl-a2ui-muted">Chapters: {chapters.length} · Owner voice consent verified</div>
      </div>
    );
  },

  OpenSourcePointSpeakDemoCard: ({ props }: { props: Record<string, unknown> }) => {
    const events = Array.isArray(props.events) ? (props.events as Array<Record<string, unknown>>) : [];
    return (
      <div
        className="sl-a2ui-col"
        data-testid="open-source-demo-card"
        data-open-source={String(Boolean(props.openSource))}
        data-global-input={String(Boolean(props.globalInput))}
        data-placed={Number(props.placedCount ?? 0)}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Open-Source Point & Speak Demo')}</div>
          <span className="sl-a2ui-badge is-tone-success">{Number(props.placedCount ?? 0)} items filled</span>
        </div>
        <div className="sl-a2ui-col">
          {events.map((ev, idx) => (
            <div key={String(ev.id ?? idx)} className="sl-a2ui-hint-step" data-testid="open-source-demo-event">
              <div className="sl-a2ui-row">
                <span className="sl-a2ui-badge is-tone-info">{String(ev.item_kind ?? 'item')}</span>
                <span className="sl-a2ui-text">“{toText(ev.phrase ?? '')}”</span>
                <span className="sl-a2ui-muted sl-a2ui-mono">
                  ({Math.round(Number(ev.x ?? 0))}, {Math.round(Number(ev.y ?? 0))})
                </span>
              </div>
            </div>
          ))}
        </div>
      </div>
    );
  },

  AttentionRegionCaptureCard: ({ props }: { props: Record<string, unknown> }) => {
    const b = (props.bounds && typeof props.bounds === 'object' ? props.bounds : {}) as Record<string, unknown>;
    return (
      <div
        className="sl-a2ui-col"
        data-testid="attention-region-capture-card"
        data-capture-owner={String(props.captureOwner ?? 'capture-the-screen')}
        data-global-input={String(Boolean(props.globalInput))}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Marked Region Capture')}</div>
          <span className="sl-a2ui-badge is-tone-info sl-a2ui-mono">{String(props.captureOwner ?? 'capture-the-screen')}</span>
        </div>
        <div className="sl-a2ui-remote-screen">
          <div className="sl-a2ui-muted sl-a2ui-mono">
            Mark: {String(props.markId ?? '')} · Bounds: ({Math.round(Number(b.x ?? 0))}, {Math.round(Number(b.y ?? 0))}) {Math.round(Number(b.width ?? 0))}×{Math.round(Number(b.height ?? 0))}
          </div>
          <div className="sl-a2ui-muted sl-a2ui-mono" data-testid="attention-pixel-digest">
            SHA-256: {String(props.pixelDigest ?? '').slice(0, 16)}
          </div>
        </div>
      </div>
    );
  },

  AttentionRegionAnswerCard: ({ props }: { props: Record<string, unknown> }) => {
    return (
      <div
        className="sl-a2ui-col"
        data-testid="attention-region-answer-card"
        data-route-owner={String(props.routeOwner ?? 'route-model-calls')}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Region Model Answer')}</div>
          <span className="sl-a2ui-badge is-tone-success sl-a2ui-mono">{String(props.modelRoute ?? 'vision-fast-grounded')}</span>
        </div>
        <div className="sl-a2ui-muted">Q: {toText(props.question ?? '')}</div>
        <div className="sl-a2ui-tweet-quote" data-testid="attention-routed-answer">{toText(props.answerText ?? '')}</div>
        <div className="sl-a2ui-muted sl-a2ui-mono">
          Capture: {String(props.captureId ?? '')} · {Number(props.latencyMs ?? 0)} ms
        </div>
      </div>
    );
  },

  AttentionAnswerCard: ({ props }: { props: Record<string, unknown> }) => {
    return (
      <div
        className="sl-a2ui-col"
        data-testid="attention-answer-card"
        data-beside-mark={String(Boolean(props.besideMark))}
        data-layer-path={String(props.layerPath ?? '')}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Answer Beside Mark')}</div>
          <span className="sl-a2ui-badge is-tone-success">{String(props.linkKind ?? 'explains-mark')}</span>
        </div>
        <div className="sl-a2ui-muted">{toText(props.question ?? '')}</div>
        <div className="sl-a2ui-text" data-testid="attention-answer-body">{toText(props.answerText ?? '')}</div>
        <div className="sl-a2ui-muted sl-a2ui-mono">Mark: {String(props.markId ?? '')} · Layer: {String(props.layerPath ?? '/')}</div>
      </div>
    );
  },

  CircleToExplainDemoCard: ({ props }: { props: Record<string, unknown> }) => {
    const stages = Array.isArray(props.stages) ? (props.stages as Array<Record<string, unknown>>) : [];
    const cur = Number(props.currentStage ?? 0);
    return (
      <div
        className="sl-a2ui-col"
        data-testid="circle-to-explain-demo-card"
        data-one-click={String(Boolean(props.oneClick))}
        data-global-input={String(Boolean(props.globalInput))}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Circle-to-Explain Demo')}</div>
          <span className="sl-a2ui-badge is-tone-success">{cur}/{stages.length} stages</span>
        </div>
        <div className="sl-a2ui-col">
          {stages.map((st, idx) => (
            <div key={idx} className="sl-a2ui-row" data-testid="circle-demo-stage">
              <span className={`sl-a2ui-badge is-tone-${st.done ? 'success' : 'info'}`}>{st.done ? '✓' : '…'}</span>
              <span className="sl-a2ui-text">{toText(st.label ?? '')}</span>
            </div>
          ))}
        </div>
      </div>
    );
  },

  CameraHandWatchCard: ({ props }: { props: Record<string, unknown> }) => {
    return (
      <div
        className="sl-a2ui-col"
        data-testid="camera-hand-watch-card"
        data-target-kind={String(props.targetKind ?? 'hand')}
        data-frames={Number(props.frameCount ?? 0)}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Live Camera Watch')}</div>
          <span className="sl-a2ui-badge is-tone-info sl-a2ui-mono">{String(props.targetKind ?? 'hand')}</span>
        </div>
        <div className="sl-a2ui-row">
          <span className="sl-a2ui-badge is-tone-success sl-a2ui-mono">Angle: {Number(props.latestAngleDeg ?? 0).toFixed(1)}°</span>
          <span className="sl-a2ui-badge is-tone-info sl-a2ui-mono">Frames: {Number(props.frameCount ?? 0)}</span>
          <span className="sl-a2ui-muted sl-a2ui-mono">Conf: {Math.round(Number(props.latestConfidence ?? 0) * 100)}%</span>
        </div>
        <div className="sl-a2ui-muted sl-a2ui-mono">Owner: {String(props.ownerTool ?? 'watch-and-keep-a-live-camera')}</div>
      </div>
    );
  },

  CameraFrameCalibrationCard: ({ props }: { props: Record<string, unknown> }) => {
    const calibrated = Boolean(props.calibrated);
    return (
      <div
        className="sl-a2ui-col"
        data-testid="camera-frame-calibration-card"
        data-calibrated={String(calibrated)}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Camera Frame Calibration')}</div>
          <span className={`sl-a2ui-badge is-tone-${calibrated ? 'success' : 'warning'}`}>
            {calibrated ? 'Calibrated' : 'Calibration Required'}
          </span>
        </div>
        <div className="sl-a2ui-row">
          <span className="sl-a2ui-badge is-tone-info sl-a2ui-mono">Corners: {Number(props.cornerCount ?? 0)}</span>
          <span className="sl-a2ui-badge is-tone-info sl-a2ui-mono">Err: {Number(props.reprojectionErrorPx ?? 0).toFixed(2)} px</span>
          <span className="sl-a2ui-muted sl-a2ui-mono">Deadzone: ±{Number(props.deadzoneDeg ?? 4).toFixed(1)}°</span>
        </div>
      </div>
    );
  },

  GameSteeringDispatchCard: ({ props }: { props: Record<string, unknown> }) => {
    return (
      <div
        className="sl-a2ui-col"
        data-testid="game-steering-dispatch-card"
        data-calibrated={String(Boolean(props.calibrated))}
        data-global-input={String(Boolean(props.globalInput))}
        data-dispatches={Number(props.dispatchCount ?? 0)}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Target-Scoped Game Steering')}</div>
          <span className="sl-a2ui-badge is-tone-success sl-a2ui-mono">{String(props.targetApp ?? 'FixtureGame')}</span>
        </div>
        <div className="sl-a2ui-row">
          <span className="sl-a2ui-badge is-tone-info sl-a2ui-mono">Steer: {Number(props.latestSteer ?? 0).toFixed(2)}</span>
          <span className="sl-a2ui-badge is-tone-info sl-a2ui-mono">Dispatches: {Number(props.dispatchCount ?? 0)}</span>
        </div>
        <div className="sl-a2ui-muted sl-a2ui-mono">Window: {String(props.targetWindowId ?? '')} · Global input: off</div>
      </div>
    );
  },

  AiOpponentGameCard: ({ props }: { props: Record<string, unknown> }) => {
    return (
      <div
        className="sl-a2ui-col"
        data-testid="ai-opponent-game-card"
        data-reuses-loop={String(Boolean(props.reusesSteeringLoop))}
        data-actor-parity={String(Boolean(props.actorParity))}
        data-ticks={Number(props.ticks ?? 0)}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Play vs AI Opponent')}</div>
          <span className="sl-a2ui-badge is-tone-success">{String(props.mode ?? 'rally-pong')}</span>
        </div>
        <div className="sl-a2ui-row">
          <span className="sl-a2ui-badge is-tone-info sl-a2ui-mono">Person: {Number(props.humanScore ?? 0)} (steer {Number(props.humanSteer ?? 0).toFixed(2)})</span>
          <span className="sl-a2ui-badge is-tone-info sl-a2ui-mono">AI: {Number(props.aiScore ?? 0)} (steer {Number(props.aiSteer ?? 0).toFixed(2)})</span>
        </div>
        <div className="sl-a2ui-muted">Shared steering control loop · Ticks: {Number(props.ticks ?? 0)}</div>
      </div>
    );
  },

  GameWindowFollowGuardCard: ({ props }: { props: Record<string, unknown> }) => {
    const b = (props.bounds && typeof props.bounds === 'object' ? props.bounds : {}) as Record<string, unknown>;
    return (
      <div
        className="sl-a2ui-col"
        data-testid="game-window-follow-guard-card"
        data-moves={Number(props.moveCount ?? 0)}
        data-leaked={Number(props.leakedCount ?? 0)}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Moved-Window Input Guard')}</div>
          <span className="sl-a2ui-badge is-tone-success">{Number(props.leakedCount ?? 0)} leaked</span>
        </div>
        <div className="sl-a2ui-muted sl-a2ui-mono">
          Window {String(props.targetWindowId ?? '')} @ ({Math.round(Number(b.x ?? 0))}, {Math.round(Number(b.y ?? 0))}) {Math.round(Number(b.width ?? 0))}×{Math.round(Number(b.height ?? 0))}
        </div>
        <div className="sl-a2ui-muted">Moves tracked: {Number(props.moveCount ?? 0)} · Scoped inputs delivered: {Number(props.deliveredCount ?? 0)}</div>
      </div>
    );
  },

  CameraGameDemoCard: ({ props }: { props: Record<string, unknown> }) => {
    const stages = Array.isArray(props.stages) ? (props.stages as Array<Record<string, unknown>>) : [];
    const cur = Number(props.currentStage ?? 0);
    return (
      <div
        className="sl-a2ui-col"
        data-testid="camera-game-demo-card"
        data-one-click={String(Boolean(props.oneClick))}
        data-fixture-only={String(Boolean(props.fixtureTargetOnly))}
        data-global-input={String(Boolean(props.globalInput))}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Camera Game Control Demo')}</div>
          <span className="sl-a2ui-badge is-tone-success">{cur}/{stages.length} stages</span>
        </div>
        <div className="sl-a2ui-col">
          {stages.map((st, idx) => (
            <div key={idx} className="sl-a2ui-row" data-testid="camera-game-demo-stage">
              <span className={`sl-a2ui-badge is-tone-${st.done ? 'success' : 'info'}`}>{st.done ? '✓' : '…'}</span>
              <span className="sl-a2ui-text">{toText(st.label ?? '')}</span>
            </div>
          ))}
        </div>
      </div>
    );
  },

  ImproveOfferUpstreamCard: ({ props }: { props: Record<string, unknown> }) => {
    return (
      <div
        className="sl-a2ui-col"
        data-testid="improve-offer-upstream-card"
        data-every-user-fork={String(Boolean(props.everyUserAFork))}
        data-status={String(props.status ?? 'offered')}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Offer Recipe Change Upstream')}</div>
          <span className="sl-a2ui-badge is-tone-success">{String(props.status ?? 'offered')}</span>
        </div>
        <div className="sl-a2ui-muted sl-a2ui-mono">{String(props.offerTool ?? 'tool:offer-changes-between-a-copied-tool-and-its-source')}</div>
        <div className="sl-a2ui-text">{toText(props.summary ?? '')}</div>
        <div className="sl-a2ui-muted sl-a2ui-mono">Fork: {String(props.forkId ?? '')} · RFC 6902 ops: {Number(props.patchCount ?? 0)}</div>
      </div>
    );
  },

  ImproveBoxDemoCard: ({ props }: { props: Record<string, unknown> }) => {
    const stages = Array.isArray(props.stages) ? (props.stages as Array<Record<string, unknown>>) : [];
    const cur = Number(props.currentStage ?? 0);
    return (
      <div
        className="sl-a2ui-col"
        data-testid="improve-box-demo-card"
        data-one-click={String(Boolean(props.oneClick))}
        data-global-input={String(Boolean(props.globalInput))}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Improve Box Demo')}</div>
          <span className="sl-a2ui-badge is-tone-success">{cur}/{stages.length} stages</span>
        </div>
        <div className="sl-a2ui-col">
          {stages.map((st, idx) => (
            <div key={idx} className="sl-a2ui-row" data-testid="improve-demo-stage">
              <span className={`sl-a2ui-badge is-tone-${st.done ? 'success' : 'info'}`}>{st.done ? '✓' : '…'}</span>
              <span className="sl-a2ui-text">{toText(st.label ?? '')}</span>
            </div>
          ))}
        </div>
      </div>
    );
  },

  MacWindowMirrorCard: ({ props }: { props: Record<string, unknown> }) => {
    return (
      <div
        className="sl-a2ui-col"
        data-testid="mac-window-mirror-card"
        data-scale={Number(props.scale ?? 0.6)}
        data-frame-seq={Number(props.frameSeq ?? 0)}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Mac Window Mirror')}</div>
          <span className="sl-a2ui-badge is-tone-info sl-a2ui-mono">{Math.round(Number(props.scale ?? 0.6) * 100)}%</span>
        </div>
        <div className="sl-a2ui-remote-screen">
          <div className="sl-a2ui-text">{String(props.appName ?? 'Window')} · {String(props.windowId ?? '')}</div>
          <div className="sl-a2ui-muted sl-a2ui-mono">Frame #{Number(props.frameSeq ?? 0)} · {Number(props.fps ?? 30)} fps</div>
        </div>
      </div>
    );
  },

  IphoneMirrorItemCard: ({ props }: { props: Record<string, unknown> }) => {
    return (
      <div
        className="sl-a2ui-col"
        data-testid="iphone-mirror-item-card"
        data-transport={String(props.transport ?? 'iphone-mirroring')}
        data-orientation={String(props.orientation ?? 'portrait')}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'iPhone Mirroring')}</div>
          <span className="sl-a2ui-badge is-tone-info">{String(props.orientation ?? 'portrait')}</span>
        </div>
        <div className="sl-a2ui-remote-screen">
          <div className="sl-a2ui-text">{String(props.deviceName ?? 'iPhone')}</div>
          <div className="sl-a2ui-muted sl-a2ui-mono">Scale {Math.round(Number(props.scale ?? 0.5) * 100)}% · Frame #{Number(props.frameSeq ?? 0)}</div>
        </div>
      </div>
    );
  },

  OtherMacMirrorItemCard: ({ props }: { props: Record<string, unknown> }) => {
    return (
      <div
        className="sl-a2ui-col"
        data-testid="other-mac-mirror-item-card"
        data-protocol={String(props.protocol ?? 'screen-sharing-vnc')}
        data-frame-seq={Number(props.frameSeq ?? 0)}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Other Mac Screen Sharing')}</div>
          <span className="sl-a2ui-badge is-tone-info sl-a2ui-mono">Display {Number(props.displayIndex ?? 0)}</span>
        </div>
        <div className="sl-a2ui-remote-screen">
          <div className="sl-a2ui-text">{String(props.hostName ?? 'Remote Mac')}</div>
          <div className="sl-a2ui-muted sl-a2ui-mono">{String(props.protocol ?? 'screen-sharing-vnc')} · Frame #{Number(props.frameSeq ?? 0)}</div>
        </div>
      </div>
    );
  },

  RemoteMacLayerPlaceCard: ({ props }: { props: Record<string, unknown> }) => {
    return (
      <div
        className="sl-a2ui-col"
        data-testid="remote-mac-layer-place-card"
        data-ack-state={String(props.ackState ?? 'placed')}
        data-revision={Number(props.revision ?? 1)}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Remote Mac Layer Placement')}</div>
          <span className="sl-a2ui-badge is-tone-success">{String(props.ackState ?? 'placed')}</span>
        </div>
        <div className="sl-a2ui-muted sl-a2ui-mono">
          {String(props.sourceHost ?? 'local-mac')} → {String(props.targetHost ?? 'other-mac')} ({String(props.layerPath ?? '/')})
        </div>
        <div className="sl-a2ui-muted">Rows synced: {Number(props.itemCount ?? 0)} · Rev {Number(props.revision ?? 1)}</div>
      </div>
    );
  },

  WallProjectorLayerCard: ({ props }: { props: Record<string, unknown> }) => {
    return (
      <div
        className="sl-a2ui-col sl-a2ui-wall-canvas"
        data-testid="wall-projector-layer-card"
        data-font-scale={Number(props.fontScale ?? 1.5)}
        data-keystone={Number(props.keystoneDeg ?? 0)}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Wall Projector Layer')}</div>
          <span className="sl-a2ui-badge is-tone-success sl-a2ui-mono">{String(props.aspectRatio ?? '16:9')}</span>
        </div>
        <div className="sl-a2ui-row">
          <span className="sl-a2ui-badge is-tone-info sl-a2ui-mono">Keystone: {Number(props.keystoneDeg ?? 0).toFixed(1)}°</span>
          <span className="sl-a2ui-badge is-tone-info sl-a2ui-mono">Font: {Number(props.fontScale ?? 1.5).toFixed(2)}×</span>
          <span className="sl-a2ui-muted">Items: {Number(props.projectedItemCount ?? 0)}</span>
        </div>
      </div>
    );
  },

  MultiDeviceLayerSyncCard: ({ props }: { props: Record<string, unknown> }) => {
    const surfaces = Array.isArray(props.surfaces) ? (props.surfaces as Array<Record<string, unknown>>) : [];
    return (
      <div
        className="sl-a2ui-col"
        data-testid="multi-device-layer-sync-card"
        data-transport-mode={String(props.transportMode ?? 'canonical-layer-rows')}
        data-revision={Number(props.revision ?? 1)}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Same Layer on Mac, Phone & Watch')}</div>
          <span className="sl-a2ui-badge is-tone-success sl-a2ui-mono">Rev {Number(props.revision ?? 1)}</span>
        </div>
        <div className="sl-a2ui-wall-grid">
          {surfaces.map((s, idx) => (
            <div key={String(s.surface ?? idx)} className="sl-a2ui-watch-bezel" data-testid="synced-device-surface">
              <div className="sl-a2ui-card-title">{String(s.surface ?? '')}</div>
              <div className="sl-a2ui-muted sl-a2ui-mono">{Number(s.row_count ?? 0)} rows · {String(s.layout ?? '')}</div>
            </div>
          ))}
        </div>
      </div>
    );
  },

  WatchHapticAlertCard: ({ props }: { props: Record<string, unknown> }) => {
    return (
      <div
        className="sl-a2ui-col sl-a2ui-watch-bezel"
        data-testid="watch-haptic-alert-card"
        data-feel={String(props.feelName ?? 'notice-arrived')}
        data-throttled={Number(props.throttledCount ?? 0)}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Watch Haptic Alert')}</div>
          <span className={`sl-a2ui-badge is-tone-${props.acknowledged ? 'success' : 'warning'}`}>
            {props.acknowledged ? 'Acked' : String(props.feelName ?? 'notice-arrived')}
          </span>
        </div>
        <div className="sl-a2ui-muted sl-a2ui-mono">
          Actor: {String(props.aiActor ?? '')} · Moment: {String(props.momentId ?? '')} · Gap: {Number(props.repeatGapMs ?? 1500)} ms
        </div>
        <div className="sl-a2ui-muted">{toText(props.hardwareGate ?? 'WatchFeel.swift payload ready; paired watchOS hardware check pending')}</div>
      </div>
    );
  },

  SwingCoachingCuesCard: ({ props }: { props: Record<string, unknown> }) => {
    const active = Array.isArray(props.activeCues) ? (props.activeCues as Array<Record<string, unknown>>) : [];
    return (
      <div
        className="sl-a2ui-col"
        data-testid="swing-coaching-cues-card"
        data-playing={String(Boolean(props.playing))}
        data-time-ms={Number(props.currentTimeMs ?? 0)}
        data-active-cues={active.length}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Playing Swing Coaching Cues')}</div>
          <span className="sl-a2ui-badge is-tone-success sl-a2ui-mono">
            {Number(props.currentTimeMs ?? 0)} / {Number(props.durationMs ?? 2800)} ms ({Number(props.playbackRate ?? 1)}×)
          </span>
        </div>
        <div className="sl-a2ui-col">
          {active.map((c, idx) => (
            <div key={String(c.id ?? idx)} className="sl-a2ui-subtitle-bar" data-testid="swing-active-cue">
              <div className="sl-a2ui-subtitle-target">{toText(c.cue_label ?? '')} ({String(c.phase ?? '')})</div>
              <div className="sl-a2ui-text">{toText(c.voiced_cue ?? '')}</div>
            </div>
          ))}
        </div>
      </div>
    );
  },

  ItemKindRegistryCard: ({ props }: { props: Record<string, unknown> }) => {
    const samples = Array.isArray(props.sampleKinds) ? (props.sampleKinds as string[]) : [];
    return (
      <div
        className="sl-a2ui-col"
        data-testid="item-kind-registry-card"
        data-total-kinds={Number(props.totalKinds ?? 0)}
        data-duplicates={Number(props.duplicateCount ?? 0)}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Placed-Item Kind Registry')}</div>
          <span className="sl-a2ui-badge is-tone-success">{Number(props.totalKinds ?? 0)} DATA kinds</span>
        </div>
        <div className="sl-a2ui-row">
          <span className="sl-a2ui-badge is-tone-info">A2UI-backed: {Number(props.a2uiBackedCount ?? 0)}</span>
          <span className="sl-a2ui-badge is-tone-success">Duplicates: {Number(props.duplicateCount ?? 0)}</span>
          <span className="sl-a2ui-badge is-tone-success">Mis-owned: {Number(props.misownedCount ?? 0)}</span>
        </div>
        <div className="sl-a2ui-muted sl-a2ui-mono">{samples.slice(0, 6).join(' · ')}</div>
      </div>
    );
  },

  GauntletCaseDrawCard: ({ props }: { props: Record<string, unknown> }) => {
    const results = Array.isArray(props.results) ? (props.results as Array<Record<string, unknown>>) : [];
    return (
      <div
        className="sl-a2ui-col"
        data-testid="gauntlet-case-draw-card"
        data-numeric-cases={Number(props.numericCasesTotal ?? 810)}
        data-non-numeric-axes={Number(props.nonNumericAxesCount ?? 7)}
        data-code-passed={Number(props.codeCasesPassed ?? 0)}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Gauntlet Case Draw')}</div>
          <span className="sl-a2ui-badge is-tone-success">
            {Number(props.codeCasesPassed ?? 0)}/{Number(props.codeCasesTotal ?? 0)} code cases
          </span>
        </div>
        <div className="sl-a2ui-row">
          <span className="sl-a2ui-badge is-tone-info">Numeric: {Number(props.numericCasesTotal ?? 810)}</span>
          <span className="sl-a2ui-badge is-tone-info">7 Non-Numeric Axes: {Number(props.nonNumericCasesCount ?? 0)} cases</span>
        </div>
        <div className="sl-a2ui-col">
          {results.map((r, idx) => (
            <div key={String(r.id ?? idx)} className="sl-a2ui-row" data-testid="gauntlet-code-case-row">
              <span className={`sl-a2ui-badge is-tone-${r.passed ? 'success' : 'warning'}`}>{r.passed ? 'PASS' : 'FAIL'}</span>
              <span className="sl-a2ui-text">{toText(r.label ?? r.id ?? '')}</span>
            </div>
          ))}
        </div>
      </div>
    );
  },

  ReferenceBenchmarkCard: ({ props }: { props: Record<string, unknown> }) => {
    const dims = Array.isArray(props.dimensions) ? (props.dimensions as Array<Record<string, unknown>>) : [];
    return (
      <div
        className="sl-a2ui-col"
        data-testid="reference-benchmark-card"
        data-decision={String(props.adoptionDecision ?? '')}
        data-dependency-added={String(Boolean(props.dependencyAdded))}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'exponential.at genUI vs a2ui.ts')}</div>
          <span className="sl-a2ui-badge is-tone-success">{String(props.adoptionDecision ?? '')}</span>
        </div>
        <div className="sl-a2ui-col">
          {dims.map((d, idx) => (
            <div key={idx} className="sl-a2ui-tweet-quote" data-testid="benchmark-dimension-row">
              <div className="sl-a2ui-card-title">{toText(d.dimension ?? '')}</div>
              <div className="sl-a2ui-muted">{toText(d.verdict ?? '')}</div>
            </div>
          ))}
        </div>
      </div>
    );
  },

  UiSurfaceReferencesCard: ({ props }: { props: Record<string, unknown> }) => {
    const surfaces = Array.isArray(props.surfaces) ? (props.surfaces as Array<Record<string, unknown>>) : [];
    return (
      <div
        className="sl-a2ui-col"
        data-testid="ui-surface-references-card"
        data-surface-count={Number(props.surfaceCount ?? surfaces.length)}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Mobbin & 21st.dev Surface References')}</div>
          <span className="sl-a2ui-badge is-tone-success">{surfaces.length} surfaces</span>
        </div>
        <div className="sl-a2ui-col">
          {surfaces.map((s, idx) => (
            <div key={String(s.surface_id ?? idx)} className="sl-a2ui-tweet-quote" data-testid="ui-reference-surface-row">
              <div className="sl-a2ui-card-title">{toText(s.title ?? '')}</div>
              <div className="sl-a2ui-muted sl-a2ui-mono">{String(s.implementation_file ?? '')}</div>
            </div>
          ))}
        </div>
      </div>
    );
  },

  CanvasCameraAuditCard: ({ props }: { props: Record<string, unknown> }) => {
    return (
      <div
        className="sl-a2ui-col"
        data-testid="graph-canvas-camera-audit-card"
        data-single-camera={String(Boolean(props.singleCameraVerified))}
        data-awaiting-human={String(Boolean(props.awaitingHumanConfirmation))}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Graph-Canvas Single Camera Audit')}</div>
          <span className="sl-a2ui-badge is-tone-warning">Waiting for your answer</span>
        </div>
        <div className="sl-a2ui-muted sl-a2ui-mono">{String(props.cameraModule ?? 'tools/graph-canvas/show/camera-math.ts')}</div>
        <div className="sl-a2ui-text">{toText(props.question ?? '')}</div>
      </div>
    );
  },

  HybridSyncEmbedCard: ({ props }: { props: Record<string, unknown> }) => {
    return (
      <div
        className="sl-a2ui-col"
        data-testid="hybrid-sync-embed-card"
        data-local-heavy={String(Boolean(props.heavyComputeLocalOnly))}
        data-guard-code={Number(props.cloudGuardStatusCode ?? 422)}
      >
        <div className="sl-a2ui-widget-head">
          <div className="sl-a2ui-card-title">{toText(props.title ?? 'Hybrid P2P/Cloud Sync & B2B Embed')}</div>
          <span className="sl-a2ui-badge is-tone-info sl-a2ui-mono">{String(props.embedPackage ?? '@trillion/xdive-embed')}</span>
        </div>
        <div className="sl-a2ui-row">
          <span className="sl-a2ui-badge is-tone-success">Transport: {String(props.activeTransport ?? 'tailscale-p2p')}</span>
          <span className="sl-a2ui-badge is-tone-warning">Cloud Heavy Guard: HTTP {Number(props.cloudGuardStatusCode ?? 422)}</span>
        </div>
        <div className="sl-a2ui-muted">{toText(props.waitingOn ?? '')}</div>
      </div>
    );
  },
};

export const xdiveA2UICatalog = createCatalog(
  xdiveCatalogDefinitions,
  {
    ...xdiveBuiltinCatalogRenderers,
    ...dynamicToolsUiBundle.renderers,
  } as any,
  { catalogId: XDIVE_A2UI_CATALOG_ID },
);

enableOpenCatalogResolution(xdiveA2UICatalog, dynamicToolsUiBundle.aliasIndex);

if (typeof globalThis !== 'undefined') {
  (globalThis as Record<string, unknown>).__xdiveA2uiCatalog = Object.freeze({
    ...XDIVE_UI_CATALOG_META,
    has: (name: string) => xdiveA2UICatalog.components.has(name),
    resolve: resolveCatalogComponentName,
    describe: (name: string) => {
      const resolved = resolveCatalogComponentName(name);
      return GENERATED_UI_CATALOG.components[resolved] ?? null;
    },
    size: () => xdiveA2UICatalog.components.size,
    listNames: () => [...XDIVE_A2UI_COMPONENT_NAMES],
  });
}
