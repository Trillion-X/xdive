// tools/screens/show/screen-layer-host/a2ui-catalog.tsx
//
// Canonical Level-2 A2UI v0.9 React catalog for xdive Screen-Layer Host,
// registered through the real `createCatalog` primitive from `../a2ui.ts`
// (CopilotKit React A2uiSurface + @a2ui/web_core/v0_9 + Zod 3) and styled
// strictly with `screen-look` CSS tokens.

import React, { useEffect, useMemo, useRef, useState } from 'react';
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
  const utf8 = new TextEncoder().encode(input || 'https://app.trillionxpursuits.com/');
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
      const isResolved = status !== 'pending' && status !== 'open';
      const choices = Array.isArray(props.choices) ? props.choices : [];
      const sourceRefs = Array.isArray(props.sourceRefs) ? props.sourceRefs : [];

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
            <div className="sl-a2ui-row">
              {props.madeBy ? <span className="sl-a2ui-badge">{toText(props.madeBy)}</span> : null}
              {props.workerId ? <span className="sl-a2ui-badge is-tone-info">{props.workerId}</span> : null}
              {typeof props.confidence === 'number' ? (
                <span className="sl-a2ui-badge">{Math.round(props.confidence * 100)}%</span>
              ) : null}
              <span className={`sl-a2ui-badge is-tone-${isResolved ? 'success' : 'warning'}`}>
                {status}
              </span>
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

          <div className="sl-a2ui-voiceline-pill">
            <button
              type="button"
              className="sl-a2ui-btn sl-a2ui-play-btn"
              onClick={(e) => {
                e.stopPropagation();
                const next = !playing;
                setPlaying(next);
                if (audioRef.current && src) {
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
      const targetUrl = toText(props.url ?? 'https://app.trillionxpursuits.com/');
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
