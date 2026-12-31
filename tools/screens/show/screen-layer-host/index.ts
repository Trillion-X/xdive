// tools/screens/show/screen-layer-host/index.ts
//
// Composable Interactive Screen-Layer Host composing all 5 orthogonal owners:
//   1. addressed-marks       -> DATA-driven ink/shape/text/arrow/select-move/erase
//   2. graph-canvas          -> Infinite pan/zoom CanvasCamera + nested sub-canvas frames
//   3. keep-a-space-board    -> Placed items resolved strictly via item-kinds.json DATA descriptors
//   4. show-any-file-as-itself -> Media/PDF/Audio/Markdown/Code/Note/Link renderers
//   5. screens + build-a-screen-from-patches + screen-look -> Interactive A2UI widgets,
//      inline "Improve this" + append-only RFC 6902 version history/Revert, canonical tokens,
//      per-layer opacity / multi-select / merge / view-all / look_ref inheritance, and session replay.
//
// ZERO global OS hooks, ZERO osascript, ZERO hardcoded shape/kind switches,
// ZERO artificial glow by default, ZERO left-click-deletes.

import startingMarks from '../../../addressed-marks/starting-marks.json';
import audioProfiles from '../../../keep-a-space-board/read-data/audio-profiles.json';
import spaceLayerPolicy from '../../../share-cursors-between-people-and-computers/read-data/space-layer-policy.json';
import {
  computeHeadSegments,
  mapPointsForTool,
  materializeMarkRecords,
  readMarkOperationRecords,
  readMarkStyles,
  readMarkTools,
  toolEmitsClosedSet,
  toolErases,
  toolHeadSpec,
  type MarkCoordinatePoint,
  type MarkMaterial,
  type MarkMaterialPath,
  type MarkOperationRecord,
  type MarkStyleRecord,
  type MarkTarget,
  type MarkToolRecord,
} from '../../../addressed-marks/read-data/addressed-marks.ts';
import {
  inkOpacity,
  inkGoneAt,
  type InkFade,
} from '../../../addressed-marks/read-data/ink-fade.ts';
import {
  cameraTransformCss,
  panCamera,
  screenToWorld,
  zoomCameraAtPoint,
  zoomFactorFromWheelDelta,
} from '../../../graph-canvas/show/camera-math.ts';
import type { CanvasCamera } from '../../../graph-canvas/show/types.ts';
import { resolveItemKind } from '../../../keep-a-space-board/read-data/resolve-item-kind.mjs';
import {
  applyChildPatch,
  revertToVersion,
} from '../../../build-a-screen-from-patches/read-data/recipe-versions.mjs';
import {
  applyLayerLookToElement,
  applyScreenLookTheme,
  detectPreferredOverlayLook,
  getCurrentOverlayTheme,
  registerScreenLook,
} from './theme.ts';
import { waitingForAnswer } from './a2ui-catalog.tsx';
import { ensureItemVersionTree } from './a2ui-renderer.ts';
import { brush, ear, rubber, setLoudness } from './sounds/index.ts';
import type { Sounds } from './sound.ts';
import { readBrush, type Colour, type Touch } from './brush.ts';
import { Drawings } from './drawings.ts';
import { bounds, turn, type Turn } from './motion.ts';
import { DrawingHand, awayFrom, type Line } from './hand.ts';
import { Ink, type Stroke } from './ink.ts';
import { renderPlacedItemContent, resolveScreenOrBoardKind } from './renderers.ts';
import { DrawingBar, STARTER_STICKER_CATALOG, colourOf, resolveStickerAssetUrl } from './toolbar.ts';
import { layersPanel, morePanel, replayPanel, type LayersShown, type PanelCallbacks } from './panels.ts';
import { LiveBridgeTransport } from './bridge.ts';
import { el, iconButton, onDrag, onInterruption, penPointer, wordButton } from './parts.ts';
import { felt, inkOf, inPaintOrder, penOf, travel } from './ribbon.ts';
import { areaShare, isArea, panel, penBody, type PenFrame } from './pen.ts';
import { Steps } from './steps.ts';
import { playFeel, wakeFeelSound, type FeelTone } from '../../../ui/show/feel/play-feel';
import type {
  ActorCursorRecord,
  AudioLogEntry,
  Box,
  BridgeEvent,
  BridgeEventListener,
  ClutterBudgetPolicy,
  ClutterMetrics,
  DrawingPanel,
  Given,
  ItemCommentRecord,
  ItemCropSpec,
  ItemFadePolicy,
  ItemLinkRecord,
  ItemReactionSummary,
  KillSwitchState,
  LayerRecord,
  MadeThing,
  LowVisionState,
  OwnScreen,
  PlacedItemRecord,
  PointerStyleMode,
  ReactionBurstEvent,
  ReadAloudState,
  RecipeVersionNode,
  RecipeVersionTree,
  ReplayState,
  ScreenLayerFilterState,
  ScreenLayerState,
  SessionSnapshotRecord,
  SingleFocusState,
  SpatialAudioParams,
  SpeechFocusState,
  SpotlightState,
  ToolbarDockEdge,
  ToolbarPosition,
  XdiveLayerBridge,
} from './types.ts';

const SVG_NS = 'http://www.w3.org/2000/svg';
type InkEdit = { color?: string; width?: number; content?: string; group?: string | null };
const PRESSED = '.sl-toolbar-shell, .sl-inline-text-editor, .sl-item-header, .sl-item-resize, button, a, input, textarea, select, [contenteditable="true"]';
/** Nobody answers a question they can hardly see. */
const HARDLY_SEEN = 0.5;
const WAITING_MIN_WIDTH = 280;
const WAITING_MIN_HEIGHT = 200;
const TOOLBAR_STORAGE_KEY = 'sl:toolbar-placement:v1';
/** The pen you had in your hand last, and each pen's colour and width. */
const HAND_KEY = 'sl:hand:v1';
/** So long nobody zooms before the lines are painted sharp again. */
const RESTS = 140;

function uid(prefix: string): string {
  return `${prefix}:${Date.now().toString(36)}:${Math.random().toString(36).slice(2, 8)}`;
}

function clampOpacity(value: unknown, fallback = 1): number {
  const num = Number(value);
  if (!Number.isFinite(num)) return fallback;
  return Math.max(0, Math.min(1, Math.round(num * 1000) / 1000));
}

function pointsToSvgD(points: readonly MarkCoordinatePoint[], closed?: boolean): string {
  return points
    .map((pt, idx) => `${idx === 0 ? 'M' : 'L'} ${(pt.values[0] ?? 0).toFixed(2)} ${(pt.values[1] ?? 0).toFixed(2)}`)
    .join(' ')
    .concat(closed ? ' Z' : '');
}

const boxes = new WeakMap<MarkMaterialPath, Box>();
let measure: CanvasRenderingContext2D | undefined;
const layouts = new WeakMap<MarkMaterialPath, {rows: string[], width: number, height: number, step: number}>();

/** The same line breaks for picking, showing and giving someone a picture. */
function layout(path: MarkMaterialPath) {
  const known = layouts.get(path);
  if (known) return known;
  const text = path.text!;
  if (text.step) return {rows:[text.content],width:24,height:24,step:24};
  const size = text.fontSize ?? path.style?.fontSize ?? (text.box ? 14 : 28);
  const step = size * 1.25;
  const limit = text.box ? Math.min(text.maxWidth ?? 264,264)-22 : text.maxWidth ?? Infinity;
  const canvas = measure ??= document.createElement('canvas').getContext('2d')!;
  canvas.font = (text.fontWeight ?? 500) + ' ' + size + 'px system-ui';
  const width = (line: string) => canvas.measureText(line).width;
  const rows: string[] = [];
  for (const paragraph of text.content.split('\n')) {
    if (width(paragraph) <= limit) { rows.push(paragraph); continue }
    let line = '';
    for (const word of paragraph.split(/(\s+)/u)) {
      if (width(line + word) > limit && line.trim()) { rows.push(line.trimEnd()); line = '' }
      for (const letter of word) {
        if (line && width(line + letter) > limit) { rows.push(line); line = '' }
        if (line || letter.trim()) line += letter;
      }
    }
    if (line) rows.push(line);
  }
  const result = {rows, width: Math.max(size, ...rows.map(width)), height: step * rows.length, step};
  if (text.box) {
    result.width = Math.min(264,text.maxWidth ?? result.width+22);
    result.height = Math.max(30,text.height ?? Math.min(4,rows.length)*step+14);
    const count = Math.min(4,Math.max(1,Math.round((result.height-14)/step)));
    if (rows.length>count) {
      rows.length=count;
      const last=Array.from(rows[count-1]!);
      while (last.length && width(last.join('')+'…')>limit) last.pop();
      rows[count-1]=last.join('')+'…';
    }
    result.step=(result.height-14)/rows.length;
  }
  layouts.set(path, result);
  return result;
}

/** The least box around a line, or around words, about as wide as they are. */
function boxOf(path: MarkMaterialPath): Box {
  const known = boxes.get(path);
  if (known) return known;
  let [left, top, right, bottom] = [Infinity, Infinity, -Infinity, -Infinity];
  for (const { values: [x = 0, y = 0] } of path.coordinateSet.points) {
    [left, top, right, bottom] = [Math.min(left, x), Math.min(top, y), Math.max(right, x), Math.max(bottom, y)];
  }
  const words = path.text && layout(path);
  const pad = isArea(path) ? 0 : 1;
  let box: Box = [left, top, right - left + (words?.width ?? pad), bottom - top + (words?.height ?? pad)];
  if (words && (path.scale || path.rotationDeg)) {
    const pose:Turn={origin:[left,top],scale:path.scale ?? 1,angle:path.rotationDeg ?? 0};
    box=bounds([0,words.width].flatMap(dx=>[0,words.height].map((dy):Box=>[...turn([left+dx,top+dy],pose),0,0])));
  }
  boxes.set(path, box);
  return box;
}

/** Words and highlights keep their original layout as they turn about their first point. */
function localBox(path:MarkMaterialPath, target:SVGGElement | CanvasRenderingContext2D):Box {
  if (!path.scale && !path.rotationDeg) return boxOf(path);
  const {points}=path.coordinateSet;
  const [x=0,y=0]=points[0]!.values;
  const scale=path.scale ?? 1, angle=path.rotationDeg ?? 0;
  if (target instanceof SVGGElement) {
    target.setAttribute('transform','translate('+x+' '+y+') rotate('+angle+') scale('+scale+') translate('+(-x)+' '+(-y)+')');
  } else {
    target.translate(x,y);
    target.rotate(angle*Math.PI/180);
    target.scale(scale,scale);
    target.translate(-x,-y);
  }
  if (path.text) {
    const {width,height}=layout(path);
    return [x,y,width,height];
  }
  const side=(i:number)=>Math.hypot(points[i]!.values[0]!-x,points[i]!.values[1]!-y)/scale;
  return [x,y,side(1),side(3)];
}

/** What a line's row says beyond its points: the brush, the sheet it's on, and whether it rubs. */
const bodyOf = (path: MarkMaterialPath) => path.operation.body.raw as { brush?: unknown; on?: string; rubs?: boolean };

/** What a pen's row says about its line. A shape has none of it: it's drawn with the pen you had last. */
const penRow = (tool: MarkToolRecord | undefined) => (tool?.raw.body ?? {}) as { brush?: unknown; sound?: unknown; widths?: number[]; width?: number };
const isPen = (tool: MarkToolRecord): boolean => !tool.mode && (tool.mapper?.kind ?? 'passthrough') === 'passthrough';

/** A shape has only its corners. For the brush the way between them has points, too, so that it stays straight and the corners stay sharp. */
function along(points: readonly MarkCoordinatePoint[], closed: boolean | undefined, step: number): Touch[] {
  const ends = closed ? [...points, points[0]!] : points;
  const way: Touch[] = [];
  for (let index = 1; index < ends.length; index += 1) {
    const [[ax = 0, ay = 0], [bx = 0, by = 0]] = [ends[index - 1]!.values, ends[index]!.values];
    const many = Math.max(1, Math.ceil(Math.hypot(bx - ax, by - ay) / step));
    for (let one = 0; one < many; one += 1) way.push({ x: ax + (bx - ax) * (one / many), y: ay + (by - ay) * (one / many) });
  }
  const [x = 0, y = 0] = ends.at(-1)!.values;
  return [...way, { x, y }];
}

interface Hand {
  pen?: string;
  /** For each pen, by its id. */
  has: Record<string, { style?: string; width?: number }>;
}

function lastHand(): Hand {
  try {
    const { pen, has } = JSON.parse(window.localStorage.getItem(HAND_KEY) ?? '{}') as Partial<Hand>;
    return { pen: typeof pen === 'string' ? pen : undefined, has: has && typeof has === 'object' ? has : {} };
  } catch {
    return { has: {} };
  }
}

const meet = (a: Box, b: Box): boolean => a[0] < b[0] + b[2] && b[0] < a[0] + a[2] && a[1] < b[1] + b[3] && b[1] < a[1] + a[3];

function around(points: readonly MarkCoordinatePoint[], more: number): Box {
  const [xs, ys] = [points.map(({ values }) => values[0] ?? 0), points.map(({ values }) => values[1] ?? 0)];
  const [left, top] = [Math.min(...xs) - more, Math.min(...ys) - more];
  return [left, top, Math.max(...xs) + more - left, Math.max(...ys) + more - top];
}

/** A drawing and a page are things on the layer, but they aren't cards. */
const isCard = (item: PlacedItemRecord): boolean => item.kind !== 'drawing' && item.kind !== 'page';

function loadPersistedToolbarPlacement(): { dock: ToolbarDockEdge; position: ToolbarPosition | null } {
  try {
    if (typeof window === 'undefined' || !window.localStorage) {
      return { dock: 'bottom', position: null };
    }
    const raw = window.localStorage.getItem(TOOLBAR_STORAGE_KEY);
    if (!raw) return { dock: 'bottom', position: null };
    const parsed = JSON.parse(raw) as { dock?: unknown; position?: { x?: unknown; y?: unknown } | null };
    const validDocks: ToolbarDockEdge[] = ['bottom', 'top', 'left', 'right', 'floating'];
    const dock = validDocks.includes(parsed.dock as ToolbarDockEdge)
      ? (parsed.dock as ToolbarDockEdge)
      : 'bottom';
    if (
      dock === 'floating' &&
      parsed.position &&
      typeof parsed.position.x === 'number' &&
      typeof parsed.position.y === 'number' &&
      Number.isFinite(parsed.position.x) &&
      Number.isFinite(parsed.position.y)
    ) {
      return { dock: 'floating', position: { x: parsed.position.x, y: parsed.position.y } };
    }
    return { dock: dock === 'floating' ? 'bottom' : dock, position: null };
  } catch {
    return { dock: 'bottom', position: null };
  }
}

function persistToolbarPlacement(dock: ToolbarDockEdge, position: ToolbarPosition | null): void {
  try {
    if (typeof window === 'undefined' || !window.localStorage) return;
    window.localStorage.setItem(TOOLBAR_STORAGE_KEY, JSON.stringify({ dock, position }));
  } catch {
    // Storage unavailable in sandboxed iframe/WebView
  }
}

function emptyReplayState(): ReplayState {
  return {
    active: false,
    sessionId: null,
    playing: false,
    atIndex: 0,
    totalEvents: 0,
    positionRatio: 1,
    atMs: 0,
    durationMs: 0,
  };
}

export class ScreenLayerHostApp {
  private state: ScreenLayerState;
  private listeners = new Set<BridgeEventListener>();
  private transport: LiveBridgeTransport;

  private rootEl: HTMLDivElement;
  private viewportEl: HTMLDivElement;
  private worldEl: HTMLDivElement;
  private marksSvgEl: SVGSVGElement;
  private linksSvgEl: SVGSVGElement;
  private cursorsSvgEl: SVGSVGElement;
  private itemsLayerEl: HTMLDivElement;
  private burstLayerEl: HTMLDivElement;
  private singleFocusHudEl: HTMLDivElement;
  private readAloudBarEl: HTMLDivElement;
  private draftGroupEl: SVGGElement;
  private lastPointerClient: { x: number; y: number } | null = null;
  private audioLog: AudioLogEntry[] = [];
  private unwakeFeelSound: (() => void) | null = null;
  private toolbar: DrawingBar;
  private panels: PanelCallbacks;
  private penTip?: { key: string; pointer: string };
  /** Puts the words you are typing on the screen. */
  private finishText: (() => void) | null = null;
  /** The screen under this page. None in a browser, where there is one picture and it starts at 0. */
  private readonly screen?: OwnScreen = typeof window === 'undefined' ? undefined : (window as unknown as { __xdiveScreen?: OwnScreen }).__xdiveScreen;
  private steps = new Steps(this.screen?.sharedHistory ? (command,key) => this.emit('ink:step',{command,key}) : undefined);

  private draftPoints: MarkCoordinatePoint[] = [];
  private activePointerId: number | null = null;
  private penCameDown = 0;
  private readonly hand = lastHand();
  private readonly drawingHand: DrawingHand;
  private readonly ink = new Ink();
  private readonly drawings: Drawings;
  private inkTimer = 0;
  private isFilling = false;
  private material: { of: unknown[]; is: MarkMaterial } | null = null;
  private groups = new Map<string, { key: string; group: SVGGElement }>();
  private strokes = new Map<string, Stroke>();
  private colours = new Map<string, Colour>();
  private spacePressed = false;
  private panDrag: { pointerId: number; lastX: number; lastY: number } | null = null;
  private command = false;
  private replayTimer: number | null = null;
  private fadeTimer: number | null = null;
  private lastItemsRenderSig = '';
  private answers = new Map<string, { status: string; chosenId?: string }>();
  private questions: HTMLElement[] = [];
  private lastPlaces = '[]';
  /** The answers are drawn a moment after their card. */
  private isCutOff = false;
  private drawnAnew = 0;
  private looksAgain = 0;
  private drawn = new MutationObserver(() => this.reportQuestions());
  /** What is open at a card: one thing, at one card. */
  private openAt: { id: string; what: 'more' | 'why' | 'comments' } | null = null;
  private whyTextByItem = new Map<string, string>();
  private explicitThemeOverride = false;
  private seq = 0;
  private itemCleanups: Array<() => void> = [];

  constructor(mount: HTMLElement) {
    const initialResolved = applyScreenLookTheme(detectPreferredOverlayLook());
    if (typeof document !== 'undefined' && document.body) {
      document.body.classList.add('screen-look-page');
    }

    const starterStyles = [...readMarkStyles(startingMarks.styles)];
    const starterTools = [...readMarkTools(startingMarks.tools)];

    const bootWin = typeof window !== 'undefined'
      ? (window as unknown as {
          __xdiveInitialInteractive?: boolean;
          webkit?: { messageHandlers?: { xdiveLayer?: unknown } };
        })
      : undefined;
    const bootParams = new URLSearchParams(typeof window !== 'undefined' ? window.location.search : '');
    if (bootParams.has('theme') || bootParams.has('look')) {
      this.explicitThemeOverride = true;
    }

    const initialInteractive =
      typeof bootWin?.__xdiveInitialInteractive === 'boolean'
        ? bootWin.__xdiveInitialInteractive
        : bootParams.get('interactive') === '1'
          ? true
          : bootParams.get('interactive') === '0'
            ? false
            : !Boolean(bootWin?.webkit?.messageHandlers?.xdiveLayer);

    const persistedToolbar = loadPersistedToolbarPlacement();

    this.state = {
      target: { address: 'screen:primary' },
      interactive: initialInteractive,
      camera: this.normal,
      followActorId: null,
      cursors: {},
      layers: [
        { path: '/workspace/default', name: 'Default', made_by: 'actor:human', visible: true, opacity: 1, selected: false },
      ],
      activeLayerPath: '/workspace/default',
      soloLayerPath: null,
      selectedLayerPaths: [],
      actor: 'actor:human',
      styles: starterStyles,
      tools: starterTools,
      operations: [],
      items: [],
      links: [],
      commentsByItem: {},
      filters: { madeBy: null, kind: null, timeWindow: 'all', layerPath: null },
      makers: { others: true, by: {} },
      defaultMarkFade: null,
      selectedToolId: this.hand.pen ?? starterTools[0]?.id ?? 'tool:draw',
      selectedStyleId: starterStyles[0]?.id ?? 'style:primary-line',
      strokeWidth: 3,
      textFontFamily: 'Instrument Sans',
      textFontSize: 28,
      selectedItemId: null,
      selectedMarkRef: null,
      toolbarVisible: initialInteractive,
      toolbarDock: persistedToolbar.dock,
      toolbarPosition: persistedToolbar.position,
      panel: null,
      sessions: [],
      replay: emptyReplayState(),
      themeId: initialResolved.id,
      themeScheme: initialResolved.scheme,
      clutterBudget: {
        max_visible_items: Number(spaceLayerPolicy.clutter_budget?.max_visible_items ?? 4),
        active_speech_focus_window_ms: Number(spaceLayerPolicy.clutter_budget?.active_speech_focus_window_ms ?? 15000),
        auto_collapse_unrelated: Boolean(spaceLayerPolicy.clutter_budget?.auto_collapse_unrelated ?? true),
        min_keyword_length: Number(spaceLayerPolicy.clutter_budget?.min_keyword_length ?? 3),
      },
      speechFocus: {
        utterance: '',
        keywords: [],
        actor: null,
        updated_at_ms: 0,
      },
      expandedItemIds: [],
      selectedItemIds: [],
      spotlight: {
        item_id: null,
        dim_opacity: 0.22,
      },
      mediaPlaybackByRef: {},
      reactionsByItem: {},
      silencedLayers: {},
      workMoodByLayer: {},
      killSwitch: { engaged: false, engaged_by: null, engaged_at: null, reason: '', item_id: null },
      singleFocus: { enabled: false, layer_path: null, focused_item_id: null, queue: [], index: 0 },
      lowVision: { zoom: 1.0, high_contrast: false, speak_descriptions: true, last_description: null },
      readAloud: { item_id: null, words: [], word_index: 0, rate_wpm: 160, playing: false, dyslexia_font: false },
      pointerStyle: 'standard',
    };

    // Follow OS prefers-color-scheme changes automatically unless explicitly overridden.
    if (typeof window !== 'undefined' && typeof window.matchMedia === 'function') {
      try {
        const mq = window.matchMedia('(prefers-color-scheme: light)');
        mq.addEventListener?.('change', () => {
          if (this.explicitThemeOverride) return;
          const next = applyScreenLookTheme(detectPreferredOverlayLook());
          this.state.themeId = next.id;
          this.state.themeScheme = next.scheme;
          this.renderAll();
        });
      } catch {
        // Ignore in headless runtimes without MediaQueryList.addEventListener
      }
    }

    // Build DOM skeleton
    mount.innerHTML = '';
    this.rootEl = document.createElement('div');
    this.rootEl.className = 'sl-root';
    this.rootEl.dataset.testid = 'screen-layer-host';

    this.viewportEl = document.createElement('div');
    this.viewportEl.className = 'sl-viewport';
    this.viewportEl.dataset.testid = 'screen-layer-viewport';

    this.worldEl = document.createElement('div');
    this.worldEl.className = 'sl-world';

    this.itemsLayerEl = document.createElement('div');
    this.itemsLayerEl.className = 'sl-items-layer';
    this.itemsLayerEl.dataset.testid = 'placed-items-layer';

    this.burstLayerEl = document.createElement('div');
    this.burstLayerEl.className = 'sl-burst-layer';
    this.burstLayerEl.dataset.testid = 'reaction-burst-layer';
    this.singleFocusHudEl = document.createElement('div');
    this.singleFocusHudEl.className = 'sl-single-focus-hud';
    this.singleFocusHudEl.dataset.testid = 'single-focus-hud';
    this.singleFocusHudEl.style.display = 'none';
    this.readAloudBarEl = document.createElement('div');
    this.readAloudBarEl.className = 'sl-read-aloud-bar';
    this.readAloudBarEl.dataset.testid = 'read-aloud-bar';
    this.readAloudBarEl.style.display = 'none';

    this.marksSvgEl = document.createElementNS(SVG_NS, 'svg');
    this.marksSvgEl.setAttribute('class', 'sl-marks-svg');
    this.marksSvgEl.setAttribute('data-testid', 'addressed-marks-svg');
    this.marksSvgEl.setAttribute('overflow', 'visible');

    this.linksSvgEl = document.createElementNS(SVG_NS, 'svg');
    this.linksSvgEl.setAttribute('class', 'sl-links-svg');
    this.linksSvgEl.setAttribute('data-testid', 'item-links-svg');
    this.linksSvgEl.setAttribute('overflow', 'visible');

    this.cursorsSvgEl = document.createElementNS(SVG_NS, 'svg');
    this.cursorsSvgEl.setAttribute('class', 'sl-cursors-svg');
    this.cursorsSvgEl.setAttribute('data-testid', 'actor-cursors-svg');
    this.cursorsSvgEl.setAttribute('overflow', 'visible');

    this.draftGroupEl = document.createElementNS(SVG_NS, 'g');
    this.draftGroupEl.setAttribute('class', 'sl-draft-group');

    const { screen } = this;
    this.drawings = new Drawings({
      screen: screen ?? null,
      isDrawing: () => this.state.interactive,
      items: () => this.state.items,
      lines: () => this.everyLine().paths,
      shows: (path) => this.shows(path),
      isYours: (maker) => this.isYours(maker),
      put: (item) => this.putItem(item),
      remove: (id) => this.removeItem(id),
      stroke: (path) => this.strokeOf(path),
      plain: (draw, path, edge) => this.drawPlain(draw, path, edge),
      box: boxOf,
      tell: (type, what) => this.emit(type, what),
      changed: () => this.renderAll(),
      // Not in the middle of a line: whoever draws the next thing keeps the pen.
      rest: () => {
        if (this.activePointerId === null) this.setInteractive(false);
      },
    });
    this.worldEl.append(this.linksSvgEl, this.itemsLayerEl, this.drawings.pages, this.drawings.paper, this.ink.root, this.marksSvgEl);
    this.viewportEl.append(this.worldEl, this.burstLayerEl, this.cursorsSvgEl, this.singleFocusHudEl, this.readAloudBarEl);

    this.toolbar = new DrawingBar({
      open: (panel) => this.open(this.state.panel === panel ? null : panel),
      selectTool: (toolId) => this.selectTool(toolId),
      selectStyle: (styleId) => {
        const style = this.state.styles.find(s => s.id === styleId);
        if (style && this.editSelection({color: colourOf(style)})) return;
        // A colour is for drawing with: the eraser and the arrow have none.
        if (this.activeTool()?.mode === 'select-move' || toolErases(this.activeTool())) this.takePen(this.pen()!.id);
        this.keepHand(this.pen(), { style: styleId });
      },
      selectWidth: (width) => { if (!this.editSelection({width})) this.keepHand(this.inHand(), { width }) },
      paper: () => {
        const { width, height } = this.viewportEl.getBoundingClientRect();
        const { x, y } = screenToWorld(this.normal, 0, 0);
        if (this.isMoved()) this.look(this.normal);
        this.drawings.pull([x, y, width, height]);
      },
      give: () => void this.give(),
      saveStyle: (style) => this.saveCustomStyle(style),
      saveTool: (tool) => this.saveCustomTool(tool),
      textFont: (font) => {
        this.state.textFontFamily = font;
        this.renderChrome();
      },
      textSize: (size) => {
        this.state.textFontSize = size;
      },
      dropSticker: (entry) => {
        this.stick({
          sticker_id: entry.id,
          src: resolveStickerAssetUrl(entry),
          title: entry.label,
          width: entry.default_size?.width ?? 168,
          height: entry.default_size?.height ?? 168,
        });
        this.open(null);
      },
      only: (id) => this.emit('people:only', { id }),
      undo: () => this.undo(),
      // What was rubbed out stays so, or a line that's only hidden would come back whole.
      takeEverythingOff: () => this.takeOff(this.linesHere().filter((path) => !bodyOf(path).rubs).map((path) => path.ref), this.itemsHere()),
      backToNormal: () => this.look(this.normal),
      moved: (position, dock, committed) => {
        this.state.toolbarDock = dock;
        this.state.toolbarPosition = position ? { ...position } : null;
        if (!committed) return;
        persistToolbarPlacement(dock, this.state.toolbarPosition);
        this.renderChrome();
        this.emit('toolbar:move', { dock, position: this.state.toolbarPosition });
      },
      done: () => {
        this.setInteractive(false);
        this.emit('toolbar:done', {});
      },
    });

    this.panels = {
      zoomBy: (factor) => {
        const { width, height } = this.viewportEl.getBoundingClientRect();
        this.look(zoomCameraAtPoint(this.state.camera, factor, width / 2, height / 2));
      },
      open: (panel) => this.open(panel),
      selectActiveLayer: (path) => {
        this.state.activeLayerPath = path;
        this.renderChrome();
        this.emit('layer:active', { layer_path: path });
      },
      toggleLayer: (path) => this.toggleLayerVisibility(path),
      soloLayer: (path) => {
        this.state.soloLayerPath = this.state.soloLayerPath === path ? null : path;
        this.renderAll();
        this.emit('layer:solo', { path: this.state.soloLayerPath });
      },
      setLayerOpacity: (path, opacity, committed) => this.setLayerOpacity(path, opacity, committed),
      selectLayer: (path, selected) => this.toggleLayerSelect(path, selected),
      mergeSelectedLayers: () => this.mergeSelectedLayers(),
      showAllLayers: () => this.viewAllLayers(),
      hideAllLayers: () => {
        this.state.soloLayerPath = null;
        this.state.layers = this.state.layers.map(l => ({...l, visible:false}));
        this.renderAll();
        this.transport.postRest('/api/layers', {action:'hide_all'}, 'PATCH');
      },
      createLayer: (name) => this.createLayer(name),
      filter: (partial) => this.setFilters(partial),
      saveSession: (name) => this.saveSession(name),
      replay: (sessionId, options, isHeld) => this.replaySession(sessionId, options, isHeld),
      backToNow: () => this.exitReplay(),
    };

    this.rootEl.append(this.viewportEl, this.toolbar.root);
    mount.appendChild(this.rootEl);

    this.transport = new LiveBridgeTransport({
      onServerSnapshot: (snap) => this.applyStatePatch(snap, true),
      onServerMessage: (msg) => this.handleServerMessage(msg),
      onLine: (isThere) => {
        this.isCutOff = !isThere;
        this.reportQuestions();
      },
    });

    this.drawingHand = new DrawingHand({
      ink:this.ink, world:this.worldEl, viewport:this.viewportEl,
      atRest:() => !this.screen && !this.state.interactive,
      open:at => { if (this.screen) this.emit('ink:open',at ? {x:at[0],y:at[1]} : {}) },
      carry:move => { if (this.screen) this.emit('ink:carry',move) },
      keep:paths => this.keepDrawing(paths),
      move:(paths,dx,dy,turn) => this.placeDrawing(paths,dx,dy,turn),
      screens:() => {
        const {pan_x,pan_y,zoom}=this.state.camera;
        return this.screen?.all ?? [[-pan_x/zoom,-pan_y/zoom,innerWidth/zoom,innerHeight/zoom]];
      },
      select:ref => {
        this.state.selectedMarkRef = ref;
        this.state.selectedItemId = null;
        this.syncItemSelectionClasses();
        this.renderMarks();
        this.renderChrome();
      },
      camera:() => this.state.camera,
      report:(boxes,buttons,focused) => { if (this.screen) this.emit('ink:places',{boxes,buttons,focused}) },
      remove:paths => this.removeDrawing(paths),
      name:path => !path.madeBy || this.isYours(path.madeBy) ? undefined :
        this.nameOf(path.madeBy,true) || String(path.operation.raw.maker_name || this.nameOf(path.madeBy)),
    });
    this.wireViewportInput();
    // In a browser the page can observe motion over the app without owning the click.
    if (!this.screen) window.addEventListener('pointermove', e => {
      if (!this.state.interactive && !e.buttons) this.drawingHand.point(e.clientX, e.clientY);
    });
    this.takePen(this.state.selectedToolId);
    if (!this.screen) window.addEventListener('blur', () => this.drawingHand.dismiss());
    window.addEventListener('pointerout', e => {
      if (!e.relatedTarget && (!this.screen || this.state.interactive)) this.drawingHand.point();
    });
    this.drawings.drawingIsOpen(initialInteractive);
    this.lookAtInk();
    window.addEventListener('resize', () => {
      this.lookAtInk();
      this.drawingHand.moved();
      this.reportQuestions();
    });
    this.updatePointerMode();
    this.renderAll();
    this.transport.start();
  }

  private emit(type: string, payload: Record<string, unknown>): void {
    const ev: BridgeEvent = { type, payload };
    for (const listener of this.listeners) {
      try {
        listener(ev);
      } catch {
        // Listener error never breaks host
      }
    }
    this.transport.sendNative(ev);
  }

  /** Pen, colour or width changed: the bar and the pointer show it. */
  private penChanged(): void {
    this.updatePointerMode();
    this.renderChrome();
  }

  /** One panel at a time; none closes the one that is open. */
  private open(panel: DrawingPanel | null): void {
    this.state.panel = panel;
    if (panel === 'replay') this.listSessions();
    this.renderChrome();
  }

  /** How the view stands when nobody moved it: everything on the screen is where it was put. */
  private get normal(): CanvasCamera {
    const [left, top] = this.screen?.here ?? [0, 0];
    return { pan_x: 0 - left, pan_y: 0 - top, zoom: 1 };
  }

  private isMoved(): boolean {
    const { camera, normal } = { camera: this.state.camera, normal: this.normal };
    return camera.zoom !== 1 || camera.pan_x !== normal.pan_x || camera.pan_y !== normal.pan_y;
  }

  private look(camera: CanvasCamera): void {
    this.state.camera = camera;
    this.applyCameraTransform();
    this.penChanged();
    this.emit('camera:change', { camera: { ...camera } });
  }

  private activeTool(): MarkToolRecord | undefined {
    return this.state.tools.find((t) => t.id === this.state.selectedToolId) ?? this.state.tools[0];
  }

  private layerByPath(layerPath?: string): LayerRecord | undefined {
    const path = layerPath || '/workspace/default';
    return this.state.layers.find((l) => l.path === path);
  }

  private layerOpacity(layerPath?: string): number {
    const found = this.layerByPath(layerPath);
    return found ? clampOpacity(found.opacity, 1) : 1;
  }

  private isLayerLocked(layerPath?: string): boolean {
    return Boolean(this.layerByPath(layerPath)?.locked);
  }

  private isLayerVisible(layerPath?: string): boolean {
    const path = layerPath || '/workspace/default';
    if (this.state.soloLayerPath) {
      return path === this.state.soloLayerPath && this.layerOpacity(path) > 0;
    }
    const found = this.layerByPath(path);
    if (!found) return true;
    return found.visible && clampOpacity(found.opacity, 1) > 0;
  }

  private ensureLayerExists(layerPath: string, madeBy = this.state.actor): void {
    if (!layerPath) return;
    if (this.state.layers.some((l) => l.path === layerPath)) return;
    const visible = !layerPath.startsWith('/workspace/pen/') || !this.state.layers.length || this.state.layers.some(l => l.visible);
    const label = layerPath.split('/').filter(Boolean).at(-1) || layerPath;
    this.state.layers = [
      ...this.state.layers,
      { path: layerPath, name: label, made_by: madeBy, visible, opacity: 1, selected: false },
    ];
  }

  private selectTool(toolId: string): void {
    this.state.selectedMarkRef = null;
    this.drawingHand.dismiss();
    this.renderMarks();
    this.takePen(toolId);
    this.penChanged();
  }

  /** The pen a line is drawn with now. A shape is drawn with the one you had last. */
  private pen(): MarkToolRecord | undefined {
    const tool = this.activeTool();
    return tool && isPen(tool) ? tool : this.state.tools.find((one) => one.id === this.hand.pen && isPen(one)) ?? this.state.tools.find(isPen);
  }

  /** What has a width now: the eraser has its own. */
  private inHand(): MarkToolRecord | undefined {
    const tool = this.activeTool();
    return penRow(tool).widths ? tool : this.pen();
  }

  /** Each pen comes back as you left it, with its colour and its width. */
  private takePen(toolId: string): void {
    this.state.selectedToolId = toolId;
    const tool = this.activeTool();
    if (tool && isPen(tool)) this.hand.pen = tool.id;
    const [pen, held] = [this.pen(), this.inHand()];
    const knows = (id: string | undefined) => id !== undefined && this.state.styles.some((style) => style.id === id);
    const style = [this.hand.has[pen?.id ?? '']?.style, tool?.defaultStyleRef ?? pen?.defaultStyleRef].find(knows);
    if (style) this.state.selectedStyleId = style;
    this.state.strokeWidth = this.hand.has[held?.id ?? '']?.width ?? penRow(held).width ?? 3;
    this.saveHand();
  }

  private keepHand(tool: MarkToolRecord | undefined, now: { style?: string; width?: number }): void {
    if (tool) this.hand.has[tool.id] = { ...this.hand.has[tool.id], ...now };
    if (now.style) this.state.selectedStyleId = now.style;
    if (now.width) this.state.strokeWidth = now.width;
    this.saveHand();
    this.penChanged();
  }

  private saveHand(): void {
    try {
      window.localStorage.setItem(HAND_KEY, JSON.stringify(this.hand));
    } catch {
      // Nowhere to keep it: next time it begins with the brush.
    }
  }

  /** In drawing mode the pointer is the tip of your pen. The other tools have the pointer everybody knows. */
  private pointer(tool: MarkToolRecord | undefined): string {
    if (tool?.mode === 'text' || tool?.mode === 'select-move') return '';
    const isBrush = Boolean(readBrush(penRow(this.inHand()).brush));
    const [red, green, blue] = this.rgb(colourOf(this.state.styles.find((one) => one.id === this.state.selectedStyleId)));
    const colour = toolErases(tool) ? 'transparent' : `rgba(${red}, ${green}, ${blue}, ${isBrush ? 0.4 : 1})`;
    const width = Math.round(this.state.strokeWidth * this.state.camera.zoom);
    const key = `${colour} ${width}`;
    if (this.penTip?.key !== key) this.penTip = { key, pointer: penPointer(colour, width) };
    return this.penTip.pointer;
  }

  /** A colour as the page shows it now, whatever it is called. */
  private rgb(colour: string): Colour {
    const key = `${this.state.themeId} ${this.state.themeScheme} ${colour}`;
    const known = this.colours.get(key);
    if (known) return known;
    const canvas = el('canvas', '', { width: 1, height: 1 });
    const draw = canvas.getContext('2d', { willReadFrequently: true })!;
    const probe = el('span');
    probe.style.color = colour;
    document.body.append(probe);
    draw.fillStyle = getComputedStyle(probe).color;
    probe.remove();
    draw.fillRect(0, 0, 1, 1);
    const [red, green, blue] = draw.getImageData(0, 0, 1, 1).data;
    const found: Colour = [red!, green!, blue!];
    this.colours.set(key, found);
    return found;
  }

  /** The lines are painted for the part of the world you see. While you zoom they're only stretched. */
  private lookAtInk(): void {
    window.clearTimeout(this.inkTimer);
    const { width, height } = this.viewportEl.getBoundingClientRect();
    const { pan_x, pan_y, zoom } = this.state.camera;
    this.ink.look({ left: 0 - pan_x / zoom, top: 0 - pan_y / zoom, width: width / zoom, height: height / zoom, scale: zoom * (devicePixelRatio || 1) });
  }

  /** Every tool but the arrow does something where you press. */
  private marksWithPress(): boolean {
    const tool=this.activeTool();
    return tool?.mode !== 'select-move' && !(this.command && tool && isPen(tool));
  }

  private putPenBack() {
    this.command = false;
    if (this.marksWithPress() && !this.drawingHand.busy) this.drawingHand.dismiss();
  }

  private sounds: Sounds | null = null;

  private updatePointerMode(): void {
    const tool = this.activeTool();
    const row = penRow(tool);
    const sounds = toolErases(tool) ? rubber : tool && isPen(tool) && readBrush(row.brush) ? ear.readSounds(row.sound) ?? brush : null;
    if (this.state.interactive && sounds && sounds !== this.sounds) void ear.ready(sounds);
    if (this.sounds && (!this.state.interactive || !sounds)) ear.putAway();
    this.sounds = this.state.interactive ? sounds : null;
    this.viewportEl.dataset.toolMode = tool?.mode ?? 'draw';
    this.viewportEl.style.cursor = this.state.interactive ? this.pointer(tool) : '';
    this.rootEl.dataset.interactive = String(this.state.interactive);
    document.body.dataset.interactive = String(this.state.interactive);
  }

  private wireViewportInput(): void {
    // Track Space key for pan + Delete/Backspace to remove selected mark or item
    window.addEventListener('keydown', (e) => {
      if (e.key === 'Escape' && this.drawingHand.cancel()) {
        e.preventDefault();
        return;
      }
      // While something is open over the page, the keys belong to that.
      if (this.isEditingInput(e.target) || document.querySelector('dialog[open], [aria-modal="true"]:not([hidden])')) return;
      if (e.key === 'Meta' && this.state.interactive && !e.repeat) {
        this.command = true;
        const point = this.lastPointerClient;
        if (point && !this.marksWithPress()) this.drawingHand.point(point.x,point.y);
      }
      if (e.code === 'Space') {
        this.spacePressed = true;
        this.viewportEl.classList.add('is-pan-ready');
      } else if (this.state.interactive && (e.key === 'Delete' || e.key === 'Backspace')) {
        if (this.state.selectedMarkRef) {
          e.preventDefault();
          const ref = this.state.selectedMarkRef;
          this.state.selectedMarkRef = null;
          this.takeOff(this.family(ref).map(p => p.ref));
        } else if (this.state.selectedItemId) {
          e.preventDefault();
          const itemId = this.state.selectedItemId;
          this.state.selectedItemId = null;
          this.takeOff([], this.state.items.filter((item) => item.id === itemId));
        }
      } else if ((this.state.interactive || (!this.screen && this.drawingHand.overInk && (e.shiftKey ? this.steps.canGoAgain : this.steps.canGoBack)))
          && (e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'z') {
        e.preventDefault();
        if (e.shiftKey) this.redo();
        else this.undo();
      } else if (this.state.interactive && (e.key === '[' || e.key === ']')) {
        const widths = penRow(this.inHand()).widths ?? [];
        const next = e.key === ']' ? widths.find((width) => width > this.state.strokeWidth) : widths.filter((width) => width < this.state.strokeWidth).at(-1);
        if (next) this.keepHand(this.inHand(), { width: next });
      } else if (this.state.interactive && e.key === 'Escape') {
        e.preventDefault();
        this.setInteractive(false);
      }
    });
    window.addEventListener('keyup', (e) => {
      if (e.key === 'Meta') this.putPenBack();
      if (e.code === 'Space') {
        this.spacePressed = false;
        this.viewportEl.classList.remove('is-pan-ready');
      }
    });

    // Track last pointer client coordinates for Cmd+V paste placement
    window.addEventListener('pointermove', (e) => {
      this.lastPointerClient = { x: e.clientX, y: e.clientY };
    });

    // Drag-and-drop PNG/WebP/JPG/GIF/SVG image files onto active spatial layer -> transparent sticker
    const isImageFile = (file: File): boolean => {
      const mime = (file.type || '').toLowerCase();
      if (mime.startsWith('image/')) return true;
      return /\.(png|webp|jpe?g|gif|svg)$/i.test(file.name || '');
    };
    const placeImageFile = (file: File, clientX?: number, clientY?: number) => {
      if (!isImageFile(file)) return;
      if (file.size > 12 * 1024 * 1024) return;
      const reader = new FileReader();
      reader.onload = () => {
        const dataUri = typeof reader.result === 'string' ? reader.result : '';
        if (!dataUri.startsWith('data:image/')) return;
        const img = new Image();
        img.onload = () => {
          const maxEdge = 180;
          const nw = Math.max(1, img.naturalWidth || maxEdge);
          const nh = Math.max(1, img.naturalHeight || maxEdge);
          const scale = Math.min(1, maxEdge / Math.max(nw, nh));
          const w = Math.max(64, Math.round(nw * scale));
          const h = Math.max(64, Math.round(nh * scale));
          const worldPt = this.clientPointToWorld(clientX, clientY);
          this.stick({
            src: dataUri,
            title: file.name.replace(/\.[^.]+$/, '') || 'Sticker',
            x: Math.round(worldPt.x - w / 2),
            y: Math.round(worldPt.y - h / 2),
            width: w,
            height: h,
          });
        };
        img.onerror = () => {
          const worldPt = this.clientPointToWorld(clientX, clientY);
          this.stick({
            src: dataUri,
            title: file.name.replace(/\.[^.]+$/, '') || 'Sticker',
            x: Math.round(worldPt.x - 80),
            y: Math.round(worldPt.y - 80),
            width: 160,
            height: 160,
          });
        };
        img.src = dataUri;
      };
      reader.readAsDataURL(file);
    };

    this.rootEl.addEventListener('dragover', (e) => {
      if (!this.state.interactive) return;
      const dt = e.dataTransfer;
      if (!dt) return;
      const hasFiles = Array.from(dt.types || []).includes('Files');
      if (!hasFiles) return;
      e.preventDefault();
      dt.dropEffect = 'copy';
      this.rootEl.classList.add('is-file-drop-active');
    });
    this.rootEl.addEventListener('dragleave', (e) => {
      if (e.target === this.rootEl || !this.rootEl.contains(e.relatedTarget as Node | null)) {
        this.rootEl.classList.remove('is-file-drop-active');
      }
    });
    this.rootEl.addEventListener('drop', (e) => {
      this.rootEl.classList.remove('is-file-drop-active');
      if (!this.state.interactive) return;
      const files = Array.from(e.dataTransfer?.files ?? []).filter(isImageFile);
      if (files.length === 0) return;
      e.preventDefault();
      e.stopPropagation();
      files.forEach((f, idx) => {
        placeImageFile(f, e.clientX + idx * 24, e.clientY + idx * 24);
      });
    });

    // Cmd+V / Ctrl+V clipboard image paste -> transparent sticker on active layer
    window.addEventListener('paste', (e) => {
      if (!this.state.interactive || this.isEditingInput(e.target)) return;
      const cd = e.clipboardData;
      if (!cd) return;
      const files: File[] = [];
      for (const item of Array.from(cd.items ?? [])) {
        if (item.kind === 'file' && item.type.startsWith('image/')) {
          const f = item.getAsFile();
          if (f) files.push(f);
        }
      }
      if (files.length === 0) {
        for (const f of Array.from(cd.files ?? [])) {
          if (isImageFile(f)) files.push(f);
        }
      }
      if (files.length === 0) return;
      e.preventDefault();
      const pt = this.lastPointerClient;
      files.forEach((f, idx) => {
        placeImageFile(f, pt ? pt.x + idx * 20 : undefined, pt ? pt.y + idx * 20 : undefined);
      });
    });

    // Wheel pan + ctrl/meta-wheel smooth zoom (GraphCanvas camera-math)
    this.viewportEl.addEventListener(
      'wheel',
      (e) => {
        if (!this.state.interactive) return;
        const targetEl = e.target instanceof HTMLElement ? e.target : null;
        if (
          targetEl?.closest(
            '.sl-nested-board, .sl-md-body, .sl-code-pre, .sl-a2ui-body, .sl-panel',
          )
        ) {
          return;
        }
        e.preventDefault();
        const rect = this.viewportEl.getBoundingClientRect();
        if (e.ctrlKey || e.metaKey) {
          this.look(zoomCameraAtPoint(this.state.camera, zoomFactorFromWheelDelta(e.deltaY), e.clientX - rect.left, e.clientY - rect.top));
        } else if (!this.screen || this.isMoved()) {
          // On a screen a line stays on the thing it was drawn on, until you zoom.
          this.look(panCamera(this.state.camera, -e.deltaX, -e.deltaY));
        }
      },
      { passive: false },
    );

    // WebKit/WKWebView trackpad pinch gestures
    let gestureStartZoom = this.state.camera.zoom;
    this.viewportEl.addEventListener('gesturestart', (e) => {
      if (!this.state.interactive) return;
      e.preventDefault();
      gestureStartZoom = this.state.camera.zoom;
    });
    this.viewportEl.addEventListener('gesturechange', (e) => {
      if (!this.state.interactive) return;
      e.preventDefault();
      const ge = e as Event & { scale?: number; clientX?: number; clientY?: number };
      const rect = this.viewportEl.getBoundingClientRect();
      const targetZoom = gestureStartZoom * (ge.scale ?? 1);
      const factor = targetZoom / this.state.camera.zoom;
      this.state.camera = zoomCameraAtPoint(
        this.state.camera,
        factor,
        (ge.clientX ?? rect.width / 2) - rect.left,
        (ge.clientY ?? rect.height / 2) - rect.top,
      );
      this.applyCameraTransform();
      this.renderChrome();
    });

    // Pointer events on viewport for pan, draw, text placement, erase, and select-move
    this.viewportEl.addEventListener('dblclick', e => {
      if (!this.state.interactive || this.marksWithPress() || this.finishText ||
          (e.target instanceof Element && e.target.closest(PRESSED))) return;
      const path = this.drawingHand.hit(e.clientX,e.clientY,8)?.path;
      if (path?.text) {
        this.drawingHand.dismiss();
        this.openInlineRawTextEditor(path.coordinateSet.points[0]!,path);
      }
    });
    this.viewportEl.addEventListener('pointerdown', (e) => this.handlePointerDown(e));
    this.viewportEl.addEventListener('pointermove', (e) => this.handlePointerMove(e));
    this.viewportEl.addEventListener('pointerup', (e) => this.handlePointerUp(e));
    this.viewportEl.addEventListener('pointercancel', (e) => {
      if (this.activePointerId === null || this.activePointerId === e.pointerId) this.cancelPointer();
    });
    this.viewportEl.addEventListener('lostpointercapture', (e) => {
      if (this.activePointerId === e.pointerId) this.letGo();
    });
    onInterruption(() => { this.putPenBack(); this.letGo() });
  }

  private cancelPointer(): void {
    if (this.activePointerId === null && !this.panDrag && !this.drawingHand.busy) return;
    if (this.activePointerId !== null) {
      ear.lift();
      try {
        this.viewportEl.releasePointerCapture?.(this.activePointerId);
      } catch {
        // The pointer already left.
      }
    }
    this.draftPoints = [];
    this.activePointerId = null;
    this.panDrag = null;
    this.renderDraft();
  }

  private isEditingInput(target: EventTarget | null): boolean {
    if (!(target instanceof HTMLElement)) return false;
    return Boolean(target.closest('input, textarea, select, [contenteditable="true"]'));
  }

  private worldPointFromPointer(e: Pick<PointerEvent, 'clientX' | 'clientY'>): MarkCoordinatePoint {
    const rect = this.viewportEl.getBoundingClientRect();
    const w = screenToWorld(this.state.camera, e.clientX - rect.left, e.clientY - rect.top);
    return { values: [w.x, w.y] };
  }

  /** Where the brush was in between, too, when it came there, and how hard a real pen was pressed. */
  private touches(e: PointerEvent, between: readonly PointerEvent[] = []): MarkCoordinatePoint[] {
    const tenth = (value: number) => Math.round(value * 10) / 10;
    return (between.length > 0 ? between : [e]).map((one) => {
      const { values: [x = 0, y = 0] } = this.worldPointFromPointer(one);
      return {
        values: [tenth(x), tenth(y)],
        at: Math.max(0, Math.round(one.timeStamp - this.penCameDown)),
        ...(e.pointerType === 'pen' && one.pressure > 0 ? { weight: Math.round(one.pressure * 100) / 100 } : {}),
      };
    });
  }

  // A stopped preview can be put back, but its pen stays stopped.
  private readonly stopped = new Map<string,boolean>();
  private readonly stoppedBatches = new Set<string>();

  private inkAccess: 'all' | 'own' | 'none' = 'all';

  private mayErase(path: MarkMaterialPath) {
    if (this.inkAccess === 'none' || (this.inkAccess === 'own' && path.madeBy !== this.state.actor)) return false;
    return !this.isLayerLocked(path.layerPath) && (!path.locked || this.isYours(path.lockedBy));
  }

  private removeDrawing(paths: MarkMaterialPath[]) {
    const ids = new Set<string>(), batches = new Set<string>(), makers = new Set<string>();
    for (const path of paths) {
      this.groups.delete(path.ref);
      const {id,raw} = path.operation;
      if (!raw.maker_name) continue;
      ids.add(id);
      if (raw.transient) this.stopped.set(id,true);
      if (typeof raw.batch === 'string') {
        batches.add(raw.batch);
        this.stoppedBatches.add(raw.batch);
      }
      if (path.madeBy && !this.isYours(path.madeBy)) makers.add(path.madeBy);
    }
    // The pen may already have started the next line when the press gets here.
    // Protected covers stay active until their own ID is explicitly taken off.
    if (batches.size) this.state.operations = this.state.operations.filter(op => {
      if (!op.raw.transient || op.raw.cover || !batches.has(String(op.raw.batch)) || ids.has(op.id) || op.raw.part === 1) return true;
      this.stopped.set(op.id,true);
      op.body.coordinateSets.forEach((_,i) => this.groups.delete(op.id+':set:'+i));
      return false;
    });
    if (ids.size) this.emit('ink:taken',{ids:[...ids],batches:[...batches]});
    return this.takeOff(paths.map(p => p.ref),[],false,this.state.actor,[...makers]);
  }

  /** Releasing any cover tells the app to drop its shared-screen mask; covers are never restored by JS undo alone. */
  private releaseCovers(refs: readonly string[]): Set<string> {
    const refSet = new Set(refs);
    const coverRefs = new Set<string>();
    const toRelease = new Set<string>();
    for (const op of this.state.operations) {
      if (!op.raw.cover) continue;
      const opRefs = [op.id, ...op.body.coordinateSets.map((_, i) => `${op.id}:set:${i}`)];
      const hit = opRefs.filter((r) => refSet.has(r));
      if (!hit.length) continue;
      for (const r of hit) coverRefs.add(r);
      if (!this.stopped.has(op.id)) {
        this.stopped.set(op.id, true);
        toRelease.add(op.id);
      }
    }
    if (toRelease.size) this.emit('ink:taken', { ids: [...toRelease], batches: [] });
    return coverRefs;
  }

  private family(ref: string): MarkMaterialPath[] {
    const lines = this.linesHere();
    const one = lines.find(path => path.ref === ref);
    if (!one) return [];
    if (one.group) return lines.filter(path => path.group === one.group);
    return lines.filter(path => path.operation.id === one.operation.id && !path.group);
  }

  private editSelection(edit: InkEdit): boolean {
    const ref = this.state.selectedMarkRef;
    return !!ref && this.activeTool()?.mode === 'select-move' && this.edit(this.family(ref), edit);
  }

  /** Each hand records only the properties it changed, so undoing a colour keeps somebody else's move. */
  private edit(paths: MarkMaterialPath[], edit: InkEdit, actor = this.state.actor, steps = this.steps): boolean {
    if (!paths.length) return false;
    const after: Record<string, unknown> = {}, before: Record<string, unknown> = {};
    for (const path of paths) {
      const old = path.style ?? undefined;
      const patch = (back: boolean) => ({
        ...('group' in edit ? {group: back ? path.group ?? null : edit.group} : {}),
        ...(edit.content && path.text ? {content: back ? path.text.content : edit.content} : {}),
        ...(edit.width && path.text ? {font_size: back ? path.text.fontSize ?? old?.fontSize ?? 28 : edit.width} : {}),
        style: {
          ...(edit.color ? {stroke: back ? colourOf(old) : edit.color, ...(old?.fill ? {fill: back ? old.fill : edit.color} : {})} : {}),
          ...(edit.width && !path.text ? {stroke_width: back ? old?.strokeWidth ?? 3 : edit.width} : {}),
        },
      });
      after[path.ref] = patch(false);
      before[path.ref] = patch(true);
    }
    const apply = (edit_by_ref: Record<string, unknown>) => this.change({edit_by_ref}, 'tool:select-move', false, actor);
    steps.take({again: () => apply(after), back: () => apply(before)});
    return true;
  }

  private handlePointerDown(e: PointerEvent): void {
    // The same hand presses again, and nobody said it had let go.
    if (this.activePointerId === e.pointerId) this.letGo();
    // A second finger, or the side of your hand, doesn't end the line you're drawing.
    if (!this.state.interactive || this.activePointerId !== null || this.panDrag || this.drawingHand.busy) return;
    // What can be pressed is pressed. With a pen you draw over the rest, also over a card.
    if (e.target instanceof Element && e.target.closest(this.marksWithPress() ? PRESSED : `.sl-item-card, ${PRESSED}`)) return;
    if (e.metaKey) this.command = true;
    if (this.marksWithPress() || this.spacePressed) this.drawingHand.dismiss();
    if (this.state.panel) this.open(null);

    // Middle-button or Space+left-click => pan camera
    if (e.button === 1 || (e.button === 0 && this.spacePressed)) {
      e.preventDefault();
      this.panDrag = { pointerId: e.pointerId, lastX: e.clientX, lastY: e.clientY };
      try {
        this.viewportEl.setPointerCapture?.(e.pointerId);
      } catch {
        // ignore
      }
      return;
    }

    if (e.button !== 0) return;
    const tool = this.activeTool();
    const pt = this.worldPointFromPointer(e);

    // Direct raw text placement (ZERO bubble/box by default!)
    if (tool?.mode === 'text') {
      if (this.isLayerLocked(this.state.activeLayerPath)) return;
      e.preventDefault();
      this.openInlineRawTextEditor(pt);
      return;
    }

    if (!this.marksWithPress()) {
      const hit = this.drawingHand.hit(e.clientX,e.clientY,18)?.path;
      if (e.shiftKey && hit && this.state.selectedMarkRef && ![...this.family(this.state.selectedMarkRef), ...this.family(hit.ref)].some(p => p.operation.raw.cover)) {
        this.edit([...this.family(this.state.selectedMarkRef), ...this.family(hit.ref)], {group: uid('group')});
      }
      if (hit && this.drawingHand.pick(e,hit.ref)) {
        try { this.viewportEl.setPointerCapture(e.pointerId) } catch { /* already up */ }
      } else {
        this.state.selectedMarkRef = hit?.ref ?? null;
        this.state.selectedItemId = null;
        this.syncItemSelectionClasses();
        this.renderMarks();
        this.renderChrome();
      }
      return;
    }

    if (this.isLayerLocked(this.state.activeLayerPath)) return;

    // Start drawing or erasing stroke (ZERO single-click accidental deletion — erase requires stroke/hit with Erase tool!)
    this.activePointerId = e.pointerId;
    this.penCameDown = e.timeStamp;
    this.draftPoints = this.touches(e);
    try {
      this.viewportEl.setPointerCapture?.(e.pointerId);
    } catch {
      // ignore
    }
    this.renderDraft();
    if (this.sounds) ear.down(this.sounds, {
      x: e.clientX, y: e.clientY, at: e.timeStamp, press: this.draftPoints[0]?.weight,
      width: this.state.strokeWidth, paper: Boolean(this.drawings.under([pt.values[0]!, pt.values[1]!, 1, 1])),
    });
  }

  private handlePointerMove(e: PointerEvent): void {
    if (this.state.interactive && !this.marksWithPress() && !this.finishText && !e.buttons &&
        this.activePointerId === null && !this.drawingHand.busy && !this.panDrag) this.drawingHand.point(e.clientX,e.clientY);
    if (this.panDrag && e.pointerId === this.panDrag.pointerId) {
      const dx = e.clientX - this.panDrag.lastX;
      const dy = e.clientY - this.panDrag.lastY;
      this.panDrag.lastX = e.clientX;
      this.panDrag.lastY = e.clientY;
      this.state.camera = panCamera(this.state.camera, dx, dy);
      this.applyCameraTransform();
      return;
    }

    if (this.activePointerId !== e.pointerId || this.draftPoints.length === 0) return;
    const between = e.getCoalescedEvents?.() ?? [];
    this.draftPoints.push(...this.touches(e, between));
    this.renderDraft();
    if (this.sounds) ear.move((between.length ? between : [e]).map((one) => ({
      x: one.clientX, y: one.clientY, at: one.timeStamp, press: one.pointerType === 'pen' && one.pressure > 0 ? one.pressure : undefined,
    })));
  }

  private handlePointerUp(e: PointerEvent): void {
    try {
      this.viewportEl.releasePointerCapture?.(e.pointerId);
    } catch {
      // ignore
    }

    if (this.panDrag ? e.pointerId === this.panDrag.pointerId : this.activePointerId === e.pointerId) this.letGo(this.touches(e));
  }

  /** The hand is gone. What it drew or moved until then stays. */
  private letGo(last: readonly MarkCoordinatePoint[] = []): void {
    if (this.panDrag) {
      this.panDrag = null;
      this.emit('camera:change', { camera: { ...this.state.camera } });
      return;
    }

    if (this.activePointerId === null) return;
    ear.lift();
    const pts = [...this.draftPoints, ...last];
    this.draftPoints = [];
    this.activePointerId = null;
    if (toolErases(this.activeTool())) this.erase(pts);
    else this.drawLine(pts);
    this.renderDraft();
  }

  /** The line you just drew, or the shape. */
  private drawLine(pts: readonly MarkCoordinatePoint[]): void {
    const tool = this.activeTool();
    const mapped = mapPointsForTool(tool, pts);
    const { brush } = penRow(this.pen());
    const width = this.state.strokeWidth;
    const head = this.headFor(tool, brush);
    const on = this.drawings.under(around(mapped, 0));
    this.draw({
      id: uid('mark'),
      target: this.state.target,
      tool_ref: tool?.id ?? 'tool:draw',
      style_ref: this.state.selectedStyleId,
      made_by: this.state.actor,
      layer_path: this.state.activeLayerPath,
      created_at: new Date().toISOString(),
      body: {
        coordinate_sets: [
          {
            id: 'path:0',
            closed: toolEmitsClosedSet(tool),
            // A shape only has corners: nobody came past them at some time.
            points: mapped === pts ? pts : mapped.map((p) => ({ values: [...p.values] })),
            ...(head ? { head: { kind: head.kind, length: head.length, angle_deg: head.angleDeg } } : {}),
          },
        ],
        style: {
          stroke_width: width,
          glow: false,
        },
        ...(brush ? { brush } : {}),
        ...(on ? { on } : {}),
        effects: {},
      },
    });
  }

  /** The head of an arrow gets bigger with the brush. */
  private headFor(tool: MarkToolRecord | undefined, brush: unknown) {
    const head = toolHeadSpec(tool);
    return head && brush ? { ...head, length: Math.max(head.length, this.state.strokeWidth * 3) } : head;
  }

  /** Paint goes where you rub. A thin line, which is no paint, goes as a whole. */
  private erase(pts: readonly MarkCoordinatePoint[]): void {
    const { brush } = penRow(this.activeTool());
    const width = this.state.strokeWidth;
    const reach = around(pts, width / 2);
    const hidden = new Set<string>();
    let isPainted = false;
    for (const path of this.visibleMaterial().paths) {
      if (bodyOf(path).rubs || !this.mayErase(path)) continue;
      const half = bodyOf(path).brush ? (path.style?.strokeWidth ?? 0) / 2 : 0;
      const [left, top, wide, high] = boxOf(path);
      if (!meet([left - half, top - half, wide + half * 2, high + half * 2], reach)) continue;
      const isHit = path.text
        ? pts.some(({ values: [x = 0, y = 0] }) => meet(boxOf(path), [x, y, 1, 1]))
        : pts.some(({ values: [x = 0, y = 0] }) => awayFrom(path.coordinateSet, x, y) <= half + width / 2);
      if (isHit && half > 0) isPainted = true;
      else if (isHit) hidden.add(path.ref);
    }
    const refs = [...hidden];
    const on = this.drawings.under(reach);
    const rub = brush && isPainted ? {
      id: uid('mark'),
      target: this.state.target,
      tool_ref: 'tool:erase',
      made_by: this.state.actor,
      layer_path: this.state.activeLayerPath,
      created_at: new Date().toISOString(),
      body: {
        coordinate_sets: [{ id: 'path:0', closed: false, points: pts }],
        // A page that doesn't know how to rub shows nothing instead of a line.
        style: { stroke: 'transparent', stroke_width: width, stroke_opacity: 0, glow: false },
        brush, rubs: true, ...(on ? { on } : {}), effects: {},
      },
    } : null;
    if (!rub && refs.length === 0) return;
    const coverRefs = this.releaseCovers(refs);
    const restorable = refs.filter((r) => !coverRefs.has(r));
    if (!rub && restorable.length === 0) {
      this.change({ hide_refs: refs });
      return;
    }
    let isNew = true;
    this.steps.take({
      again: () => {
        if (refs.length > 0) this.change({ hide_refs: isNew ? refs : restorable });
        if (rub && isNew) this.appendOperation(rub);
        else if (rub) this.change({ show_refs: [rub.id] });
        isNew = false;
      },
      back: () => {
        if (rub) this.change({ hide_refs: [rub.id] });
        if (restorable.length > 0) this.change({ show_refs: restorable });
      },
    });
  }

  /** Finish a passing mark under its own name before the next frame can fade it out. */
  private keepDrawing(paths: MarkMaterialPath[]) {
    if (!paths.some(p=>p.operation.raw.transient)) return;
    const ids = new Set<string>();
    const ops = new Map(this.state.operations.map(op=>[op.id,op]));
    for (const {operation:{id,raw}} of paths) {
      if (ids.has(id) || !raw.transient) continue;
      const {transient,part,alpha,...saved} = raw;
      if (this.appendOperation(saved,false,ops)) ids.add(id);
    }
    if (!ids.size) return;
    this.state.operations = [...ops.values()];
    for (const id of ids) this.moving.delete(id);
    this.emit('ink:taken',{ids:[...ids],batches:[]});
  }

  private placeDrawing(paths: (MarkMaterialPath & {broughtBy?: [number,number]})[], dx:number, dy:number, pose?:Turn) {
    const group = paths[0]?.group ?? uid('group');
    const apply = (back:boolean) => {
      const translate_by_ref:Record<string,number[]> = {}, transform_by_ref:Record<string,unknown> = {};
      const edit_by_ref:Record<string,unknown> = {};
      for (const p of paths) {
        const [x,y] = p.broughtBy ?? [0,0], sign = back ? -1 : 1;
        translate_by_ref[p.ref] = [sign*(dx+x),sign*(dy+y)];
        edit_by_ref[p.ref] = {group:back ? p.group ?? null : group};
        if (pose) {
          const [u,v] = pose.origin;
          transform_by_ref[p.ref] = {scale:back ? 1/pose.scale : pose.scale, rotation_deg:sign*pose.angle,
            origin:back ? [u-x,v-y] : [u+dx,v+dy]};
        }
      }
      this.change({translate_by_ref,edit_by_ref,...(pose ? {transform_by_ref} : {})},'tool:select-move');
    };
    this.steps.take({again:()=>apply(false), back:()=>apply(true)});
    this.renderChrome();
  }

  private moveLines(paths: MarkMaterialPath[], dx: number, dy: number, actor = this.state.actor, steps = this.steps): void {
    const movable = paths.filter(p => !p.operation.raw.cover);
    if (!movable.length) return;
    const shift = (n: number) => this.change({translate_by_ref: Object.fromEntries(movable.map(p => [p.ref, [n*dx, n*dy]]))}, 'tool:select-move', false, actor);
    steps.take({again: () => shift(1), back: () => shift(-1)});
  }

  private openInlineRawTextEditor(worldPoint: MarkCoordinatePoint, existing?: MarkMaterialPath): void {
    this.finishText?.();

    const style = this.state.styles.find((s) => s.id === this.state.selectedStyleId) ?? null;
    const color = colourOf(style ?? undefined);

    const editor = document.createElement('div');
    editor.className = 'sl-inline-text-editor';
    editor.contentEditable = 'true';
    editor.dataset.testid = 'raw-text-editor';
    editor.style.left = `${worldPoint.values[0] ?? 0}px`;
    editor.style.top = `${worldPoint.values[1] ?? 0}px`;
    editor.style.fontFamily = this.state.textFontFamily;
    editor.style.fontSize = `${this.state.textFontSize}px`;
    editor.style.color = existing ? colourOf(existing.style ?? undefined) : color;
    if (existing?.text) {
      editor.textContent = existing.text.content;
      editor.style.fontSize = (existing.text.fontSize ?? 28) + 'px';
      this.groups.get(existing.ref)?.group.setAttribute('visibility', 'hidden');
    }

    const commit = () => {
      if (this.finishText !== commit) return;
      this.finishText = null;
      const content = (editor.textContent ?? '').trim();
      const [x = 0, y = 0] = worldPoint.values;
      const on = this.drawings.under([x, y, editor.offsetWidth, editor.offsetHeight]);
      editor.remove();
      if (existing) {
        this.groups.get(existing.ref)?.group.removeAttribute('visibility');
        if (content && content !== existing.text?.content) this.edit([existing], {content});
        return;
      }
      if (!content) return;
      this.draw({
        id: uid('mark:text'),
        target: this.state.target,
        tool_ref: 'tool:text',
        style_ref: this.state.selectedStyleId,
        made_by: this.state.actor,
        layer_path: this.state.activeLayerPath,
        created_at: new Date().toISOString(),
        body: {
          text: {
            content,
            font_family: this.state.textFontFamily,
            font_size: this.state.textFontSize,
            box: false,
            anchor: { values: [...worldPoint.values] },
          },
          style: { glow: false },
          ...(on ? { on } : {}),
          effects: {},
        },
      });
    };

    editor.addEventListener('keydown', (e) => {
      e.stopPropagation();
      if (e.isComposing) return;  // Return picks a word in Japanese or Chinese, it doesn't end the line
      // Escape is done with it too: what you wrote is never thrown away, and Undo takes it back.
      if ((e.key === 'Enter' && !e.shiftKey) || e.key === 'Escape') {
        e.preventDefault();
        commit();
      }
    });
    editor.addEventListener('blur', commit);
    this.finishText = commit;

    this.worldEl.appendChild(editor);
    editor.focus();
  }

  private activeOperationsForRender(): MarkOperationRecord[] {
    if (!this.state.replay.active) {
      return this.state.operations;
    }
    const session = this.state.sessions.find((s) => s.id === this.state.replay.sessionId);
    const sourceOps = (session
      ? [...readMarkOperationRecords(session.operations)]
      : this.state.operations).filter((op) => !op.raw.cover);
    const count = Math.max(0, Math.min(sourceOps.length, this.state.replay.atIndex));
    return sourceOps.slice(0, count);
  }

  private activeItemsForRender(): PlacedItemRecord[] {
    if (!this.state.replay.active) {
      return this.state.items;
    }
    const session = this.state.sessions.find((s) => s.id === this.state.replay.sessionId);
    return session ? session.items : this.state.items;
  }

  private filterWindowCutoffMs(): number | null {
    const win = this.state.filters.timeWindow;
    if (win === '5m') return Date.now() - 5 * 60 * 1000;
    if (win === '1h') return Date.now() - 60 * 60 * 1000;
    return null;
  }

  private matchesFilters(entry: {
    madeBy?: string | null;
    kind?: string | null;
    layerPath?: string | null;
    createdAt?: string | null;
  }): boolean {
    const f = this.state.filters;
    if (f.madeBy && entry.madeBy !== f.madeBy) return false;
    if (f.kind && entry.kind !== f.kind) return false;
    if (f.layerPath && (entry.layerPath || '/workspace/default') !== f.layerPath) return false;
    const cutoff = this.filterWindowCutoffMs();
    if (cutoff !== null) {
      const ts = entry.createdAt ? Date.parse(entry.createdAt) : Number.NaN;
      if (Number.isFinite(ts) && ts < cutoff) return false;
    }
    return true;
  }

  private resolveFadePolicy(raw: unknown): InkFade | null {
    if (!raw || typeof raw !== 'object') return null;
    const obj = raw as Partial<ItemFadePolicy>;
    const hold = Number(obj.hold_ms);
    const fade = Number(obj.fade_ms);
    const tick = Number(obj.tick_ms ?? 250);
    if (!Number.isFinite(hold) || !Number.isFinite(fade)) return null;
    return { hold_ms: Math.max(0, hold), fade_ms: Math.max(0, fade), tick_ms: Math.max(50, Number.isFinite(tick) ? tick : 250) };
  }

  private itemFadeOpacity(item: PlacedItemRecord, nowMs = Date.now()): number {
    const policy = this.resolveFadePolicy(item.fade_policy ?? item.data?.fade_policy);
    if (!policy) return 1;
    const createdAt = item.created_at ?? (typeof item.data?.created_at === 'string' ? item.data.created_at : undefined);
    return inkOpacity(createdAt, nowMs, policy);
  }

  private markFadeOpacity(op: MarkOperationRecord, nowMs = Date.now()): number {
    const rawPolicy = (op.raw as Record<string, unknown> | undefined)?.fade_policy;
    const policy = this.resolveFadePolicy(rawPolicy) ?? this.resolveFadePolicy(this.state.defaultMarkFade);
    if (!policy) return 1;
    return inkOpacity(op.createdAt, nowMs, policy);
  }

  private ensureFadeTicker(): void {
    const nowMs = Date.now();
    let minTickMs: number | null = null;

    for (const item of this.state.items) {
      const policy = this.resolveFadePolicy(item.fade_policy ?? item.data?.fade_policy);
      if (!policy) continue;
      const createdAt = item.created_at ?? (typeof item.data?.created_at === 'string' ? item.data.created_at : undefined);
      const goneAt = inkGoneAt(createdAt, policy);
      if (goneAt !== null && goneAt > nowMs) {
        minTickMs = minTickMs === null ? policy.tick_ms : Math.min(minTickMs, policy.tick_ms);
      }
    }
    for (const op of this.state.operations) {
      const rawPolicy = (op.raw as Record<string, unknown> | undefined)?.fade_policy;
      const policy = this.resolveFadePolicy(rawPolicy) ?? this.resolveFadePolicy(this.state.defaultMarkFade);
      if (!policy) continue;
      const goneAt = inkGoneAt(op.createdAt, policy);
      if (goneAt !== null && goneAt > nowMs) {
        minTickMs = minTickMs === null ? policy.tick_ms : Math.min(minTickMs, policy.tick_ms);
      }
    }

    if (this.fadeTimer !== null) {
      window.clearInterval(this.fadeTimer);
      this.fadeTimer = null;
    }
    if (minTickMs !== null && typeof window !== 'undefined') {
      this.fadeTimer = window.setInterval(() => {
        this.renderItems();
        this.renderMarks();
        this.ensureFadeTicker();
      }, minTickMs);
    }
  }

  private setFilters(partial: Partial<ScreenLayerFilterState>): void {
    this.state.filters = {
      ...this.state.filters,
      ...partial,
    };
    this.renderAll();
    this.emit('filters:change', { filters: { ...this.state.filters } });
  }

  /** Whose things show is the app's to say: for each maker by name, and for everybody else. */
  private showsMaker(maker = ''): boolean {
    return this.state.makers.by[maker.trim().toLowerCase()] ?? this.state.makers.others;
  }

  private isYours(maker = ''): boolean {
    return maker === this.state.actor || Boolean(this.state.makers.people?.some((one) => one.isYou && one.makers.includes(maker)));
  }

  /** What is yours on a screen that isn't there any more comes to the main one, as near to its old place as it goes. */
  private broughtBy(maker: string | undefined, box: Box): [number, number] {
    const { screen } = this;
    if (!screen?.main || !this.isYours(maker) || screen.all.some((one) => meet(one, box))) return [0, 0];
    const into = (side: 0 | 1) => {
      const [from, size, start, all] = [box[side], box[side + 2]!, screen.here[side], screen.here[side + 2]!];
      return Math.min(Math.max(from, start), Math.max(start, start + all - size)) - from;
    };
    return [into(0), into(1)];
  }

  /** On the screen under this page, or anywhere in a browser. */
  private isHere(box: Box): boolean {
    return !this.screen || meet(this.screen.here, box);
  }

  private linesHere() {
    return this.visibleMaterial().paths.filter((path) => this.isHere(boxOf(path)) && this.mayErase(path));
  }

  /** What the bin takes. A page has a window of its own, and a sheet that lies aside isn't there. */
  private itemsHere(): PlacedItemRecord[] {
    const sheet = this.drawings.lying();
    return this.visibleItemsForRender().filter((item) => (isCard(item) || item.id === sheet?.id)
      && this.isHere([item.x, item.y, item.width, item.height]) && !item.locked && !this.isLayerLocked(item.layer_path));
  }

  /** Everything that is on the layer now, and who made it. What the app hides is told as well. */
  private whose(): MadeThing[] {
    const away = this.drawings.away();
    return [
      ...this.everyLine().paths.filter(path => !bodyOf(path).rubs && !away(path)).map(path => ({
        id: path.operation.raw.maker_name ? path.operation.id : path.ref, by: path.madeBy ?? '', kind: 'mark',
      })),
      ...this.visibleItemsForRender(true).map((item) => ({ id: item.id, by: item.made_by, kind: item.kind })),
    ];
  }

  /** Every line that wasn't erased. Put together again only when a line came, went or moved. */
  private everyLine(): MarkMaterial {
    const { styles, target } = this.state;
    const of = [this.activeOperationsForRender(), styles, target];
    if (!this.material || of.some((one, index) => one !== this.material!.of[index])) {
      this.material = { of, is: materializeMarkRecords({ operations: of[0], styles, target }) };
    }
    return this.material.is;
  }

  /** Whether nothing hides it. Only lines are hidden here, never what erased or moved them: that counts, whoever did it and wherever. */
  private shows(path: MarkMaterialPath, ofEveryMaker = false, nowMs = Date.now()): boolean {
    const { madeBy, layerPath, operation } = path;
    return Boolean(bodyOf(path).rubs) || (this.isLayerVisible(layerPath)
      && !this.stopped.get(operation.id) && Number(operation.raw.alpha ?? 1) > 0
      && (ofEveryMaker || this.showsMaker(madeBy))
      && this.matchesFilters({ madeBy, kind: operation.toolRef ?? 'mark', layerPath, createdAt: operation.createdAt })
      && this.markFadeOpacity(operation, nowMs) > 0);
  }

  /** The lines to draw. */
  private visibleMaterial(ofEveryMaker = false) {
    const nowMs = Date.now();
    const material = this.everyLine();
    const isAway = this.drawings.away();
    const seen = material.paths.filter((path) => this.shows(path, ofEveryMaker, nowMs) && !isAway(path));
    return {
      ...material,
      paths: seen.map((path): MarkMaterialPath & { broughtBy?: [number, number] } => {
        const [dx, dy] = this.broughtBy(path.madeBy, boxOf(path));
        if (dx === 0 && dy === 0) return path;
        const points = path.coordinateSet.points.map((point) => ({ ...point, values: [(point.values[0] ?? 0) + dx, (point.values[1] ?? 0) + dy, ...point.values.slice(2)] }));
        return { ...path, coordinateSet: { ...path.coordinateSet, points }, broughtBy: [dx, dy],
          offset:[(path.offset?.[0] ?? 0)+dx,(path.offset?.[1] ?? 0)+dy] };
      }),
    };
  }

  private normalizeIncomingOperation(rawOp: Record<string, unknown>): Record<string, unknown> {
    const rawLayer = typeof rawOp.layer_path === 'string'
      ? rawOp.layer_path
      : typeof rawOp.layer === 'string'
        ? rawOp.layer
        : undefined;
    const layerPath = !rawLayer || rawLayer === 'layer:default' ? this.state.activeLayerPath : rawLayer;
    const target = rawOp.target && typeof rawOp.target === 'object' ? rawOp.target : this.state.target;
    const id = typeof rawOp.id === 'string' && rawOp.id.trim()
      ? rawOp.id
      : typeof rawOp.ref === 'string' && rawOp.ref.trim()
        ? rawOp.ref
        : uid('mark');

    // Already a canonical addressed-marks operation with a body object.
    if (rawOp.body && typeof rawOp.body === 'object' && !Array.isArray(rawOp.body)) {
      return {
        ...rawOp,
        id,
        target,
        layer_path: layerPath,
      };
    }

    // Normalize shorthand bridge payloads (e.g. Swift ScreenLayerOp.bridgeOperationPayload:
    // circle, arrow, box, line, highlight, text, label, polygon, erase).
    const opKind = String(rawOp.kind ?? rawOp.tool ?? 'draw').toLowerCase();
    const action = String(rawOp.op ?? 'add').toLowerCase();
    const madeBy = typeof rawOp.made_by === 'string' ? rawOp.made_by : this.state.actor;
    const ref = typeof rawOp.ref === 'string' && rawOp.ref.trim() ? rawOp.ref : undefined;

    if (action === 'remove' || action === 'clear' || opKind === 'erase' || opKind === 'clear') {
      const explicitRef = ref
        ?? (opKind !== 'clear' && action !== 'clear' && typeof rawOp.id === 'string' && rawOp.id.trim()
          ? rawOp.id
          : undefined);
      const hideRefs = explicitRef
        ? [explicitRef]
        : this.visibleMaterial(true).paths.filter((path) => path.madeBy === madeBy).map((path) => path.ref);
      return {
        id: uid('mark:erase'),
        target,
        tool_ref: 'tool:erase',
        made_by: madeBy,
        layer_path: layerPath,
        created_at: new Date().toISOString(),
        body: {
          coordinate_sets: [],
          effects: { hide_refs: hideRefs },
        },
      };
    }

    const extractPoints = (): MarkCoordinatePoint[] => {
      const rawPts = Array.isArray(rawOp.points)
        ? rawOp.points
        : Array.isArray(rawOp.coordinates)
          ? rawOp.coordinates
          : [];
      const parsed: MarkCoordinatePoint[] = [];
      for (const entry of rawPts) {
        if (Array.isArray(entry) && entry.length >= 2) {
          const x = Number(entry[0]);
          const y = Number(entry[1]);
          if (Number.isFinite(x) && Number.isFinite(y)) parsed.push({ values: [x, y] });
        } else if (entry && typeof entry === 'object' && Array.isArray((entry as { values?: unknown }).values)) {
          const vals = ((entry as { values: unknown[] }).values).map(Number).filter(Number.isFinite);
          if (vals.length >= 2) parsed.push({ values: [vals[0]!, vals[1]!] });
        }
      }
      if (parsed.length > 0) return parsed;
      if (Array.isArray(rawOp.center) && rawOp.center.length >= 2) {
        const cx = Number(rawOp.center[0]);
        const cy = Number(rawOp.center[1]);
        const r = Number(rawOp.radius ?? 24);
        if (Number.isFinite(cx) && Number.isFinite(cy) && Number.isFinite(r)) {
          return [{ values: [cx - r, cy - r] }, { values: [cx + r, cy + r] }];
        }
      }
      if (Array.isArray(rawOp.rect) && rawOp.rect.length >= 4) {
        const [x, y, w, h] = rawOp.rect.map(Number);
        if ([x, y, w, h].every(Number.isFinite)) {
          return [{ values: [x!, y!] }, { values: [x! + w!, y! + h!] }];
        }
      }
      return [];
    };

    const pts = extractPoints();
    const color = typeof rawOp.color === 'string' && rawOp.color.trim() ? rawOp.color.trim() : undefined;
    const textStr = typeof rawOp.text === 'string' && rawOp.text.trim() ? rawOp.text.trim() : undefined;
    const styleObj: Record<string, unknown> = { glow: false };
    if (color) styleObj.stroke = color;
    if (typeof rawOp.stroke_width === 'number' && Number.isFinite(rawOp.stroke_width)) {
      styleObj.stroke_width = rawOp.stroke_width;
    }

    if ((opKind === 'text' || opKind === 'label') && textStr) {
      const anchor = pts[0] ?? { values: [120, 120] };
      return {
        id,
        target,
        tool_ref: 'tool:text',
        style_ref: typeof rawOp.style_ref === 'string' ? rawOp.style_ref : 'style:primary-line',
        made_by: madeBy,
        layer_path: layerPath,
        created_at: new Date().toISOString(),
        body: {
          text: {
            content: textStr,
            font_family: typeof rawOp.font_family === 'string' ? rawOp.font_family : this.state.textFontFamily,
            font_size: typeof rawOp.font_size === 'number' ? rawOp.font_size : this.state.textFontSize,
            box: false,
            anchor: { values: [...anchor.values] },
          },
          style: styleObj,
          effects: {},
        },
      };
    }

    const aliasMap: Record<string, string> = {
      circle: 'tool:ellipse',
      dot: 'tool:ellipse',
      ellipse: 'tool:ellipse',
      oval: 'tool:ellipse',
      box: 'tool:rectangle',
      rect: 'tool:rectangle',
      rectangle: 'tool:rectangle',
      square: 'tool:rectangle',
      arrow: 'tool:arrow',
      line: 'tool:line',
      highlight: 'tool:highlight',
      highlighter: 'tool:highlight',
      pen: 'tool:draw',
      stroke: 'tool:draw',
      marker: 'tool:draw',
    };
    const toolId = aliasMap[opKind] ?? (opKind.startsWith('tool:') ? opKind : `tool:${opKind}`);
    let tool = this.state.tools.find((t) => t.id === toolId);
    if (!tool && opKind === 'polygon' && typeof rawOp.sides === 'number' && rawOp.sides >= 3) {
      tool = {
        id: `tool:polygon:${rawOp.sides}`,
        mapper: { kind: 'polygon', sides: rawOp.sides, closed: true, inscribed: true },
        raw: { body: { coordinate_set: { closed: true } } },
      };
    }

    const mapped = pts.length >= 2 ? mapPointsForTool(tool, pts) : pts;
    const head = toolHeadSpec(tool);
    const closed = toolEmitsClosedSet(tool);
    const defaultStyleRef = tool?.defaultStyleRef ?? 'style:primary-line';

    const coordinateSets: Record<string, unknown>[] = [];
    if (mapped.length > 0) {
      coordinateSets.push({
        id: 'path:0',
        ...(ref ? { refs: [ref] } : {}),
        closed,
        points: mapped.map((p) => ({ values: [...p.values] })),
        ...(head ? { head: { kind: head.kind, length: head.length, angle_deg: head.angleDeg } } : {}),
      });
    }
    if (textStr && pts.length > 0) {
      const anchor = pts[0]!;
      coordinateSets.push({
        id: 'label:0',
        closed: false,
        points: [{ values: [anchor.values[0] ?? 0, Math.max(0, (anchor.values[1] ?? 0) - 24)] }],
        text: {
          content: textStr,
          font_family: this.state.textFontFamily,
          font_size: 16,
          box: false,
        },
      });
    }

    return {
      id,
      target,
      tool_ref: tool?.id ?? toolId,
      style_ref: typeof rawOp.style_ref === 'string' ? rawOp.style_ref : defaultStyleRef,
      made_by: madeBy,
      layer_path: layerPath,
      created_at: new Date().toISOString(),
      body: {
        coordinate_sets: coordinateSets,
        style: styleObj,
        effects: {},
      },
    };
  }

  /** Drawing and editing with a second pen must leave the first pen’s undo history alone. */
  private readonly hands = new Map<string, Steps>();

  /** Only return what is drawn here. Never hand the operation log to a reader. */
  private editInk(by: string, request: Record<string, unknown>) {
    const {action, refs, color, width, content, dx, dy, x, y, src, sticker_id} = request;
    if (action === 'canDraw') {
      const path = request.layer ?? '/workspace/pen/' + encodeURIComponent(by);
      if (typeof path !== 'string' || this.isLayerLocked(path) || !this.isLayerVisible(path)) return false;
      return !!this.layerByPath(path) || (request.layer == null && this.state.layers.some(l => l.visible));
    }
    const paths = this.linesHere().filter(p => !bodyOf(p).rubs && this.showsAs(p) > 0 && (p.operation.raw.part ?? 1) === 1);
    if (action === 'read') return paths.map(p => ({
      ref: p.ref, by: p.madeBy, layer: p.layerPath, group: p.group, box: boxOf(p),
      color: colourOf(p.style ?? undefined), width: p.text ? (p.text.fontSize ?? 28)*(p.scale ?? 1) : p.style?.strokeWidth, text: p.text?.content,
    }));
    const hand = this.history(by);
    if (action === 'undo') return hand.back();
    if (action === 'redo') return hand.again();
    if (action === 'note' || action === 'picture' || action === 'face' || action === 'sticker') {
      if (typeof x !== 'number' || typeof y !== 'number' || !this.isHere([x,y,1,1])) return false;
      const layer_path = '/workspace/pen/' + encodeURIComponent(by);
      if (this.isLayerLocked(layer_path) || !this.isLayerVisible(layer_path)) return false;
      const at = {made_by: by, x, y, layer_path};
      let item: PlacedItemRecord | null;
      if (action === 'note' && typeof content === 'string') {
        item = this.putItem({...at, kind:'note', data:{text:content}});
      } else if (action === 'sticker' && typeof sticker_id === 'string') {
        item = this.placeSticker({...at, sticker_id});
      } else if (typeof src === 'string' && /^data:image\/(png|jpeg);base64,[a-z0-9+/]+=*$/i.test(src)) {
        item = this.placeSticker({...at, src});
      } else return false;
      if (!item) return false;
      hand.remember({again: () => this.putItem(item), back: () => this.removeItem(item.id)});
      return item.id;
    }
    if (!Array.isArray(refs) || !refs.length) return false;
    const chosen = paths.filter(p => refs.includes(p.ref));
    if (chosen.length !== refs.length) return false;
    const groups = new Set(chosen.map(p => p.group ?? p.operation.id));
    const selected = paths.filter(p => groups.has(p.group ?? p.operation.id));
    switch (action) {
      case 'move':
        if (typeof dx !== 'number' || typeof dy !== 'number' || !Number.isFinite(dx + dy)) return false;
        if (selected.some(p => p.operation.raw.cover)) return false;
        this.moveLines(selected, dx, dy, by, hand);
        return true;
      case 'erase': {
        this.takeOff(selected.map(p => p.ref), [], false, by);
        return true;
      }
      case 'group':
      case 'ungroup':
        if (action === 'group' && selected.some(p => p.operation.raw.cover)) return false;
        return this.edit(selected, {group: action === 'group' ? uid('group') : null}, by, hand);
      case 'change': {
        const edit: InkEdit = {};
        if (typeof color === 'string' && /^#[a-f0-9]{6}$/i.test(color)) edit.color = color;
        if (typeof width === 'number' && width >= 0.5 && width <= 128) edit.width = width;
        if (typeof content === 'string' && content.trim() && chosen.some(p => p.text)) edit.content = content;
        return Object.keys(edit).length > 0 && this.edit(selected, edit, by, hand);
      }
      default: return false;
    }
  }

  private history(by: string): Steps {
    if (by === this.state.actor) return this.steps;
    const steps = this.hands.get(by) ?? new Steps();
    this.hands.set(by, steps);
    return steps;
  }

  private clearInk(by: string, ids: string[], area?: Box): number {
    const marks = new Set<string>();
    const {styles,target} = this.state;
    const material = materializeMarkRecords({operations:this.activeOperationsForRender(),styles,target,includeHidden:true});
    const hidden = new Set(material.hiddenRefs);
    for (const path of material.paths) {
      const op = path.operation;
      if (!op.raw.maker_name || (op.raw.transient && !this.stopped.has(op.id)) || hidden.has(op.id)) continue;
      // An unnamed clear comes from Escape. A cover stays until somebody explicitly takes it off.
      if ((!by && op.raw.cover) || (by && op.madeBy !== by) || (ids.length && !ids.includes(op.id))) continue;
      const [x,y,w,h] = boxOf(path);
      if (area && !meet(area,[x+w/2,y+h/2,1,1])) continue;
      marks.add(op.id);
    }
    if (marks.size) this.takeOff([...marks], [], Boolean(this.screen && !this.screen.main), by || this.state.actor);
    return marks.size;
  }

  // Only the tip and the shade move between changes of shape.
  private moving = new Map<string, {path: MarkMaterialPath; group: SVGGElement}[]>();

  /** In-flight geometry is a regular operation, in its original position in
   * history. Replacing it never undoes a later drag, erase or colour change. */
  private inkFrame(rows: PenFrame[], mirror: boolean): void {
    if (rows.every(row => !row.lines && !row.gone && !row.save && row.alpha > 0 &&
        !this.stopped.has(row.id) && this.moving.get(row.id)?.[0]?.path.madeBy === row.by)) {
      for (const row of rows) {
        const parts = this.moving.get(row.id)!;
        const raw = parts[0]!.path.operation.raw;
        const sameAlpha = raw.alpha === row.alpha;
        Object.assign(raw,{part:row.part,alpha:row.alpha});
        for (const {path,group} of parts) this.progress(path,group,sameAlpha);
      }
      this.drawingHand.progress();
      return;
    }
    const ops = new Map(this.state.operations.map(op => [op.id, op]));
    let changed = false;
    for (const row of rows) {
      const old = ops.get(row.id);
      if (this.stopped.has(row.id) || (!old && row.batch && !row.cover && this.stoppedBatches.has(row.batch))) continue;
      if (old && (old.madeBy !== row.by || !old.raw.transient)) continue;
      if (row.gone) {
        if (old?.raw.transient) {
          ops.delete(row.id);
          old.body.coordinateSets.forEach((_, i) => this.groups.delete(row.id + ':set:' + i));
          changed = true;
        }
        continue;
      }
      if (!old && !row.lines) continue;
      if (row.layer && !this.layerByPath(row.layer)) continue;
      const path = old?.layerPath ?? row.layer ?? '/workspace/pen/' + encodeURIComponent(row.by);
      if (this.isLayerLocked(path) && !old) continue;
      const body = row.lines ? penBody(row) : undefined;
      if (body && row.on && !row.cover) {
        if (old) body.effects = old.body.effects;
        else {
          const pose = this.drawings.replyPose(row.on,row.picture_pose);
          if (pose) {
            const {offset,group,...transform} = pose;
            const refs = body.coordinate_sets.map((_,i) => row.id+':set:'+i);
            const shift = turn(offset,{origin:[0,0],scale:1/transform.scale,angle:-transform.rotation_deg});
            body.effects = {
              translate_by_ref: Object.fromEntries(refs.map(ref => [ref,shift])),
              transform_by_ref: Object.fromEntries(refs.map(ref => [ref,transform])),
              ...(group ? { edit_by_ref: Object.fromEntries(refs.map(ref => [ref,{group}])) } : {}),
            };
          }
        }
      }
      const raw = {
        sequence: old?.sequence ?? ++this.seq, id: row.id, target: old?.target ?? this.state.target,
        batch: row.batch ?? old?.raw.batch, cover: row.cover ?? old?.raw.cover, follows: row.follows ?? old?.raw.follows,
        made_by: row.by, maker_name: row.name ?? old?.raw.maker_name, layer_path: path, tool_ref: 'tool:draw',
        created_at: old?.createdAt ?? new Date().toISOString(),
        body: body ?? old!.body.raw,
      };
      if (row.save) {
        changed = this.draw(raw, ops, mirror) || changed;
      } else {
        const display = {...raw, transient:true, part:row.part, alpha:row.alpha};
        if (old && !row.lines) {
          ops.set(row.id, {...old, raw:display});
          changed = true;
        } else changed = this.appendOperation(display, true, ops) || changed;
      }
    }
    if (!changed) return;
    this.state.operations = [...ops.values()];
    this.renderMarks();
    if (rows.some(row => row.lines || row.gone || row.save)) this.renderChrome();
  }

  /** Every writer replaces a preview in place or adds a new operation once.
   * A batch shares the same ordered map and paints once after the last change. */
  private appendOperation(raw: Record<string, unknown>, received = false, batch?: Map<string, MarkOperationRecord>): boolean {
    const operation = { sequence: this.seq + 1, ...this.normalizeIncomingOperation(raw) };
    const [parsed] = readMarkOperationRecords([operation]);
    if (!parsed) return false;
    const ops = batch ?? new Map(this.state.operations.map(op => [op.id, op]));
    const old = ops.get(parsed.id);
    if (old && (!old.raw.transient || old.madeBy !== parsed.madeBy)) return false;
    this.seq = Math.max(this.seq, parsed.sequence ?? 0);
    if (parsed.layerPath) this.ensureLayerExists(parsed.layerPath, parsed.madeBy);
    ops.set(parsed.id, parsed);
    if (!batch) {
      this.state.operations = [...ops.values()];
      this.renderMarks();
      this.renderChrome();
    }
    if (!received) {
      this.transport.postRest('/api/marks', operation);
      this.emit('mark:operation', { operation });
    }
    return true;
  }

  private saveCustomStyle(rawStyle: Record<string, unknown>, fromServer = false): void {
    const [parsed] = readMarkStyles([rawStyle]);
    if (!parsed) return;
    this.state.styles = [...this.state.styles.filter((s) => s.id !== parsed.id), parsed];
    this.state.selectedStyleId = parsed.id;
    this.penChanged();
    if (!fromServer) {
      this.transport.postRest('/api/styles', rawStyle);
      this.emit('mark:style', { style: rawStyle });
    }
  }

  private saveCustomTool(rawTool: Record<string, unknown>, fromServer = false): void {
    const [parsed] = readMarkTools([rawTool]);
    if (!parsed) return;
    this.state.tools = [...this.state.tools.filter((t) => t.id !== parsed.id), parsed];
    this.state.selectedToolId = parsed.id;
    this.penChanged();
    if (!fromServer) {
      this.transport.postRest('/api/tools', rawTool);
      this.emit('mark:tool', { tool: rawTool });
    }
  }

  private draw(operation: Record<string, unknown> & {id: string; made_by: string},
               batch?: Map<string, MarkOperationRecord>, mirror = false): boolean {
    if (!this.appendOperation(operation, mirror, batch)) return false;
    const {id, made_by: actor} = operation;
    this.history(actor).remember({
      again: () => this.change({show_refs:[id]}, 'tool:erase', false, actor),
      back: () => this.change({hide_refs:[id]}, 'tool:erase', false, actor),
    });
    if (!batch) this.renderChrome();
    return true;
  }

  /** A step that draws nothing: lines go, come back or move. */
  private change(effects: Record<string, unknown>, toolRef = 'tool:erase', fromServer = false, actor = this.state.actor): string {
    const id = uid('mark:change');
    this.appendOperation({
      id,
      target: this.state.target,
      tool_ref: toolRef,
      made_by: actor,
      layer_path: this.state.activeLayerPath,
      created_at: new Date().toISOString(),
      body: { coordinate_sets: [], effects },
    }, fromServer);
    return id;
  }

  /** Lines and things off the screen, in one step. `fromServer`: another page saves it. */
  private takeOff(refs: readonly string[], items: readonly PlacedItemRecord[] = [], fromServer = false, actor = this.state.actor, taken: string[] = []): () => void {
    if (refs.length + items.length === 0) return () => {};
    const coverRefs = this.releaseCovers(refs);
    const restorableRefs = refs.filter((ref) => !coverRefs.has(ref));
    const ids = new Set(items.map((item) => item.id));
    const links = this.state.links.filter((link) => ids.has(link.from_id) || ids.has(link.to_id));
    // A snapshot from the service knows nothing about a stopped preview.
    const previews = this.state.operations.filter(op => op.raw.transient && !op.raw.cover && this.stopped.has(op.id)
      && op.body.coordinateSets.some((_,i) => restorableRefs.includes(op.id+':set:'+i)));
    if (restorableRefs.length + items.length === 0) {
      if (refs.length > 0) this.change({ hide_refs: refs, ...(taken.length ? {taken_off:taken} : {}) }, 'tool:erase', fromServer, actor);
      this.renderChrome();
      return () => {};
    }
    let removal: string;
    let firstRun = true;
    const step = {
      again: () => {
        for (const op of previews) this.stopped.set(op.id,true);
        const toHide = firstRun ? refs : restorableRefs;
        firstRun = false;
        if (toHide.length > 0) removal = this.change({ hide_refs: toHide, ...(taken.length ? {taken_off:taken} : {}) }, 'tool:erase', fromServer, actor);
        for (const id of ids) this.removeItem(id, fromServer);
      },
      back: () => {
        // Another hand may since have taken the same lines off. Covers are never restored without a native mask.
        const back = new Set(restorableRefs);
        for (let i = this.state.operations.length-1; i>=0 && back.size; i--) {
          const op = this.state.operations[i]!;
          if (op.id === removal) break;
          const {hide_refs,hideRefs} = op.body.effects;
          const later = hide_refs ?? hideRefs;
          if (Array.isArray(later)) for (const ref of later) back.delete(ref);
        }
        for (const op of previews) this.stopped.set(op.id,false);
        if (back.size) this.change({ show_refs: [...back] }, 'tool:erase', false, actor);
        for (const item of items) this.putItem(item);
        for (const link of links) this.linkItems(link.from_id, link.to_id, link.label, false, link);
      },
    };
    const history = this.history(actor);
    history.take(step);
    this.renderChrome();
    return () => { history.restore(step); this.renderChrome() };
  }

  private undo(): boolean {
    const [newest] = this.linesHere().filter((path) => this.isYours(path.madeBy)).slice(-1);
    // Nothing left from this time: your newest line from before goes.
    this.drawingHand.dismiss();
    const isDone = this.steps.back(newest && {
      again: () => this.change({ show_refs: [newest.ref] }),
      back: () => this.change({ hide_refs: [newest.ref] }),
    });
    this.renderChrome();
    return isDone;
  }

  private redo(): boolean {
    const isDone = this.steps.again();
    this.renderChrome();
    return isDone;
  }

  /** A sticker you put there yourself. With no place named it lands in the middle, each a little further than the last. */
  private stick(raw: Parameters<ScreenLayerHostApp['placeSticker']>[0], fromServer = false): PlacedItemRecord | null {
    const { width, height } = this.viewportEl.getBoundingClientRect();
    const aside = (this.state.items.filter((item) => item.kind === 'sticker').length % 6) * 24;
    const middle = this.clientPointToWorld(width / 2 + aside, height / 2 + aside);
    let item: PlacedItemRecord | null = null;
    this.steps.take({
      again: () => {
        item = item ? this.putItem(item) : this.placeSticker({ x: middle.x - (raw.width ?? 160) / 2, y: middle.y - (raw.height ?? 160) / 2, ...raw }, fromServer);
      },
      back: () => {
        if (item) this.removeItem(item.id);
      },
    });
    this.renderChrome();
    return item;
  }

  /** Everything these made, taken off. */
  private takeAway(makers: string[], fromServer: boolean): void {
    const things = this.whose().filter((thing) => makers.includes(thing.by));
    const ids = new Set(things.map((thing) => thing.id));
    this.takeOff(things.filter((thing) => thing.kind === 'mark').map((thing) => thing.id), this.state.items.filter((item) => ids.has(item.id)), fromServer);
  }

  private toggleLayerVisibility(path: string): void {
    const layer = this.layerByPath(path);
    if (!layer) return;
    const visible = !layer.visible;
    this.state.layers = this.state.layers.map(l => l === layer ? {...l, visible} : l);
    this.state.soloLayerPath = null;
    this.renderAll();
    this.transport.postRest('/api/layers', {action:'update', path, visible, made_by:layer.made_by}, 'PATCH');
    this.emit('layer:toggle', { path });
  }

  private setLayerOpacity(path: string, opacity: number, committed = true): void {
    const clamped = clampOpacity(opacity, 1);
    const prevOpacity = this.layerOpacity(path);
    this.state.layers = this.state.layers.map((l) =>
      l.path === path ? { ...l, opacity: clamped } : l,
    );

    // Crossing 0 <-> >0 adds or removes item nodes, and crossing half a question's hold on your pointer; otherwise update their opacity in-place
    // so dragging the range slider stays smooth without destroying the input mid-drag.
    this.renderMarks();
    if ((prevOpacity === 0) !== (clamped === 0) || (prevOpacity < HARDLY_SEEN) !== (clamped < HARDLY_SEEN)) {
      this.renderItems();
    } else {
      const escaped = typeof CSS !== 'undefined' && CSS.escape ? CSS.escape(path) : path.replace(/"/g, '\\"');
      const cards = this.itemsLayerEl.querySelectorAll<HTMLElement>(`.sl-item-card[data-layer-path="${escaped}"]`);
      for (const card of cards) {
        card.style.opacity = String(clamped);
        card.dataset.layerOpacity = String(clamped);
      }
    }

    this.emit('layer:opacity', { path, opacity: clamped, committed });
    if (committed) {
      this.transport.postRest('/api/layers', { action: 'set_opacity', path, opacity: clamped }, 'PATCH');
    }
  }

  private toggleLayerSelect(path: string, selected: boolean): void {
    const set = new Set(this.state.selectedLayerPaths);
    if (selected) {
      set.add(path);
    } else {
      set.delete(path);
    }
    this.selectLayers([...set]);
  }

  private selectLayers(layerPaths: readonly string[]): void {
    const valid = new Set(this.state.layers.map((l) => l.path));
    const next = [...new Set(layerPaths.filter((p) => valid.has(p)))];
    this.state.selectedLayerPaths = next;
    const selectedSet = new Set(next);
    this.state.layers = this.state.layers.map((l) => ({
      ...l,
      selected: selectedSet.has(l.path),
    }));
    this.renderChrome();
    this.emit('layer:select', { selected_paths: [...next] });
    this.transport.postRest('/api/layers', { action: 'select_layers', paths: [...next] }, 'PATCH');
  }

  private mergeSelectedLayers(targetName?: string): LayerRecord | null {
    const selectedSet = new Set(this.state.selectedLayerPaths);
    const chosen = this.state.layers.filter((l) => selectedSet.has(l.path));
    if (chosen.length < 2) return null;

    const primary = chosen[0]!;
    const sourcePaths = chosen.map((l) => l.path);
    const removedSet = new Set(sourcePaths.slice(1));
    const targetPath = primary.path;

    const mergedFrom = [
      ...new Set([
        ...(primary.merged_from_layers ?? []),
        ...sourcePaths,
      ]),
    ];

    const mergedLayer: LayerRecord = {
      ...primary,
      name: targetName?.trim() || primary.name,
      visible: true,
      selected: false,
      merged_from_layers: mergedFrom,
    };

    // Preserve every operation's & item's original `made_by` while reassigning `layer_path`.
    this.state.operations = this.state.operations.map((op) => {
      if (!op.layerPath || !removedSet.has(op.layerPath)) return op;
      const rawCopy = {
        ...op.raw,
        layer_path: targetPath,
      };
      return {
        ...op,
        layerPath: targetPath,
        raw: rawCopy,
      };
    });

    this.state.items = this.state.items.map((item) =>
      removedSet.has(item.layer_path) ? { ...item, layer_path: targetPath } : item,
    );

    this.state.layers = this.state.layers
      .filter((l) => !removedSet.has(l.path))
      .map((l) => (l.path === targetPath ? mergedLayer : { ...l, selected: false }));

    this.state.selectedLayerPaths = [];
    this.state.activeLayerPath = targetPath;
    if (this.state.soloLayerPath && removedSet.has(this.state.soloLayerPath)) {
      this.state.soloLayerPath = targetPath;
    }

    this.renderAll();
    this.emit('layer:merge', {
      source_paths: sourcePaths,
      target_path: targetPath,
      merged_from_layers: mergedFrom,
    });
    this.transport.postRest(
      '/api/layers',
      { action: 'merge_layers', paths: sourcePaths, target_path: targetPath, name: mergedLayer.name },
      'POST',
    );
    return mergedLayer;
  }

  private viewAllLayers(): void {
    this.state.soloLayerPath = null;
    this.state.layers = this.state.layers.map((l) => ({
      ...l,
      visible: true,
      opacity: clampOpacity(l.opacity, 1) <= 0 ? 1 : clampOpacity(l.opacity, 1),
    }));
    this.renderAll();
    const paths = this.state.layers.map((l) => l.path);
    this.emit('layer:view_all', { layer_paths: paths });
    this.transport.postRest('/api/layers', { action: 'view_all' }, 'PATCH');
  }

  private setLayerLook(
    path: string,
    look: { look_ref?: string; accent?: string; theme?: Record<string, unknown> },
  ): void {
    this.ensureLayerExists(path);
    this.state.layers = this.state.layers.map((l) =>
      l.path === path
        ? {
            ...l,
            ...(look.look_ref !== undefined ? { look_ref: look.look_ref } : {}),
            ...(look.accent !== undefined ? { accent: look.accent } : {}),
            ...(look.theme !== undefined ? { theme: look.theme } : {}),
          }
        : l,
    );
    this.renderAll();
    this.emit('layer:look', { path, ...look });
  }

  private createLayer(name: string): void {
    const slug = name.toLowerCase().replace(/[^a-z0-9_-]+/g, '-').replace(/^-|-$/g, '') || 'layer';
    const path = `/workspace/${slug}`;
    if (!this.state.layers.some((l) => l.path === path)) {
      const layer: LayerRecord = {
        path,
        name,
        made_by: this.state.actor,
        visible: true,
        opacity: 1,
        selected: false,
      };
      this.state.layers = [...this.state.layers, layer];
      this.transport.postRest('/api/layers', { action: 'create', layer });
      this.emit('layer:create', { layer });
    }
    this.state.activeLayerPath = path;
    this.renderAll();
  }

  private computeDurationMs(rawOps: readonly Record<string, unknown>[]): number {
    const times = rawOps
      .map((op) => Date.parse(String(op.created_at ?? '')))
      .filter((t) => Number.isFinite(t));
    if (times.length < 2) return rawOps.length * 400;
    return Math.max(0, Math.max(...times) - Math.min(...times));
  }

  private saveSession(name?: string): SessionSnapshotRecord {
    const rawOps = this.state.operations.filter((op) => !op.raw.cover).map((op) => structuredClone(op.raw));
    const id = uid('session');
    const session: SessionSnapshotRecord = {
      id,
      name: name?.trim() || `Session ${this.state.sessions.length + 1}`,
      created_at: new Date().toISOString(),
      event_count: rawOps.length,
      duration_ms: this.computeDurationMs(rawOps),
      operations: rawOps,
      items: structuredClone(this.state.items),
      layers: structuredClone(this.state.layers),
      camera: { ...this.state.camera },
    };
    this.state.sessions = [session, ...this.state.sessions];
    this.renderChrome();
    this.emit('session:save', {
      session_id: session.id,
      name: session.name,
      event_count: session.event_count,
      duration_ms: session.duration_ms,
      snapshot: session,
    });
    this.transport.postRest('/api/sessions', { action: 'save', session });
    return session;
  }

  private listSessions(): SessionSnapshotRecord[] {
    const snapshot = structuredClone(this.state.sessions);
    this.emit('session:list', {
      count: snapshot.length,
      session_ids: snapshot.map((s) => s.id),
    });
    return snapshot;
  }

  private stopReplayTimer(): void {
    if (this.replayTimer !== null) {
      window.clearInterval(this.replayTimer);
      this.replayTimer = null;
    }
  }

  private replaySession(
    sessionId: string,
    options: { positionRatio?: number; atIndex?: number; atMs?: number; play?: boolean } = {},
    preserveScrubberDom = false,
  ): void {
    this.stopReplayTimer();
    const session = this.state.sessions.find((s) => s.id === sessionId);
    const totalEvents = session ? session.operations.length : this.state.operations.length;
    const durationMs = session
      ? session.duration_ms
      : this.computeDurationMs(this.state.operations.map((o) => o.raw));

    let atIndex: number;
    if (typeof options.atIndex === 'number' && Number.isFinite(options.atIndex)) {
      atIndex = Math.max(0, Math.min(totalEvents, Math.round(options.atIndex)));
    } else if (typeof options.atMs === 'number' && Number.isFinite(options.atMs) && durationMs > 0) {
      const ratio = Math.max(0, Math.min(1, options.atMs / durationMs));
      atIndex = Math.round(ratio * totalEvents);
    } else if (typeof options.positionRatio === 'number' && Number.isFinite(options.positionRatio)) {
      const ratio = Math.max(0, Math.min(1, options.positionRatio));
      atIndex = Math.round(ratio * totalEvents);
    } else {
      atIndex = totalEvents;
    }

    const positionRatio = totalEvents > 0 ? atIndex / totalEvents : 1;
    const atMs = Math.round(durationMs * positionRatio);
    const playing = Boolean(options.play) && totalEvents > 0;

    this.state.replay = {
      active: true,
      sessionId: session ? session.id : sessionId,
      playing,
      atIndex,
      totalEvents,
      positionRatio,
      atMs,
      durationMs,
    };

    this.renderItems();
    this.renderMarks();
    if (!preserveScrubberDom || playing) {
      this.renderChrome();
    }

    this.emit('session:replay', {
      session_id: this.state.replay.sessionId,
      position_ratio: positionRatio,
      at_index: atIndex,
      at_ms: atMs,
      total_events: totalEvents,
      playing,
    });

    if (playing) {
      this.replayTimer = window.setInterval(() => {
        if (!this.state.replay.active || !this.state.replay.playing) {
          this.stopReplayTimer();
          return;
        }
        const nextIdx = this.state.replay.atIndex + 1;
        if (nextIdx > this.state.replay.totalEvents) {
          this.stopReplayTimer();
          this.state.replay = { ...this.state.replay, playing: false };
          this.renderChrome();
          return;
        }
        const nextRatio = this.state.replay.totalEvents > 0 ? nextIdx / this.state.replay.totalEvents : 1;
        this.state.replay = {
          ...this.state.replay,
          atIndex: nextIdx,
          positionRatio: nextRatio,
          atMs: Math.round(this.state.replay.durationMs * nextRatio),
        };
        this.renderMarks();
        this.renderChrome();
        this.emit('session:replay', {
          session_id: this.state.replay.sessionId,
          position_ratio: nextRatio,
          at_index: nextIdx,
          at_ms: this.state.replay.atMs,
          total_events: this.state.replay.totalEvents,
          playing: true,
        });
      }, 350);
    }
  }

  private exitReplay(): void {
    this.stopReplayTimer();
    const prevId = this.state.replay.sessionId;
    this.state.replay = emptyReplayState();
    this.renderAll();
    this.emit('session:replay', {
      session_id: prevId,
      live: true,
      playing: false,
    });
  }

  private clientPointToWorld(clientX?: number, clientY?: number): { x: number; y: number } {
    const rect = this.viewportEl.getBoundingClientRect();
    const cx = typeof clientX === 'number' && Number.isFinite(clientX)
      ? clientX - rect.left
      : (rect.width > 0 ? rect.width / 2 : 360);
    const cy = typeof clientY === 'number' && Number.isFinite(clientY)
      ? clientY - rect.top
      : (rect.height > 0 ? rect.height / 2 : 240);
    const zoom = Math.max(0.1, this.state.camera.zoom || 1);
    return {
      x: (cx - this.state.camera.pan_x) / zoom,
      y: (cy - this.state.camera.pan_y) / zoom,
    };
  }

  private placeSticker(raw: {
    id?: string;
    sticker_id?: string;
    src?: string;
    title?: string;
    x?: number;
    y?: number;
    width?: number;
    height?: number;
    rotation_deg?: number;
    layer_path?: string;
    made_by?: string;
  }, fromServer = false): PlacedItemRecord | null {
    const catalogHit = raw.sticker_id
      ? STARTER_STICKER_CATALOG.find((s) => s.id === raw.sticker_id || s.slug === raw.sticker_id)
      : undefined;
    const src = (raw.src || (catalogHit ? resolveStickerAssetUrl(catalogHit) : '')).trim();
    if (!src) return null;
    const width = Number.isFinite(raw.width) ? Math.max(48, Math.min(960, raw.width!)) : (catalogHit?.default_size?.width ?? 160);
    const height = Number.isFinite(raw.height) ? Math.max(48, Math.min(960, raw.height!)) : (catalogHit?.default_size?.height ?? 160);
    const fallbackWorld = this.clientPointToWorld(this.lastPointerClient?.x, this.lastPointerClient?.y);
    const x = Number.isFinite(raw.x) ? raw.x! : Math.round(fallbackWorld.x - width / 2);
    const y = Number.isFinite(raw.y) ? raw.y! : Math.round(fallbackWorld.y - height / 2);
    const placed = this.putItem(
      {
        id: raw.id || uid('sticker'),
        kind: 'sticker',
        title: raw.title || catalogHit?.label || 'Sticker',
        layer_path: raw.layer_path || this.state.activeLayerPath,
        made_by: raw.made_by || this.state.actor,
        x,
        y,
        width,
        height,
        rotation_deg: Number.isFinite(raw.rotation_deg) ? raw.rotation_deg : 0,
        data: {
          src,
          title: raw.title || catalogHit?.label || 'Sticker',
          width,
          height,
          transparent: true,
          ...(raw.sticker_id ? { sticker_id: raw.sticker_id } : {}),
        },
      },
      fromServer,
    );
    if (!fromServer) this.emit('sticker:placed', { item: placed });
    return placed;
  }

  private setPointerStyle(style: PointerStyleMode): void {
    const normalized: PointerStyleMode = style === 'stretchy_arm' ? 'stretchy_arm' : 'standard';
    if (this.state.pointerStyle === normalized) return;
    this.state.pointerStyle = normalized;
    this.renderChrome();
    this.renderCursors();
    this.emit('pointer:style', { style: normalized });
  }

  private renderCursors(): void {
    while (this.cursorsSvgEl.firstChild) this.cursorsSvgEl.removeChild(this.cursorsSvgEl.firstChild);
    const entries = Object.values(this.state.cursors);
    if (entries.length === 0) return;
    const vw = typeof window !== 'undefined' && window.innerWidth > 0 ? window.innerWidth : 1280;
    const vh = typeof window !== 'undefined' && window.innerHeight > 0 ? window.innerHeight : 800;

    if (this.state.pointerStyle !== 'stretchy_arm') {
      for (const cursor of entries) {
        const sx = this.state.camera.pan_x + cursor.x * this.state.camera.zoom;
        const sy = this.state.camera.pan_y + cursor.y * this.state.camera.zoom;
        const g = document.createElementNS(SVG_NS, 'g');
        g.setAttribute('data-actor-cursor', cursor.actor_id);
        g.setAttribute('transform', `translate(${sx}, ${sy})`);

        const halo = document.createElementNS(SVG_NS, 'circle');
        halo.setAttribute('cx', '0');
        halo.setAttribute('cy', '0');
        halo.setAttribute('r', cursor.poking ? '15' : '11');
        halo.setAttribute('fill', 'var(--accent-soft, rgba(255, 29, 29, 0.16))');

        const dot = document.createElementNS(SVG_NS, 'circle');
        dot.setAttribute('cx', '0');
        dot.setAttribute('cy', '0');
        dot.setAttribute('r', cursor.poking ? '6.5' : '5');
        dot.setAttribute('fill', 'var(--accent-primary, #ff1d1d)');
        dot.setAttribute('stroke', 'var(--bg-surface, #fffdf8)');
        dot.setAttribute('stroke-width', '2');

        const rawLabel = (cursor.label || cursor.actor_id || '').trim();
        if (rawLabel) {
          const shortLabel = rawLabel.length > 18 ? `${rawLabel.slice(0, 17)}...` : rawLabel;
          const pillW = Math.max(40, shortLabel.length * 6.8 + 14);
          const placeLeft = sx + 12 + pillW > vw - 8;
          const lx = placeLeft ? -10 - pillW : 10;
          const ly = sy + 28 > vh - 8 ? -28 : 8;

          const pill = document.createElementNS(SVG_NS, 'rect');
          pill.setAttribute('x', String(lx));
          pill.setAttribute('y', String(ly));
          pill.setAttribute('width', String(pillW));
          pill.setAttribute('height', '20');
          pill.setAttribute('rx', '6');
          pill.setAttribute('fill', 'var(--surface-panel, rgba(255, 253, 248, 0.94))');
          pill.setAttribute('stroke', 'var(--border-subtle, rgba(25, 25, 25, 0.14))');
          pill.setAttribute('stroke-width', '1');

          const text = document.createElementNS(SVG_NS, 'text');
          text.setAttribute('x', String(lx + pillW / 2));
          text.setAttribute('y', String(ly + 13.5));
          text.setAttribute('text-anchor', 'middle');
          text.setAttribute('fill', 'var(--text-primary, #191919)');
          text.setAttribute('font-size', '11');
          text.setAttribute('font-weight', '600');
          text.setAttribute('font-family', 'var(--font-sans, system-ui, sans-serif)');
          text.textContent = shortLabel;

          g.append(halo, dot, pill, text);
        } else {
          g.append(halo, dot);
        }
        this.cursorsSvgEl.appendChild(g);
      }
      return;
    }

    for (const cursor of entries) {
      const sx = this.state.camera.pan_x + cursor.x * this.state.camera.zoom;
      const sy = this.state.camera.pan_y + cursor.y * this.state.camera.zoom;
      const fromRight = sx > vw * 0.5;
      const anchorX = fromRight ? vw : 0;
      const anchorY = Math.max(48, Math.min(vh - 48, sy + 72));
      const dx = sx - anchorX;
      const dy = sy - anchorY;
      const dist = Math.max(1, Math.hypot(dx, dy));
      const elbowX = anchorX + dx * 0.48;
      const elbowY = anchorY + dy * 0.48 + Math.min(64, dist * 0.14);
      const sleeveW = Math.max(10, Math.min(24, 24 - (dist / 900) * 12));

      const g = document.createElementNS(SVG_NS, 'g');
      g.setAttribute('data-actor-arm', cursor.actor_id);

      const arm = document.createElementNS(SVG_NS, 'path');
      arm.setAttribute('d', `M ${anchorX} ${anchorY} Q ${elbowX} ${elbowY} ${sx} ${sy}`);
      arm.setAttribute('fill', 'none');
      arm.setAttribute('stroke', 'var(--accent-primary, #2e70fa)');
      arm.setAttribute('stroke-width', String(sleeveW));
      arm.setAttribute('stroke-linecap', 'round');
      arm.setAttribute('opacity', '0.92');

      const hand = document.createElementNS(SVG_NS, 'circle');
      hand.setAttribute('cx', String(sx));
      hand.setAttribute('cy', String(sy));
      hand.setAttribute('r', cursor.poking ? '9' : '7');
      hand.setAttribute('fill', '#ffd4b0');
      hand.setAttribute('stroke', '#1c1d22');
      hand.setAttribute('stroke-width', '2');

      g.append(arm, hand);
      this.cursorsSvgEl.appendChild(g);
    }
  }

  private putItem(raw: Partial<PlacedItemRecord> & { kind: string }, fromServer = false): PlacedItemRecord {
    const descriptor = resolveScreenOrBoardKind(raw.kind);
    const defaultSize = descriptor.default_size ?? { width: 380, height: 260 };
    const id = raw.id || uid('item');
    const item: PlacedItemRecord = {
      id,
      kind: raw.kind,
      layer_path: raw.layer_path || this.state.activeLayerPath,
      made_by: raw.made_by || this.state.actor,
      title: raw.title ?? descriptor.label ?? raw.kind,
      x: Number.isFinite(raw.x) ? raw.x! : 120,
      y: Number.isFinite(raw.y) ? raw.y! : 120,
      width: Number.isFinite(raw.width) ? raw.width! : defaultSize.width,
      height: Number.isFinite(raw.height) ? raw.height! : defaultSize.height,
      rotation_deg: Number.isFinite(raw.rotation_deg) ? Number(raw.rotation_deg) : 0,
      crop: raw.crop ? structuredClone(raw.crop) : null,
      locked: Boolean(raw.locked ?? false),
      locked_by: raw.locked_by ?? null,
      ...(raw.last_acted_by !== undefined ? { last_acted_by: raw.last_acted_by } : {}),
      ...(raw.media_anchor ? { media_anchor: structuredClone(raw.media_anchor) } : {}),
      ...(raw.reactions ? { reactions: structuredClone(raw.reactions) } : {}),
      ...(raw.votes ? { votes: structuredClone(raw.votes) } : {}),
      ...(raw.pinned_reasons ? { pinned_reasons: structuredClone(raw.pinned_reasons) } : {}),
      ...(raw.seen_by ? { seen_by: structuredClone(raw.seen_by) } : {}),
      z_index: raw.z_index ?? this.state.items.length + 1,
      selected: raw.selected ?? false,
      ...(raw.reason !== undefined ? { reason: String(raw.reason) } : {}),
      ...(raw.step_id !== undefined ? { step_id: String(raw.step_id) } : {}),
      ...(raw.job_id !== undefined ? { job_id: String(raw.job_id) } : {}),
      ...(raw.ttl_mode !== undefined ? { ttl_mode: String(raw.ttl_mode) } : {}),
      ...(raw.fade_policy ? { fade_policy: structuredClone(raw.fade_policy) } : {}),
      created_at: raw.created_at ?? new Date().toISOString(),
      updated_at: raw.updated_at ?? new Date().toISOString(),
      data: raw.data ? structuredClone(raw.data) : {},
      ...(raw.version_tree ? { version_tree: structuredClone(raw.version_tree) } : {}),
    };
    const hasA2uiShorthand =
      typeof (descriptor as { a2ui_component?: string }).a2ui_component === 'string' &&
      Boolean((descriptor as { a2ui_component?: string }).a2ui_component) &&
      !Array.isArray(item.data.messages) &&
      !item.data.recipe &&
      !item.data.spec;
    if (
      isCard(item) &&
      !hasA2uiShorthand &&
      descriptor.supports_improve &&
      Number(item.data.level ?? 2) === 2 &&
      !(typeof item.data.tool === 'string' && typeof item.data.address === 'string') &&
      typeof item.data.custom_path !== 'string' &&
      typeof item.data.level3_url !== 'string'
    ) {
      ensureItemVersionTree(item);
    }
    this.ensureLayerExists(item.layer_path, item.made_by);
    const exists = this.state.items.some((i) => i.id === item.id);
    this.state.items = exists
      ? this.state.items.map((i) => (i.id === item.id ? item : i))
      : [...this.state.items, item];
    if (!this.isFilling) {
      this.renderItems();
      // A sheet or a page brings lines with it, or takes them away.
      if (!isCard(item)) this.renderMarks();
      this.renderChrome();
      this.ensureFadeTicker();
    }
    if (!fromServer) {
      this.transport.postRest('/api/items', { action: 'put', item });
      this.emit('item:put', { item });
    }
    return item;
  }

  private moveItem(id: string, x: number, y: number, fromServer = false): void {
    this.state.items = this.state.items.map((i) => (i.id === id ? { ...i, x, y } : i));
    const escaped = typeof CSS !== 'undefined' && CSS.escape ? CSS.escape(id) : id.replace(/"/g, '\\"');
    const el = this.itemsLayerEl.querySelector<HTMLElement>(`[data-item-id="${escaped}"]`);
    if (el) {
      el.style.left = `${x}px`;
      el.style.top = `${y}px`;
    }
    this.reportQuestions();
    this.renderLinks();
    if (!fromServer) {
      this.transport.postRest('/api/items', { action: 'move', id, x, y });
      this.emit('item:move', { id, x, y });
    }
  }

  private resizeItem(id: string, width: number, height: number, fromServer = false): void {
    const existing = this.state.items.find((i) => i.id === id);
    const escaped = typeof CSS !== 'undefined' && CSS.escape ? CSS.escape(id) : id.replace(/"/g, '\\"');
    const el = this.itemsLayerEl.querySelector<HTMLElement>(`[data-item-id="${escaped}"]`);
    const waiting = Boolean(el?.dataset.waiting);
    const minW = existing?.kind === 'sticker' ? 48 : waiting ? WAITING_MIN_WIDTH : 160;
    const minH = existing?.kind === 'sticker' ? 48 : waiting ? WAITING_MIN_HEIGHT : 96;
    const w = Math.max(minW, width);
    const h = Math.max(minH, height);
    this.state.items = this.state.items.map((i) => (i.id === id ? { ...i, width: w, height: h } : i));
    if (el) {
      el.style.width = `${w}px`;
      el.style.height = `${h}px`;
    }
    this.reportQuestions();
    this.renderLinks();
    if (!fromServer) {
      this.transport.postRest('/api/items', { action: 'resize', id, width: w, height: h });
      this.emit('item:resize', { id, width: w, height: h });
    }
  }

  private removeItem(id: string, fromServer = false): void {
    this.state.items = this.state.items.filter((i) => i.id !== id);
    this.state.links = this.state.links.filter((l) => l.from_id !== id && l.to_id !== id);
    this.renderItems();
    if (!fromServer) {
      this.transport.postRest('/api/items', { action: 'remove', id }, 'DELETE');
      this.emit('item:remove', { id });
    }
  }

  private linkItems(fromId: string, toId: string, label = '', fromServer = false, explicit?: Partial<ItemLinkRecord>): ItemLinkRecord {
    const link: ItemLinkRecord = {
      id: explicit?.id || uid('link'),
      from_id: fromId,
      to_id: toId,
      label: explicit?.label ?? label,
      made_by: explicit?.made_by ?? this.state.actor,
      created_at: explicit?.created_at ?? new Date().toISOString(),
    };
    this.state.links = [...this.state.links.filter((l) => l.id !== link.id), link];
    this.renderLinks();
    if (!fromServer) {
      this.transport.postRest('/api/links', {...link}, 'POST');
      this.emit('link:created', { link });
    }
    return link;
  }

  private unlinkItems(linkId: string, fromServer = false): void {
    this.state.links = this.state.links.filter((l) => l.id !== linkId);
    this.renderLinks();
    if (!fromServer) {
      this.transport.postRest(`/api/links/${encodeURIComponent(linkId)}`, { id: linkId }, 'DELETE');
      this.emit('link:deleted', { id: linkId });
    }
  }

  private addComment(
    itemId: string,
    text: string,
    parentCommentId: string | null = null,
    fromServer = false,
    explicit?: Partial<ItemCommentRecord>,
  ): ItemCommentRecord {
    const comment: ItemCommentRecord = {
      id: explicit?.id || uid('comment'),
      item_id: itemId,
      text: text.trim(),
      made_by: explicit?.made_by ?? this.state.actor,
      parent_comment_id: explicit?.parent_comment_id ?? parentCommentId,
      created_at: explicit?.created_at ?? new Date().toISOString(),
    };
    const existing = this.state.commentsByItem[itemId] ?? [];
    if (!existing.some((c) => c.id === comment.id)) {
      this.state.commentsByItem = {
        ...this.state.commentsByItem,
        [itemId]: [...existing, comment],
      };
    }
    this.renderItems();
    if (!fromServer) {
      this.transport.postRest(`/api/items/${encodeURIComponent(itemId)}/comments`, {
        id: comment.id,
        text: comment.text,
        made_by: comment.made_by,
        parent_comment_id: comment.parent_comment_id,
      });
      this.emit('comment:added', { item_id: itemId, comment });
    }
    return comment;
  }

  private async getItemWhy(itemId: string, question = 'why did you put this here?'): Promise<Record<string, unknown>> {
    const item = this.state.items.find((i) => i.id === itemId);
    try {
      if (typeof fetch === 'function' && typeof window !== 'undefined' && window.location.protocol.startsWith('http')) {
        const res = await fetch(
          `/api/items/${encodeURIComponent(itemId)}/why?question=${encodeURIComponent(question)}`,
        );
        if (res.ok) {
          const payload = (await res.json()) as Record<string, unknown>;
          if (typeof payload.text === 'string') {
            this.whyTextByItem.set(itemId, payload.text);
          }
          return payload;
        }
      }
    } catch {
      // Offline / static host fallback below
    }
    const reason = item?.reason ?? (typeof item?.data?.reason === 'string' ? item.data.reason : undefined);
    const text = reason
      ? `${item?.made_by ?? 'Actor'} placed ${item?.title ?? itemId}. Why: ${reason.replace(/\.$/, '')}.`
      : 'No reason was written for this item yet.';
    this.whyTextByItem.set(itemId, text);
    return { ok: true, item_id: itemId, text, reason: reason ?? null, step_id: item?.step_id ?? null };
  }

  private finishJob(jobId: string, fromServer = false): string[] {
    const removedIds = this.state.items
      .filter((it) => it.job_id === jobId && it.ttl_mode === 'job')
      .map((it) => it.id);
    if (removedIds.length > 0) {
      const removedSet = new Set(removedIds);
      this.state.items = this.state.items.filter((it) => !removedSet.has(it.id));
      this.state.links = this.state.links.filter((l) => !removedSet.has(l.from_id) && !removedSet.has(l.to_id));
      this.renderItems();
    }
    if (!fromServer) {
      this.transport.postRest(`/api/jobs/${encodeURIComponent(jobId)}/finish`, { made_by: this.state.actor });
      this.emit('job:finished', { job_id: jobId, removed_ids: removedIds });
    }
    return removedIds;
  }

  private renderLinks(): void {
    this.linksSvgEl.innerHTML = '';
    const visibleItems = this.visibleItemsForRender();
    const byId = new Map<string, PlacedItemRecord>();
    for (const it of visibleItems) byId.set(it.id, it);

    for (const link of this.state.links) {
      const src = byId.get(link.from_id);
      const dst = byId.get(link.to_id);
      if (!src || !dst) continue;

      const x1 = src.x + src.width / 2;
      const y1 = src.y + src.height / 2;
      const x2 = dst.x + dst.width / 2;
      const y2 = dst.y + dst.height / 2;

      const g = document.createElementNS(SVG_NS, 'g');
      g.setAttribute('class', 'sl-link-group');
      g.setAttribute('data-testid', 'item-link-arrow');
      g.setAttribute('data-link-id', link.id);
      g.setAttribute('data-from-id', link.from_id);
      g.setAttribute('data-to-id', link.to_id);
      g.setAttribute('data-x1', x1.toFixed(1));
      g.setAttribute('data-y1', y1.toFixed(1));
      g.setAttribute('data-x2', x2.toFixed(1));
      g.setAttribute('data-y2', y2.toFixed(1));

      const line = document.createElementNS(SVG_NS, 'line');
      line.setAttribute('class', 'sl-link-line');
      line.setAttribute('x1', x1.toFixed(2));
      line.setAttribute('y1', y1.toFixed(2));
      line.setAttribute('x2', x2.toFixed(2));
      line.setAttribute('y2', y2.toFixed(2));
      g.appendChild(line);

      const angle = Math.atan2(y2 - y1, x2 - x1);
      const headLen = 11;
      const spread = Math.PI / 7;
      const ax1 = x2 - headLen * Math.cos(angle - spread);
      const ay1 = y2 - headLen * Math.sin(angle - spread);
      const ax2 = x2 - headLen * Math.cos(angle + spread);
      const ay2 = y2 - headLen * Math.sin(angle + spread);
      const head = document.createElementNS(SVG_NS, 'path');
      head.setAttribute('class', 'sl-link-line');
      head.setAttribute('d', `M ${ax1.toFixed(2)} ${ay1.toFixed(2)} L ${x2.toFixed(2)} ${y2.toFixed(2)} L ${ax2.toFixed(2)} ${ay2.toFixed(2)}`);
      g.appendChild(head);

      if (link.label) {
        const txt = document.createElementNS(SVG_NS, 'text');
        txt.setAttribute('class', 'sl-link-label');
        txt.setAttribute('x', ((x1 + x2) / 2).toFixed(2));
        txt.setAttribute('y', ((y1 + y2) / 2 - 6).toFixed(2));
        txt.setAttribute('text-anchor', 'middle');
        txt.textContent = link.label;
        g.appendChild(txt);
      }

      this.linksSvgEl.appendChild(g);
    }
  }

  private syncItemSelectionClasses(): void {
    const cards = this.itemsLayerEl.querySelectorAll<HTMLElement>('.sl-item-card');
    for (const card of cards) {
      card.classList.toggle('is-selected', card.dataset.itemId === this.state.selectedItemId);
    }
  }

  private patchScreenItem(
    itemId: string,
    ops: unknown[],
    actor = this.state.actor,
    note = '',
    fromServer = false,
  ): RecipeVersionNode {
    const item = this.state.items.find((i) => i.id === itemId);
    if (!item) throw new Error(`Unknown placed screen item: ${itemId}`);
    const tree = ensureItemVersionTree(item);
    const { tree: nextTree, version } = applyChildPatch(tree, tree.headId, actor, ops, { note }) as {
      tree: RecipeVersionTree;
      version: RecipeVersionNode;
    };
    item.version_tree = nextTree;
    item.data.recipe = version.recipe;
    this.renderItems();
    if (!fromServer) {
      this.transport.postRest('/api/screens/patch', { item_id: itemId, parent_version_id: tree.headId, actor, ops, note });
      this.emit('screen:patch', { item_id: itemId, version });
    }
    return version;
  }

  private revertScreenItem(
    itemId: string,
    targetVersionId: string,
    actor = this.state.actor,
    fromServer = false,
  ): RecipeVersionNode {
    const item = this.state.items.find((i) => i.id === itemId);
    if (!item) throw new Error(`Unknown placed screen item: ${itemId}`);
    const tree = ensureItemVersionTree(item);
    const { tree: nextTree, version } = revertToVersion(tree, targetVersionId, actor) as {
      tree: RecipeVersionTree;
      version: RecipeVersionNode;
    };
    item.version_tree = nextTree;
    item.data.recipe = version.recipe;
    this.renderItems();
    if (!fromServer) {
      this.transport.postRest('/api/screens/revert', { item_id: itemId, target_version_id: targetVersionId, actor });
      this.emit('screen:revert', { item_id: itemId, version });
    }
    return version;
  }

  private setInteractive(interactive: boolean): void {
    const next = Boolean(interactive);
    this.state.interactive = next;
    this.state.toolbarVisible = next;
    this.state.panel = null;
    this.drawingHand.dismiss();
    if (!next) {
      this.state.selectedMarkRef = null;
      this.finishText?.();
      this.cancelPointer();
      // At rest everything is where it was put.
      if (this.screen && this.isMoved()) this.look(this.normal);
    }
    // A sheet and what's on it are only there while you draw.
    this.drawings.drawingIsOpen(next);
    this.renderMarks();
    this.updatePointerMode();
    this.renderChrome();
    this.emit('mode:interactive', { interactive: this.state.interactive });
  }

  private applyCameraTransform(): void {
    const transform = cameraTransformCss(this.state.camera);
    if (this.worldEl.style.transform !== transform) {
      this.worldEl.style.transform = transform;
      this.drawingHand.moved();
    }
    this.reportQuestions();
    window.clearTimeout(this.inkTimer);
    this.inkTimer = window.setTimeout(() => this.lookAtInk(), RESTS);
  }

  /** It goes to an AI. The app hears of it and sends it. */
  private async give(): Promise<void> {
    const drawing = await this.toGive();
    if (drawing) this.emit('drawing:give', { ...drawing });
  }

  private async toGive(): Promise<Given | null> {
    this.finishText?.();
    return this.drawings.give();
  }

  private renderMarks(): void {
    this.moving.clear();
    const groups: {path:MarkMaterialPath; group:SVGGElement}[] = [];
    let selected: MarkMaterialPath | undefined;
    const lines: Line[] = [];
    const strokes: Stroke[] = [];
    for (const path of this.visibleMaterial().paths) {
      if (path.mediaAnchor && path.mediaAnchor.media_ref in this.state.mediaPlaybackByRef) {
        const curT = this.state.mediaPlaybackByRef[path.mediaAnchor.media_ref]!;
        const start = Number(path.mediaAnchor.time_ms ?? 0);
        const dur = Number(path.mediaAnchor.duration_ms ?? 3000);
        if (curT < start || curT > start + dur) continue;
      }
      if (this.state.interactive && path.ref === this.state.selectedMarkRef) selected = path;
      const stroke = this.strokeOf(path);
      if (stroke && !stroke.rubs) strokes.push(stroke);
      if (!bodyOf(path).rubs) {
        const group = this.groupOf(path, Boolean(stroke));
        groups.push({path,group});
        if (path.operation.raw.transient) {
          const parts = this.moving.get(path.operation.id) ?? [];
          parts.push({path,group});
          this.moving.set(path.operation.id,parts);
        }
        const box = boxOf(path);
        if (this.mayErase(path) && this.showsAs(path) > 0) lines.push({path,box,group,stroke});
      }
    }
    let next: Node | null = this.marksSvgEl.firstChild;
    const place = (group:SVGGElement) => {
      if (group === next) next = next.nextSibling;
      else this.marksSvgEl.insertBefore(group, next);
    }
    inPaintOrder(groups, ({group}) => {
      const pen=penOf(group);
      if (pen) place(pen.edge);
    }, ({group}) => place(group));
    place(this.draftGroupEl);
    while (next) {
      const gone = next;
      next = next.nextSibling;
      this.marksSvgEl.removeChild(gone);
    }
    // Keep selection chrome outside the measured ink, including after a display disappears.
    if (selected) {
      const [x,y,w,h] = boxOf(selected);
      const focus = document.createElementNS(SVG_NS, 'rect');
      for (const [key,value] of Object.entries({x:x-6,y:y-6,width:w+12,height:h+12,rx:6,fill:'none',stroke:'var(--border-focus)', 'stroke-width':1.5,'stroke-dasharray':'5 4'})) {
        focus.setAttribute(key, String(value));
      }
      focus.classList.add('sl-ink-focus');
      this.marksSvgEl.insertBefore(focus, this.draftGroupEl);
    }

    this.drawingHand.update(lines,strokes,selected?.ref);
  }

  private showsAs(path: MarkMaterialPath): number {
    if (path.operation.raw.cover) return 1;
    const spot = this.state.spotlight.item_id ? this.state.spotlight.dim_opacity : 1;
    return Math.max(0, Math.min(1, this.layerOpacity(path.layerPath) * this.markFadeOpacity(path.operation) * spot * Number(path.operation.raw.alpha ?? 1)));
  }

  /** A line as the brush paints it. None for a thin line and for words: those are drawn as they are. */
  private strokeOf(path: MarkMaterialPath, [dx, dy]: readonly [number, number] = [0, 0]): Stroke | null {
    const { brush: row, rubs } = bodyOf(path);
    const brush = row && !path.text ? readBrush(row) : null;
    if (!brush) return null;
    const { points, closed } = path.coordinateSet;
    const [first, last] = [points[0]?.values ?? [], points.at(-1)?.values ?? []];
    const colour = rubs ? ([0, 0, 0] as const) : this.rgb(colourOf(path.style ?? undefined));
    const width = path.style?.strokeWidth ?? 20;
    const shows = this.showsAs(path);
    const cuts = path.cuts?.flatMap(({rub,offset,scale,angle}) => {
      const factor=(path.scale ?? 1)/(scale ?? 1), rotation=(path.rotationDeg ?? 0)-(angle ?? 0);
      if (factor!==1 || rotation) {
        const [a,b]=offset ?? [0,0], [u,v]=path.offset ?? [0,0];
        const pose:Turn={origin:[0,0],scale:factor,angle:rotation};
        const points=rub.coordinateSet.points.map(p=>{
          const [x,y]=turn([p.values[0]!-a,p.values[1]!-b],pose);
          return {...p,values:[x+u,y+v]};
        });
        return this.strokeOf({...rub,coordinateSet:{...rub.coordinateSet,points},scale:factor,rotationDeg:rotation,
          style:{...rub.style!,strokeWidth:(rub.style?.strokeWidth ?? 20)*factor}}) ?? [];
      }
      const x = (path.offset?.[0] ?? 0) - (offset?.[0] ?? 0), y = (path.offset?.[1] ?? 0) - (offset?.[1] ?? 0);
      const [a,b,w,h] = boxOf(rub);
      const margin = (width+(rub.style?.strokeWidth ?? 20))/2+2;
      if (!meet(boxOf(path),[a+x-margin,b+y-margin,w+2*margin,h+2*margin])) return [];
      return this.strokeOf(rub,[x,y]) ?? [];
    });
    const key = [path.ref, path.offset, path.scale, path.rotationDeg, cuts?.map(c=>c.key), ...colour, width, shows, points.length, first[0]! + dx, first[1]! + dy, last[0]! + dx, last[1]! + dy].join(' ');
    const known = this.strokes.get(path.ref);
    if (known?.key === key) return known;
    const isShape = points.length > 1 && points.every((point) => point.at === undefined);
    // What you go over with the eraser is gone, however quick or light your hand is, right up to where you stop.
    const touch = ({ values: [x = 0, y = 0], at, weight }: MarkCoordinatePoint): Touch =>
      rubs ? { x, y, press: 1 } : { x, y, ...(typeof at === 'number' ? { at } : {}), ...(weight === undefined ? {} : { press: weight }) };
    const way = isShape ? along(points, closed, Math.max(2, width / 4)) : points.map(touch);
    // The head of an arrow is one more stroke, there and back over its point.
    const [[left, tip] = [], [right] = []] = path.head ? computeHeadSegments(points, path.head) : [];
    const ways = [way, ...(tip && left && right ? [along([left, tip, right], false, Math.max(2, width / 4))] : [])]
      .map((one) => (dx === 0 && dy === 0 ? one : one.map((at) => ({ ...at, x: at.x + dx, y: at.y + dy }))));
    const stroke: Stroke = { key, scale:path.scale, angle:path.rotationDeg, offset:rubs ? [dx,dy] : path.offset, cuts, ways, width, brush, colour, isClosed: Boolean(closed || rubs), rubs: Boolean(rubs), shows };
    this.strokes.set(path.ref, stroke);
    return stroke;
  }

  /** A line's place among the lines, and the line itself when no brush paints it. Kept as long as it looks the same. */
  private groupOf(path: MarkMaterialPath, isPainted: boolean): SVGGElement {
    const { points, closed } = path.coordinateSet;
    const layer = this.layerByPath(path.layerPath);
    const isSelected = path.ref === this.state.selectedMarkRef;
    const key = JSON.stringify([
      path.scale, path.rotationDeg, isPainted, isSelected, this.showsAs(path), points.length, points[0]?.values, points.at(-1)?.values, closed, path.style?.id, colourOf(path.style ?? undefined),
      path.operation.raw.transient, path.operation.raw.transient || inkOf(path) ? points : null,
      inkOf(path), path.operation.raw.cover, path.style?.fill, path.style?.fillOpacity,
      path.style?.strokeWidth, path.style?.strokeOpacity, path.text, path.head, path.madeBy, path.layerPath, layer?.look_ref, layer?.accent, layer?.theme,
    ]);
    const known = this.groups.get(path.ref);
    const group = known?.key === key ? known.group : this.renderMaterialPath(path, isPainted);
    if (path.operation.raw.transient) this.progress(path,group);
    if (known?.group !== group) this.groups.set(path.ref, { key, group });
    return group;
  }

  private progress(path: MarkMaterialPath, group: SVGGElement, sameAlpha = false) {
    const part = Number(path.operation.raw.part ?? 1);
    const pen = penOf(group);
    if (pen) {
      const {before,total,length} = travel(path);
      const drawn = part>=1 ? length : Math.min(length,Math.max(0,total*part-before));
      // The tip passes only a few strokes in a frame. Leave the rest alone.
      if (sameAlpha && length && drawn===pen.shown) return;
      const opacity = part<1 && total*part<=before ? '0' : String(this.showsAs(path));
      group.style.opacity = pen.edge.style.opacity = opacity;
      pen.shown = drawn;
      pen.draw(drawn);
      return;
    }
    const opacity = String(this.showsAs(path));
    group.setAttribute('opacity',opacity);
    group.style.opacity = opacity;
    group.removeAttribute('stroke-dasharray');
    if (path.coordinateSet.closed && path.style?.fill) {
      const share = areaShare(path);
      if (isArea(path)) {
        group.querySelector('rect')!.setAttribute('width',String(boxOf(path)[2]*share));
        if (!share) group.style.opacity = '0';
        return;
      }
      const left = boxOf(path)[0];
      group.setAttribute('transform','translate('+left*(1-share)+' 0) scale('+share+' 1)');
      if (!share) group.style.opacity = '0';
    } else if (part<1) {
      if (path.text) {
        group.style.opacity='0';
        return;
      }
      const {before,total,length}=travel(path);
      const drawn=total*part-before;
      if (drawn<=0) group.style.opacity='0';
      else if (drawn<length) group.setAttribute('stroke-dasharray',drawn+' '+length*2);
    }
  }

  private renderMaterialPath(path: MarkMaterialPath, isPainted: boolean): SVGGElement {
    const g = document.createElementNS(SVG_NS, 'g');
    const layerPath = path.layerPath || '/workspace/default';
    const effectiveAlpha = this.showsAs(path);

    g.setAttribute('data-mark-ref', path.ref);
    if (path.madeBy) g.setAttribute('data-made-by', path.madeBy);
    g.setAttribute('data-layer-path', layerPath);
    g.setAttribute('opacity', String(effectiveAlpha));
    g.style.opacity = String(effectiveAlpha);
    applyLayerLookToElement(g, this.layerByPath(layerPath));
    const isSelected = path.ref === this.state.selectedMarkRef;
    if (isSelected) g.setAttribute('class', 'sl-mark-selected');

    const all = path.coordinateSet.points;
    const stroke = colourOf(path.style ?? undefined);
    const strokeWidth = path.style?.strokeWidth ?? 3;
    const opacity = path.style?.strokeOpacity ?? 1;

    if (path.text?.box || path.text?.step || isArea(path)) {
      panel(g,path,localBox(path,g),stroke,
        path.text?.step ? this.rgb(stroke) : undefined,path.text && layout(path));
      return g;
    }
    const ink=inkOf(path);
    if (ink && !path.text && !isPainted) {
      felt(path,all,ink).show(g,stroke);
      return g;
    }

    if (path.text) {
      localBox(path,g);
      const anchor = all[0];
      const textEl = document.createElementNS(SVG_NS, 'text');
      textEl.setAttribute('x', String(anchor?.values[0] ?? 0));
      textEl.setAttribute('y', String(anchor?.values[1] ?? 0));
      textEl.setAttribute('fill', stroke);
      textEl.setAttribute('fill-opacity', String(opacity));
      textEl.setAttribute('font-family', path.text.fontFamily ?? path.style?.fontFamily ?? 'var(--font-sans)');
      textEl.setAttribute('font-size', String(path.text.fontSize ?? path.style?.fontSize ?? 28));
      textEl.setAttribute('font-weight', String(path.text.fontWeight ?? 500));
      textEl.setAttribute('dominant-baseline', 'hanging');
      const {rows, step} = layout(path);
      rows.forEach((row, i) => {
        const span = document.createElementNS(SVG_NS, 'tspan');
        span.setAttribute('x', String(anchor?.values[0] ?? 0));
        span.setAttribute('y', String((anchor?.values[1] ?? 0) + i * step));
        span.textContent = row;
        textEl.append(span);
      });
      g.appendChild(textEl);
      return g;
    }

    if (isPainted) {
      // The paint is on the canvas. Here is only its way, which shows as a thin line when you have it in your hand.
      const every = Math.max(1, Math.floor(all.length / 32));
      const way = document.createElementNS(SVG_NS, 'path');
      way.setAttribute('d', pointsToSvgD(all.filter((_, index) => index % every === 0 || index === all.length - 1), path.coordinateSet.closed));
      way.setAttribute('fill', 'none');
      way.setAttribute('stroke', isSelected ? 'var(--border-focus)' : 'none');
      way.setAttribute('stroke-width', '1.5');
      way.setAttribute('vector-effect', 'non-scaling-stroke');
      g.appendChild(way);
      return g;
    }

    const thin = (d: string) => {
      const line = document.createElementNS(SVG_NS, 'path');
      for (const [name, value] of Object.entries({
        d, fill: path.style?.fill ?? 'none', 'fill-opacity': String(path.style?.fillOpacity ?? 1), stroke, 'stroke-width': String(strokeWidth), 'stroke-opacity': String(opacity),
        'stroke-linecap': 'round', 'stroke-linejoin': 'round', 'vector-effect': 'non-scaling-stroke',
      })) line.setAttribute(name, value);
      g.appendChild(line);
    };
    thin(pointsToSvgD(all, path.coordinateSet.closed));
    if (path.head) for (const [tip, end] of computeHeadSegments(all, path.head)) thin(pointsToSvgD([tip, end], false));
    return g;
  }

  /** A thin line, or words, on a picture for somebody. */
  private drawPlain(draw: CanvasRenderingContext2D, path: MarkMaterialPath, edge: boolean): void {
    const [red, green, blue] = this.rgb(colourOf(path.style ?? undefined));
    draw.globalAlpha = path.style?.strokeOpacity ?? 1;
    draw.fillStyle = draw.strokeStyle = `rgb(${red}, ${green}, ${blue})`;
    const { points, closed } = path.coordinateSet;
    if (path.text?.box || path.text?.step || isArea(path)) {
      panel(draw,path,localBox(path,draw),String(draw.strokeStyle),
        [red,green,blue],path.text && layout(path));
      return;
    }
    const ink=inkOf(path);
    if (ink && !path.text) return felt(path,points,ink).paint(draw,edge);
    if (path.text) {
      localBox(path,draw);
      const font = path.text.fontFamily ?? path.style?.fontFamily ?? 'system-ui';
      draw.font = `${path.text.fontWeight ?? 500} ${path.text.fontSize ?? path.style?.fontSize ?? 28}px "${font}", system-ui, sans-serif`;
      draw.textBaseline = 'hanging';
      const {rows, step} = layout(path);
      rows.forEach((row, i) => draw.fillText(row, points[0]?.values[0] ?? 0, (points[0]?.values[1] ?? 0) + i * step));
      return;
    }
    [draw.lineWidth, draw.lineCap, draw.lineJoin] = [path.style?.strokeWidth ?? 3, 'round', 'round'];
    const way = new Path2D(pointsToSvgD(points, closed));
    if (path.style?.fill && path.style.fill !== 'none') {
      draw.fillStyle = path.style.fill;
      draw.globalAlpha = path.style.fillOpacity ?? 1;
      draw.fill(way);
      draw.globalAlpha = path.style.strokeOpacity ?? 1;
    }
    if (path.style?.strokeWidth === 0) return;
    draw.stroke(way);
    if (path.head) for (const [tip, end] of computeHeadSegments(points, path.head)) draw.stroke(new Path2D(pointsToSvgD([tip, end], false)));
  }

  /** What is under your hand now, before you lift it. */
  private renderDraft(): void {
    this.draftGroupEl.innerHTML = '';
    const { draftPoints } = this;
    if (draftPoints.length === 0) return this.ink.lifted();
    const tool = this.activeTool();
    const isErasing = toolErases(tool);
    const { brush } = penRow(isErasing ? tool : this.pen());
    const mapped = mapPointsForTool(tool, draftPoints);
    const style = this.state.styles.find((s) => s.id === this.state.selectedStyleId) ?? null;
    const head = this.headFor(tool, brush);
    const width = this.state.strokeWidth;
    if (brush || isErasing) {
      const stroke = !brush ? null : this.strokeOf({
        ref: 'draft', targetKey: '', order: 0, layerPath: this.state.activeLayerPath,
        coordinateSet: { id: 'draft', points: mapped, closed: toolEmitsClosedSet(tool) },
        style: { id: 'draft', raw: {}, stroke: colourOf(style ?? undefined), strokeWidth: width },
        operation: { id: 'draft', target: this.state.target, body: { coordinateSets: [], effects: {}, raw: { brush, rubs: isErasing } }, raw: {} },
        ...(head ? { head } : {}),
      });
      this.strokes.delete('draft');
      if (stroke) this.ink.under(stroke, mapped === draftPoints);
      return;
    }
    if (draftPoints.length < 2) return;
    this.draftGroupEl.style.opacity = String(this.layerOpacity(this.state.activeLayerPath));
    applyLayerLookToElement(this.draftGroupEl, this.layerByPath(this.state.activeLayerPath));
    const thin = (points: readonly MarkCoordinatePoint[], closed = false) => {
      const line = document.createElementNS(SVG_NS, 'path');
      for (const [name, value] of Object.entries({
        d: pointsToSvgD(points, closed), fill: 'none', stroke: colourOf(style ?? undefined), 'stroke-width': String(width),
        'stroke-opacity': String(style?.strokeOpacity ?? 1), 'stroke-linecap': 'round', 'stroke-linejoin': 'round', 'vector-effect': 'non-scaling-stroke',
      })) line.setAttribute(name, value);
      this.draftGroupEl.appendChild(line);
    };
    thin(mapped, toolEmitsClosedSet(tool));
    if (head) for (const [tip, end] of computeHeadSegments(mapped, head)) thin([tip, end]);
  }

  private visibleItemsForRender(ofEveryMaker = false): PlacedItemRecord[] {
    const nowMs = Date.now();
    return this.activeItemsForRender().filter((item) => {
      if (!this.isLayerVisible(item.layer_path)) return false;
      if (!ofEveryMaker && !this.showsMaker(item.made_by)) return false;
      if (
        !this.matchesFilters({
          madeBy: item.made_by,
          kind: item.kind,
          layerPath: item.layer_path,
          createdAt: item.created_at,
        })
      ) {
        return false;
      }
      if (item.media_anchor && item.media_anchor.media_ref in this.state.mediaPlaybackByRef) {
        const curT = this.state.mediaPlaybackByRef[item.media_anchor.media_ref]!;
        const start = Number(item.media_anchor.time_ms ?? 0);
        const dur = Number(item.media_anchor.duration_ms ?? 3000);
        if (curT < start || curT > start + dur) return false;
      }
      return this.itemFadeOpacity(item, nowMs) > 0;
    }).map((item) => {
      const [dx, dy] = this.broughtBy(item.made_by, [item.x, item.y, item.width, item.height]);
      return dx === 0 && dy === 0 ? item : { ...item, x: item.x + dx, y: item.y + dy };
    });
  }

  private extractSpeechKeywords(utterance: string): string[] {
    const minLen = Math.max(2, Number(this.state.clutterBudget.min_keyword_length ?? 3));
    const stop = new Set([
      'the', 'and', 'for', 'that', 'this', 'with', 'from', 'have', 'what',
      'about', 'just', 'show', 'look', 'here', 'there', 'please', 'now',
    ]);
    const tokens = utterance.toLowerCase().match(/[a-z0-9_-]+/g) ?? [];
    const seen = new Set<string>();
    const out: string[] = [];
    for (const tok of tokens) {
      if (tok.length >= minLen && !stop.has(tok) && !seen.has(tok)) {
        seen.add(tok);
        out.push(tok);
      }
    }
    return out;
  }

  private isSpeechFocusActive(nowMs = Date.now()): boolean {
    const sf = this.state.speechFocus;
    const budget = this.state.clutterBudget;
    if (!budget.auto_collapse_unrelated) return false;
    if (!sf.utterance.trim() && sf.keywords.length === 0) return false;
    if (!sf.updated_at_ms) return true;
    return nowMs - sf.updated_at_ms <= Math.max(1000, budget.active_speech_focus_window_ms);
  }

  private itemRelevanceScore(item: PlacedItemRecord, keywords: readonly string[]): number {
    if (keywords.length === 0) return 0;
    const haystack = [
      item.id,
      item.kind,
      item.title ?? '',
      item.made_by,
      typeof item.data?.text === 'string' ? item.data.text : '',
      typeof item.data?.transcript === 'string' ? item.data.transcript : '',
      typeof item.data?.summary === 'string' ? item.data.summary : '',
      Array.isArray(item.data?.tags) ? item.data.tags.join(' ') : '',
    ]
      .join(' ')
      .toLowerCase();
    let score = 0;
    for (const kw of keywords) {
      if (haystack.includes(kw)) score += 1;
    }
    return score;
  }

  private computeCollapsedItemIds(visibleItems: readonly PlacedItemRecord[], nowMs = Date.now()): Set<string> {
    const collapsed = new Set<string>();
    if (!this.isSpeechFocusActive(nowMs)) return collapsed;
    const maxVisible = Math.max(1, Number(this.state.clutterBudget.max_visible_items ?? 4));
    const keywords = this.state.speechFocus.keywords;
    const pinned = new Set(this.state.expandedItemIds);
    const scored = visibleItems.map((item, idx) => ({
      item,
      idx,
      score: this.itemRelevanceScore(item, keywords),
      pinned: pinned.has(item.id) || item.id === this.state.selectedItemId,
    }));
    const matching = scored.filter((s) => s.score > 0 || s.pinned);
    matching.sort((a, b) => Number(b.pinned) - Number(a.pinned) || b.score - a.score || b.idx - a.idx);
    const keepExpanded = new Set<string>();
    for (const entry of matching) {
      if (keepExpanded.size < maxVisible || entry.pinned) {
        keepExpanded.add(entry.item.id);
      }
    }
    if (keepExpanded.size === 0) {
      for (const entry of scored.slice(-maxVisible)) {
        keepExpanded.add(entry.item.id);
      }
    }
    for (const item of visibleItems) {
      if (!keepExpanded.has(item.id)) {
        collapsed.add(item.id);
      }
    }
    return collapsed;
  }

  private setSpeechFocus(utterance: string, keywords?: string[], nowMs?: number): ClutterMetrics {
    const clean = String(utterance ?? '').trim();
    const resolvedKeywords = Array.isArray(keywords)
      ? keywords.map((k) => String(k).trim().toLowerCase()).filter(Boolean)
      : this.extractSpeechKeywords(clean);
    this.state.speechFocus = {
      utterance: clean,
      keywords: resolvedKeywords,
      actor: this.state.actor,
      updated_at_ms: typeof nowMs === 'number' && Number.isFinite(nowMs) ? nowMs : Date.now(),
    };
    this.renderItems();
    const metrics = this.getClutterMetrics();
    this.emit('speech:focus', { speech_focus: this.state.speechFocus, metrics });
    return metrics;
  }

  private getClutterMetrics(nowMs = Date.now()): ClutterMetrics {
    const visibleItems = this.activeItemsForRender().filter((item) => this.isLayerVisible(item.layer_path));
    const collapsed = this.computeCollapsedItemIds(visibleItems, nowMs);
    const expanded = visibleItems.length - collapsed.size;
    const maxVisible = Math.max(1, Number(this.state.clutterBudget.max_visible_items ?? 4));
    const active = this.isSpeechFocusActive(nowMs);
    return {
      totalItems: visibleItems.length,
      expandedItems: expanded,
      collapsedPills: collapsed.size,
      maxVisibleItems: maxVisible,
      budgetRespected: !active || expanded <= maxVisible + this.state.expandedItemIds.length,
      activeUtterance: this.state.speechFocus.utterance,
      activeKeywords: [...this.state.speechFocus.keywords],
    };
  }

  private reviseDraftLine(
    draftId: string,
    lineSelector: number | string,
    newText: string,
    actor = this.state.actor,
  ): void {
    const trimmed = String(newText ?? '').trim();
    if (!trimmed) return;
    this.state.items = this.state.items.map((it) => {
      if (String(it.data?.draft_id ?? '') !== draftId) return it;
      const matchIndex = typeof lineSelector === 'number' && Number(it.data?.line_index) === lineSelector;
      const matchId = typeof lineSelector === 'string' && String(it.data?.line_id ?? '') === lineSelector;
      if (!matchIndex && !matchId) return it;
      return {
        ...it,
        data: {
          ...it.data,
          text: trimmed,
          revised_by: actor,
        },
      };
    });
    const payload =
      typeof lineSelector === 'number'
        ? { index: lineSelector, text: trimmed, actor, reason: 'touch_edit' }
        : { line_id: lineSelector, text: trimmed, actor, reason: 'touch_edit' };
    this.transport.postRest(`/api/drafts/${encodeURIComponent(draftId)}/revise`, payload);
    this.emit('draft:revise', { draft_id: draftId, line_selector: lineSelector, text: trimmed, actor });
    this.renderItems();
  }

  private syncWindowBounds(
    windowId: string,
    newFrame: { x: number; y: number; width: number; height: number },
    scrollDX = 0,
    scrollDY = 0,
    fromServer = false,
  ): number {
    let movedCount = 0;
    const nw = Math.max(1, Number(newFrame.width));
    const nh = Math.max(1, Number(newFrame.height));
    const nx = Number(newFrame.x);
    const ny = Number(newFrame.y);
    const sdx = Number(scrollDX || 0);
    const sdy = Number(scrollDY || 0);

    this.state.items = this.state.items.map((item) => {
      const anchor = item.data?.window_anchor as
        | {
            window_id?: string;
            region?: {
              rel_box?: { rx: number; ry: number; rw: number; rh: number };
              box?: { x: number; y: number; width: number; height: number };
              window_frame?: { x: number; y: number; width: number; height: number };
            };
          }
        | undefined;
      if (!anchor || String(anchor.window_id ?? '') !== windowId) return item;
      const rel = anchor.region?.rel_box;
      let nextX = item.x;
      let nextY = item.y;
      if (rel) {
        nextX = Math.round((nx + rel.rx * nw - sdx) * 100) / 100;
        nextY = Math.round((ny + rel.ry * nh - sdy) * 100) / 100;
      } else if (anchor.region?.window_frame) {
        const old = anchor.region.window_frame;
        nextX = Math.round((item.x + (nx - old.x) - sdx) * 100) / 100;
        nextY = Math.round((item.y + (ny - old.y) - sdy) * 100) / 100;
      }
      movedCount += 1;
      const nextRegion = {
        ...(anchor.region ?? {}),
        window_frame: { x: nx, y: ny, width: nw, height: nh },
        box: {
          x: nextX,
          y: nextY,
          width: anchor.region?.box?.width ?? item.width,
          height: anchor.region?.box?.height ?? item.height,
        },
      };
      return {
        ...item,
        x: nextX,
        y: nextY,
        data: {
          ...item.data,
          window_anchor: {
            ...anchor,
            region: nextRegion,
            scroll_offset: { dx: sdx, dy: sdy },
          },
        },
      };
    });

    if (movedCount > 0) {
      this.renderItems();
      this.emit('window:moved', {
        window_id: windowId,
        window_frame: { x: nx, y: ny, width: nw, height: nh },
        scroll_dx: sdx,
        scroll_dy: sdy,
        moved_count: movedCount,
      });
      if (!fromServer) {
        this.transport.postRest('/api/window-anchors/move', {
          window_id: windowId,
          window_frame: { x: nx, y: ny, width: nw, height: nh },
          scroll_dx: sdx,
          scroll_dy: sdy,
        });
      }
    }
    return movedCount;
  }

  /** The app adds this display's origin. Never send the same places twice. */
  private reportQuestions(): void {
    if (!this.screen || (!this.questions.length && this.lastPlaces === '[]')) return;
    // A card that is drawn anew gets its answers a moment later, and keeps its place until then.
    const before = JSON.parse(this.lastPlaces || '[]') as { id: string }[];
    const isFresh = performance.now() - this.drawnAnew < 1000;
    // While the service is away nobody takes an answer.
    const cards = (this.isCutOff ? [] : this.questions).flatMap((card) => {
      if (isFresh && !card.querySelector('.sl-a2ui-decision')) return before.filter((one) => one.id === card.dataset.itemId);
      const { x, y, width, height } = card.getBoundingClientRect();
      // It takes your pointer only while you can reach an answer on it: not one beside the screen, and not one that is scrolled away.
      const screen = new DOMRect(0, 0, innerWidth, innerHeight);
      const canReach = [...card.querySelectorAll('[data-decision-choice]:enabled')].some((one) => {
        const at = one.getBoundingClientRect(), [left, top] = [at.x + at.width / 2, at.y + at.height / 2];
        return at.width > 0 && [screen, card.getBoundingClientRect(), one.parentElement!.getBoundingClientRect()]
          .every((place) => left >= place.left && left <= place.right && top >= place.top && top <= place.bottom);
      });
      if (!canReach) return [];
      return [{ id: card.dataset.itemId, x, y, width, height }];
    });
    const places = JSON.stringify(cards);
    if (places === this.lastPlaces) return;
    this.lastPlaces = places;
    this.emit('decision:places', { cards });
  }

  private renderItems(): void {
    const nowMs = Date.now();
    const all = this.visibleItemsForRender();
    this.drawings.draw(all);
    const visibleItems = all.filter(isCard);
    const collapsedIds = this.computeCollapsedItemIds(visibleItems, nowMs);
    const sig = JSON.stringify({
      interactive: this.state.interactive,
      selected: this.state.selectedItemId,
      open: this.openAt,
      spotlight: this.state.spotlight,
      singleFocus: this.state.singleFocus,
      items: visibleItems.map((it) => ({
        id: it.id,
        kind: it.kind,
        title: it.title,
        x: Math.round(it.x),
        y: Math.round(it.y),
        w: Math.round(it.width),
        h: Math.round(it.height),
        lp: it.layer_path,
        rot: it.rotation_deg ?? 0,
        z: it.z_index ?? 0,
        locked: Boolean(it.locked),
        collapsed: collapsedIds.has(it.id),
        alpha: Math.round(this.layerOpacity(it.layer_path) * this.itemFadeOpacity(it, nowMs) * 100),
        head: it.version_tree?.headId ?? '',
        cc: (this.state.commentsByItem[it.id] ?? []).length,
        data: it.data,
        maker: this.nameOf(it.made_by, it.kind === 'decision'),
        answer: this.answers.get(it.id),
      })),
    });
    if (sig === this.lastItemsRenderSig) {
      return;
    }
    this.lastItemsRenderSig = sig;

    for (const cleanup of this.itemCleanups) {
      try {
        cleanup();
      } catch {
        // ignore cleanup errors
      }
    }
    this.itemCleanups = [];
    this.questions = [];
    this.drawnAnew = performance.now();
    window.clearTimeout(this.looksAgain);
    this.looksAgain = window.setTimeout(() => this.reportQuestions(), 1100);
    this.drawn.disconnect();
    this.itemsLayerEl.innerHTML = '';

    for (const item of visibleItems) {
      const layer = this.layerByPath(item.layer_path);
      const layerAlpha = this.layerOpacity(item.layer_path);
      const fadeAlpha = this.itemFadeOpacity(item, nowMs);
      const spotlightId = this.state.spotlight.item_id;
      const isSpotlightFocus = Boolean(spotlightId && spotlightId === item.id);
      const isSpotlightDimmed = Boolean(spotlightId && spotlightId !== item.id);
      const spotAlpha = isSpotlightDimmed ? this.state.spotlight.dim_opacity : 1;
      const effectiveAlpha = Math.max(0, Math.min(1, layerAlpha * fadeAlpha * spotAlpha));
      const isCollapsed = collapsedIds.has(item.id) && !isSpotlightFocus;
      const isItemLocked = Boolean(item.locked);
      const canMutateItem = !isItemLocked || (item.locked_by || item.made_by) === this.state.actor;
      const sf = this.state.singleFocus;
      const singleFocusApplies = Boolean(sf?.enabled && sf.focused_item_id);
      const isSingleFocusTarget = singleFocusApplies && sf.focused_item_id === item.id;
      const isSingleFocusHidden = singleFocusApplies && sf.focused_item_id !== item.id;

      const maker = this.nameOf(item.made_by, item.kind === 'decision');
      const isSticker = item.kind === 'sticker';
      const card = document.createElement('div');
      card.className = `sl-item-card${isSticker ? ' is-sticker' : ''}${this.state.selectedItemId === item.id ? ' is-selected' : ''}${isCollapsed ? ' is-collapsed-pill' : ''}${isItemLocked ? ' is-locked' : ''}${isSpotlightFocus ? ' is-spotlight-focus' : ''}${isSpotlightDimmed ? ' is-spotlight-dimmed' : ''}${isSingleFocusTarget ? ' is-single-focus-target' : ''}${isSingleFocusHidden ? ' is-single-focus-hidden' : ''}`;
      card.dataset.itemId = item.id;
      card.dataset.itemKind = item.kind;
      card.dataset.layerPath = item.layer_path;
      card.dataset.layerOpacity = String(effectiveAlpha);
      card.dataset.fadeOpacity = String(fadeAlpha);
      card.dataset.collapsed = isCollapsed ? 'true' : 'false';
      card.dataset.locked = isItemLocked ? 'true' : 'false';
      card.dataset.spotlight = isSpotlightFocus ? 'focus' : (isSpotlightDimmed ? 'dimmed' : 'none');
      card.dataset.singleFocusHidden = isSingleFocusHidden ? 'true' : 'false';
      if (isSingleFocusHidden) card.setAttribute('aria-hidden', 'true');
      card.style.left = `${item.x}px`;
      card.style.top = `${item.y}px`;
      card.style.width = isCollapsed ? 'auto' : `${item.width}px`;
      card.style.height = isCollapsed ? 'auto' : `${item.height}px`;
      card.style.opacity = String(effectiveAlpha);
      if (item.rotation_deg && Math.abs(item.rotation_deg) > 0.001) {
        card.style.transform = `rotate(${item.rotation_deg}deg)`;
        card.dataset.rotationDeg = String(item.rotation_deg);
      }
      if (item.z_index) card.style.zIndex = String(item.z_index);
      applyLayerLookToElement(card, layer);

      if (isCollapsed) {
        const pillBtn = document.createElement('button');
        pillBtn.type = 'button';
        pillBtn.className = 'sl-clutter-pill-btn';
        pillBtn.dataset.testid = 'collapsed-item-pill';
        pillBtn.textContent = [item.title || item.kind, maker].filter(Boolean).join(' · ');
        pillBtn.addEventListener('click', (e) => {
          e.stopPropagation();
          if (!this.state.expandedItemIds.includes(item.id)) {
            this.state.expandedItemIds = [...this.state.expandedItemIds, item.id];
          }
          this.renderItems();
        });
        card.appendChild(pillBtn);
        this.itemsLayerEl.appendChild(card);
        continue;
      }

      card.addEventListener('pointerdown', () => {
        if (!this.state.interactive || this.marksWithPress()) return;
        this.state.selectedItemId = item.id;
        this.state.selectedMarkRef = null;
        this.syncItemSelectionClasses();
      });

      // Subtle interactive header: drag to move + made_by + kind + title + close
      const header = document.createElement('div');
      header.className = 'sl-item-header';

      const meta = document.createElement('div');
      meta.className = 'sl-item-meta';
      const isNamed = Boolean(item.title) && item.title !== item.kind && item.title !== resolveScreenOrBoardKind(item.kind).label;
      meta.append(el('span', 'sl-item-title', {}, isNamed ? item.title! : maker));
      if (isNamed && maker && item.title !== maker) meta.append(el('span', 'sl-item-badge', {}, maker));

      const comments = this.state.commentsByItem[item.id] ?? [];
      const isOpen = this.openAt?.id === item.id ? this.openAt.what : null;
      const open = (what: 'more' | 'why' | 'comments') => {
        this.openAt = isOpen === what || (what === 'more' && isOpen) ? null : { id: item.id, what };
        this.renderItems();
        if (this.openAt?.what === 'why') void this.getItemWhy(item.id).then(() => this.renderItems());
      };
      const data = (testid: string) => ({ testid, itemId: item.id });
      header.append(meta, el(
        'div', 'sl-item-actions', {},
        iconButton('More', 'More', () => open('more'), { on: isOpen !== null, data: data('item-more') }),
        canMutateItem && iconButton('Close', 'Take it off', () => this.takeOff([], [item]), { data: data('item-close') }),
      ));
      const more = isOpen && el(
        'div', 'sl-item-more', {},
        wordButton('Why?', () => open('why'), { on: isOpen === 'why', data: data('item-why-btn') }),
        wordButton(comments.length > 0 ? `Comments ${comments.length}` : 'Comment', () => open('comments'), { on: isOpen === 'comments', data: data('item-comments-toggle') }),
        wordButton(isItemLocked ? 'Unlock' : 'Lock', () => this.lockItem(item.id, !isItemLocked, this.state.actor), { data: data('item-lock-btn') }),
      );

      const move = (handle: HTMLElement) => onDrag(handle, (e) => {
        if (!this.state.interactive || this.isLayerLocked(item.layer_path) || !canMutateItem || (e.target as Element).closest('button')) return false;
        if (handle !== header && this.marksWithPress()) return false;
        this.state.selectedItemId = item.id;
        this.state.selectedMarkRef = null;
        this.syncItemSelectionClasses();
        card.classList.add('is-dragging');
        return true;
      }, (dx, dy, isDone) => {
        const [x, y] = [item.x + dx / this.state.camera.zoom, item.y + dy / this.state.camera.zoom];
        if (!isDone) return this.moveItem(item.id, x, y, true);
        card.classList.remove('is-dragging');
        if (dx === 0 && dy === 0) return;
        this.steps.take({ again: () => this.moveItem(item.id, x, y), back: () => this.moveItem(item.id, item.x, item.y) });
        this.renderChrome();
      });
      move(header);

      const body = document.createElement('div');
      body.className = 'sl-item-body';
      if (item.crop) {
        const c = item.crop;
        if ((c.unit ?? 'ratio') === 'px') {
          const top = Math.max(0, Number(c.y ?? 0));
          const left = Math.max(0, Number(c.x ?? 0));
          const right = Math.max(0, item.width - left - Number(c.width ?? item.width));
          const bottom = Math.max(0, item.height - top - Number(c.height ?? item.height));
          body.style.clipPath = `inset(${top}px ${right}px ${bottom}px ${left}px)`;
        } else {
          const top = Math.max(0, Math.min(100, Number(c.y ?? 0) * 100));
          const left = Math.max(0, Math.min(100, Number(c.x ?? 0) * 100));
          const right = Math.max(0, Math.min(100, (1 - Number(c.x ?? 0) - Number(c.width ?? 1)) * 100));
          const bottom = Math.max(0, Math.min(100, (1 - Number(c.y ?? 0) - Number(c.height ?? 1)) * 100));
          body.style.clipPath = `inset(${top}% ${right}% ${bottom}% ${left}%)`;
        }
        body.dataset.cropped = 'true';
      }
      if (typeof item.data?.draft_id === 'string' && item.data.draft_id && item.data?.editable === true) {
        const draftId = item.data.draft_id;
        const lineIndex = typeof item.data.line_index === 'number' ? item.data.line_index : 0;
        const lineId = typeof item.data.line_id === 'string' ? item.data.line_id : undefined;
        const editor = document.createElement('textarea');
        editor.className = 'sl-draft-line-editor';
        editor.value = String(item.data.text ?? '');
        editor.rows = 2;
        editor.dataset.noDrag = 'true';
        editor.dataset.draftEditable = 'true';
        editor.dataset.draftId = draftId;
        editor.dataset.lineIndex = String(lineIndex);
        if (lineId) editor.dataset.lineId = lineId;
        editor.setAttribute('aria-label', `Edit script line ${lineIndex + 1}`);
        const commitTouchEdit = () => {
          const next = editor.value.trim();
          if (next && next !== String(item.data.text ?? '').trim()) {
            this.reviseDraftLine(draftId, lineId ?? lineIndex, next, this.state.actor);
          }
        };
        editor.addEventListener('blur', commitTouchEdit);
        editor.addEventListener('keydown', (ev) => {
          ev.stopPropagation();
          if (ev.key === 'Enter' && !ev.shiftKey) {
            ev.preventDefault();
            editor.blur();
          }
        });
        body.appendChild(editor);
        card.dataset.rendererOwner = 'addressed-marks';
      } else {
        const { rendererOwner, cleanup } = renderPlacedItemContent(body, item, {
          actor: this.state.actor,
          decision: item.kind === 'decision' ? { ...this.answers.get(item.id), madeBy: maker } : undefined,
          onPatchScreen: (id, ops, actor, note) => this.patchScreenItem(id, ops, actor, note),
          onRevertScreen: (id, targetId, actor) => this.revertScreenItem(id, targetId, actor),
          onImproveRequested: (id, prompt, headId) => {
            this.emit('screen:improve', { item_id: id, prompt, head_version_id: headId });
            this.transport.sendWs({ type: 'screen:improve', item_id: id, prompt, head_version_id: headId });
          },
          onScreenAction: (id, action, detail) => {
            this.emit('screen:action', { item_id: id, action, detail });
            this.transport.sendWs({ type: 'screen:action', item_id: id, action, detail });
            if (action === 'decision:respond' && typeof detail.choice_id === 'string') {
              // Its maker wrote everything in `detail`, a number of a question too. `id` is the card that was pressed.
              this.respondDecision(id, detail.choice_id, typeof detail.modality === 'string' ? detail.modality : 'click');
            } else if (action === 'safety:action-preview:resolve' && typeof detail.decision === 'string') {
              this.transport.postRest(`/api/safety/action-preview/${encodeURIComponent(id)}/resolve`, {
                decision: detail.decision,
                made_by: this.state.actor,
              });
            } else if (action === 'board-game:move') {
              this.transport.postRest('/api/flows/board-game', {
                action: 'move',
                item_id: id,
                move: detail,
                made_by: this.state.actor,
              });
            }
          },
        });
        if (cleanup) this.itemCleanups.push(cleanup);
        if (body.dataset.waiting && !isSingleFocusHidden && effectiveAlpha >= HARDLY_SEEN) {
          body.style.clipPath = '';  // its answers are always there to press
          card.dataset.waiting = 'true';
          this.questions.push(card);
          this.drawn.observe(body, { childList: true, subtree: true });
        }
        body.classList.add('sl-item-body');
        card.dataset.rendererOwner = rendererOwner;
      }
      if (item.crop) {
        card.dataset.cropped = 'true';
        body.dataset.cropped = 'true';
      }

      // Bottom-right resize handle with pointer capture
      const resizeHandle = document.createElement('div');
      resizeHandle.className = 'sl-item-resize';
      resizeHandle.dataset.testid = 'item-resize-handle';
      resizeHandle.title = 'Resize';
      onDrag(resizeHandle, () => this.state.interactive && !this.isLayerLocked(item.layer_path) && canMutateItem, (dx, dy, isDone) => {
        const baseW = card.dataset.waiting ? Math.max(item.width, WAITING_MIN_WIDTH) : item.width;
        const baseH = card.dataset.waiting ? Math.max(item.height, WAITING_MIN_HEIGHT) : item.height;
        const [width, height] = [baseW + dx / this.state.camera.zoom, baseH + dy / this.state.camera.zoom];
        if (!isDone) return this.resizeItem(item.id, width, height, true);
        if (dx === 0 && dy === 0) return;
        this.steps.take({ again: () => this.resizeItem(item.id, width, height), back: () => this.resizeItem(item.id, item.width, item.height) });
        this.renderChrome();
      });

      if (isSticker) {
        // Stickers are frameless & transparent: drag anywhere on the sticker body, hover/select shows crisp × delete pill
        if (canMutateItem) card.append(iconButton('Close', 'Take it off', () => this.takeOff([], [item]), { className: 'sl-sticker-delete', data: data('sticker-delete-btn') }));
        move(body);
      } else {
        card.append(header);
        if (more) card.append(more);
      }

      if (isOpen === 'why') {
        const why = this.whyTextByItem.get(item.id) ?? item.reason ?? '…';
        card.append(el('div', 'sl-item-why-tooltip', { data: data('item-why-tooltip') }, why));
      }

      if (isOpen === 'comments') {
        const popover = document.createElement('div');
        popover.className = 'sl-item-comments-popover';
        popover.dataset.testid = 'item-comments-popover';
        popover.dataset.itemId = item.id;
        popover.addEventListener('pointerdown', (e) => e.stopPropagation());

        const listEl = document.createElement('div');
        listEl.className = 'sl-item-comments-list';
        for (const { id, made_by: by, text } of comments) {
          listEl.append(el('div', 'sl-item-comment-row', { data: { commentId: id } }, el('span', 'sl-item-comment-author', {}, this.nameOf(by)), el('span', '', {}, text)));
        }

        const form = document.createElement('form');
        form.className = 'sl-item-comment-form';
        const input = document.createElement('input');
        input.type = 'text';
        input.className = 'sl-mini-input';
        input.dataset.testid = 'item-comment-input';
        input.placeholder = 'Add comment…';
        input.setAttribute('aria-label', 'Add comment');
        const submitBtn = document.createElement('button');
        submitBtn.type = 'submit';
        submitBtn.className = 'sl-action-btn is-primary';
        submitBtn.dataset.testid = 'item-comment-submit';
        submitBtn.textContent = 'Post';
        form.addEventListener('submit', (e) => {
          e.preventDefault();
          const val = input.value.trim();
          if (!val) return;
          this.addComment(item.id, val);
          input.value = '';
        });
        form.append(input, submitBtn);
        popover.append(listEl, form);
        card.appendChild(popover);
      }

      card.append(body, resizeHandle);
      const reactSummary = this.state.reactionsByItem[item.id] ?? (item.reactions ? {
        item_id: item.id,
        reactions: item.reactions,
        votes: item.votes ?? {},
        score: Object.values(item.votes ?? {}).reduce((a, b) => a + Number(b), 0),
      } : null);
      if (reactSummary && Object.keys(reactSummary.reactions).length > 0) {
        const bar = document.createElement('div');
        bar.className = 'sl-reactions-bar';
        bar.dataset.testid = 'item-reactions-bar';
        for (const [rKey, actors] of Object.entries(reactSummary.reactions)) {
          const pill = document.createElement('button');
          pill.type = 'button';
          pill.className = 'sl-reaction-pill';
          pill.dataset.reaction = rKey;
          pill.title = actors.join(', ');
          pill.textContent = `${rKey} ${actors.length}`;
          pill.addEventListener('click', (e) => {
            e.stopPropagation();
            this.reactToItem(item.id, rKey, this.state.actor);
          });
          bar.appendChild(pill);
        }
        card.appendChild(bar);
      }
      const pinnedReasons = Array.isArray(item.pinned_reasons) ? item.pinned_reasons : [];
      const seenBy = Array.isArray(item.seen_by) ? item.seen_by : [];
      const revBadgeData =
        item.data && typeof item.data.revenue_badge === 'object' && item.data.revenue_badge !== null
          ? (item.data.revenue_badge as Record<string, unknown>)
          : null;
      if (pinnedReasons.length > 0 || seenBy.length > 0 || revBadgeData !== null) {
        const provRow = document.createElement('div');
        provRow.className = 'sl-item-provenance-row';
        provRow.dataset.testid = 'item-provenance-row';
        if (revBadgeData !== null) {
          const revVal = Number(revBadgeData.revenue_usd ?? revBadgeData.revenue ?? 0);
          const orders = Number(revBadgeData.orders ?? 0);
          const currency = String(revBadgeData.currency ?? 'USD');
          const revEl = document.createElement('span');
          revEl.className = 'sl-item-revenue-badge';
          revEl.dataset.testid = 'item-revenue-badge';
          revEl.dataset.revenueUsd = revVal.toFixed(2);
          revEl.dataset.orders = String(orders);
          revEl.title = `Attributed revenue (${currency}): $${revVal.toFixed(2)} across ${orders} orders`;
          revEl.textContent = `$${revVal.toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: 2 })}${orders > 0 ? ` · ${orders} orders` : ''}`;
          provRow.appendChild(revEl);
        }
        if (pinnedReasons.length > 0) {
          const latest = pinnedReasons[pinnedReasons.length - 1];
          const rBadge = document.createElement('span');
          rBadge.className = 'sl-item-reason-badge';
          rBadge.dataset.testid = 'item-reason-badge';
          rBadge.dataset.reasonCount = String(pinnedReasons.length);
          rBadge.title = pinnedReasons.map((r) => `${r.made_by}: ${r.reason}`).join('\n');
          rBadge.textContent = `Reason: ${latest.reason}`;
          provRow.appendChild(rBadge);
        }
        if (seenBy.length > 0) {
          const sBadge = document.createElement('span');
          sBadge.className = 'sl-item-seen-badge';
          sBadge.dataset.testid = 'item-seen-badge';
          sBadge.dataset.seenCount = String(seenBy.length);
          sBadge.title = seenBy.map((s) => `${s.actor_id} (${s.count}×)`).join(', ');
          sBadge.textContent = `Seen by ${seenBy.map((s) => s.actor_id).join(', ')}`;
          provRow.appendChild(sBadge);
        }
        card.appendChild(provRow);
      }
      this.itemsLayerEl.appendChild(card);
    }
    this.reportQuestions();
    this.renderLinks();
  }

  private respondDecision(itemId: string, choiceId: string, modality = 'click'): void {
    // Only the app hears it, and it answers for the person. The service takes no answer from a page: any program could send one.
    this.emit('decision:respond', { item_id: itemId, choice_id: choiceId, modality });
  }

  private renderChrome(): void {
    const { panel, replay, sessions, camera, makers } = this.state;
    const layers = panel === 'layers' ? this.layersShown() : null;
    const isOn = this.state.toolbarVisible && this.state.interactive;
    const lines = isOn ? this.linesHere().filter((path) => !bodyOf(path).rubs) : [];
    const picked = this.activeTool()?.mode === 'select-move' ? lines.find(p => p.ref === this.state.selectedMarkRef) : undefined;
    this.drawings.draw(this.visibleItemsForRender());
    const { receiver, handed } = this.drawings;
    this.toolbar.render({
      visible: isOn,
      dock: this.state.toolbarDock,
      position: this.state.toolbarPosition,
      open: panel,
      tools: this.state.tools,
      styles: this.state.styles,
      toolId: this.state.selectedToolId,
      styleId: this.state.selectedStyleId,
      width: picked?.text?.fontSize ?? picked?.style?.strokeWidth ?? this.state.strokeWidth,
      widths: this.activeTool()?.mode === 'select-move' && !picked ? [] : penRow(this.inHand()).widths ?? [],
      sheets: this.drawings.sheets(),
      // Without the app nobody is there to get it.
      give: this.screen || receiver ? { to: receiver, can: isOn && this.drawings.canGive(), handed } : null,
      font: this.state.textFontFamily,
      fontSize: this.state.textFontSize,
      // Alone with only your own things, your face says nothing.
      people: makers.people && (makers.people.length > 1 || !makers.others || makers.people.some((one) => !one.shown)) ? makers.people : [],
      canUndo: this.steps.canGoBack || lines.some((path) => this.isYours(path.madeBy)),
      hasThings: lines.length > 0 || (isOn && this.itemsHere().length > 0),
      isMoved: this.isMoved(),
    }, layers ? { shows: layers, make: () => layersPanel(layers, this.panels) }
      : panel === 'replay' ? {
          shows: [replay, sessions.map((session) => [session.id, session.name]), this.state.operations.length],
          make: () => replayPanel(sessions, replay, this.state.operations.length, this.panels),
        }
      : panel === 'more' ? { shows: camera.zoom, make: () => morePanel(camera.zoom, this.panels) }
      : undefined);
  }

  private layersShown(): LayersShown {
    const { layers, activeLayerPath, soloLayerPath, selectedLayerPaths, filters, items, operations, tools } = this.state;
    const by = [...items.map((item) => item.made_by), ...operations.map((op) => op.madeBy)].filter((maker): maker is string => Boolean(maker));
    const kinds = [...items.map((item) => item.kind), ...operations.map((op) => op.toolRef)].filter((kind): kind is string => Boolean(kind));
    const rows = (values: string[], name: (value: string) => string) =>
      [...new Set(values)].map((value): [string, string] => [value, name(value)]).sort((a, b) => a[1].localeCompare(b[1]));
    return {
      layers: layers.map(layer => {
        const person = this.state.makers.people?.find(p => p.makers.includes(layer.made_by));
        const owner = operations.find(op => op.layerPath === layer.path)?.raw.maker_name;
        return { ...layer, face: person?.face, name: layer.path.startsWith('/workspace/pen/')
          ? person?.name ?? (typeof owner === 'string' ? owner : this.nameOf(layer.made_by)) : layer.name };
      }), active: activeLayerPath, solo: soloLayerPath, selected: selectedLayerPaths, filters,
      makers: rows(by, (maker) => this.nameOf(maker)),
      kinds: rows(kinds, (kind) => tools.find((tool) => tool.id === kind)?.label ?? resolveScreenOrBoardKind(kind).label ?? kind),
    };
  }

  /** What somebody goes by: "actor:human" is you, "agent:juno" is Juno. */
  private nameOf(maker: string, knownOnly = false): string {
    const { names, people } = this.state.makers;
    if (this.isYours(maker)) return 'You';
    if (knownOnly && names) return Object.hasOwn(names, maker) ? names[maker]! : '';
    const known = people?.find((one) => one.makers.includes(maker));
    if (known) return known.name;
    if (knownOnly) return '';
    const last = (maker.split(':').pop() ?? '').replace(/[-_]+/g, ' ').trim();
    return last ? last[0]!.toUpperCase() + last.slice(1) : maker;
  }

  private renderAccessibilityOverlays(): void {
    // Low-vision zoom & high contrast (ledger:use:071)
    const lv = this.state.lowVision;
    const lvZoom = Math.max(1, Math.min(4, Number(lv?.zoom ?? 1)));
    this.rootEl.dataset.lowVisionZoom = String(lvZoom);
    this.rootEl.classList.toggle('is-high-contrast', Boolean(lv?.high_contrast));
    this.rootEl.dataset.killSwitchEngaged = this.state.killSwitch?.engaged ? 'true' : 'false';
    if (lvZoom > 1.001) {
      this.viewportEl.style.zoom = String(lvZoom);
    } else {
      this.viewportEl.style.zoom = '';
    }

    this.reportQuestions();

    // ADHD Single-Focus HUD (ledger:use:076)
    const sf = this.state.singleFocus;
    if (sf?.enabled && sf.focused_item_id) {
      this.rootEl.dataset.singleFocusActive = 'true';
      this.singleFocusHudEl.style.display = 'inline-flex';
      this.singleFocusHudEl.innerHTML = '';
      const label = document.createElement('span');
      const total = Math.max(1, (sf.queue || []).length);
      label.textContent = `Focus mode · ${(sf.index ?? 0) + 1}/${total}`;
      const prevBtn = document.createElement('button');
      prevBtn.type = 'button';
      prevBtn.className = 'sl-a2ui-btn';
      prevBtn.dataset.testid = 'single-focus-prev';
      prevBtn.textContent = 'Prev';
      prevBtn.addEventListener('click', () => this.setSingleFocus({ step: 'prev' }));
      const nextBtn = document.createElement('button');
      nextBtn.type = 'button';
      nextBtn.className = 'sl-a2ui-btn';
      nextBtn.dataset.testid = 'single-focus-next';
      nextBtn.textContent = 'Next';
      nextBtn.addEventListener('click', () => this.setSingleFocus({ step: 'next' }));
      const exitBtn = document.createElement('button');
      exitBtn.type = 'button';
      exitBtn.className = 'sl-a2ui-btn';
      exitBtn.dataset.testid = 'single-focus-exit';
      exitBtn.textContent = 'Show All';
      exitBtn.addEventListener('click', () => this.setSingleFocus({ enabled: false }));
      this.singleFocusHudEl.append(label, prevBtn, nextBtn, exitBtn);
    } else {
      this.rootEl.dataset.singleFocusActive = 'false';
      this.singleFocusHudEl.style.display = 'none';
    }

    // Dyslexia word-by-word read-aloud highlight bar (ledger:use:074)
    const ra = this.state.readAloud;
    if (ra && Array.isArray(ra.words) && ra.words.length > 0 && (ra.playing || ra.item_id)) {
      this.readAloudBarEl.style.display = 'inline-flex';
      this.readAloudBarEl.classList.toggle('is-dyslexia-font', Boolean(ra.dyslexia_font));
      this.readAloudBarEl.dataset.wordIndex = String(ra.word_index ?? 0);
      this.readAloudBarEl.innerHTML = '';
      ra.words.forEach((w, idx) => {
        const sp = document.createElement('span');
        sp.className = `sl-read-word${idx === ra.word_index ? ' is-active' : ''}`;
        sp.dataset.wordIndex = String(idx);
        sp.textContent = w.word;
        this.readAloudBarEl.appendChild(sp);
      });
    } else {
      this.readAloudBarEl.style.display = 'none';
    }
  }

  private renderAll(): void {
    this.applyCameraTransform();
    this.updatePointerMode();
    this.renderItems();
    this.renderMarks();
    this.renderChrome();
    this.renderAccessibilityOverlays();
  }

  private readDecision(decision: Record<string, unknown>): void {
    const id = decision.item_id ?? decision.decision_id;
    if (typeof id !== 'string') return;
    const chosenId = typeof decision.chosen_id === 'string' ? decision.chosen_id : undefined;
    if (waitingForAnswer(decision.status, chosenId)) this.answers.delete(id);
    else this.answers.set(id, { status: String(decision.status || chosenId), chosenId });
  }

  private applyStatePatch(snap: Record<string, unknown>, fromServer = false): void {
    if (Array.isArray(snap.decisions)) {
      this.answers.clear();
      for (const decision of snap.decisions) this.readDecision(decision);
    }
    if (Array.isArray(snap.styles)) {
      const merged = new Map<string, MarkStyleRecord>();
      for (const s of readMarkStyles(startingMarks.styles)) merged.set(s.id, s);
      for (const s of readMarkStyles(snap.styles)) merged.set(s.id, s);
      this.state.styles = [...merged.values()];
    }
    if (Array.isArray(snap.tools)) {
      const merged = new Map<string, MarkToolRecord>();
      for (const t of readMarkTools(startingMarks.tools)) merged.set(t.id, t);
      for (const t of readMarkTools(snap.tools)) merged.set(t.id, t);
      this.state.tools = [...merged.values()];
    }
    if (Array.isArray(snap.operations)) {
      const saved = readMarkOperationRecords(snap.operations);
      const ids = new Set(saved.map(op => op.id));
      this.state.operations = [...saved, ...this.state.operations.filter(op => op.raw.transient && !ids.has(op.id))];
      this.seq = this.state.operations.reduce((most, op) => Math.max(most, op.sequence ?? 0), this.seq);
    }
    if (Array.isArray(snap.layers)) {
      this.state.layers = (snap.layers as LayerRecord[]).map((l) => ({
        ...l,
        opacity: clampOpacity(l.opacity, 1),
        selected: Boolean(l.selected),
      }));
      this.state.selectedLayerPaths = this.state.layers
        .filter((l) => l.selected)
        .map((l) => l.path);
    }
    for (const op of this.state.operations) if (op.layerPath) this.ensureLayerExists(op.layerPath, op.madeBy);
    if (typeof snap.activeLayerPath === 'string') {
      this.state.activeLayerPath = snap.activeLayerPath;
    }
    // Which picture is under the layer: only the marks made on that one show.
    if (snap.target && typeof snap.target === 'object') this.state.target = snap.target as MarkTarget;
    if (Array.isArray(snap.selectedLayerPaths)) {
      const set = new Set((snap.selectedLayerPaths as unknown[]).filter((p): p is string => typeof p === 'string'));
      this.state.selectedLayerPaths = [...set];
      this.state.layers = this.state.layers.map((l) => ({ ...l, selected: set.has(l.path) }));
    }
    if (Array.isArray(snap.sessions)) {
      this.state.sessions = snap.sessions as SessionSnapshotRecord[];
    }
    if (Array.isArray(snap.items)) {
      // What was there before this page counts as seen. What came while it was cut off doesn't.
      const isFirst = this.state.items.length === 0;
      this.state.items = [];
      const all = snap.items as Array<Partial<PlacedItemRecord> & { kind: string }>;
      if (isFirst) this.drawings.know(all);
      // Nothing is shown before all of it is there, or a page would seem gone for a moment.
      this.isFilling = true;
      for (const raw of all) this.putItem(raw, true);
      this.isFilling = false;
    }
    if (Array.isArray(snap.links)) {
      this.state.links = structuredClone(snap.links as ItemLinkRecord[]);
    }
    if (snap.comments_by_item && typeof snap.comments_by_item === 'object') {
      this.state.commentsByItem = structuredClone(snap.comments_by_item as Record<string, ItemCommentRecord[]>);
    }
    if (snap.filters && typeof snap.filters === 'object') {
      this.state.filters = {
        ...this.state.filters,
        ...(snap.filters as Partial<ScreenLayerFilterState>),
      };
    }
    if (snap.defaultMarkFade !== undefined) {
      this.state.defaultMarkFade = this.resolveFadePolicy(snap.defaultMarkFade);
      this.ensureFadeTicker();
    }
    if (snap.theme && (typeof snap.theme === 'string' || typeof snap.theme === 'object')) {
      this.explicitThemeOverride = true;
      const resolved = applyScreenLookTheme(snap.theme as string | Record<string, unknown>);
      this.state.themeId = resolved.id;
      this.state.themeScheme = resolved.scheme;
    }
    if (!fromServer) {
      if (typeof snap.actor === 'string') this.state.actor = snap.actor;
      if (snap.inkAccess === 'all' || snap.inkAccess === 'own' || snap.inkAccess === 'none') {
        this.drawingHand.dismiss();
        this.inkAccess = snap.inkAccess;
      }
      if (typeof snap.toolbarVisible === 'boolean') {
        this.state.toolbarVisible = snap.toolbarVisible;
      }
      if (typeof snap.toolbarDock === 'string') {
        this.state.toolbarDock = snap.toolbarDock as ToolbarDockEdge;
      }
      if (snap.toolbarPosition && typeof snap.toolbarPosition === 'object') {
        const pos = snap.toolbarPosition as { x?: unknown; y?: unknown };
        if (typeof pos.x === 'number' && typeof pos.y === 'number') {
          this.state.toolbarPosition = { x: pos.x, y: pos.y };
        }
      }
      if (snap.panel === null || typeof snap.panel === 'string') this.state.panel = snap.panel as DrawingPanel | null;
      if (typeof snap.interactive === 'boolean') {
        if (snap.interactive !== this.state.interactive) this.drawingHand.dismiss();
        this.state.interactive = snap.interactive;
        if (!snap.interactive) {
          this.cancelPointer();
          this.state.toolbarVisible = false;
          this.state.panel = null;
        } else if (typeof snap.toolbarVisible !== 'boolean') {
          this.state.toolbarVisible = true;
        }
      }
    }
    if (snap.clutter_budget && typeof snap.clutter_budget === 'object') {
      const cb = snap.clutter_budget as Partial<ClutterBudgetPolicy>;
      this.state.clutterBudget = {
        max_visible_items: Number(cb.max_visible_items ?? this.state.clutterBudget.max_visible_items),
        active_speech_focus_window_ms: Number(
          cb.active_speech_focus_window_ms ?? this.state.clutterBudget.active_speech_focus_window_ms,
        ),
        auto_collapse_unrelated: Boolean(
          cb.auto_collapse_unrelated ?? this.state.clutterBudget.auto_collapse_unrelated,
        ),
        min_keyword_length: Number(cb.min_keyword_length ?? this.state.clutterBudget.min_keyword_length ?? 3),
      };
    }
    if (snap.speech_focus && typeof snap.speech_focus === 'object') {
      const sf = snap.speech_focus as Partial<SpeechFocusState>;
      this.state.speechFocus = {
        utterance: String(sf.utterance ?? ''),
        keywords: Array.isArray(sf.keywords) ? sf.keywords.map(String) : [],
        actor: sf.actor ? String(sf.actor) : null,
        updated_at_ms: Number(sf.updated_at_ms ?? 0),
      };
    }
    if (snap.spotlight && typeof snap.spotlight === 'object') {
      const sp = snap.spotlight as Partial<SpotlightState>;
      this.state.spotlight = {
        item_id: sp.item_id ? String(sp.item_id) : null,
        dim_opacity: Number(sp.dim_opacity ?? 0.22),
      };
    }
    if (snap.reactions_by_item && typeof snap.reactions_by_item === 'object' && !Array.isArray(snap.reactions_by_item)) {
      this.state.reactionsByItem = structuredClone(snap.reactions_by_item as Record<string, ItemReactionSummary>);
    }
    if (snap.media_playback && typeof snap.media_playback === 'object' && !Array.isArray(snap.media_playback)) {
      this.state.mediaPlaybackByRef = structuredClone(snap.media_playback as Record<string, number>);
    }
    if (snap.silenced_layers && typeof snap.silenced_layers === 'object' && !Array.isArray(snap.silenced_layers)) {
      this.state.silencedLayers = structuredClone(snap.silenced_layers as Record<string, boolean>);
      for (const l of this.state.layers) {
        if (typeof this.state.silencedLayers[l.path] === 'boolean') {
          l.silenced = this.state.silencedLayers[l.path];
        }
      }
    }
    if (snap.work_moods && typeof snap.work_moods === 'object' && !Array.isArray(snap.work_moods)) {
      const wm = snap.work_moods as Record<string, { mood?: string } | string>;
      const nextMoods: Record<string, string> = {};
      for (const [lp, val] of Object.entries(wm)) {
        nextMoods[lp] = typeof val === 'string' ? val : String(val?.mood ?? '');
      }
      this.state.workMoodByLayer = nextMoods;
    }
    if (snap.kill_switch && typeof snap.kill_switch === 'object') {
      this.state.killSwitch = { ...this.state.killSwitch, ...(snap.kill_switch as Partial<KillSwitchState>) };
    }
    if (snap.single_focus && typeof snap.single_focus === 'object') {
      this.state.singleFocus = { ...this.state.singleFocus, ...(snap.single_focus as Partial<SingleFocusState>) };
    }
    if (snap.low_vision && typeof snap.low_vision === 'object') {
      this.state.lowVision = { ...this.state.lowVision, ...(snap.low_vision as Partial<LowVisionState>) };
    }
    if (snap.read_aloud && typeof snap.read_aloud === 'object') {
      this.state.readAloud = { ...this.state.readAloud, ...(snap.read_aloud as Partial<ReadAloudState>) };
    }
    if (snap.camera && typeof snap.camera === 'object') {
      const cam = snap.camera as Partial<{ pan_x: number; pan_y: number; zoom: number }>;
      this.state.camera = {
        pan_x: cam.pan_x ?? this.state.camera.pan_x,
        pan_y: cam.pan_y ?? this.state.camera.pan_y,
        zoom: cam.zoom ?? this.state.camera.zoom,
      };
    }
    if (snap.followActorId === null || typeof snap.followActorId === 'string') {
      this.state.followActorId = typeof snap.followActorId === 'string' ? snap.followActorId : null;
    }
    if (snap.cursors && typeof snap.cursors === 'object' && !Array.isArray(snap.cursors)) {
      this.state.cursors = structuredClone(snap.cursors as Record<string, ActorCursorRecord>);
      this.renderCursors();
    }
    if (fromServer) this.keepUnsaved();
    this.renderAll();
  }

  /** What the service doesn't have yet stays as you left it, whatever it says it has. */
  private keepUnsaved(): void {
    for (const { path, body } of this.transport.saving) {
      const id = String(body.id ?? '');
      if (path === '/api/marks') this.appendOperation(body, true);
      if (path === '/api/layers') {
        const {action, visible} = body;
        if (action === 'hide_all' || action === 'view_all') {
          this.state.layers = this.state.layers.map(l => ({...l, visible:action === 'view_all',
            opacity:action === 'view_all' && !l.opacity ? 1 : l.opacity}));
        } else if (action === 'update' && typeof visible === 'boolean') {
          this.state.layers = this.state.layers.map(l => l.path === body.path ? {...l, visible} : l);
        }
      }
      if (path !== '/api/items') continue;
      if (body.action === 'put') this.putItem(body.item as PlacedItemRecord, true);
      else if (body.action === 'move') this.moveItem(id, Number(body.x), Number(body.y), true);
      else if (body.action === 'resize') this.resizeItem(id, Number(body.width), Number(body.height), true);
      else if (body.action === 'remove') this.removeItem(id, true);
    }
  }

  private answered(decision: Record<string, unknown>): void {
    this.readDecision(decision);
    this.renderItems();
  }

  private handleServerMessage(msg: Record<string, unknown>): void {
    const type = String(msg.type ?? '');
    if (type === 'state' && msg.state && typeof msg.state === 'object') {
      this.applyStatePatch(msg.state as Record<string, unknown>, true);
    } else if ((type === 'decision:resolved' || type === 'decision:updated') && msg.decision && typeof msg.decision === 'object') {
      this.answered(msg.decision as Record<string, unknown>);
    } else if (type === 'mark:operation' && msg.operation && typeof msg.operation === 'object') {
      this.appendOperation(msg.operation as Record<string, unknown>, true);
    } else if (type === 'mark:style' && msg.style && typeof msg.style === 'object') {
      this.saveCustomStyle(msg.style as Record<string, unknown>, true);
    } else if (type === 'mark:tool' && msg.tool && typeof msg.tool === 'object') {
      this.saveCustomTool(msg.tool as Record<string, unknown>, true);
    } else if (type === 'item:put' && msg.item && typeof msg.item === 'object') {
      this.putItem(msg.item as Partial<PlacedItemRecord> & { kind: string }, true);
    } else if (type === 'item:remove' && typeof msg.id === 'string') {
      this.removeItem(msg.id, true);
    } else if (type === 'link:created' && msg.link && typeof msg.link === 'object') {
      const l = msg.link as ItemLinkRecord;
      this.linkItems(l.from_id, l.to_id, l.label ?? '', true, l);
    } else if (type === 'link:deleted' && typeof msg.id === 'string') {
      this.unlinkItems(msg.id, true);
    } else if (type === 'comment:added' && typeof msg.item_id === 'string' && msg.comment && typeof msg.comment === 'object') {
      const c = msg.comment as ItemCommentRecord;
      this.addComment(msg.item_id, c.text, c.parent_comment_id ?? null, true, c);
    } else if (type === 'job:finished' && typeof msg.job_id === 'string') {
      this.finishJob(msg.job_id, true);
    } else if (type === 'layers' && Array.isArray(msg.layers)) {
      this.state.layers = (msg.layers as LayerRecord[]).map((l) => ({
        ...l,
        opacity: clampOpacity(l.opacity, 1),
      }));
      for (const op of this.state.operations) if (op.layerPath) this.ensureLayerExists(op.layerPath, op.madeBy);
      this.renderAll();
    } else if (type === 'sessions:list' && Array.isArray(msg.sessions)) {
      this.state.sessions = msg.sessions as SessionSnapshotRecord[];
      this.renderChrome();
    } else if (type === 'theme' && (typeof msg.theme === 'string' || typeof msg.theme === 'object')) {
      this.explicitThemeOverride = true;
      const resolved = applyScreenLookTheme(msg.theme as string | Record<string, unknown>);
      this.state.themeId = resolved.id;
      this.state.themeScheme = resolved.scheme;
      this.renderAll();
    } else if (type === 'interactive' && typeof msg.interactive === 'boolean') {
      this.setInteractive(msg.interactive);
    } else if ((type === 'cursor:update' || type === 'space:cursor_updated') && msg.cursor && typeof msg.cursor === 'object') {
      const c = msg.cursor as Partial<ActorCursorRecord>;
      if (typeof c.actor_id === 'string' && Number.isFinite(Number(c.x)) && Number.isFinite(Number(c.y))) {
        this.handleActorCursor({
          actor_id: c.actor_id,
          x: Number(c.x),
          y: Number(c.y),
          updated_at: typeof c.updated_at === 'number' ? c.updated_at : Date.now() / 1000,
          label: typeof c.label === 'string' ? c.label : undefined,
        });
      }
    } else if (type === 'space:lead_updated' && msg.active_focus_target && typeof msg.active_focus_target === 'object') {
      const focus = msg.active_focus_target as { actor_id?: unknown; x?: unknown; y?: unknown };
      if (typeof focus.actor_id === 'string' && Number.isFinite(Number(focus.x)) && Number.isFinite(Number(focus.y))) {
        this.handleActorCursor({
          actor_id: focus.actor_id,
          x: Number(focus.x),
          y: Number(focus.y),
          updated_at: Date.now() / 1000,
        });
      }
    } else if (type === 'speech:focus' && msg.speech_focus && typeof msg.speech_focus === 'object') {
      const sf = msg.speech_focus as Partial<SpeechFocusState>;
      if (msg.clutter_budget && typeof msg.clutter_budget === 'object') {
        const cb = msg.clutter_budget as Partial<ClutterBudgetPolicy>;
        this.state.clutterBudget = {
          ...this.state.clutterBudget,
          ...cb,
        };
      }
      this.state.speechFocus = {
        utterance: String(sf.utterance ?? ''),
        keywords: Array.isArray(sf.keywords) ? sf.keywords.map(String) : [],
        actor: sf.actor ? String(sf.actor) : null,
        updated_at_ms: Number(sf.updated_at_ms ?? Date.now()),
      };
      this.renderItems();
    } else if (type === 'window:moved' && typeof msg.window_id === 'string' && msg.window_frame && typeof msg.window_frame === 'object') {
      const wf = msg.window_frame as { x: number; y: number; width: number; height: number };
      this.syncWindowBounds(
        msg.window_id,
        wf,
        Number(msg.scroll_dx ?? 0),
        Number(msg.scroll_dy ?? 0),
        true,
      );
    } else if (type === 'item:reacted' && typeof msg.item_id === 'string' && msg.summary && typeof msg.summary === 'object') {
      this.state.reactionsByItem = {
        ...this.state.reactionsByItem,
        [msg.item_id]: structuredClone(msg.summary as ItemReactionSummary),
      };
      this.renderItems();
    } else if (type === 'spotlight:updated' && msg.spotlight && typeof msg.spotlight === 'object') {
      const sp = msg.spotlight as Partial<SpotlightState>;
      this.state.spotlight = {
        item_id: sp.item_id ? String(sp.item_id) : null,
        dim_opacity: Number(sp.dim_opacity ?? 0.22),
      };
      this.renderAll();
    } else if (type === 'layer:silence' && typeof msg.layer_path === 'string') {
      this.setLayerSilence(msg.layer_path, Boolean(msg.silenced), true);
    } else if (type === 'audio:mood' && typeof msg.mood === 'string') {
      this.setWorkMood(msg.mood, typeof msg.layer_path === 'string' ? msg.layer_path : undefined, true);
    } else if (type === 'audio:sfx' && typeof msg.event_type === 'string') {
      this.triggerSoundEffect(
        msg.event_type,
        {
          layerPath: typeof msg.layer_path === 'string' ? msg.layer_path : undefined,
          itemId: typeof msg.item_id === 'string' ? msg.item_id : undefined,
        },
        true,
      );
    } else if (type === 'audio:cue' && typeof msg.cue === 'string') {
      const sp = msg.spatial && typeof msg.spatial === 'object' ? (msg.spatial as Record<string, unknown>) : {};
      this.emitAudioCue(
        msg.cue,
        {
          layerPath: typeof msg.layer_path === 'string' ? msg.layer_path : undefined,
          itemId: typeof msg.item_id === 'string' ? msg.item_id : undefined,
          pan: typeof sp.pan === 'number' ? sp.pan : undefined,
          panTo: typeof sp.pan_to === 'number' ? sp.pan_to : undefined,
        },
        true,
      );
    } else if (type === 'burst:emit' && msg.burst && typeof msg.burst === 'object') {
      const b = msg.burst as Partial<ReactionBurstEvent>;
      this.triggerReactionBurst(
        {
          emoji: b.emoji,
          itemId: b.item_id ?? undefined,
          x: b.x,
          y: b.y,
          count: b.count,
          layerPath: b.layer_path,
        },
        true,
      );
    } else if (type === 'link:put' && msg.link && typeof msg.link === 'object') {
      const l = msg.link as ItemLinkRecord;
      this.linkItems(l.from_id, l.to_id, l.label ?? '', true, l);
    } else if (type === 'safety:kill-switch' && msg.kill_switch && typeof msg.kill_switch === 'object') {
      this.state.killSwitch = { ...this.state.killSwitch, ...(msg.kill_switch as Partial<KillSwitchState>) };
      this.renderAccessibilityOverlays();
    } else if (type === 'accessibility:single-focus' && msg.single_focus && typeof msg.single_focus === 'object') {
      this.state.singleFocus = { ...this.state.singleFocus, ...(msg.single_focus as Partial<SingleFocusState>) };
      this.renderAll();
    } else if (type === 'accessibility:low-vision' && msg.low_vision && typeof msg.low_vision === 'object') {
      this.state.lowVision = { ...this.state.lowVision, ...(msg.low_vision as Partial<LowVisionState>) };
      this.renderAccessibilityOverlays();
    } else if (type === 'accessibility:read-aloud' && msg.read_aloud && typeof msg.read_aloud === 'object') {
      this.state.readAloud = { ...this.state.readAloud, ...(msg.read_aloud as Partial<ReadAloudState>) };
      this.renderAccessibilityOverlays();
    }
  }

  private playWebAudioTone(
    frequenciesHz: number[],
    durationMs: number,
    volume: number,
    waveform: OscillatorType = 'sine',
    _pan = 0,
    _panTo?: number,
  ): void {
    if (typeof window === 'undefined' || !frequenciesHz.length) return;
    if (!this.unwakeFeelSound && typeof document !== 'undefined') {
      this.unwakeFeelSound = wakeFeelSound(document);
    }
    const stepMs = Math.max(20, durationMs / Math.max(1, frequenciesHz.length));
    const gain = Math.max(0.001, Math.min(0.2, volume));
    const tones: FeelTone[] = frequenciesHz.map((hz, idx) => ({
      at: (idx * stepMs) / 1000,
      hz,
      ms: stepMs,
      gain,
      wave: waveform,
    }));
    playFeel(
      [{ output: 'sound', play: { tones } }],
      { target: this.rootEl, moment: 'screen-layer-host', feel: 'audio-tone' },
    );
  }

  private setLayerSilence(layerPath: string, silenced: boolean, fromServer = false): boolean {
    const lp = layerPath || this.state.activeLayerPath || '/workspace/default';
    this.ensureLayerExists(lp);
    this.state.silencedLayers[lp] = Boolean(silenced);
    const layer = this.layerByPath(lp);
    if (layer) layer.silenced = Boolean(silenced);
    this.rootEl.dataset.activeLayerSilenced = this.isLayerSilenced(this.state.activeLayerPath) ? 'true' : 'false';
    this.renderChrome();
    if (!fromServer) {
      this.transport.postRest('/api/layers/silence', {
        layer_path: lp,
        silenced: Boolean(silenced),
        made_by: this.state.actor,
      });
    }
    return Boolean(silenced);
  }

  private isLayerSilenced(layerPath?: string): boolean {
    const lp = layerPath || this.state.activeLayerPath || '/workspace/default';
    if (typeof this.state.silencedLayers[lp] === 'boolean') return this.state.silencedLayers[lp];
    return Boolean(this.layerByPath(lp)?.silenced);
  }

  private getSpatialAudioParams(itemId: string): SpatialAudioParams | null {
    const item = this.state.items.find((it) => it.id === itemId);
    if (!item) return null;
    const rect = this.viewportEl?.getBoundingClientRect?.();
    const vw = Math.max(1, Number(rect?.width || window.innerWidth || 1440));
    const vh = Math.max(1, Number(rect?.height || window.innerHeight || 900));
    const cx = Number(item.x) + Number(item.width || 200) / 2;
    const cy = Number(item.y) + Number(item.height || 120) / 2;
    const nx = (cx / vw) * 2 - 1;
    const ny = (cy / vh) * 2 - 1;
    const pan = Math.max(-1, Math.min(1, Number(nx.toFixed(4))));
    const elevation = Math.max(-1, Math.min(1, Number((-ny).toFixed(4))));
    const dist = Math.hypot(nx, ny);
    const gain = Math.max(0.25, Math.min(1, Number((1 - 0.35 * Math.min(dist, 2)).toFixed(4))));
    const silenced = this.isLayerSilenced(item.layer_path);
    return {
      item_id: item.id,
      layer_path: item.layer_path,
      center: { x: Number(cx.toFixed(2)), y: Number(cy.toFixed(2)) },
      viewport: { width: vw, height: vh },
      pan,
      elevation,
      gain,
      silenced,
      effective_gain: silenced ? 0 : gain,
    };
  }

  private setWorkMood(
    mood: string,
    layerPath?: string,
    fromServer = false,
  ): { mood: string; layer_path: string; played: boolean } {
    const lp = layerPath || this.state.activeLayerPath || '/workspace/default';
    const profiles = (audioProfiles.mood_profiles ?? {}) as Record<
      string,
      { waveform?: OscillatorType; chord_hz?: number[]; volume?: number }
    >;
    const key = String(mood || '').trim().toLowerCase();
    const prof = profiles[key];
    this.state.workMoodByLayer[lp] = key;
    this.rootEl.dataset.workMood = key;
    const silenced = this.isLayerSilenced(lp);
    const played = Boolean(prof) && !silenced;
    if (played && prof?.chord_hz) {
      this.playWebAudioTone(prof.chord_hz, 320, Number(prof.volume ?? 0.08), prof.waveform ?? 'sine', 0);
    }
    this.audioLog.push({
      kind: 'mood',
      name: key,
      layer_path: lp,
      played,
      suppressed_reason: silenced ? 'layer_silenced' : prof ? null : 'unknown_mood',
      pan: 0,
      gain: played ? Number(prof?.volume ?? 0.08) : 0,
      at: new Date().toISOString(),
    });
    if (!fromServer) {
      this.transport.postRest('/api/audio/mood', { mood: key, layer_path: lp, made_by: this.state.actor });
    }
    return { mood: key, layer_path: lp, played };
  }

  private triggerSoundEffect(
    eventType: string,
    opts?: { layerPath?: string; itemId?: string },
    fromServer = false,
  ): AudioLogEntry {
    const item = opts?.itemId ? this.state.items.find((it) => it.id === opts.itemId) : undefined;
    const lp = opts?.layerPath || item?.layer_path || this.state.activeLayerPath || '/workspace/default';
    const sfxMap = (audioProfiles.event_sound_effects ?? {}) as Record<
      string,
      { waveform?: OscillatorType; frequencies_hz?: number[]; duration_ms?: number; volume?: number }
    >;
    const spec = sfxMap[eventType] ?? { waveform: 'sine' as OscillatorType, frequencies_hz: [523.25], duration_ms: 100, volume: 0.16 };
    const spatial = item ? this.getSpatialAudioParams(item.id) : null;
    const silenced = this.isLayerSilenced(lp);
    const pan = spatial ? spatial.pan : 0;
    const gain = silenced ? 0 : (spatial ? spatial.gain : 1) * Number(spec.volume ?? 0.16);
    if (!silenced) {
      this.playWebAudioTone(
        spec.frequencies_hz ?? [523.25],
        Number(spec.duration_ms ?? 100),
        gain,
        spec.waveform ?? 'sine',
        pan,
      );
    }
    const entry: AudioLogEntry = {
      kind: 'sfx',
      name: eventType,
      layer_path: lp,
      played: !silenced,
      suppressed_reason: silenced ? 'layer_silenced' : null,
      pan,
      gain: Number(gain.toFixed(4)),
      at: new Date().toISOString(),
    };
    this.audioLog.push(entry);
    if (!fromServer) {
      this.transport.postNow('/api/sound-effects', {
        event_type: eventType,
        trigger: true,
        layer_path: lp,
        item_id: opts?.itemId ?? null,
        actor: this.state.actor,
      });
    }
    return entry;
  }

  private emitAudioCue(
    cue: string,
    opts?: { layerPath?: string; itemId?: string; pan?: number; panTo?: number },
    fromServer = false,
  ): AudioLogEntry {
    const item = opts?.itemId ? this.state.items.find((it) => it.id === opts.itemId) : undefined;
    const lp = opts?.layerPath || item?.layer_path || this.state.activeLayerPath || '/workspace/default';
    const cues = (audioProfiles.cues ?? {}) as Record<
      string,
      { waveform?: OscillatorType; frequencies_hz?: number[]; duration_ms?: number; volume?: number }
    >;
    const spec = cues[cue] ?? { waveform: 'sine' as OscillatorType, frequencies_hz: [660], duration_ms: 70, volume: 0.12 };
    const silenced = this.isLayerSilenced(lp);
    const spatial = item ? this.getSpatialAudioParams(item.id) : null;
    const pan = typeof opts?.pan === 'number' ? opts.pan : (spatial ? spatial.pan : 0);
    const gain = silenced ? 0 : Number(spec.volume ?? 0.12);
    if (!silenced) {
      this.playWebAudioTone(
        spec.frequencies_hz ?? [660],
        Number(spec.duration_ms ?? 70),
        gain,
        spec.waveform ?? 'sine',
        pan,
        opts?.panTo,
      );
    }
    const entry: AudioLogEntry = {
      kind: 'cue',
      name: cue,
      layer_path: lp,
      played: !silenced,
      suppressed_reason: silenced ? 'layer_silenced' : null,
      pan,
      gain: Number(gain.toFixed(4)),
      at: new Date().toISOString(),
    };
    this.audioLog.push(entry);
    if (!fromServer) {
      this.transport.postNow('/api/audio/cue', {
        cue,
        layer_path: lp,
        item_id: opts?.itemId ?? null,
        pan: opts?.pan ?? null,
        pan_to: opts?.panTo ?? null,
        actor: this.state.actor,
      });
    }
    return entry;
  }

  private triggerReactionBurst(
    opts: { emoji?: string; itemId?: string; x?: number; y?: number; count?: number; layerPath?: string },
    fromServer = false,
  ): ReactionBurstEvent {
    const item = opts.itemId ? this.state.items.find((it) => it.id === opts.itemId) : undefined;
    const lp = opts.layerPath || item?.layer_path || this.state.activeLayerPath || '/workspace/default';
    const bx = typeof opts.x === 'number' ? opts.x : (item ? Number(item.x) + Number(item.width || 200) / 2 : 360);
    const by = typeof opts.y === 'number' ? opts.y : (item ? Number(item.y) + Number(item.height || 120) / 2 : 240);
    const count = Math.max(1, Math.min(32, Number(opts.count ?? 10)));
    const emoji = String(opts.emoji || '🎉');
    const ev: ReactionBurstEvent = {
      id: uid('burst'),
      emoji,
      made_by: this.state.actor,
      item_id: opts.itemId ?? null,
      layer_path: lp,
      x: bx,
      y: by,
      count,
      at: new Date().toISOString(),
    };
    for (let i = 0; i < count; i += 1) {
      const p = document.createElement('span');
      p.className = 'sl-burst-particle';
      p.dataset.burstId = ev.id;
      p.dataset.emoji = emoji;
      p.textContent = emoji;
      const angle = (Math.PI * 2 * i) / count;
      const dist = 48 + (i % 3) * 26;
      p.style.left = `${bx}px`;
      p.style.top = `${by}px`;
      p.style.setProperty('--burst-dx', `${Math.round(Math.cos(angle) * dist)}px`);
      p.style.setProperty('--burst-dy', `${Math.round(Math.sin(angle) * dist - 24)}px`);
      this.burstLayerEl.appendChild(p);
      window.setTimeout(() => p.remove(), 1200);
    }
    if (!fromServer) {
      this.triggerSoundEffect('item:burst', { layerPath: lp, itemId: opts.itemId }, true);
      this.transport.postNow(opts.itemId ? `/api/items/${encodeURIComponent(opts.itemId)}/burst` : '/api/burst', {
        emoji,
        x: bx,
        y: by,
        count,
        layer_path: lp,
        made_by: this.state.actor,
      });
    }
    return ev;
  }

  private setSingleFocus(opts: { enabled?: boolean; itemId?: string | null; step?: 'next' | 'prev'; layerPath?: string }): SingleFocusState {
    const lp = opts.layerPath || this.state.activeLayerPath || '/workspace/default';
    const queue = this.state.items.filter((it) => it.layer_path === lp).map((it) => it.id);
    const cur = this.state.singleFocus;
    let enabled = typeof opts.enabled === 'boolean' ? opts.enabled : cur.enabled;
    let focusedId = cur.focused_item_id;
    let idx = cur.index;
    if (opts.itemId) {
      focusedId = opts.itemId;
      idx = Math.max(0, queue.indexOf(opts.itemId));
      if (opts.enabled === undefined) enabled = true;
    } else if (opts.step && queue.length > 0) {
      const curIdx = focusedId ? queue.indexOf(focusedId) : 0;
      idx = ((curIdx < 0 ? 0 : curIdx) + (opts.step === 'next' ? 1 : -1) + queue.length) % queue.length;
      focusedId = queue[idx] ?? null;
      enabled = true;
    } else if (enabled && (!focusedId || !queue.includes(focusedId))) {
      idx = 0;
      focusedId = queue[0] ?? null;
    }
    this.state.singleFocus = { enabled, layer_path: lp, focused_item_id: focusedId, queue, index: idx };
    this.renderAll();
    this.transport.postRest('/api/accessibility/single-focus', {
      enabled,
      item_id: opts.itemId ?? focusedId,
      step: opts.step ?? null,
      layer_path: lp,
      made_by: this.state.actor,
    });
    return { ...this.state.singleFocus };
  }

  private setLowVision(opts: { zoom?: number; highContrast?: boolean }): LowVisionState {
    if (typeof opts.zoom === 'number') {
      this.state.lowVision.zoom = Math.max(1, Math.min(4, opts.zoom));
    }
    if (typeof opts.highContrast === 'boolean') {
      this.state.lowVision.high_contrast = opts.highContrast;
    }
    this.renderAccessibilityOverlays();
    this.transport.postRest('/api/accessibility/low-vision', {
      zoom: this.state.lowVision.zoom,
      high_contrast: this.state.lowVision.high_contrast,
      made_by: this.state.actor,
    });
    return { ...this.state.lowVision };
  }

  private setReadAloud(opts: Partial<ReadAloudState>): ReadAloudState {
    this.state.readAloud = { ...this.state.readAloud, ...opts };
    this.renderAccessibilityOverlays();
    return { ...this.state.readAloud };
  }

  private rotateItem(id: string, rotationDeg: number, fromServer = false): void {
    const item = this.state.items.find((it) => it.id === id);
    if (!item) return;
    if (item.locked && (item.locked_by || item.made_by) !== this.state.actor && !fromServer) return;
    item.rotation_deg = ((Number(rotationDeg) % 360) + 360) % 360;
    this.renderItems();
    if (!fromServer) {
      this.transport.postRest(`/api/items/${encodeURIComponent(id)}/transform`, {
        rotation_deg: item.rotation_deg,
        made_by: this.state.actor,
      });
    }
  }

  private cropItem(id: string, crop: ItemCropSpec | null, fromServer = false): void {
    const item = this.state.items.find((it) => it.id === id);
    if (!item) return;
    if (item.locked && (item.locked_by || item.made_by) !== this.state.actor && !fromServer) return;
    item.crop = crop ? structuredClone(crop) : null;
    this.renderItems();
    if (!fromServer) {
      this.transport.postRest(`/api/items/${encodeURIComponent(id)}/transform`, {
        crop: item.crop,
        made_by: this.state.actor,
      });
    }
  }

  private lockItem(id: string, locked: boolean, actor = this.state.actor, fromServer = false): boolean {
    const item = this.state.items.find((it) => it.id === id);
    if (!item) return false;
    const owner = item.locked_by || item.made_by;
    if (owner && actor !== owner && !fromServer) return false;
    item.locked = Boolean(locked);
    item.locked_by = item.locked ? owner : null;
    this.renderItems();
    if (!fromServer) {
      this.transport.postRest(`/api/items/${encodeURIComponent(id)}/lock`, {
        locked: item.locked,
        made_by: actor,
      });
    }
    return true;
  }

  private pinToMediaMoment(id: string, mediaRef: string, timeMs: number, durationMs = 3000, fromServer = false): void {
    const item = this.state.items.find((it) => it.id === id);
    if (!item) return;
    item.media_anchor = { media_ref: mediaRef, time_ms: Math.max(0, timeMs), duration_ms: Math.max(0, durationMs) };
    this.renderItems();
    if (!fromServer) {
      this.transport.postRest(`/api/items/${encodeURIComponent(id)}/pin-media`, {
        media_ref: mediaRef,
        time_ms: timeMs,
        duration_ms: durationMs,
        made_by: this.state.actor,
      });
    }
  }

  private setMediaPlaybackTime(mediaRef: string, timeMs: number | null): void {
    if (timeMs === null) {
      const next = { ...this.state.mediaPlaybackByRef };
      delete next[mediaRef];
      this.state.mediaPlaybackByRef = next;
    } else {
      this.state.mediaPlaybackByRef = { ...this.state.mediaPlaybackByRef, [mediaRef]: Math.max(0, Number(timeMs)) };
    }
    this.renderAll();
  }

  private reactToItem(itemId: string, reaction: string, actor = this.state.actor, vote = 1, fromServer = false): ItemReactionSummary {
    const prev = this.state.reactionsByItem[itemId] ?? { item_id: itemId, reactions: {}, votes: {}, score: 0 };
    const nextReactions = structuredClone(prev.reactions);
    const nextVotes = { ...prev.votes };
    const list = nextReactions[reaction] ?? [];
    if (list.includes(actor)) {
      const rem = list.filter((a) => a !== actor);
      if (rem.length > 0) nextReactions[reaction] = rem;
      else delete nextReactions[reaction];
      delete nextVotes[actor];
    } else {
      nextReactions[reaction] = [...list, actor];
      nextVotes[actor] = vote;
    }
    const summary: ItemReactionSummary = {
      item_id: itemId,
      reactions: nextReactions,
      votes: nextVotes,
      score: Object.values(nextVotes).reduce((a, b) => a + Number(b), 0),
    };
    this.state.reactionsByItem = { ...this.state.reactionsByItem, [itemId]: summary };
    this.renderItems();
    if (!fromServer) {
      this.transport.postRest(`/api/items/${encodeURIComponent(itemId)}/reactions`, {
        reaction,
        made_by: actor,
        vote,
      });
    }
    return summary;
  }

  private setSpotlight(itemId: string | null, dimOpacity = 0.22, fromServer = false): SpotlightState {
    const clamped = Math.max(0.05, Math.min(0.85, Number(dimOpacity)));
    this.state.spotlight = { item_id: itemId || null, dim_opacity: clamped };
    this.renderAll();
    if (!fromServer) {
      this.transport.postRest('/api/spotlight', { item_id: this.state.spotlight.item_id, dim_opacity: clamped });
    }
    return { ...this.state.spotlight };
  }

  private autoArrange(layout: 'grid' | 'flow' | 'timeline', opts?: { layerPath?: string; columns?: number }): number {
    const layerPath = opts?.layerPath;
    const cols = Math.max(1, Number(opts?.columns ?? 3));
    const items = this.state.items.filter((it) => (!layerPath || it.layer_path === layerPath) && (!it.locked || (it.locked_by || it.made_by) === this.state.actor));
    if (layout === 'grid') {
      items.forEach((it, idx) => {
        const c = idx % cols;
        const r = Math.floor(idx / cols);
        it.x = 80 + c * 390;
        it.y = 80 + r * 270;
      });
    } else if (layout === 'timeline') {
      const sorted = [...items].sort((a, b) => {
        const ta = a.media_anchor?.time_ms ?? Number.MAX_SAFE_INTEGER;
        const tb = b.media_anchor?.time_ms ?? Number.MAX_SAFE_INTEGER;
        if (ta !== tb) return ta - tb;
        return String(a.created_at ?? '').localeCompare(String(b.created_at ?? ''));
      });
      let curX = 80;
      for (const it of sorted) {
        it.x = curX;
        it.y = 80;
        curX += it.width + 28;
      }
    } else {
      let curX = 80;
      for (const it of items) {
        it.x = curX;
        it.y = 80;
        curX += it.width + 28;
      }
    }
    this.renderItems();
    this.transport.postRest('/api/items/auto-arrange', { layout, layer_path: layerPath, columns: cols, made_by: this.state.actor });
    return items.length;
  }

  private searchAcrossLayers(query: string, mode: 'all' | 'words' | 'look' | 'sound' = 'all'): { items: PlacedItemRecord[]; total: number } {
    const q = String(query || '').trim().toLowerCase();
    if (!q) return { items: [], total: 0 };
    const matched = this.state.items.filter((it) => {
      const data = it.data ?? {};
      const wordsHit =
        (mode === 'all' || mode === 'words') &&
        [it.title, it.reason, it.made_by, it.layer_path, data.text, data.content, data.body]
          .some((v) => v && String(v).toLowerCase().includes(q));
      const lookHit =
        (mode === 'all' || mode === 'look') &&
        [it.kind, data.color, data.theme, data.look_ref, data.visual_description]
          .some((v) => v && String(v).toLowerCase().includes(q));
      const soundHit =
        (mode === 'all' || mode === 'sound') &&
        [data.transcript, data.utterance, data.caption, data.audio_cue, it.media_anchor?.media_ref]
          .some((v) => v && String(v).toLowerCase().includes(q));
      return wordsHit || lookHit || soundHit;
    });
    return { items: structuredClone(matched), total: matched.length };
  }

  private centerCameraOnWorldPoint(worldX: number, worldY: number): void {
    const rect = this.viewportEl.getBoundingClientRect();
    const vw = rect.width > 0 ? rect.width : (typeof window !== 'undefined' ? window.innerWidth : 1280);
    const vh = rect.height > 0 ? rect.height : (typeof window !== 'undefined' ? window.innerHeight : 720);
    const zoom = this.state.camera.zoom || 1;
    const targetPanX = vw / 2 - worldX * zoom;
    const targetPanY = vh / 2 - worldY * zoom;
    this.state.camera = {
      pan_x: Math.round(targetPanX * 100) / 100,
      pan_y: Math.round(targetPanY * 100) / 100,
      zoom,
    };
    this.applyCameraTransform();
    this.renderChrome();
    this.emit('camera:change', { camera: { ...this.state.camera }, follow_actor_id: this.state.followActorId });
  }

  private setFollowActor(actorId: string | null): void {
    const next = actorId && actorId.trim() ? actorId.trim() : null;
    this.state.followActorId = next;
    if (next && this.state.cursors[next]) {
      const c = this.state.cursors[next]!;
      this.centerCameraOnWorldPoint(c.x, c.y);
    }
    this.emit('camera:follow', { follow_actor_id: next });
  }

  private handleActorCursor(cursor: ActorCursorRecord): void {
    this.state.cursors = {
      ...this.state.cursors,
      [cursor.actor_id]: { ...cursor },
    };
    if (this.state.followActorId && this.state.followActorId === cursor.actor_id) {
      this.centerCameraOnWorldPoint(cursor.x, cursor.y);
    }
    this.renderCursors();
  }

  createBridge(): XdiveLayerBridge {
    // The app says the same to the page on each screen, and one of them saves it.
    const isSaved = Boolean(this.screen && !this.screen.main);
    return {
      setTaken: (taken) => {
        this.drawings.taken = taken;
        ['top', 'right', 'bottom', 'left'].forEach((edge, at) => document.documentElement.style.setProperty(`--taken-${edge}`, `${taken[at]}px`));
      },
      setLoudness,
      setInteractive: (interactive) => this.setInteractive(interactive),
      restAt: (x, y) => { if (!this.state.interactive) this.drawingHand.point(x, y) },
      dismissInk: () => this.drawingHand.dismiss(true),
      turnInk: (kind,scale,angle) => this.drawingHand.gesture(kind,scale,angle),
      pullInk: (kind,x,y,at) => this.drawingHand.pull(kind,x,y,at),
      carryInk: move => this.drawingHand.carry(move),
      inkHistory: (back,again) => { this.steps.sync(back,again); this.renderChrome() },
      inkStep: (key,result) => { this.steps.run(key,result); this.renderChrome() },
      getInteractive: () => this.state.interactive,
      setState: (partial) => this.applyStatePatch(partial),
      getState: () => structuredClone(this.state),
      editInk: (by, request) => JSON.parse(JSON.stringify(this.editInk(by, request))),
      clearInk: (by, ids, area) => this.clearInk(by, ids, area),
      inkFrame: (rows) => this.inkFrame(rows, isSaved),
      pushOperation: (op) => this.appendOperation(op, true),
      pushStyle: (style) => this.saveCustomStyle(style, true),
      pushTool: (tool) => this.saveCustomTool(tool, true),
      putItem: (item) => this.putItem(item, isSaved),
      moveItem: (id, x, y) => this.moveItem(id, x, y, isSaved),
      resizeItem: (id, w, h) => this.resizeItem(id, w, h, isSaved),
      removeItem: (id) => this.removeItem(id, isSaved),
      linkItems: (fromId, toId, label) => this.linkItems(fromId, toId, label ?? '', false),
      unlinkItems: (linkId) => this.unlinkItems(linkId, false),
      addComment: (itemId, text, parentCommentId) => this.addComment(itemId, text, parentCommentId ?? null, false),
      getItemWhy: (itemId, question) => this.getItemWhy(itemId, question),
      setFilters: (partial) => this.setFilters(partial),
      setMakers: (makers) => {
        this.state.makers = makers;
        this.renderAll();
      },
      whose: () => this.whose(),
      drawing: () => this.toGive(),
      given: (id, who) => {
        this.drawings.given(id, who);
        this.renderChrome();
      },
      answered: (decision) => this.answered(decision),
      notGiven: (id) => this.drawings.notGiven(id),
      drawnOn: (id, page) => this.drawings.drawnOn(id, page),
      stands: (id, version) => this.drawings.stands(id, version),
      setReceiver: (who) => {
        this.drawings.receiver = who;
        this.renderChrome();
      },
      unsaved: () => {
        this.finishText?.();
        return [...this.transport.saving];
      },
      save: (more) => {
        this.transport.save(more);
        this.keepUnsaved();
        this.renderAll();
        return true;
      },
      takeAway: (makers) => this.takeAway(makers, isSaved),
      undo: () => this.undo(),
      redo: () => this.redo(),
      finishJob: (jobId) => this.finishJob(jobId, false),
      setDefaultMarkFade: (fade) => {
        this.state.defaultMarkFade = this.resolveFadePolicy(fade);
        this.renderMarks();
        this.ensureFadeTicker();
      },
      setLayers: (layers) => {
        this.state.layers = layers.map((l) => ({
          ...l,
          opacity: clampOpacity(l.opacity, 1),
          selected: Boolean(l.selected),
        }));
        this.state.selectedLayerPaths = this.state.layers
          .filter((l) => l.selected)
          .map((l) => l.path);
        this.renderAll();
      },
      setActiveLayer: (path) => {
        this.ensureLayerExists(path);
        this.state.activeLayerPath = path;
        this.renderChrome();
      },
      toggleLayer: (path) => this.toggleLayerVisibility(path),
      setLayerOpacity: (path, opacity) => this.setLayerOpacity(path, opacity, true),
      selectLayers: (paths) => this.selectLayers(paths),
      mergeSelectedLayers: (targetName) => this.mergeSelectedLayers(targetName),
      viewAllLayers: () => this.viewAllLayers(),
      setLayerLook: (path, look) => this.setLayerLook(path, look),
      setToolbarPosition: (pos, dock) => {
        const nextDock: ToolbarDockEdge = dock ?? (pos ? 'floating' : 'bottom');
        this.state.toolbarDock = nextDock;
        this.state.toolbarPosition = pos ? { ...pos } : null;
        persistToolbarPlacement(nextDock, this.state.toolbarPosition);
        this.renderChrome();
        this.emit('toolbar:move', { dock: nextDock, position: this.state.toolbarPosition });
      },
      saveSession: (name) => this.saveSession(name),
      listSessions: () => this.listSessions(),
      replaySession: (sessionId, options) => this.replaySession(sessionId, options, false),
      exitReplay: () => this.exitReplay(),
      patchScreenItem: (itemId, ops, actor, note) => this.patchScreenItem(itemId, ops, actor, note),
      revertScreenItem: (itemId, targetVersionId, actor) => this.revertScreenItem(itemId, targetVersionId, actor),
      respondDecision: (itemId, choiceId, modality) => this.respondDecision(itemId, choiceId, modality),
      reviseDraftLine: (draftId, lineSelector, newText, actor) => this.reviseDraftLine(draftId, lineSelector, newText, actor),
      setSpeechFocus: (utterance, keywords, nowMs) => this.setSpeechFocus(utterance, keywords, nowMs),
      getClutterMetrics: () => this.getClutterMetrics(),
      syncWindowBounds: (windowId, newFrame, scrollDX, scrollDY) =>
        this.syncWindowBounds(windowId, newFrame, scrollDX ?? 0, scrollDY ?? 0, false),
      rotateItem: (id, rotationDeg) => this.rotateItem(id, rotationDeg, false),
      cropItem: (id, crop) => this.cropItem(id, crop, false),
      lockItem: (id, locked, actor) => this.lockItem(id, locked, actor ?? this.state.actor, false),
      pinToMediaMoment: (id, mediaRef, timeMs, durationMs) =>
        this.pinToMediaMoment(id, mediaRef, timeMs, durationMs ?? 3000, false),
      setMediaPlaybackTime: (mediaRef, timeMs) => this.setMediaPlaybackTime(mediaRef, timeMs),
      reactToItem: (itemId, reaction, actor, vote) =>
        this.reactToItem(itemId, reaction, actor ?? this.state.actor, vote ?? 1, false),
      setSpotlight: (itemId, dimOpacity) => this.setSpotlight(itemId, dimOpacity ?? 0.22, false),
      autoArrange: (layout, opts) => this.autoArrange(layout, opts),
      searchAcrossLayers: (query, mode) => this.searchAcrossLayers(query, mode ?? 'all'),
      setLayerSilence: (layerPath, silenced) => this.setLayerSilence(layerPath, silenced, false),
      isLayerSilenced: (layerPath) => this.isLayerSilenced(layerPath),
      setWorkMood: (mood, layerPath) => this.setWorkMood(mood, layerPath, false),
      getWorkMood: (layerPath) => this.state.workMoodByLayer[layerPath || this.state.activeLayerPath] ?? null,
      triggerSoundEffect: (eventType, opts) => this.triggerSoundEffect(eventType, opts, false),
      emitAudioCue: (cue, opts) => this.emitAudioCue(cue, opts, false),
      getSpatialAudioParams: (itemId) => this.getSpatialAudioParams(itemId),
      triggerReactionBurst: (opts) => this.triggerReactionBurst(opts, false),
      setSingleFocus: (opts) => this.setSingleFocus(opts),
      setLowVision: (opts) => this.setLowVision(opts),
      setReadAloud: (opts) => this.setReadAloud(opts),
      getAudioLog: () => structuredClone(this.audioLog),
      setCamera: (cam) => {
        this.state.camera = {
          pan_x: cam.pan_x ?? this.state.camera.pan_x,
          pan_y: cam.pan_y ?? this.state.camera.pan_y,
          zoom: cam.zoom ?? this.state.camera.zoom,
        };
        this.applyCameraTransform();
        this.renderChrome();
      },
      resetCamera: () => {
        this.state.camera = this.normal;
        this.applyCameraTransform();
        this.renderChrome();
      },
      getCamera: () => ({ ...this.state.camera }),
      setFollowActor: (actorId) => this.setFollowActor(actorId),
      pushCursor: (cursor) => this.handleActorCursor(cursor),
      placeSticker: (sticker) => (this.state.interactive ? this.stick(sticker, isSaved) : this.placeSticker(sticker, isSaved)),
      setPointerStyle: (style) => this.setPointerStyle(style),
      getPointerStyle: () => this.state.pointerStyle,
      setTheme: (theme) => {
        this.explicitThemeOverride = true;
        const resolved = applyScreenLookTheme(theme);
        this.state.themeId = resolved.id;
        this.state.themeScheme = resolved.scheme;
        this.renderAll();
        this.emit('theme:change', { id: resolved.id, scheme: resolved.scheme });
      },
      registerLook: (id, theme) => {
        registerScreenLook(id, theme);
      },
      getTheme: () => {
        const cur = getCurrentOverlayTheme();
        return { id: cur.id, scheme: cur.scheme, palette: { ...cur.palette } };
      },
      onEvent: (listener) => {
        this.listeners.add(listener);
        return () => this.listeners.delete(listener);
      },
    };
  }
}

declare global {
  interface Window {
    xdiveLayerBridge?: XdiveLayerBridge;
  }
}

export function bootScreenLayerHost(mount?: HTMLElement | null): XdiveLayerBridge {
  const target = mount ?? document.getElementById('screen-layer-root') ?? document.body;
  const app = new ScreenLayerHostApp(target);
  const bridge = app.createBridge();
  window.xdiveLayerBridge = bridge;
  return bridge;
}

if (typeof document !== 'undefined') {
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', () => bootScreenLayerHost());
  } else {
    bootScreenLayerHost();
  }
}
