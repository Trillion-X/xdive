// tools/screens/show/screen-layer-host/toolbar.ts
//
// The drawing bar: your pen, stickers, the people whose things are here, Undo, the bin, More and Done. Everything else opens
// from it, one panel at a time. Pens and colours are rows of data (addressed-marks); new ones are kept as more rows.

import type { MarkStyleRecord, MarkToolRecord } from '../../../addressed-marks/read-data/addressed-marks.ts';
import STARTER_STICKERS_DATA from '../../../place-stickers-and-gifs-on-a-layer/read-data/sticker-catalog.json';
import { readBrush, type Colour } from './brush.ts';
import { paint, pen } from './ink.ts';
import { divider, drawIcon, el, iconButton, wordButton } from './parts.ts';
import type { DrawingPanel, PersonHere, Receiver, StickerCatalogEntry, ToolbarDockEdge, ToolbarPosition } from './types.ts';

export const STARTER_STICKER_CATALOG: readonly StickerCatalogEntry[] = (
  (STARTER_STICKERS_DATA as { stickers?: StickerCatalogEntry[] }).stickers ?? []
);

const WIDTH_NAMES = ['Thin', 'Normal', 'Thick', 'Very thick'];
/** How many colours of your own stand in the bar: the newest ones. */
const OWN = 4;
const FONTS = ['Instrument Sans', 'system-ui', 'Helvetica Neue', 'Avenir Next', 'Futura', 'Georgia', 'Times New Roman', 'Menlo', 'Courier New'];
const STICKER_TABS: ReadonlyArray<[string, string]> = [
  ['gif', 'GIFs'], ['meme', 'Memes'], ['y2k-chrome-3d', 'Y2K 3D'], ['unhinged-meme-stickers', 'Unhinged'],
];
/** How near the screen's edge the bar and its panel come, and how far a hand moves before a press is a drag. */
const EDGE = 8;
const DRAG_FROM = 4;
/** So near an edge your hand means that edge. */
const NEAR = 44;

export interface DrawingBarCallbacks {
  open: (panel: DrawingPanel) => void;
  selectTool: (toolId: string) => void;
  selectStyle: (styleId: string) => void;
  selectWidth: (width: number) => void;
  paper: () => void;
  give: () => void;
  saveStyle: (style: Record<string, unknown>) => void;
  saveTool: (tool: Record<string, unknown>) => void;
  textFont: (fontFamily: string) => void;
  textSize: (fontSize: number) => void;
  dropSticker: (entry: StickerCatalogEntry) => void;
  only: (person: string) => void;
  undo: () => void;
  takeEverythingOff: () => void;
  backToNormal: () => void;
  moved: (position: ToolbarPosition | null, dock: ToolbarDockEdge, committed: boolean) => void;
  done: () => void;
}

export interface DrawingBarState {
  visible: boolean;
  dock: ToolbarDockEdge;
  position: ToolbarPosition | null;
  open: DrawingPanel | null;
  tools: readonly MarkToolRecord[];
  styles: readonly MarkStyleRecord[];
  toolId: string;
  styleId: string;
  width: number;
  /** The widths the pen in your hand comes in. */
  widths: readonly number[];
  /** Sheets of paper that lie there: none, one you can see through, or two. */
  sheets: 0 | 1 | 2;
  /** Who gets what you drew, whether there is something to give, and who has it already. None without the app. */
  give: { to: Receiver | null; can: boolean; handed: { name?: string } | null } | null;
  font: string;
  fontSize: number;
  people: readonly PersonHere[];
  canUndo: boolean;
  hasThings: boolean;
  /** The view was zoomed or moved, so lines aren't where they were drawn. */
  isMoved: boolean;
}

interface FoundSticker {
  id: string;
  title: string;
  kind: string;
  preview_url: string;
  url: string;
  animated?: boolean;
}

function serviceOrigin(): string {
  const { origin } = window.location;
  return /^https?:\/\/(127\.0\.0\.1|localhost)(:\d+)?$/i.test(origin) ? origin : 'http://127.0.0.1:8765';
}

export function resolveStickerAssetUrl(entry: StickerCatalogEntry): string {
  if (entry.url && /^https?:\/\//.test(entry.url)) return entry.url;
  if (entry.asset_url) return entry.asset_url.startsWith('/') ? `${serviceOrigin()}${entry.asset_url}` : entry.asset_url;
  if (entry.file) return `${serviceOrigin()}/api/stickers/asset/${entry.file}`;
  return entry.data_uri ?? '';
}

export function colourOf(style: MarkStyleRecord | undefined): string {
  return style?.stroke ?? `var(${style?.strokeToken ?? '--color-info'})`;
}

const rgbOf = (hex: string): Colour | null => {
  const found = /^#([0-9a-f]{2})([0-9a-f]{2})([0-9a-f]{2})$/i.exec(hex);
  return found ? [parseInt(found[1]!, 16), parseInt(found[2]!, 16), parseInt(found[3]!, 16)] : null;
};

const dabs = new Map<string, string>();

/** A dab of paint as the brush leaves it. */
function dab(colour: string, brush: unknown, width: number, size: number): HTMLElement {
  const rgb = rgbOf(colour);
  const read = readBrush(brush);
  const spot = el('span', 'sl-dab');
  Object.assign(spot.style, { width: `${size}px`, height: `${size}px` });
  if (!rgb || !read) {
    Object.assign(spot.style, { background: colour, width: `${width}px`, height: `${width}px` });
    spot.classList.add('is-plain');
    return spot;
  }
  const key = JSON.stringify([rgb, read, width, size]);
  if (!dabs.has(key)) {
    const canvas = el('canvas', '', { width: size * 2, height: size * 2 });
    // Each colour comes from another part of the paper, so no two dabs are alike.
    const from = (rgb[0] * 7 + rgb[1] * 3 + rgb[2]) % 200;
    const within = { left: from * 2, top: from * 2, width: size * 2, height: size * 2 };
    paint(pen(canvas), {
      key, ways: [[{ x: from + size / 2, y: from + size / 2 }]], width, brush: read, colour: rgb, isClosed: false, rubs: false, shows: 1,
    }, 2, within);
    dabs.set(key, `url("${canvas.toDataURL()}")`);
  }
  spot.style.setProperty('--paint', dabs.get(key)!);
  return spot;
}

/** The brush of a pen, or of the first one that has one. */
const brushOf = (tools: readonly MarkToolRecord[], id?: string): unknown => {
  const has = (row: MarkToolRecord | undefined) => (row?.raw.body as { brush?: unknown } | undefined)?.brush;
  return id ? has(tools.find((row) => row.id === id)) : tools.map(has).find(Boolean);
};

/** The colours in the bar. A row says `in_bar: false` when it is only there for lines from before. */
const paints = (styles: readonly MarkStyleRecord[]): MarkStyleRecord[] => {
  const all = styles.filter((row) => row.raw.in_bar !== false);
  const own = all.filter((row) => row.id.startsWith('style:own:'));
  return all.filter((row) => !own.includes(row) || own.indexOf(row) >= own.length - OWN);
};

export class DrawingBar {
  readonly root = el('div', 'sl-toolbar-shell', { hidden: true, 'aria-hidden': 'true', role: 'toolbar', 'aria-label': 'Drawing', data: { testid: 'mark-toolbar' } });
  private dock: ToolbarDockEdge = 'bottom';
  private at: ToolbarPosition | null = null;
  private made: Partial<Record<'pill' | 'panel', { shows: string; element: HTMLElement | null }>> = {};
  private state: DrawingBarState | null = null;
  /** Corners of the shape you are making; none while you aren't. */
  private corners: number | null = null;
  private stickers = { tab: STICKER_TABS[0]![0], words: '', found: [] as FoundSticker[], asked: 0, isLooking: false };

  constructor(private on: DrawingBarCallbacks) {
    this.root.addEventListener('pointerdown', (e) => this.grab(e));
    this.root.addEventListener('dblclick', (e) => {
      if ((e.target as Element).classList.contains('sl-toolbar-pill')) this.stand('bottom', null, true);
    });
    window.addEventListener('resize', () => this.place());
  }

  /** `panel`: what "More" opened, made elsewhere, and what it shows. */
  render(state: DrawingBarState, panel?: { shows: unknown; make: () => HTMLElement }): void {
    this.state = state;
    [this.dock, this.at] = [state.dock, state.position];
    this.root.hidden = !state.visible;
    this.root.setAttribute('aria-hidden', String(!state.visible));
    if (!state.visible) {
      this.root.replaceChildren();
      [this.made, this.corners] = [{}, null];
      return;
    }
    const { tools, styles, toolId, styleId, width, widths, font, open, people, canUndo, hasThings, isMoved, sheets, give } = state;
    this.keep('pill', { tools, styles, toolId, styleId, width, open, people, canUndo, hasThings, isMoved, sheets, give, dock: this.dock }, () => this.pill(state));
    if (open === 'pens') this.keep('panel', { open, tools, styleId, toolId, width, widths, font, corners: this.corners }, () => this.pens(state));
    else if (open === 'stickers') this.keep('panel', { open, tab: this.stickers.tab }, () => this.stickerPanel());
    else this.keep('panel', { open, shows: panel?.shows }, () => panel?.make() ?? null);
    this.place();
  }

  /** Makes a part again only when what it shows changed, so nothing goes from under a hand or a word being typed. */
  private keep(part: 'pill' | 'panel', shows: unknown, make: () => HTMLElement | null): void {
    const was = this.made[part];
    const now = JSON.stringify(shows);
    if (was?.shows === now) return;
    const focused = was?.element?.contains(document.activeElement) ? (document.activeElement as HTMLElement).dataset.testid : undefined;
    const element = make();
    if (was?.element && element) was.element.replaceWith(element);
    else if (element) {
      element.classList.add('is-new');
      this.root.append(element);
    } else was?.element?.remove();
    this.made[part] = { shows: now, element };
    if (focused) element?.querySelector<HTMLElement>(`[data-testid="${focused}"]`)?.focus();
  }

  private again(): void {
    if (this.state) this.render(this.state);
  }

  // The bar

  private pill(state: DrawingBarState): HTMLElement {
    const tool = state.tools.find((row) => row.id === state.toolId) ?? state.tools[0];
    const own = el('input', '', { type: 'color', value: '#ff1d1d', 'aria-label': 'Your own colour' });
    own.addEventListener('change', () => this.on.saveStyle({
      id: `style:own:${own.value.slice(1)}`, label: own.value, stroke: own.value, stroke_width: state.width, glow: false, order: 100,
    }));
    return el(
      'div', 'sl-toolbar-pill', {},
      iconButton(drawIcon(tool?.icon ?? 'Pencil'), 'Pens', () => this.on.open('pens'), { on: state.open === 'pens', data: { testid: 'open-pens' } }),
      el(
        'div', 'sl-paints', { role: 'group', 'aria-label': 'Colours' },
        ...paints(state.styles).map((row) => {
          const paint = iconButton(dab(colourOf(row), brushOf(state.tools), 19, 26), row.label ?? row.id, () => this.on.selectStyle(row.id), { on: row.id === state.styleId, data: { styleId: row.id } });
          paint.classList.add('is-paint');
          return paint;
        }),
        el('label', 'sl-tool-btn is-paint', { title: 'Your own colour' }, drawIcon('Plus'), own),
      ),
      divider(),
      iconButton('Paper', ['Paper', 'One more sheet', 'Paper away'][state.sheets]!, this.on.paper, { on: state.sheets > 0, data: { testid: 'paper-button', sheets: String(state.sheets) } }),
      iconButton('Sticker', 'Stickers', () => this.openStickers(), { on: state.open === 'stickers', data: { testid: 'open-stickers' } }),
      ...(state.people.length > 0 ? [divider(), ...state.people.map((person) => this.face(person)), divider()] : []),
      iconButton('Undo', 'Undo', this.on.undo, { disabled: !state.canUndo, data: { testid: 'mark-undo' } }),
      iconButton('Trash', 'Take everything off', this.on.takeEverythingOff, { disabled: !state.hasThings, data: { testid: 'mark-clear' } }),
      state.isMoved && wordButton('Back to normal', this.on.backToNormal, { data: { testid: 'back-to-normal' } }),
      iconButton('More', 'More', () => this.on.open('more'), {
        on: state.open !== null && state.open !== 'pens' && state.open !== 'stickers', data: { testid: 'open-more' },
      }),
      wordButton('Done', this.on.done, { data: { testid: 'toolbar-done' } }),
      state.give && this.giveButton(state.give),
    );
  }

  /** Only appears once there is something drawn to send, with plain English wording. */
  private giveButton({ to, can, handed }: NonNullable<DrawingBarState['give']>): HTMLElement | null {
    if (!can && !handed) return null;
    const words = handed?.name ? `Sent to ${handed.name}` : handed ? 'Sending…' : to?.name ? `Send to ${to.name}` : 'Send drawing';
    const isReady = can && !handed;
    const give = wordButton(words, this.on.give, {
      // Given away, the button itself says who has it. A hint would stay behind when the pen goes away under your pointer.
      main: isReady, disabled: !isReady, title: handed ? '' : to ? `Send your drawing to ${to.name}` : 'Send your drawing', data: { testid: 'give-drawing' },
    });
    give.classList.add('sl-give');
    if (to?.face) give.prepend(el('img', '', { src: to.face, alt: to.name, draggable: false }));
    return give;
  }

  private face(person: PersonHere): HTMLElement {
    return el(
      'button', `sl-face${person.shown ? '' : ' is-away'}`,
      { type: 'button', title: person.name, 'aria-label': `Only ${person.name}`, onclick: () => this.on.only(person.id), data: { testid: 'only-person', person: person.id } },
      el('img', '', { src: person.face, alt: '', draggable: false }),
    );
  }

  // Pens and how thick they are

  private pens(state: DrawingBarState): HTMLElement {
    const tool = state.tools.find((row) => row.id === state.toolId) ?? state.tools[0];
    const colour = colourOf(state.styles.find((row) => row.id === state.styleId));
    const most = Math.max(...state.widths);
    return el(
      'div', 'sl-panel', { data: { testid: 'pens-panel' } },
      el(
        'div', 'sl-panel-row', { role: 'group', 'aria-label': 'Pens' },
        ...state.tools.map((row) => iconButton(row.icon ?? 'Pencil', row.label ?? row.id, () => this.on.selectTool(row.id), { on: row.id === tool?.id, data: { toolId: row.id } })),
        iconButton('AddShape', 'Your own shape', () => {
          this.corners = this.corners === null ? 6 : null;
          this.again();
        }, { on: this.corners !== null, data: { testid: 'own-shape' } }),
      ),
      this.corners !== null && this.shapeRow(this.corners),
      tool?.mode === 'text' ? this.textRow(state) : tool?.mode !== 'select-move' && el(
        'div', 'sl-panel-row', { role: 'group', 'aria-label': 'How thick' },
        ...state.widths.map((width, index) => {
          // As big as it draws, as long as it fits.
          const wide = most > 28 ? 5 + (width / most) * 21 : width;
          const button = iconButton(dab(colour, brushOf(state.tools, tool?.id), wide, 30), WIDTH_NAMES[index] ?? `${width}`, () => this.on.selectWidth(width), { on: width === state.width, data: { strokeWidth: String(width) } });
          button.classList.add('is-size');
          return button;
        }),
      ),
    );
  }

  private shapeRow(corners: number): HTMLElement {
    const number = el('span', 'sl-number', {}, `${corners} corners`);
    const slider = el('input', 'sl-range', { type: 'range', min: '3', max: '36', value: String(corners), 'aria-label': 'How many corners' });
    slider.addEventListener('input', () => {
      number.textContent = `${slider.value} corners`;
    });
    return el('div', 'sl-panel-row', { data: { testid: 'own-shape-row' } }, slider, number, wordButton('Add', () => {
      const sides = Number(slider.value);
      this.corners = null;
      this.on.saveTool({
        id: `tool:own:${sides}`, label: `${sides} corners`, icon: 'Hexagon', order: 50,
        body: { coordinate_set: { closed: true }, mapper: { kind: 'polygon', sides, closed: true, inscribed: true } },
      });
    }));
  }

  private textRow(state: DrawingBarState): HTMLElement {
    const fonts = FONTS.includes(state.font) ? FONTS : [state.font, ...FONTS];
    const list = el('select', 'sl-select', { 'aria-label': 'Font' }, ...fonts.map((font) => el('option', '', { value: font, selected: font === state.font }, font)), el('option', '', { value: '' }, 'Another…'));
    list.addEventListener('change', () => {
      if (list.value) return this.on.textFont(list.value);
      const other = el('input', 'sl-mini-input', { type: 'text', 'aria-label': 'Name of the font' });
      other.addEventListener('change', () => other.value.trim() && this.on.textFont(other.value.trim()));
      list.replaceWith(other);
      other.focus();
    });
    const number = el('span', 'sl-number', {}, String(state.fontSize));
    const size = el('input', 'sl-range', { type: 'range', min: '8', max: '300', value: String(state.fontSize), 'aria-label': 'How big' });
    size.addEventListener('input', () => {
      number.textContent = size.value;
      this.on.textSize(Number(size.value));
    });
    return el('div', 'sl-panel-row', { data: { testid: 'text-tool-controls' } }, list, size, number);
  }

  // Stickers

  private openStickers(): void {
    if (this.state?.open !== 'stickers') this.look();
    this.on.open('stickers');
  }

  private stickerPanel(): HTMLElement {
    const search = el('input', 'sl-mini-input', { type: 'search', placeholder: 'Search', 'aria-label': 'Search stickers', value: this.stickers.words, data: { testid: 'search-stickers' } });
    search.addEventListener('input', () => {
      this.stickers.words = search.value;
      this.look(250);
    });
    return el(
      'div', 'sl-panel is-wide', { data: { testid: 'stickers-panel' } },
      search,
      el('div', 'sl-panel-row', { role: 'group' }, ...STICKER_TABS.map(([id, name]) => wordButton(name, () => {
        this.stickers.tab = id;
        this.look();
        this.again();
      }, { on: id === this.stickers.tab, data: { stickerTab: id } }))),
      el('div', 'sl-sticker-grid', { data: { testid: 'stickers' } }, ...this.stickerTiles()),
    );
  }

  private stickerTiles(): HTMLElement[] {
    const { tab, words, found, isLooking } = this.stickers;
    const isFound = tab === 'gif' || tab === 'meme';
    if (isFound && isLooking) return [];
    const entries = isFound
      ? found.map((item): [StickerCatalogEntry, string] => [{
          id: item.id, slug: item.id, label: item.title, category: item.kind, media_kind: item.kind, animated: Boolean(item.animated),
          url: item.url || item.preview_url, default_size: { width: 200, height: 168 },
        }, item.preview_url || item.url])
      : STARTER_STICKER_CATALOG
          .filter((entry) => (entry.pack_id || entry.category) === tab)
          .filter((entry) => `${entry.label} ${entry.slug} ${(entry.tags ?? []).join(' ')}`.toLowerCase().includes(words.trim().toLowerCase()))
          .map((entry): [StickerCatalogEntry, string] => [entry, resolveStickerAssetUrl(entry)]);
    return entries.map(([entry, picture]) => el(
      'button', 'sl-sticker-tile',
      { type: 'button', title: entry.label, 'aria-label': entry.label, onclick: () => this.on.dropSticker(entry), data: { stickerId: entry.id } },
      el('img', '', { src: picture, alt: '', loading: 'lazy', draggable: false }),
    ));
  }

  /** GIFs and memes come from the service. Only the pictures change when they arrive, never the field you type in. */
  private look(after = 0): void {
    const { tab } = this.stickers;
    const asked = ++this.stickers.asked;
    const show = () => this.root.querySelector('[data-testid="stickers"]')?.replaceChildren(...this.stickerTiles());
    if (tab !== 'gif' && tab !== 'meme') return show();
    window.setTimeout(async () => {
      if (asked !== this.stickers.asked) return;
      this.stickers.isLooking = true;
      const words = this.stickers.words.trim();
      const what = words ? `search?q=${encodeURIComponent(words)}&` : 'trending?';
      const found = await fetch(`${serviceOrigin()}/api/stickers/${what}kind=${tab}&limit=24`).then((answer) => (answer.ok ? answer.json() : null)).catch(() => null);
      if (asked !== this.stickers.asked) return;
      Object.assign(this.stickers, { isLooking: false, found: Array.isArray(found?.items) ? found.items : [] });
      show();
    }, after);
  }

  // Where it stands

  /** The bar moves with your hand from anywhere on it. Pushed against an edge it stands there. */
  private grab(e: PointerEvent): void {
    e.stopPropagation();
    if (e.button || !(e.target as Element).closest('.sl-toolbar-pill')) return;
    const was = this.root.getBoundingClientRect();
    const hold = { x: (e.clientX - was.left) / (was.width || 1), y: (e.clientY - was.top) / (was.height || 1) };
    let isMoving = false;
    const move = (to: PointerEvent) => {
      if (to.pointerId !== e.pointerId) return;
      if (!isMoving && Math.hypot(to.clientX - e.clientX, to.clientY - e.clientY) < DRAG_FROM) return;
      if (!isMoving) this.stand('floating', { x: was.left, y: was.top }, false);  // a bar that stood upright lies down
      isMoving = true;
      const now = this.root.getBoundingClientRect();
      this.stand('floating', { x: to.clientX - hold.x * now.width, y: to.clientY - hold.y * now.height }, false);
    };
    const end = (up: PointerEvent) => {
      if (up.pointerId !== e.pointerId) return;
      window.removeEventListener('pointermove', move);
      window.removeEventListener('pointerup', end);
      window.removeEventListener('pointercancel', end);
      if (!isMoving) return;
      // The press that moved the bar isn't a press on the button under it.
      const swallow = (click: Event) => click.stopPropagation();
      window.addEventListener('click', swallow, true);
      window.setTimeout(() => window.removeEventListener('click', swallow, true));
      const edge = this.edge(up);
      this.stand(edge ?? 'floating', edge ? null : this.at, true);
    };
    window.addEventListener('pointermove', move);
    window.addEventListener('pointerup', end);
    window.addEventListener('pointercancel', end);
  }

  /** The edge your hand brought it to. The bar is wide, so where it ends says nothing. */
  private edge({ clientX: x, clientY: y }: PointerEvent): Exclude<ToolbarDockEdge, 'floating'> | null {
    const [far, edge] = ([[window.innerHeight - y, 'bottom'], [y, 'top'], [x, 'left'], [window.innerWidth - x, 'right']] as const).reduce((a, b) => (b[0] < a[0] ? b : a));
    return far <= NEAR ? edge : null;
  }

  private room(): ToolbarPosition {
    const { width, height } = this.root.getBoundingClientRect();
    return { x: Math.max(EDGE, window.innerWidth - width - EDGE), y: Math.max(EDGE, window.innerHeight - height - EDGE) };
  }

  private stand(dock: ToolbarDockEdge, at: ToolbarPosition | null, committed: boolean): void {
    [this.dock, this.at] = [dock, at];
    this.place();
    this.on.moved(this.at, dock, committed);
  }

  private place(): void {
    this.root.dataset.dock = this.dock;
    if (this.dock === 'floating' && this.at) {
      const most = this.room();
      this.at = { x: Math.round(Math.min(most.x, Math.max(EDGE, this.at.x))), y: Math.round(Math.min(most.y, Math.max(EDGE, this.at.y))) };
      this.root.style.setProperty('--sl-toolbar-x', `${this.at.x}px`);
      this.root.style.setProperty('--sl-toolbar-y', `${this.at.y}px`);
    }
    this.placePanel();
  }

  /** The open panel stands on the side of the bar that has room, all of it on the screen. */
  private placePanel(): void {
    const panel = this.made.panel?.element;
    const bar = this.root.getBoundingClientRect();
    this.root.dataset.opens = { left: 'right', right: 'left', top: 'down', bottom: 'up', floating: bar.top > window.innerHeight / 2 ? 'up' : 'down' }[this.dock];
    if (!panel) return;
    panel.style.translate = '';
    const box = panel.getBoundingClientRect();
    const inside = (from: number, size: number, all: number) => Math.min(Math.max(from, EDGE), Math.max(EDGE, all - size - EDGE)) - from;
    panel.style.translate = `${inside(box.left, box.width, window.innerWidth)}px ${inside(box.top, box.height, window.innerHeight)}px`;
  }
}
