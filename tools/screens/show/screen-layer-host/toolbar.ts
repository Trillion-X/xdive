// tools/screens/show/screen-layer-host/toolbar.ts
//
// Dockable/draggable DATA-driven MarkToolbar backed by addressed-marks records
// and styled strictly with tools/screen-look tokens.
// Zero hardcoded tool/shape/color lists: tools come from MarkToolRecord rows,
// styles come from MarkStyleRecord rows, custom colors and custom N-gon polygons
// save live as canonical DATA records.

import type {
  MarkStyleRecord,
  MarkToolRecord,
} from '../../../addressed-marks/read-data/addressed-marks.ts';
import STARTER_STICKERS_DATA from '../../../place-stickers-and-gifs-on-a-layer/read-data/sticker-catalog.json';
import { getCurrentOverlayTheme } from './theme.ts';
import type { PointerStyleMode, StickerCatalogEntry, ToolbarDockEdge, ToolbarPosition } from './types.ts';

export const STARTER_STICKER_CATALOG: readonly StickerCatalogEntry[] = (
  (STARTER_STICKERS_DATA as { stickers?: StickerCatalogEntry[] }).stickers ?? []
);

const STROKE_WIDTH_CHOICES = [2, 3, 6, 12] as const;
const VIEWPORT_MARGIN = 8;

const SYSTEM_FONTS = [
  'Instrument Sans',
  'system-ui',
  'SF Pro Display',
  'Helvetica Neue',
  'Georgia',
  'Times New Roman',
  'Menlo',
  'Courier New',
  'Futura',
  'Avenir Next',
];

const SVG_NS = 'http://www.w3.org/2000/svg';

type SvgElementSpec =
  | { tag: 'path'; d: string }
  | { tag: 'line'; x1: string; y1: string; x2: string; y2: string }
  | { tag: 'rect'; x: string; y: string; width: string; height: string; rx?: string }
  | { tag: 'circle'; cx: string; cy: string; r: string };

const SVG_ICON_SPECS: Record<string, readonly SvgElementSpec[]> = {
  Pencil: [
    { tag: 'path', d: 'M17 3a2.85 2.85 0 1 1 4 4L7.5 20.5 2 22l1.5-5.5Z' },
    { tag: 'path', d: 'M15 5l4 4' },
  ],
  Minus: [
    { tag: 'line', x1: '5', y1: '19', x2: '19', y2: '5' },
  ],
  ArrowUpRight: [
    { tag: 'line', x1: '6', y1: '18', x2: '18', y2: '6' },
    { tag: 'path', d: 'M9 6h9v9' },
  ],
  Square: [
    { tag: 'rect', x: '4', y: '5', width: '16', height: '14', rx: '2' },
  ],
  Circle: [
    { tag: 'circle', cx: '12', cy: '12', r: '8' },
  ],
  Highlighter: [
    { tag: 'path', d: 'M9 11l-6 6v3h9l3-3' },
    { tag: 'path', d: 'M22 12l-4.6 4.6a2 2 0 0 1-2.8 0l-5.2-5.2a2 2 0 0 1 0-2.8L14 4' },
  ],
  Type: [
    { tag: 'path', d: 'M5 6V4h14v2' },
    { tag: 'line', x1: '12', y1: '4', x2: '12', y2: '20' },
    { tag: 'line', x1: '9', y1: '20', x2: '15', y2: '20' },
  ],
  MousePointer2: [
    { tag: 'path', d: 'M5 4l6.5 16 2.3-6.2L20 11.5Z' },
  ],
  Eraser: [
    { tag: 'path', d: 'M7 20h12' },
    { tag: 'path', d: 'M5.5 13.5L13 6a2.12 2.12 0 0 1 3 0l3.5 3.5a2.12 2.12 0 0 1 0 3L12 20H7.5l-2-2a2.12 2.12 0 0 1 0-3Z' },
    { tag: 'path', d: 'M10 9l5.5 5.5' },
  ],
  Hexagon: [
    { tag: 'path', d: 'M12 3l7.5 4.33v8.66L12 20.33 4.5 16V7.33Z' },
  ],
  DockCycle: [
    { tag: 'rect', x: '3', y: '4', width: '18', height: '16', rx: '2.5' },
    { tag: 'line', x1: '3', y1: '15', x2: '21', y2: '15' },
  ],
  AddShape: [
    { tag: 'path', d: 'M10.5 3.5L17 7.25v3.25' },
    { tag: 'path', d: 'M10.5 3.5L4 7.25v7.5l6.5 3.75 2.5-1.44' },
    { tag: 'line', x1: '17.5', y1: '13.5', x2: '17.5', y2: '20.5' },
    { tag: 'line', x1: '14', y1: '17', x2: '21', y2: '17' },
  ],
  AddColor: [
    { tag: 'circle', cx: '10', cy: '11', r: '6' },
    { tag: 'line', x1: '17.5', y1: '13.5', x2: '17.5', y2: '20.5' },
    { tag: 'line', x1: '14', y1: '17', x2: '21', y2: '17' },
  ],
  Undo: [
    { tag: 'path', d: 'M9 14L4 9l5-5' },
    { tag: 'path', d: 'M4 9h10.5a5.5 5.5 0 0 1 0 11H11' },
  ],
  Clear: [
    { tag: 'line', x1: '18', y1: '6', x2: '6', y2: '18' },
    { tag: 'line', x1: '6', y1: '6', x2: '18', y2: '18' },
  ],
  Sticker: [
    { tag: 'path', d: 'M15.5 3H5a2 2 0 0 0-2 2v14c0 1.1.9 2 2 2h14a2 2 0 0 0 2-2V8.5L15.5 3Z' },
    { tag: 'path', d: 'M14 3v4a2 2 0 0 0 2 2h4' },
    { tag: 'circle', cx: '9', cy: '11', r: '1' },
    { tag: 'circle', cx: '14', cy: '11', r: '1' },
    { tag: 'path', d: 'M9 15c.9 1 2 1.5 3 1.5s2.1-.5 3-1.5' },
  ],
  StretchyArm: [
    { tag: 'path', d: 'M3 17c4 0 5-6 9-6h7' },
    { tag: 'path', d: 'M16 8l3 3-3 3' },
    { tag: 'circle', cx: '4', cy: '17', r: '1.5' },
  ],
};

function createToolbarSvgIcon(name: string, size = 15): SVGSVGElement | null {
  const specs = SVG_ICON_SPECS[name];
  if (!specs) return null;
  const svg = document.createElementNS(SVG_NS, 'svg');
  svg.setAttribute('width', String(size));
  svg.setAttribute('height', String(size));
  svg.setAttribute('viewBox', '0 0 24 24');
  svg.setAttribute('fill', 'none');
  svg.setAttribute('stroke', 'currentColor');
  svg.setAttribute('stroke-width', '1.5');
  svg.setAttribute('stroke-linecap', 'round');
  svg.setAttribute('stroke-linejoin', 'round');
  svg.setAttribute('aria-hidden', 'true');
  for (const spec of specs) {
    const el = document.createElementNS(SVG_NS, spec.tag);
    for (const [k, v] of Object.entries(spec)) {
      if (k !== 'tag' && v !== undefined) el.setAttribute(k, v);
    }
    svg.appendChild(el);
  }
  return svg;
}

export interface ToolbarCallbacks {
  onSelectTool: (toolId: string) => void;
  onSelectStyle: (styleId: string) => void;
  onSelectWidth: (width: number) => void;
  onSaveStyle: (style: { id: string; label: string; stroke: string; stroke_width: number; glow: false; order: number }) => void;
  onSaveTool: (tool: { id: string; label: string; icon: string; order: number; body: Record<string, unknown> }) => void;
  onTextFontChange: (fontFamily: string) => void;
  onTextSizeChange: (fontSize: number) => void;
  onPositionChange: (pos: ToolbarPosition | null, dock: ToolbarDockEdge, committed: boolean) => void;
  onUndo: () => void;
  onClearAll: () => void;
  onDropStarterSticker?: (entry: StickerCatalogEntry) => void;
  onTogglePointerStyle?: () => void;
  onDone: () => void;
}

export interface ToolbarRenderState {
  visible: boolean;
  dock: ToolbarDockEdge;
  position: ToolbarPosition | null;
  tools: readonly MarkToolRecord[];
  styles: readonly MarkStyleRecord[];
  selectedToolId: string;
  selectedStyleId: string;
  strokeWidth: number;
  textFontFamily: string;
  textFontSize: number;
  pointerStyle?: PointerStyleMode;
}

function createGripIcon(): SVGSVGElement {
  const svg = document.createElementNS(SVG_NS, 'svg');
  svg.setAttribute('width', '10');
  svg.setAttribute('height', '14');
  svg.setAttribute('viewBox', '0 0 10 14');
  svg.setAttribute('aria-hidden', 'true');
  const coords: Array<[number, number]> = [
    [3, 2.5],
    [7, 2.5],
    [3, 7],
    [7, 7],
    [3, 11.5],
    [7, 11.5],
  ];
  for (const [cx, cy] of coords) {
    const circle = document.createElementNS(SVG_NS, 'circle');
    circle.setAttribute('cx', String(cx));
    circle.setAttribute('cy', String(cy));
    circle.setAttribute('r', '1.15');
    circle.setAttribute('fill', 'currentColor');
    svg.appendChild(circle);
  }
  return svg;
}

export type StickerPickerTab = 'gif' | 'meme' | 'y2k-chrome-3d' | 'unhinged-meme-stickers';

interface RemoteMediaResult {
  id: string;
  title: string;
  kind: string;
  preview_url: string;
  url: string;
  width?: number;
  height?: number;
  provider?: string;
  animated?: boolean;
}

function resolveDaemonOrigin(): string {
  if (typeof window !== 'undefined' && window.location && /^https?:\/\/(127\.0\.0\.1|localhost)(:\d+)?$/i.test(window.location.origin)) {
    return window.location.origin;
  }
  return 'http://127.0.0.1:8765';
}

export function resolveStickerAssetUrl(entry: StickerCatalogEntry): string {
  if (entry.url && (entry.url.startsWith('http://') || entry.url.startsWith('https://'))) {
    return entry.url;
  }
  if (entry.asset_url) {
    return entry.asset_url.startsWith('/') ? `${resolveDaemonOrigin()}${entry.asset_url}` : entry.asset_url;
  }
  if (entry.file) {
    return `${resolveDaemonOrigin()}/api/stickers/asset/${entry.file}`;
  }
  return entry.data_uri ?? '';
}

export class ScreenLayerToolbar {
  readonly root: HTMLDivElement;
  private dock: ToolbarDockEdge = 'bottom';
  private floatPos: ToolbarPosition | null = null;
  private colorPopoverOpen = false;
  private shapePopoverOpen = false;
  private stickerPopoverOpen = false;
  private stickerTab: StickerPickerTab = 'gif';
  private stickerQuery = '';
  private stickerRemoteItems: RemoteMediaResult[] = [];
  private stickerLoading = false;
  private stickerDebounce: ReturnType<typeof setTimeout> | null = null;
  private stickerFetchSeq = 0;
  private draftColor: string | null = null;
  private draftColorLabel = '';
  private draftSides = 6;
  private callbacks: ToolbarCallbacks;
  private lastState: ToolbarRenderState | null = null;

  constructor(callbacks: ToolbarCallbacks) {
    this.callbacks = callbacks;
    this.root = document.createElement('div');
    this.root.className = 'sl-toolbar-shell';
    this.root.dataset.testid = 'mark-toolbar';
    this.root.dataset.noDrag = 'true';
    this.root.hidden = true;
    this.root.setAttribute('aria-hidden', 'true');

    // Never let toolbar clicks/drags leak to the underlying drawing viewport.
    this.root.addEventListener('pointerdown', (e) => {
      e.stopPropagation();
    });

    if (typeof window !== 'undefined') {
      window.addEventListener('resize', () => {
        if (this.dock === 'floating' && this.floatPos) {
          this.floatPos = this.clampPosition(this.floatPos.x, this.floatPos.y);
          this.applyPlacement();
          this.callbacks.onPositionChange({ ...this.floatPos }, 'floating', false);
        }
      });
    }
  }

  private defaultAccentColor(): string {
    return getCurrentOverlayTheme().palette['--accent-primary'] || '#ff1d1d';
  }

  private styleSwatchColor(style: MarkStyleRecord): string {
    if (style.stroke) return style.stroke;
    if (style.strokeToken) return `var(${style.strokeToken})`;
    return 'var(--color-info)';
  }

  private clampPosition(x: number, y: number): ToolbarPosition {
    const vw = typeof window !== 'undefined' && window.innerWidth > 0 ? window.innerWidth : 1280;
    const vh = typeof window !== 'undefined' && window.innerHeight > 0 ? window.innerHeight : 800;
    const rect = this.root.getBoundingClientRect();
    const width = rect.width > 0 ? rect.width : 420;
    const height = rect.height > 0 ? rect.height : 48;
    const maxX = Math.max(VIEWPORT_MARGIN, vw - width - VIEWPORT_MARGIN);
    const maxY = Math.max(VIEWPORT_MARGIN, vh - height - VIEWPORT_MARGIN);
    return {
      x: Math.round(Math.min(maxX, Math.max(VIEWPORT_MARGIN, x))),
      y: Math.round(Math.min(maxY, Math.max(VIEWPORT_MARGIN, y))),
    };
  }

  private applyPlacement(): void {
    this.root.dataset.dock = this.dock;
    if (this.dock === 'floating' && this.floatPos) {
      const clamped = this.clampPosition(this.floatPos.x, this.floatPos.y);
      this.floatPos = clamped;
      this.root.style.setProperty('--sl-toolbar-x', `${clamped.x}px`);
      this.root.style.setProperty('--sl-toolbar-y', `${clamped.y}px`);
      this.root.dataset.toolbarX = String(clamped.x);
      this.root.dataset.toolbarY = String(clamped.y);
    } else {
      this.root.style.removeProperty('--sl-toolbar-x');
      this.root.style.removeProperty('--sl-toolbar-y');
      delete this.root.dataset.toolbarX;
      delete this.root.dataset.toolbarY;
    }
  }

  render(state: ToolbarRenderState): void {
    this.lastState = state;
    this.dock = state.dock;
    this.floatPos = state.position ? { ...state.position } : null;
    this.root.hidden = !state.visible;
    this.root.setAttribute('aria-hidden', state.visible ? 'false' : 'true');
    this.root.innerHTML = '';
    if (!state.visible) {
      this.colorPopoverOpen = false;
      this.shapePopoverOpen = false;
      this.stickerPopoverOpen = false;
      return;
    }

    const activeTool = state.tools.find((t) => t.id === state.selectedToolId) ?? state.tools[0];

    // Optional Text tool options bar (direct raw text: font family + size slider up to 300px)
    if (activeTool?.mode === 'text') {
      const textBar = document.createElement('div');
      textBar.className = 'sl-text-bar';
      textBar.dataset.testid = 'text-tool-controls';

      const fontSelect = document.createElement('select');
      fontSelect.className = 'sl-select';
      fontSelect.setAttribute('aria-label', 'Font family');
      const fonts = SYSTEM_FONTS.includes(state.textFontFamily)
        ? SYSTEM_FONTS
        : [state.textFontFamily, ...SYSTEM_FONTS];
      for (const fam of fonts) {
        const opt = document.createElement('option');
        opt.value = fam;
        opt.textContent = fam;
        if (fam === state.textFontFamily) opt.selected = true;
        fontSelect.appendChild(opt);
      }
      fontSelect.addEventListener('change', () => this.callbacks.onTextFontChange(fontSelect.value));

      const customFontInput = document.createElement('input');
      customFontInput.type = 'text';
      customFontInput.className = 'sl-mini-input';
      customFontInput.placeholder = 'Any installed font…';
      customFontInput.value = state.textFontFamily;
      customFontInput.setAttribute('aria-label', 'Custom font family');
      customFontInput.addEventListener('change', () => {
        const val = customFontInput.value.trim();
        if (val) this.callbacks.onTextFontChange(val);
      });

      const sizeSlider = document.createElement('input');
      sizeSlider.type = 'range';
      sizeSlider.min = '8';
      sizeSlider.max = '300';
      sizeSlider.value = String(state.textFontSize);
      sizeSlider.className = 'sl-range';
      sizeSlider.setAttribute('aria-label', 'Font size');

      const sizeLabel = document.createElement('span');
      sizeLabel.className = 'sl-size-readout';
      sizeLabel.textContent = `${state.textFontSize}px`;

      sizeSlider.addEventListener('input', () => {
        const px = Math.max(8, Math.min(300, Number(sizeSlider.value) || 28));
        sizeLabel.textContent = `${px}px`;
        this.callbacks.onTextSizeChange(px);
      });

      textBar.append(fontSelect, customFontInput, sizeSlider, sizeLabel);
      this.root.appendChild(textBar);
    }

    // Popover: Save Custom Color as DATA MarkStyleRecord
    if (this.colorPopoverOpen) {
      const pop = document.createElement('div');
      pop.className = 'sl-popover';
      pop.dataset.testid = 'custom-color-popover';

      const colorInput = document.createElement('input');
      colorInput.type = 'color';
      colorInput.value = this.draftColor ?? this.defaultAccentColor();
      colorInput.className = 'sl-color-input';
      colorInput.addEventListener('input', () => {
        this.draftColor = colorInput.value;
      });

      const labelInput = document.createElement('input');
      labelInput.type = 'text';
      labelInput.className = 'sl-mini-input';
      labelInput.placeholder = 'Color label (optional)';
      labelInput.value = this.draftColorLabel;
      labelInput.addEventListener('input', () => {
        this.draftColorLabel = labelInput.value;
      });

      const saveBtn = document.createElement('button');
      saveBtn.type = 'button';
      saveBtn.className = 'sl-action-btn is-primary';
      saveBtn.textContent = 'Save color';
      saveBtn.addEventListener('click', () => {
        const hex = this.draftColor ?? this.defaultAccentColor();
        const id = `style:custom:${hex.replace('#', '')}:${Date.now().toString(36)}`;
        this.callbacks.onSaveStyle({
          id,
          label: this.draftColorLabel.trim() || hex,
          stroke: hex,
          stroke_width: state.strokeWidth,
          glow: false,
          order: 100,
        });
        this.colorPopoverOpen = false;
        this.draftColorLabel = '';
        if (this.lastState) this.render(this.lastState);
      });

      pop.append(colorInput, labelInput, saveBtn);
      this.root.appendChild(pop);
    }

    // Popover: Save Custom N-gon Polygon as DATA MarkToolRecord
    if (this.shapePopoverOpen) {
      const pop = document.createElement('div');
      pop.className = 'sl-popover';
      pop.dataset.testid = 'custom-shape-popover';

      const sidesReadout = document.createElement('span');
      sidesReadout.className = 'sl-size-readout';
      sidesReadout.textContent = `${this.draftSides}-gon`;

      const slider = document.createElement('input');
      slider.type = 'range';
      slider.min = '3';
      slider.max = '36';
      slider.value = String(this.draftSides);
      slider.className = 'sl-range';
      slider.addEventListener('input', () => {
        this.draftSides = Math.max(3, Math.min(36, Math.round(Number(slider.value) || 6)));
        sidesReadout.textContent = `${this.draftSides}-gon`;
      });

      const saveBtn = document.createElement('button');
      saveBtn.type = 'button';
      saveBtn.className = 'sl-action-btn is-primary';
      saveBtn.textContent = 'Save shape';
      saveBtn.addEventListener('click', () => {
        const sides = this.draftSides;
        this.callbacks.onSaveTool({
          id: `tool:custom:${sides}gon:${Date.now().toString(36)}`,
          label: `${sides}-gon`,
          icon: 'Hexagon',
          order: 50,
          body: {
            coordinate_set: { closed: true },
            mapper: { kind: 'polygon', sides, closed: true, inscribed: true },
          },
        });
        this.shapePopoverOpen = false;
        if (this.lastState) this.render(this.lastState);
      });

      pop.append(sidesReadout, slider, saveBtn);
      this.root.appendChild(pop);
    }

    // Popover: 4-Tab Viral Stickers, Live Animated GIFs & Memes Picker
    if (this.stickerPopoverOpen) {
      const pop = document.createElement('div');
      pop.className = 'sl-popover sl-sticker-popover';
      pop.dataset.testid = 'starter-stickers-popover';

      // 4-tab bar: GIFs | Memes | Y2K 3D | Unhinged
      const tabsRow = document.createElement('div');
      tabsRow.className = 'sl-sticker-tabs';
      const tabSpecs: Array<{ id: StickerPickerTab; label: string }> = [
        { id: 'gif', label: 'GIFs' },
        { id: 'meme', label: 'Memes' },
        { id: 'y2k-chrome-3d', label: 'Y2K 3D' },
        { id: 'unhinged-meme-stickers', label: 'Unhinged' },
      ];
      for (const tab of tabSpecs) {
        const tb = document.createElement('button');
        tb.type = 'button';
        tb.className = `sl-sticker-tab${this.stickerTab === tab.id ? ' is-active' : ''}`;
        tb.dataset.stickerTab = tab.id;
        tb.textContent = tab.label;
        tb.addEventListener('click', () => {
          this.stickerTab = tab.id;
          if (tab.id === 'gif' || tab.id === 'meme') {
            this.fetchRemoteStickerTab();
          } else if (this.lastState) {
            this.render(this.lastState);
          }
        });
        tabsRow.appendChild(tb);
      }
      pop.appendChild(tabsRow);

      // Search input
      const searchInput = document.createElement('input');
      searchInput.type = 'search';
      searchInput.className = 'sl-sticker-search';
      searchInput.placeholder = 'Search GIFs, memes, stickers...';
      searchInput.value = this.stickerQuery;
      searchInput.setAttribute('aria-label', 'Search GIFs, memes, stickers');
      searchInput.addEventListener('input', () => {
        this.stickerQuery = searchInput.value;
        if (this.stickerDebounce) clearTimeout(this.stickerDebounce);
        this.stickerDebounce = setTimeout(() => {
          if (this.stickerTab === 'gif' || this.stickerTab === 'meme') {
            this.fetchRemoteStickerTab();
          } else if (this.lastState) {
            this.render(this.lastState);
          }
        }, 250);
      });
      pop.appendChild(searchInput);

      const gridWrap = document.createElement('div');
      gridWrap.className = 'sl-sticker-scroll';
      const grid = document.createElement('div');
      grid.className = 'sl-sticker-grid';

      if (this.stickerTab === 'gif' || this.stickerTab === 'meme') {
        if (this.stickerLoading && this.stickerRemoteItems.length === 0) {
          const loading = document.createElement('div');
          loading.className = 'sl-sticker-hint';
          loading.textContent = `Loading ${this.stickerTab === 'gif' ? 'animated GIFs' : 'viral memes'}...`;
          gridWrap.appendChild(loading);
        } else {
          for (const item of this.stickerRemoteItems) {
            const tile = document.createElement('button');
            tile.type = 'button';
            tile.className = 'sl-sticker-tile is-media';
            tile.title = `Drop "${item.title}"`;
            tile.setAttribute('aria-label', `Drop ${item.title}`);

            const img = document.createElement('img');
            img.className = 'sl-sticker-thumb is-media';
            img.src = item.preview_url || item.url;
            img.alt = item.title;
            img.loading = 'lazy';
            img.draggable = false;

            const lbl = document.createElement('span');
            lbl.className = 'sl-sticker-label';
            lbl.textContent = item.title;

            tile.append(img, lbl);
            tile.addEventListener('click', () => {
              const targetUrl = item.url || item.preview_url;
              const entry: StickerCatalogEntry = {
                id: item.id,
                slug: item.id,
                label: item.title,
                category: item.kind,
                media_kind: item.kind,
                animated: Boolean(item.animated),
                mime: item.animated ? 'image/gif' : 'image/jpeg',
                url: targetUrl,
                default_size: { width: 200, height: 168 },
              };
              this.callbacks.onDropStarterSticker?.(entry);
              this.stickerPopoverOpen = false;
              if (this.lastState) this.render(this.lastState);
            });
            grid.appendChild(tile);
          }
          gridWrap.appendChild(grid);
        }
      } else {
        const q = this.stickerQuery.trim().toLowerCase();
        const filtered = STARTER_STICKER_CATALOG.filter((e) => {
          const pid = e.pack_id || e.category;
          if (pid !== this.stickerTab) return false;
          if (!q) return true;
          const hay = `${e.label} ${e.slug} ${(e.tags ?? []).join(' ')}`.toLowerCase();
          return hay.includes(q);
        });
        for (const entry of filtered) {
          const tile = document.createElement('button');
          tile.type = 'button';
          tile.className = 'sl-sticker-tile';
          tile.dataset.stickerId = entry.id;
          tile.title = `Drop "${entry.label}"`;
          tile.setAttribute('aria-label', `Drop ${entry.label}`);

          const img = document.createElement('img');
          img.className = 'sl-sticker-thumb';
          img.src = resolveStickerAssetUrl(entry);
          img.alt = entry.label;
          img.loading = 'lazy';
          img.draggable = false;

          const lbl = document.createElement('span');
          lbl.className = 'sl-sticker-label';
          lbl.textContent = entry.label;

          tile.append(img, lbl);
          tile.addEventListener('click', () => {
            this.callbacks.onDropStarterSticker?.(entry);
            this.stickerPopoverOpen = false;
            if (this.lastState) this.render(this.lastState);
          });
          grid.appendChild(tile);
        }
        gridWrap.appendChild(grid);
      }
      pop.appendChild(gridWrap);

      const hint = document.createElement('div');
      hint.className = 'sl-sticker-hint';
      hint.textContent = '1-click drop · drag any .gif/.png/.webp · or press ⌘V';
      pop.appendChild(hint);

      this.root.appendChild(pop);
    }

    // Main pill bar
    const pill = document.createElement('div');
    pill.className = 'sl-toolbar-pill';

    // Tactile drag handle for smooth viewport-clamped floating movement
    const grip = document.createElement('button');
    grip.type = 'button';
    grip.className = 'sl-grip';
    grip.dataset.testid = 'toolbar-drag-handle';
    grip.title = 'Drag toolbar (double-click to dock bottom)';
    grip.setAttribute('aria-label', 'Drag drawing toolbar');
    grip.appendChild(createGripIcon());

    grip.addEventListener('dblclick', (e) => {
      e.preventDefault();
      e.stopPropagation();
      this.dock = 'bottom';
      this.floatPos = null;
      this.applyPlacement();
      this.callbacks.onPositionChange(null, 'bottom', true);
    });

    grip.addEventListener('pointerdown', (e) => {
      if (e.button !== 0 && e.button !== undefined) return;
      e.preventDefault();
      e.stopPropagation();

      const rect = this.root.getBoundingClientRect();
      const startLeft = rect.width > 0 ? rect.left : (this.floatPos?.x ?? 120);
      const startTop = rect.height > 0 ? rect.top : (this.floatPos?.y ?? 120);

      this.dock = 'floating';
      this.floatPos = this.clampPosition(startLeft, startTop);
      this.applyPlacement();
      this.callbacks.onPositionChange({ ...this.floatPos }, 'floating', false);
      grip.classList.add('is-dragging');

      const pointerId = e.pointerId;
      try {
        if (pointerId != null) grip.setPointerCapture?.(pointerId);
      } catch {
        // Synthetic PointerEvents may not support capture
      }

      const startX = e.clientX ?? 0;
      const startY = e.clientY ?? 0;
      const baseX = this.floatPos.x;
      const baseY = this.floatPos.y;
      let finished = false;

      const updatePos = (clientX: number, clientY: number) => {
        const next = this.clampPosition(baseX + (clientX - startX), baseY + (clientY - startY));
        this.floatPos = next;
        this.applyPlacement();
        this.callbacks.onPositionChange({ ...next }, 'floating', false);
      };

      const onMove = (ev: PointerEvent) => {
        if (pointerId != null && ev.pointerId != null && ev.pointerId !== pointerId) return;
        updatePos(ev.clientX ?? startX, ev.clientY ?? startY);
      };

      const finish = (ev?: PointerEvent) => {
        if (finished) return;
        if (ev && pointerId != null && ev.pointerId != null && ev.pointerId !== pointerId) return;
        finished = true;
        grip.classList.remove('is-dragging');
        try {
          if (pointerId != null) grip.releasePointerCapture?.(pointerId);
        } catch {
          // ignore
        }
        grip.removeEventListener('pointermove', onMove);
        grip.removeEventListener('pointerup', finish);
        grip.removeEventListener('pointercancel', finish);
        window.removeEventListener('pointermove', onMove);
        window.removeEventListener('pointerup', finish);
        window.removeEventListener('pointercancel', finish);
        if (ev && typeof ev.clientX === 'number' && typeof ev.clientY === 'number') {
          updatePos(ev.clientX, ev.clientY);
        }
        if (this.floatPos) {
          this.callbacks.onPositionChange({ ...this.floatPos }, 'floating', true);
        }
      };

      grip.addEventListener('pointermove', onMove);
      grip.addEventListener('pointerup', finish);
      grip.addEventListener('pointercancel', finish);
      window.addEventListener('pointermove', onMove);
      window.addEventListener('pointerup', finish);
      window.addEventListener('pointercancel', finish);
    });
    pill.appendChild(grip);

    // Scrollable main tool strip so trailing actions (Undo / Clear / Done) never clip off-screen
    const strip = document.createElement('div');
    strip.className = 'sl-toolbar-scroll';

    // Dock cycle button
    const dockBtn = document.createElement('button');
    dockBtn.type = 'button';
    dockBtn.className = 'sl-tool-btn';
    dockBtn.dataset.testid = 'toolbar-dock-cycle';
    dockBtn.title = 'Cycle dock edge';
    dockBtn.setAttribute('aria-label', 'Cycle dock edge');
    const dockSvg = createToolbarSvgIcon('DockCycle');
    if (dockSvg) dockBtn.appendChild(dockSvg);
    dockBtn.addEventListener('click', () => {
      const order: Array<'bottom' | 'left' | 'top' | 'right'> = ['bottom', 'left', 'top', 'right'];
      const curIdx = order.indexOf(this.dock as 'bottom');
      this.dock = order[(curIdx + 1) % order.length]!;
      this.floatPos = null;
      this.applyPlacement();
      this.callbacks.onPositionChange(null, this.dock, true);
    });
    strip.appendChild(dockBtn);

    strip.appendChild(this.divider());

    // DATA-driven tools
    for (const tool of state.tools) {
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = `sl-tool-btn${tool.id === activeTool?.id ? ' is-active' : ''}`;
      btn.dataset.toolId = tool.id;
      btn.title = tool.label ?? tool.id;
      btn.setAttribute('aria-label', tool.label ?? tool.id);
      const svgIcon = createToolbarSvgIcon(tool.icon ?? '');
      if (svgIcon) {
        btn.appendChild(svgIcon);
      } else {
        const mono = document.createElement('span');
        mono.className = 'sl-tool-monogram';
        mono.textContent = (tool.label ?? tool.id).replace(/[^a-zA-Z0-9]/g, '').slice(0, 2).toUpperCase() || 'T';
        btn.appendChild(mono);
      }
      btn.addEventListener('click', () => this.callbacks.onSelectTool(tool.id));
      strip.appendChild(btn);
    }

    // Add custom N-gon shape trigger
    const addShapeBtn = document.createElement('button');
    addShapeBtn.type = 'button';
    addShapeBtn.className = `sl-tool-btn${this.shapePopoverOpen ? ' is-active' : ''}`;
    addShapeBtn.dataset.testid = 'open-shape-menu';
    addShapeBtn.title = 'Add custom N-gon shape';
    addShapeBtn.setAttribute('aria-label', 'Add custom N-gon shape');
    const addShapeSvg = createToolbarSvgIcon('AddShape');
    if (addShapeSvg) addShapeBtn.appendChild(addShapeSvg);
    addShapeBtn.addEventListener('click', () => {
      this.shapePopoverOpen = !this.shapePopoverOpen;
      this.colorPopoverOpen = false;
      if (this.lastState) this.render(this.lastState);
    });
    strip.appendChild(addShapeBtn);

    strip.appendChild(this.divider());

    // Stroke widths [2, 3, 6, 12]
    for (const width of STROKE_WIDTH_CHOICES) {
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = `sl-tool-btn${state.strokeWidth === width ? ' is-active' : ''}`;
      btn.dataset.strokeWidth = String(width);
      btn.title = `Stroke ${width}px`;
      btn.setAttribute('aria-label', `Stroke ${width}px`);
      const dot = document.createElement('span');
      dot.className = 'sl-width-dot';
      const px = Math.min(12, Math.max(4, width));
      dot.style.width = `${px}px`;
      dot.style.height = `${px}px`;
      btn.appendChild(dot);
      btn.addEventListener('click', () => this.callbacks.onSelectWidth(width));
      strip.appendChild(btn);
    }

    strip.appendChild(this.divider());

    // DATA-driven style swatches
    for (const style of state.styles) {
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = `sl-swatch-btn${style.id === state.selectedStyleId ? ' is-active' : ''}`;
      btn.dataset.styleId = style.id;
      btn.title = style.label ?? style.id;
      btn.setAttribute('aria-label', style.label ?? style.id);
      const dot = document.createElement('span');
      dot.className = 'sl-swatch-dot';
      dot.style.background = this.styleSwatchColor(style);
      if (style.strokeOpacity !== undefined && style.strokeOpacity < 1) {
        dot.style.opacity = String(style.strokeOpacity);
      }
      btn.appendChild(dot);
      btn.addEventListener('click', () => this.callbacks.onSelectStyle(style.id));
      strip.appendChild(btn);
    }

    // Add custom color/style trigger
    const addColorBtn = document.createElement('button');
    addColorBtn.type = 'button';
    addColorBtn.className = `sl-tool-btn${this.colorPopoverOpen ? ' is-active' : ''}`;
    addColorBtn.dataset.testid = 'open-color-menu';
    addColorBtn.title = 'Save custom color style';
    addColorBtn.setAttribute('aria-label', 'Save custom color style');
    const addColorSvg = createToolbarSvgIcon('AddColor');
    if (addColorSvg) addColorBtn.appendChild(addColorSvg);
    addColorBtn.addEventListener('click', () => {
      this.colorPopoverOpen = !this.colorPopoverOpen;
      this.shapePopoverOpen = false;
      this.stickerPopoverOpen = false;
      if (this.lastState) this.render(this.lastState);
    });
    strip.appendChild(addColorBtn);

    strip.appendChild(this.divider());

    // 1-Click Viral Stickers, GIFs & Memes trigger
    const stickerBtn = document.createElement('button');
    stickerBtn.type = 'button';
    stickerBtn.className = `sl-tool-btn${this.stickerPopoverOpen ? ' is-active' : ''}`;
    stickerBtn.dataset.testid = 'open-sticker-menu';
    stickerBtn.title = 'GIFs, Memes & Stickers (1-click drop, drag .gif/.png/.webp, or ⌘V)';
    stickerBtn.setAttribute('aria-label', 'GIFs, Memes & Stickers');
    const stickerSvg = createToolbarSvgIcon('Sticker');
    if (stickerSvg) stickerBtn.appendChild(stickerSvg);
    stickerBtn.addEventListener('click', () => {
      this.stickerPopoverOpen = !this.stickerPopoverOpen;
      this.colorPopoverOpen = false;
      this.shapePopoverOpen = false;
      if (this.stickerPopoverOpen && (this.stickerTab === 'gif' || this.stickerTab === 'meme')) {
        this.fetchRemoteStickerTab();
      } else if (this.lastState) {
        this.render(this.lastState);
      }
    });
    strip.appendChild(stickerBtn);

    pill.appendChild(strip);

    // Pinned trailing actions: Undo, Clear, Done (never clipped)
    const actions = document.createElement('div');
    actions.className = 'sl-toolbar-actions';

    actions.appendChild(this.divider());

    // Undo (append-only hide_refs)
    const undoBtn = document.createElement('button');
    undoBtn.type = 'button';
    undoBtn.className = 'sl-tool-btn';
    undoBtn.dataset.testid = 'mark-undo';
    undoBtn.title = 'Undo last mark (append-only)';
    undoBtn.setAttribute('aria-label', 'Undo last mark');
    const undoSvg = createToolbarSvgIcon('Undo');
    if (undoSvg) undoBtn.appendChild(undoSvg);
    undoBtn.addEventListener('click', () => this.callbacks.onUndo());
    actions.appendChild(undoBtn);

    // Clear All (append-only hide_refs)
    const clearBtn = document.createElement('button');
    clearBtn.type = 'button';
    clearBtn.className = 'sl-tool-btn';
    clearBtn.dataset.testid = 'mark-clear';
    clearBtn.title = 'Clear visible marks';
    clearBtn.setAttribute('aria-label', 'Clear visible marks');
    const clearSvg = createToolbarSvgIcon('Clear');
    if (clearSvg) clearBtn.appendChild(clearSvg);
    clearBtn.addEventListener('click', () => this.callbacks.onClearAll());
    actions.appendChild(clearBtn);

    // Done button
    const doneBtn = document.createElement('button');
    doneBtn.type = 'button';
    doneBtn.className = 'sl-action-btn sl-toolbar-done';
    doneBtn.dataset.testid = 'toolbar-done';
    doneBtn.textContent = 'Done';
    doneBtn.addEventListener('click', () => this.callbacks.onDone());
    actions.appendChild(doneBtn);

    pill.appendChild(actions);

    this.root.appendChild(pill);
    this.applyPlacement();
  }

  private fetchRemoteStickerTab(): void {
    const kind = this.stickerTab === 'meme' ? 'meme' : 'gif';
    const q = this.stickerQuery.trim();
    const seq = ++this.stickerFetchSeq;
    this.stickerLoading = true;
    if (this.lastState) this.render(this.lastState);

    const origin = resolveDaemonOrigin();
    const url = q
      ? `${origin}/api/stickers/search?q=${encodeURIComponent(q)}&kind=${kind}&limit=24`
      : `${origin}/api/stickers/trending?kind=${kind}&limit=24`;
    fetch(url)
      .then((res) => (res.ok ? res.json() : null))
      .then((data) => {
        if (seq !== this.stickerFetchSeq) return;
        this.stickerLoading = false;
        this.stickerRemoteItems = Array.isArray(data?.items) ? data.items : [];
        if (this.lastState) this.render(this.lastState);
      })
      .catch(() => {
        if (seq !== this.stickerFetchSeq) return;
        this.stickerLoading = false;
        if (this.lastState) this.render(this.lastState);
      });
  }

  private divider(): HTMLSpanElement {
    const d = document.createElement('span');
    d.className = 'sl-divider';
    return d;
  }
}
