// tools/screens/show/screen-layer-host/renderers.ts
//
// DATA-driven placed-item renderers. Resolves every item strictly through
// keep-a-space-board's item-kinds.json descriptor table — ZERO `if (kind === ...)`
// switches! Unknown kinds fall back cleanly to `link-card`.

import { resolveItemKind } from '../../../keep-a-space-board/read-data/resolve-item-kind.mjs';
import SCREEN_LAYER_KINDS_DATA from '../../read-data/screen-layer-kinds.json';
import {
  DEFAULT_CAMERA,
  cameraTransformCss,
  panCamera,
  resetCamera,
  zoomCameraAtPoint,
  zoomFactorFromWheelDelta,
} from '../../../graph-canvas/show/camera-math.ts';
import type { CanvasCamera } from '../../../graph-canvas/show/types.ts';
import { classifyFileContent } from '../../../show-any-file-as-itself/show/classify-file-content.ts';
import { XDIVE_A2UI_CATALOG_ID, renderA2uiWidget, type RenderA2uiWidgetOptions } from './a2ui-renderer.ts';
import type { PlacedItemRecord, RecipeVersionNode } from './types.ts';

export interface ItemRendererContext {
  decision?: RenderA2uiWidgetOptions['decision'];
  actor: string;
  onPatchScreen: (itemId: string, ops: unknown[], actor: string, note: string) => RecipeVersionNode;
  onRevertScreen: (itemId: string, targetVersionId: string, actor: string) => RecipeVersionNode;
  onImproveRequested: (itemId: string, prompt: string, headVersionId: string) => void;
  onScreenAction: (itemId: string, action: string, detail: Record<string, unknown>) => void;
  onNestedCameraChange?: (itemId: string, camera: CanvasCamera) => void;
}

type ResolvedKindDescriptor = ReturnType<typeof resolveItemKind> & {
  a2ui_component?: string;
  ledger_id?: string;
};

type RendererFn = (
  body: HTMLElement,
  item: PlacedItemRecord,
  ctx: ItemRendererContext,
  descriptor: ResolvedKindDescriptor,
) => void | (() => void);

function escapeHtml(text: string): string {
  return text
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function safeHref(raw: unknown): string {
  const s = String(raw ?? '').trim();
  if (/^(?:https?:|mailto:|data:image\/|data:video\/|data:audio\/|data:application\/pdf|blob:|\/|\.)/i.test(s)) {
    return s;
  }
  return '#';
}

/** Lightweight safe zero-dep markdown-to-HTML serializer for placed markdown items. */
function renderSafeMarkdownHtml(source: string): string {
  const lines = source.replace(/\r\n/g, '\n').split('\n');
  const out: string[] = [];
  let inCode = false;
  let inList = false;

  const formatInline = (line: string): string => {
    let s = escapeHtml(line);
    s = s.replace(/`([^`]+)`/g, '<code>$1</code>');
    s = s.replace(/\*\*([^*]+)\*\*/g, '<strong>$1</strong>');
    s = s.replace(/\*([^*]+)\*/g, '<em>$1</em>');
    s = s.replace(/\[([^\]]+)\]\(([^)]+)\)/g, (_, label: string, url: string) => {
      return `<a href="${escapeHtml(safeHref(url))}" target="_blank" rel="noopener noreferrer">${label}</a>`;
    });
    return s;
  };

  for (const line of lines) {
    if (line.trim().startsWith('```')) {
      if (inList) {
        out.push('</ul>');
        inList = false;
      }
      if (!inCode) {
        out.push('<pre class="sl-md-code"><code>');
        inCode = true;
      } else {
        out.push('</code></pre>');
        inCode = false;
      }
      continue;
    }
    if (inCode) {
      out.push(`${escapeHtml(line)}\n`);
      continue;
    }
    const trimmed = line.trim();
    if (!trimmed) {
      if (inList) {
        out.push('</ul>');
        inList = false;
      }
      continue;
    }
    const heading = /^(#{1,4})\s+(.+)$/.exec(trimmed);
    if (heading) {
      if (inList) {
        out.push('</ul>');
        inList = false;
      }
      const level = heading[1]!.length;
      out.push(`<h${level} class="sl-md-h">${formatInline(heading[2]!)}</h${level}>`);
      continue;
    }
    const bullet = /^[-*]\s+(.+)$/.exec(trimmed);
    if (bullet) {
      if (!inList) {
        out.push('<ul class="sl-md-list">');
        inList = true;
      }
      out.push(`<li>${formatInline(bullet[1]!)}</li>`);
      continue;
    }
    if (trimmed.startsWith('> ')) {
      out.push(`<blockquote class="sl-md-quote">${formatInline(trimmed.slice(2))}</blockquote>`);
      continue;
    }
    if (inList) {
      out.push('</ul>');
      inList = false;
    }
    out.push(`<p class="sl-md-p">${formatInline(trimmed)}</p>`);
  }
  if (inList) out.push('</ul>');
  if (inCode) out.push('</code></pre>');
  return out.join('');
}

const RENDERER_TABLE: Record<string, RendererFn> = {
  image(body, item) {
    const src = safeHref(item.data.src ?? item.data.url ?? item.data.file ?? '');
    const img = document.createElement('img');
    img.className = 'sl-media-image';
    img.src = src;
    img.alt = String(item.data.alt ?? item.title ?? 'Image');
    img.draggable = false;
    body.appendChild(img);
  },

  sticker(body, item) {
    const src = safeHref(item.data.src ?? item.data.data_uri ?? item.data.url ?? item.data.file ?? '');
    const wrap = document.createElement('div');
    wrap.className = 'sl-sticker-wrap';
    const img = document.createElement('img');
    img.className = 'sl-sticker-image';
    img.src = src;
    img.alt = String(item.data.alt ?? item.title ?? 'Sticker');
    img.draggable = false;
    wrap.appendChild(img);
    const memeTop = String(item.data.meme_top ?? '').trim();
    const memeBottom = String(item.data.meme_bottom ?? '').trim();
    if (memeTop) {
      const cap = document.createElement('div');
      cap.className = 'sl-meme-caption is-top';
      cap.textContent = memeTop;
      wrap.appendChild(cap);
    }
    if (memeBottom) {
      const cap = document.createElement('div');
      cap.className = 'sl-meme-caption is-bottom';
      cap.textContent = memeBottom;
      wrap.appendChild(cap);
    }
    body.appendChild(wrap);
  },

  video(body, item) {
    const src = safeHref(item.data.src ?? item.data.url ?? item.data.file ?? '');
    const video = document.createElement('video');
    video.className = 'sl-media-video';
    video.src = src;
    video.controls = true;
    video.playsInline = true;
    video.preload = 'metadata';
    if (item.data.poster) video.poster = safeHref(item.data.poster);
    video.dataset.noDrag = 'true';
    body.appendChild(video);
  },

  audio(body, item) {
    const src = safeHref(item.data.src ?? item.data.url ?? item.data.file ?? '');
    const wrap = document.createElement('div');
    wrap.className = 'sl-media-audio-wrap';
    const audio = document.createElement('audio');
    audio.className = 'sl-media-audio';
    audio.src = src;
    audio.controls = true;
    audio.preload = 'metadata';
    audio.dataset.noDrag = 'true';
    wrap.appendChild(audio);
    body.appendChild(wrap);
  },

  pdf(body, item) {
    const src = safeHref(item.data.src ?? item.data.url ?? item.data.file ?? '');
    const wrap = document.createElement('div');
    wrap.className = 'sl-media-pdf-wrap';
    const frame = document.createElement('iframe');
    frame.className = 'sl-media-pdf';
    frame.src = src;
    frame.title = String(item.title ?? 'PDF Document');
    frame.dataset.noDrag = 'true';
    wrap.appendChild(frame);
    body.appendChild(wrap);
  },

  markdown(body, item) {
    const content = String(item.data.content ?? item.data.markdown ?? item.data.text ?? '');
    const div = document.createElement('div');
    div.className = 'sl-md-body';
    div.innerHTML = renderSafeMarkdownHtml(content);
    div.dataset.noDrag = 'true';
    body.appendChild(div);
  },

  code(body, item) {
    const content = String(item.data.content ?? item.data.code ?? item.data.text ?? '');
    const fileName = String(item.data.filename ?? item.title ?? '');
    const classified = fileName ? classifyFileContent(fileName, String(item.data.mime ?? '')) : null;
    const lang = String(item.data.language ?? classified?.language ?? 'text');

    const wrap = document.createElement('div');
    wrap.className = 'sl-code-wrap';
    wrap.dataset.noDrag = 'true';

    const bar = document.createElement('div');
    bar.className = 'sl-code-bar';
    const badge = document.createElement('span');
    badge.className = 'sl-code-lang';
    badge.textContent = lang;
    const copyBtn = document.createElement('button');
    copyBtn.type = 'button';
    copyBtn.className = 'sl-mini-btn';
    copyBtn.textContent = 'Copy';
    copyBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      navigator.clipboard?.writeText(content).catch(() => {});
      copyBtn.textContent = 'Copied';
      setTimeout(() => {
        copyBtn.textContent = 'Copy';
      }, 1200);
    });
    bar.append(badge, copyBtn);

    const pre = document.createElement('pre');
    pre.className = 'sl-code-pre';
    const code = document.createElement('code');
    code.textContent = content;
    pre.appendChild(code);

    wrap.append(bar, pre);
    body.appendChild(wrap);
  },

  'note-card'(body, item) {
    const div = document.createElement('div');
    div.className = 'sl-note-body';
    div.textContent = String(item.data.text ?? item.data.content ?? '');
    div.dataset.noDrag = 'true';
    body.appendChild(div);
  },

  'link-card'(body, item) {
    const url = String(item.data.url ?? item.data.src ?? item.data.href ?? '');
    const wrap = document.createElement('div');
    wrap.className = 'sl-link-card';
    wrap.dataset.noDrag = 'true';

    let host = url;
    try {
      host = new URL(url).host || url;
    } catch {
      host = url || item.kind;
    }

    const title = document.createElement('div');
    title.className = 'sl-link-title';
    title.textContent = String(item.data.title ?? item.title ?? host);

    const desc = document.createElement('div');
    desc.className = 'sl-link-desc';
    desc.textContent = String(item.data.description ?? item.data.text ?? host);

    wrap.append(title, desc);

    if (url) {
      const anchor = document.createElement('a');
      anchor.className = 'sl-link-anchor';
      anchor.href = safeHref(url);
      anchor.target = '_blank';
      anchor.rel = 'noopener noreferrer';
      anchor.textContent = host;
      wrap.appendChild(anchor);
    }

    body.appendChild(wrap);
  },

  'nested-board'(body, item, ctx) {
    const initialCam: CanvasCamera = (item.data.camera as CanvasCamera | undefined) ?? { ...DEFAULT_CAMERA };
    let nestedCam: CanvasCamera = { ...initialCam };

    const stage = document.createElement('div');
    stage.className = 'sl-nested-board';
    stage.dataset.noDrag = 'true';

    const world = document.createElement('div');
    world.className = 'sl-nested-world';
    const applyCam = () => {
      world.style.transform = cameraTransformCss(nestedCam);
      zoomPill.textContent = `${Math.round(nestedCam.zoom * 100)}%`;
      item.data.camera = { ...nestedCam };
      ctx.onNestedCameraChange?.(item.id, nestedCam);
    };

    const controls = document.createElement('div');
    controls.className = 'sl-nested-controls';
    const zoomPill = document.createElement('span');
    zoomPill.className = 'sl-nested-zoom';
    const resetBtn = document.createElement('button');
    resetBtn.type = 'button';
    resetBtn.className = 'sl-mini-btn';
    resetBtn.textContent = '1:1';
    resetBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      nestedCam = resetCamera();
      applyCam();
    });
    controls.append(zoomPill, resetBtn);

    const childItems = Array.isArray(item.data.items) ? (item.data.items as PlacedItemRecord[]) : [];
    for (const child of childItems) {
      const node = document.createElement('div');
      node.className = 'sl-nested-item';
      node.style.left = `${child.x ?? 16}px`;
      node.style.top = `${child.y ?? 16}px`;
      node.style.width = `${child.width ?? 220}px`;
      node.style.height = `${child.height ?? 140}px`;
      const childBody = document.createElement('div');
      childBody.className = 'sl-nested-item-body';
      renderPlacedItemContent(childBody, child, ctx);
      node.appendChild(childBody);
      world.appendChild(node);
    }

    stage.addEventListener(
      'wheel',
      (e) => {
        e.preventDefault();
        e.stopPropagation();
        const rect = stage.getBoundingClientRect();
        if (e.ctrlKey || e.metaKey) {
          nestedCam = zoomCameraAtPoint(
            nestedCam,
            zoomFactorFromWheelDelta(e.deltaY),
            e.clientX - rect.left,
            e.clientY - rect.top,
          );
        } else {
          nestedCam = panCamera(nestedCam, -e.deltaX, -e.deltaY);
        }
        applyCam();
      },
      { passive: false },
    );

    let panStart: { x: number; y: number } | null = null;
    stage.addEventListener('pointerdown', (e) => {
      if (e.target !== stage && e.target !== world) return;
      e.stopPropagation();
      panStart = { x: e.clientX, y: e.clientY };
      stage.setPointerCapture?.(e.pointerId);
    });
    stage.addEventListener('pointermove', (e) => {
      if (!panStart) return;
      e.stopPropagation();
      nestedCam = panCamera(nestedCam, e.clientX - panStart.x, e.clientY - panStart.y);
      panStart = { x: e.clientX, y: e.clientY };
      applyCam();
    });
    stage.addEventListener('pointerup', () => {
      panStart = null;
    });

    stage.append(world, controls);
    applyCam();
    body.appendChild(stage);
  },

  'a2ui-screen'(body, item, ctx, descriptor) {
    const data = item.data ?? {};
    const explicitLevel = Number(data.level);
    const isLevel1Or3 =
      explicitLevel === 1 ||
      explicitLevel === 3 ||
      typeof data.level3_url === 'string' ||
      typeof data.custom_path === 'string' ||
      (typeof data.tool === 'string' && typeof data.address === 'string');

    const isRealRecipe = (candidate: unknown): boolean => {
      if (Array.isArray(candidate) && candidate.length > 0) {
        return candidate.some(
          (entry) =>
            entry &&
            typeof entry === 'object' &&
            ('createSurface' in (entry as Record<string, unknown>) ||
              'updateComponents' in (entry as Record<string, unknown>) ||
              'updateDataModel' in (entry as Record<string, unknown>) ||
              'deleteSurface' in (entry as Record<string, unknown>) ||
              (entry as Record<string, unknown>).version === 'v0.9'),
        );
      }
      if (candidate && typeof candidate === 'object') {
        const rec = candidate as Record<string, unknown>;
        if (rec.elements && typeof rec.elements === 'object') return true;
        if (typeof rec.decision_id === 'string' || Array.isArray(rec.choices)) return true;
      }
      return false;
    };

    const headRecipe =
      item.version_tree?.versions?.[item.version_tree.headId]?.recipe ??
      (data.version_tree as { versions?: Record<string, { recipe?: unknown }>; headId?: string } | undefined)?.versions?.[
        (data.version_tree as { headId?: string } | undefined)?.headId ?? ''
      ]?.recipe;

    const hasRealScreenPayload =
      isLevel1Or3 ||
      isRealRecipe(data.messages) ||
      isRealRecipe(data.recipe) ||
      isRealRecipe(data.spec) ||
      isRealRecipe(headRecipe);

    if (!hasRealScreenPayload && typeof descriptor?.a2ui_component === 'string' && descriptor.a2ui_component) {
      const surfaceId = `surface:${item.id}`;
      const {
        id: _id,
        component: _comp,
        type: _type,
        recipe: _stubRecipe,
        version_tree: _stubTree,
        level: _stubLevel,
        ...rawProps
      } = data;
      item.version_tree = undefined;
      item.data = {
        ...rawProps,
        level: 2,
        messages: [
          {
            version: 'v0.9',
            createSurface: { surfaceId, catalogId: XDIVE_A2UI_CATALOG_ID },
          },
          {
            version: 'v0.9',
            updateComponents: {
              surfaceId,
              components: [
                {
                  id: 'root',
                  component: descriptor.a2ui_component,
                  ...(item.title && rawProps.title === undefined ? { title: item.title } : {}),
                  ...(item.made_by && rawProps.madeBy === undefined && rawProps.made_by === undefined
                    ? { madeBy: item.made_by }
                    : {}),
                  ...rawProps,
                },
              ],
            },
          },
        ],
      };
    }

    return renderA2uiWidget(body, {
      item,
      actor: ctx.actor,
      decision: ctx.decision,
      onPatch: ctx.onPatchScreen,
      onRevert: ctx.onRevertScreen,
      onImproveRequested: ctx.onImproveRequested,
      onAction: ctx.onScreenAction,
    });
  },

  'slide-frame': (body, item) => {
    const data = item.data ?? {};
    const sourceLayer = String(data.source_layer_path ?? item.layer_path ?? '/');
    const itemsSnap = Array.isArray(data.items_snapshot) ? (data.items_snapshot as PlacedItemRecord[]) : [];
    const bounds = (data.bounds && typeof data.bounds === 'object'
      ? data.bounds
      : { x: 0, y: 0, width: 960, height: 540 }) as { x: number; y: number; width: number; height: number };

    const wrap = document.createElement('div');
    wrap.className = 'sl-slide-frame';
    wrap.dataset.testid = 'slide-frame-body';
    wrap.dataset.sourceLayer = sourceLayer;

    const meta = document.createElement('div');
    meta.className = 'sl-slide-meta';
    meta.textContent = `${sourceLayer} · ${Number(data.item_count ?? itemsSnap.length)} items · ${Number(data.mark_count ?? 0)} marks`;
    wrap.appendChild(meta);

    const stage = document.createElement('div');
    stage.className = 'sl-slide-stage';
    const bw = Math.max(1, Number(bounds.width || 960));
    const bh = Math.max(1, Number(bounds.height || 540));
    for (const child of itemsSnap) {
      const thumb = document.createElement('div');
      thumb.className = 'sl-slide-thumb';
      thumb.style.left = `${Math.max(0, Math.min(92, ((Number(child.x) - Number(bounds.x || 0)) / bw) * 100))}%`;
      thumb.style.top = `${Math.max(0, Math.min(90, ((Number(child.y) - Number(bounds.y || 0)) / bh) * 100))}%`;
      thumb.style.width = `${Math.max(6, Math.min(100, (Number(child.width || 120) / bw) * 100))}%`;
      thumb.style.height = `${Math.max(8, Math.min(100, (Number(child.height || 80) / bh) * 100))}%`;
      thumb.textContent = String(child.title || child.kind);
      stage.appendChild(thumb);
    }
    wrap.appendChild(stage);
    body.appendChild(wrap);
  },
};

const SCREEN_LAYER_KIND_MAP: Record<string, ResolvedKindDescriptor> = Object.fromEntries(
  ((SCREEN_LAYER_KINDS_DATA as { kinds?: ResolvedKindDescriptor[] }).kinds ?? []).map((entry) => [
    entry.kind,
    entry,
  ]),
);

export function resolveScreenOrBoardKind(kind: string): ResolvedKindDescriptor {
  const local = SCREEN_LAYER_KIND_MAP[kind];
  if (local) return local;
  return resolveItemKind(kind) as ResolvedKindDescriptor;
}

/**
 * Render one placed item strictly by looking up its DATA descriptor via
 * `tools/screens/read-data/screen-layer-kinds.json` and
 * `keep-a-space-board/read-data/resolve-item-kind.mjs`.
 */
export function renderPlacedItemContent(
  body: HTMLElement,
  item: PlacedItemRecord,
  ctx: ItemRendererContext,
): { rendererOwner: string; renderer: string; cleanup?: () => void } {
  const descriptor = resolveScreenOrBoardKind(item.kind);
  const rendererFn = RENDERER_TABLE[descriptor.renderer] ?? RENDERER_TABLE['link-card']!;
  body.innerHTML = '';
  const cleanup = rendererFn(body, item, ctx, descriptor);
  return {
    rendererOwner: descriptor.renderer_owner,
    renderer: descriptor.renderer,
    ...(typeof cleanup === 'function' ? { cleanup } : {}),
  };
}
