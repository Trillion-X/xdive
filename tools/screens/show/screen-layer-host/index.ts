// tools/screens/show/screen-layer-host/index.ts
//
// Composable Interactive Screen-Layer Host composing all 5 orthogonal owners:
//   1. addressed-marks       -> DATA-driven ink/shape/text/arrow/select-move/erase + MarkToolbar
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
import spaceLayerPolicy from '../../../share-cursors-between-people-and-computers/read-data/space-layer-policy.json';
import {
  computeHeadSegments,
  mapPointsForTool,
  materializeMarkRecords,
  nearestMarkPathRef,
  readMarkOperationRecords,
  readMarkStyles,
  readMarkTools,
  toolEmitsClosedSet,
  toolErases,
  toolHeadSpec,
  type MarkCoordinatePoint,
  type MarkMaterialPath,
  type MarkOperationRecord,
  type MarkStyleRecord,
  type MarkToolRecord,
} from '../../../addressed-marks/read-data/addressed-marks.ts';
import {
  inkOpacity,
  inkGoneAt,
  type InkFade,
} from '../../../addressed-marks/read-data/ink-fade.ts';
import {
  DEFAULT_CAMERA,
  cameraTransformCss,
  panCamera,
  resetCamera,
  screenToWorld,
  zoomCameraAtPoint,
  zoomFactorFromWheelDelta,
} from '../../../graph-canvas/show/camera-math.ts';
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
import { ensureItemVersionTree } from './a2ui-renderer.ts';
import { renderPlacedItemContent } from './renderers.ts';
import { ScreenLayerToolbar } from './toolbar.ts';
import { StackedLayersHud } from './layers-hud.ts';
import { LiveBridgeTransport } from './bridge.ts';
import type {
  ActorCursorRecord,
  BridgeEvent,
  BridgeEventListener,
  ClutterBudgetPolicy,
  ClutterMetrics,
  ItemCommentRecord,
  ItemFadePolicy,
  ItemLinkRecord,
  LayerRecord,
  PlacedItemRecord,
  RecipeVersionNode,
  RecipeVersionTree,
  ReplayState,
  ScreenLayerFilterState,
  ScreenLayerState,
  SessionSnapshotRecord,
  SpeechFocusState,
  ToolbarDockEdge,
  ToolbarPosition,
  XdiveLayerBridge,
} from './types.ts';

const SVG_NS = 'http://www.w3.org/2000/svg';
const TOOLBAR_STORAGE_KEY = 'sl:toolbar-placement:v1';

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

function strokeForStyle(style: MarkStyleRecord | null): string {
  if (style?.stroke) return style.stroke;
  if (style?.strokeToken) return `var(${style.strokeToken})`;
  return 'var(--color-info)';
}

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
  private itemsLayerEl: HTMLDivElement;
  private draftGroupEl: SVGGElement;
  private toolbar: ScreenLayerToolbar;
  private layersHud: StackedLayersHud;

  private draftPoints: MarkCoordinatePoint[] = [];
  private activePointerId: number | null = null;
  private spacePressed = false;
  private panDrag: { pointerId: number; lastX: number; lastY: number } | null = null;
  private moveMarkDrag: { ref: string; startWorldX: number; startWorldY: number; curDx: number; curDy: number } | null = null;
  private replayTimer: number | null = null;
  private fadeTimer: number | null = null;
  private openCommentsItemId: string | null = null;
  private openWhyItemId: string | null = null;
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
    const initialHudOpen = initialInteractive && bootParams.get('hud') === '1';
    const initialSessionsOpen = initialInteractive && bootParams.get('sessions') === '1';

    this.state = {
      target: { address: 'screen:primary' },
      interactive: initialInteractive,
      camera: { ...DEFAULT_CAMERA },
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
      defaultMarkFade: null,
      selectedToolId: starterTools[0]?.id ?? 'tool:draw',
      selectedStyleId: starterStyles[0]?.id ?? 'style:primary-line',
      strokeWidth: 3,
      textFontFamily: 'Instrument Sans',
      textFontSize: 28,
      selectedItemId: null,
      selectedMarkRef: null,
      toolbarVisible: initialInteractive,
      toolbarDock: persistedToolbar.dock,
      toolbarPosition: persistedToolbar.position,
      layersHudOpen: initialHudOpen,
      sessionsDrawerOpen: initialSessionsOpen,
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

    this.marksSvgEl = document.createElementNS(SVG_NS, 'svg');
    this.marksSvgEl.setAttribute('class', 'sl-marks-svg');
    this.marksSvgEl.setAttribute('data-testid', 'addressed-marks-svg');
    this.marksSvgEl.setAttribute('overflow', 'visible');

    this.linksSvgEl = document.createElementNS(SVG_NS, 'svg');
    this.linksSvgEl.setAttribute('class', 'sl-links-svg');
    this.linksSvgEl.setAttribute('data-testid', 'item-links-svg');
    this.linksSvgEl.setAttribute('overflow', 'visible');

    this.draftGroupEl = document.createElementNS(SVG_NS, 'g');
    this.draftGroupEl.setAttribute('class', 'sl-draft-group');

    this.worldEl.append(this.linksSvgEl, this.itemsLayerEl, this.marksSvgEl);
    this.viewportEl.appendChild(this.worldEl);

    this.toolbar = new ScreenLayerToolbar({
      onSelectTool: (toolId) => this.selectTool(toolId),
      onSelectStyle: (styleId) => {
        this.state.selectedStyleId = styleId;
        this.renderChrome();
      },
      onSelectWidth: (width) => {
        this.state.strokeWidth = width;
        this.renderChrome();
      },
      onSaveStyle: (style) => this.saveCustomStyle(style),
      onSaveTool: (tool) => this.saveCustomTool(tool),
      onTextFontChange: (font) => {
        this.state.textFontFamily = font;
        this.renderChrome();
      },
      onTextSizeChange: (size) => {
        this.state.textFontSize = size;
      },
      onPositionChange: (pos, dock, committed) => {
        this.state.toolbarDock = dock;
        this.state.toolbarPosition = pos ? { ...pos } : null;
        if (committed) {
          persistToolbarPlacement(dock, this.state.toolbarPosition);
          this.emit('toolbar:move', {
            dock,
            position: this.state.toolbarPosition ? { ...this.state.toolbarPosition } : null,
          });
        }
      },
      onUndo: () => this.undoLastMark(),
      onClearAll: () => this.clearVisibleMarks(),
      onDone: () => {
        this.state.toolbarVisible = false;
        this.state.layersHudOpen = false;
        this.state.sessionsDrawerOpen = false;
        this.setInteractive(false);
        this.emit('toolbar:done', {});
      },
    });

    this.layersHud = new StackedLayersHud({
      onZoomBy: (factor) => {
        const rect = this.viewportEl.getBoundingClientRect();
        this.state.camera = zoomCameraAtPoint(
          this.state.camera,
          factor,
          rect.width / 2,
          rect.height / 2,
        );
        this.applyCameraTransform();
        this.renderChrome();
        this.emit('camera:change', { camera: { ...this.state.camera } });
      },
      onResetCamera: () => {
        this.state.camera = resetCamera();
        this.applyCameraTransform();
        this.renderChrome();
        this.emit('camera:change', { camera: { ...this.state.camera } });
      },
      onToggleInteractive: () => this.setInteractive(!this.state.interactive),
      onToggleHudOpen: () => {
        this.state.layersHudOpen = !this.state.layersHudOpen;
        if (this.state.layersHudOpen) this.state.sessionsDrawerOpen = false;
        this.renderChrome();
      },
      onToggleSessionsOpen: () => {
        this.state.sessionsDrawerOpen = !this.state.sessionsDrawerOpen;
        if (this.state.sessionsDrawerOpen) {
          this.state.layersHudOpen = false;
          this.emit('session:list', { count: this.state.sessions.length });
        }
        this.renderChrome();
      },
      onSelectActiveLayer: (path) => {
        this.state.activeLayerPath = path;
        this.renderChrome();
        this.emit('layer:active', { layer_path: path });
      },
      onToggleLayerVisibility: (path) => this.toggleLayerVisibility(path),
      onSoloLayer: (path) => {
        this.state.soloLayerPath = this.state.soloLayerPath === path ? null : path;
        this.renderAll();
        this.emit('layer:solo', { path: this.state.soloLayerPath });
      },
      onSetLayerOpacity: (path, opacity, committed) => this.setLayerOpacity(path, opacity, committed),
      onToggleLayerSelect: (path, selected) => this.toggleLayerSelect(path, selected),
      onMergeSelectedLayers: () => {
        this.mergeSelectedLayers();
      },
      onViewAllLayers: () => this.viewAllLayers(),
      onCreateLayer: (name) => this.createLayer(name),
      onSaveSession: (name) => {
        this.saveSession(name);
      },
      onListSessions: () => {
        this.listSessions();
      },
      onReplaySession: (sessionId, opts) => {
        this.replaySession(sessionId, opts, true);
      },
      onExitReplay: () => this.exitReplay(),
      onUpdateFilters: (partial) => this.setFilters(partial),
    });

    this.rootEl.append(this.viewportEl, this.layersHud.root, this.toolbar.root);
    mount.appendChild(this.rootEl);

    this.transport = new LiveBridgeTransport({
      onServerSnapshot: (snap) => this.applyStatePatch(snap, true),
      onServerMessage: (msg) => this.handleServerMessage(msg),
    });

    this.wireViewportInput();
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
    const label = layerPath.split('/').filter(Boolean).at(-1) || layerPath;
    this.state.layers = [
      ...this.state.layers,
      { path: layerPath, name: label, made_by: madeBy, visible: true, opacity: 1, selected: false },
    ];
  }

  private selectTool(toolId: string): void {
    this.state.selectedToolId = toolId;
    const tool = this.activeTool();
    if (tool?.defaultStyleRef && this.state.styles.some((s) => s.id === tool.defaultStyleRef)) {
      this.state.selectedStyleId = tool.defaultStyleRef;
    }
    this.renderChrome();
    this.updatePointerMode();
  }

  private updatePointerMode(): void {
    const tool = this.activeTool();
    const isSelectMove = tool?.mode === 'select-move';
    this.viewportEl.dataset.toolMode = tool?.mode ?? 'draw';
    // When select-move is active or interactive is false, placed items sit interactively on top.
    // Even during drawing, placed items remain directly interactive when clicked!
    this.marksSvgEl.style.pointerEvents = this.state.interactive && !isSelectMove ? 'auto' : 'none';
    this.rootEl.dataset.interactive = String(this.state.interactive);
    document.body.dataset.interactive = String(this.state.interactive);
  }

  private wireViewportInput(): void {
    // Track Space key for pan + Delete/Backspace to remove selected mark or item
    window.addEventListener('keydown', (e) => {
      if (this.isEditingInput(e.target)) return;
      if (e.code === 'Space') {
        this.spacePressed = true;
        this.viewportEl.classList.add('is-pan-ready');
      } else if (this.state.interactive && (e.key === 'Delete' || e.key === 'Backspace')) {
        if (this.state.selectedMarkRef) {
          e.preventDefault();
          const ref = this.state.selectedMarkRef;
          this.state.selectedMarkRef = null;
          this.appendOperation({
            id: uid('mark:delete'),
            target: this.state.target,
            tool_ref: 'tool:erase',
            made_by: this.state.actor,
            layer_path: this.state.activeLayerPath,
            created_at: new Date().toISOString(),
            body: { coordinate_sets: [], effects: { hide_refs: [ref] } },
          });
        } else if (this.state.selectedItemId) {
          e.preventDefault();
          const itemId = this.state.selectedItemId;
          this.state.selectedItemId = null;
          this.removeItem(itemId);
        }
      }
    });
    window.addEventListener('keyup', (e) => {
      if (e.code === 'Space') {
        this.spacePressed = false;
        this.viewportEl.classList.remove('is-pan-ready');
      }
    });

    // Wheel pan + ctrl/meta-wheel smooth zoom (GraphCanvas camera-math)
    this.viewportEl.addEventListener(
      'wheel',
      (e) => {
        if (!this.state.interactive) return;
        const targetEl = e.target instanceof HTMLElement ? e.target : null;
        if (
          targetEl?.closest(
            '.sl-nested-board, .sl-md-body, .sl-code-pre, .sl-a2ui-body, .sl-layers-panel, .sl-sessions-panel',
          )
        ) {
          return;
        }
        e.preventDefault();
        const rect = this.viewportEl.getBoundingClientRect();
        if (e.ctrlKey || e.metaKey) {
          this.state.camera = zoomCameraAtPoint(
            this.state.camera,
            zoomFactorFromWheelDelta(e.deltaY),
            e.clientX - rect.left,
            e.clientY - rect.top,
          );
        } else {
          this.state.camera = panCamera(this.state.camera, -e.deltaX, -e.deltaY);
        }
        this.applyCameraTransform();
        this.renderChrome();
        this.emit('camera:change', { camera: { ...this.state.camera } });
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
    this.viewportEl.addEventListener('pointerdown', (e) => this.handlePointerDown(e));
    this.viewportEl.addEventListener('pointermove', (e) => this.handlePointerMove(e));
    this.viewportEl.addEventListener('pointerup', (e) => this.handlePointerUp(e));
    this.viewportEl.addEventListener('pointercancel', (e) => {
      try {
        this.viewportEl.releasePointerCapture?.(e.pointerId);
      } catch {
        // ignore
      }
      this.draftPoints = [];
      this.activePointerId = null;
      this.panDrag = null;
      this.moveMarkDrag = null;
      this.renderDraft();
    });
  }

  private isEditingInput(target: EventTarget | null): boolean {
    if (!(target instanceof HTMLElement)) return false;
    return Boolean(target.closest('input, textarea, select, [contenteditable="true"]'));
  }

  private worldPointFromPointer(e: PointerEvent): MarkCoordinatePoint {
    const rect = this.viewportEl.getBoundingClientRect();
    const w = screenToWorld(this.state.camera, e.clientX - rect.left, e.clientY - rect.top);
    return { values: [w.x, w.y] };
  }

  private hitTestMarkRef(pt: MarkCoordinatePoint, radius: number): string | null {
    const visibleMaterial = this.visibleMaterial();
    const direct = nearestMarkPathRef(visibleMaterial, pt, radius);
    if (direct) return direct;

    // Bounding-box fallback for text labels so clicking anywhere along the words selects them.
    const px = pt.values[0] ?? 0;
    const py = pt.values[1] ?? 0;
    for (let i = visibleMaterial.paths.length - 1; i >= 0; i -= 1) {
      const path = visibleMaterial.paths[i]!;
      if (!path.text) continue;
      const anchor = path.coordinateSet.points[0];
      if (!anchor) continue;
      const ax = anchor.values[0] ?? 0;
      const ay = anchor.values[1] ?? 0;
      const fontSize = path.text.fontSize ?? path.style?.fontSize ?? 28;
      const estW = Math.max(fontSize * 1.5, path.text.content.length * fontSize * 0.62);
      const estH = fontSize * 1.25;
      if (px >= ax - radius && px <= ax + estW + radius && py >= ay - radius && py <= ay + estH + radius) {
        return path.ref;
      }
    }
    return null;
  }

  private handlePointerDown(e: PointerEvent): void {
    if (!this.state.interactive) return;
    const targetEl = e.target instanceof HTMLElement ? e.target : null;
    // Never hijack clicks inside placed items or chrome
    if (targetEl?.closest('.sl-item-card, .sl-toolbar-shell, .sl-layers-hud, .sl-inline-text-editor')) {
      return;
    }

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

    // Select/Move tool: drag an existing mark (append-only translate_by_ref)
    if (tool?.mode === 'select-move') {
      const hitRef = this.hitTestMarkRef(pt, 18 / this.state.camera.zoom);
      this.state.selectedMarkRef = hitRef;
      this.state.selectedItemId = null;
      if (hitRef) {
        const hitPath = this.visibleMaterial().paths.find((p) => p.ref === hitRef);
        if (!this.isLayerLocked(hitPath?.layerPath)) {
          this.moveMarkDrag = {
            ref: hitRef,
            startWorldX: pt.values[0]!,
            startWorldY: pt.values[1]!,
            curDx: 0,
            curDy: 0,
          };
          try {
            this.viewportEl.setPointerCapture?.(e.pointerId);
          } catch {
            // ignore
          }
        }
      }
      this.syncItemSelectionClasses();
      this.renderMarks();
      return;
    }

    if (this.isLayerLocked(this.state.activeLayerPath)) return;

    // Start drawing or erasing stroke (ZERO single-click accidental deletion — erase requires stroke/hit with Erase tool!)
    this.activePointerId = e.pointerId;
    this.draftPoints = [pt];
    try {
      this.viewportEl.setPointerCapture?.(e.pointerId);
    } catch {
      // ignore
    }
    this.renderDraft();
  }

  private handlePointerMove(e: PointerEvent): void {
    if (this.panDrag && e.pointerId === this.panDrag.pointerId) {
      const dx = e.clientX - this.panDrag.lastX;
      const dy = e.clientY - this.panDrag.lastY;
      this.panDrag.lastX = e.clientX;
      this.panDrag.lastY = e.clientY;
      this.state.camera = panCamera(this.state.camera, dx, dy);
      this.applyCameraTransform();
      return;
    }

    if (this.moveMarkDrag) {
      const pt = this.worldPointFromPointer(e);
      this.moveMarkDrag.curDx = pt.values[0]! - this.moveMarkDrag.startWorldX;
      this.moveMarkDrag.curDy = pt.values[1]! - this.moveMarkDrag.startWorldY;
      this.renderMarks();
      return;
    }

    if (this.activePointerId !== e.pointerId || this.draftPoints.length === 0) return;
    this.draftPoints.push(this.worldPointFromPointer(e));
    this.renderDraft();
  }

  private handlePointerUp(e: PointerEvent): void {
    try {
      this.viewportEl.releasePointerCapture?.(e.pointerId);
    } catch {
      // ignore
    }

    if (this.panDrag && e.pointerId === this.panDrag.pointerId) {
      this.panDrag = null;
      this.emit('camera:change', { camera: { ...this.state.camera } });
      return;
    }

    if (this.moveMarkDrag) {
      const { ref, curDx, curDy } = this.moveMarkDrag;
      this.moveMarkDrag = null;
      if (Math.hypot(curDx, curDy) > 0.5) {
        this.appendOperation({
          id: uid('mark:move'),
          target: this.state.target,
          tool_ref: 'tool:select-move',
          made_by: this.state.actor,
          layer_path: this.state.activeLayerPath,
          created_at: new Date().toISOString(),
          body: {
            coordinate_sets: [],
            effects: { translate_by_ref: { [ref]: [curDx, curDy] } },
          },
        });
      } else {
        this.renderMarks();
      }
      return;
    }

    if (this.activePointerId !== e.pointerId || this.draftPoints.length === 0) return;
    const pts = [...this.draftPoints, this.worldPointFromPointer(e)];
    this.draftPoints = [];
    this.activePointerId = null;
    this.renderDraft();

    const tool = this.activeTool();
    if (toolErases(tool)) {
      const mat = this.visibleMaterial();
      const radius = 16 / this.state.camera.zoom;
      const hidden = new Set<string>();
      for (const p of pts) {
        const ref = nearestMarkPathRef(mat, p, radius);
        if (ref) {
          const hit = mat.paths.find((m) => m.ref === ref);
          if (!this.isLayerLocked(hit?.layerPath)) hidden.add(ref);
        }
      }
      if (hidden.size > 0) {
        this.appendOperation({
          id: uid('mark:erase'),
          target: this.state.target,
          tool_ref: tool?.id ?? 'tool:erase',
          made_by: this.state.actor,
          layer_path: this.state.activeLayerPath,
          created_at: new Date().toISOString(),
          body: {
            coordinate_sets: [],
            effects: { hide_refs: [...hidden] },
          },
        });
      }
      return;
    }

    if (pts.length < 2) return;
    const mapped = mapPointsForTool(tool, pts);
    const head = toolHeadSpec(tool);
    const selectedStyle = this.state.styles.find((s) => s.id === this.state.selectedStyleId);
    const strokeWidth = selectedStyle?.id === 'style:highlighter'
      ? (selectedStyle.strokeWidth ?? 14)
      : this.state.strokeWidth;

    this.appendOperation({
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
            points: mapped.map((p) => ({ values: [...p.values] })),
            ...(head ? { head: { kind: head.kind, length: head.length, angle_deg: head.angleDeg } } : {}),
          },
        ],
        style: {
          stroke_width: strokeWidth,
          glow: false,
        },
        effects: {},
      },
    });
  }

  private openInlineRawTextEditor(worldPoint: MarkCoordinatePoint): void {
    const existing = this.worldEl.querySelector('.sl-inline-text-editor');
    existing?.remove();

    const style = this.state.styles.find((s) => s.id === this.state.selectedStyleId) ?? null;
    const color = strokeForStyle(style);

    const editor = document.createElement('div');
    editor.className = 'sl-inline-text-editor';
    editor.contentEditable = 'true';
    editor.dataset.testid = 'raw-text-editor';
    editor.style.left = `${worldPoint.values[0] ?? 0}px`;
    editor.style.top = `${worldPoint.values[1] ?? 0}px`;
    editor.style.fontFamily = this.state.textFontFamily;
    editor.style.fontSize = `${this.state.textFontSize}px`;
    editor.style.color = color;

    let committed = false;
    const commit = () => {
      if (committed) return;
      committed = true;
      const content = (editor.textContent ?? '').trim();
      editor.remove();
      if (!content) return;
      this.appendOperation({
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
          effects: {},
        },
      });
    };

    editor.addEventListener('keydown', (e) => {
      e.stopPropagation();
      if (e.key === 'Enter' && !e.shiftKey) {
        e.preventDefault();
        commit();
      } else if (e.key === 'Escape') {
        committed = true;
        editor.remove();
      }
    });
    editor.addEventListener('blur', commit);

    this.worldEl.appendChild(editor);
    editor.focus();
  }

  private activeOperationsForRender(): MarkOperationRecord[] {
    if (!this.state.replay.active) {
      return this.state.operations;
    }
    const session = this.state.sessions.find((s) => s.id === this.state.replay.sessionId);
    const sourceOps = session
      ? [...readMarkOperationRecords(session.operations)]
      : this.state.operations;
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

  private visibleMaterial() {
    const nowMs = Date.now();
    const visibleOps = this.activeOperationsForRender().filter((op) => {
      if (!this.isLayerVisible(op.layerPath)) return false;
      if (
        !this.matchesFilters({
          madeBy: op.madeBy,
          kind: op.toolRef ?? 'mark',
          layerPath: op.layerPath,
          createdAt: op.createdAt,
        })
      ) {
        return false;
      }
      return this.markFadeOpacity(op, nowMs) > 0;
    });
    return materializeMarkRecords({
      operations: visibleOps,
      styles: this.state.styles,
      target: this.state.target,
    });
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
        : this.visibleMaterial().paths.map((p) => p.ref);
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

  private appendOperation(rawOp: Record<string, unknown>, fromServer = false): void {
    this.seq += 1;
    const normalized = this.normalizeIncomingOperation(rawOp);
    const enriched = {
      sequence: this.seq,
      ...normalized,
    };
    const [parsed] = readMarkOperationRecords([enriched]);
    if (!parsed) return;
    if (this.state.operations.some((op) => op.id === parsed.id)) return;
    if (parsed.layerPath) this.ensureLayerExists(parsed.layerPath, parsed.madeBy ?? this.state.actor);
    this.state.operations = [...this.state.operations, parsed];
    this.renderMarks();
    this.renderChrome();
    if (!fromServer) {
      this.transport.postRest('/api/marks', enriched);
      this.transport.sendWs({ type: 'mark:operation', operation: enriched });
      this.emit('mark:operation', { operation: enriched });
    }
  }

  private saveCustomStyle(rawStyle: Record<string, unknown>, fromServer = false): void {
    const [parsed] = readMarkStyles([rawStyle]);
    if (!parsed) return;
    this.state.styles = [...this.state.styles.filter((s) => s.id !== parsed.id), parsed];
    this.state.selectedStyleId = parsed.id;
    this.renderChrome();
    if (!fromServer) {
      this.transport.postRest('/api/styles', rawStyle);
      this.transport.sendWs({ type: 'mark:style', style: rawStyle });
      this.emit('mark:style', { style: rawStyle });
    }
  }

  private saveCustomTool(rawTool: Record<string, unknown>, fromServer = false): void {
    const [parsed] = readMarkTools([rawTool]);
    if (!parsed) return;
    this.state.tools = [...this.state.tools.filter((t) => t.id !== parsed.id), parsed];
    this.state.selectedToolId = parsed.id;
    this.renderChrome();
    this.updatePointerMode();
    if (!fromServer) {
      this.transport.postRest('/api/tools', rawTool);
      this.transport.sendWs({ type: 'mark:tool', tool: rawTool });
      this.emit('mark:tool', { tool: rawTool });
    }
  }

  private undoLastMark(): void {
    const mat = this.visibleMaterial();
    const newest = [...mat.paths].sort(
      (a, b) => b.order - a.order || (b.operation.createdAt ?? '').localeCompare(a.operation.createdAt ?? ''),
    )[0];
    if (!newest) return;
    this.appendOperation({
      id: uid('mark:undo'),
      target: this.state.target,
      tool_ref: 'tool:erase',
      made_by: this.state.actor,
      layer_path: newest.layerPath ?? this.state.activeLayerPath,
      created_at: new Date().toISOString(),
      body: { coordinate_sets: [], effects: { hide_refs: [newest.ref] } },
    });
  }

  private clearVisibleMarks(): void {
    const mat = this.visibleMaterial();
    if (mat.paths.length === 0) return;
    this.appendOperation({
      id: uid('mark:clear'),
      target: this.state.target,
      tool_ref: 'tool:erase',
      made_by: this.state.actor,
      layer_path: this.state.activeLayerPath,
      created_at: new Date().toISOString(),
      body: { coordinate_sets: [], effects: { hide_refs: mat.paths.map((p) => p.ref) } },
    });
  }

  private toggleLayerVisibility(path: string): void {
    this.state.layers = this.state.layers.map((l) =>
      l.path === path ? { ...l, visible: !l.visible } : l,
    );
    this.renderAll();
    this.transport.postRest('/api/layers', { action: 'toggle', path });
    this.emit('layer:toggle', { path });
  }

  private setLayerOpacity(path: string, opacity: number, committed = true): void {
    const clamped = clampOpacity(opacity, 1);
    const prevOpacity = this.layerOpacity(path);
    this.state.layers = this.state.layers.map((l) =>
      l.path === path ? { ...l, opacity: clamped } : l,
    );

    // Crossing 0 <-> >0 adds or removes SVG/item nodes; otherwise update DOM opacity in-place
    // so dragging the range slider stays smooth without destroying the input mid-drag.
    if ((prevOpacity === 0) !== (clamped === 0)) {
      this.renderItems();
      this.renderMarks();
    } else {
      const escaped = typeof CSS !== 'undefined' && CSS.escape ? CSS.escape(path) : path.replace(/"/g, '\\"');
      const marks = this.marksSvgEl.querySelectorAll<SVGGElement>(`g[data-layer-path="${escaped}"]`);
      for (const g of marks) {
        g.style.opacity = String(clamped);
        g.setAttribute('opacity', String(clamped));
      }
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
    const rawOps = this.state.operations.map((op) => structuredClone(op.raw));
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

  private putItem(raw: Partial<PlacedItemRecord> & { kind: string }, fromServer = false): PlacedItemRecord {
    const descriptor = resolveItemKind(raw.kind);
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
    this.renderItems();
    this.renderChrome();
    this.ensureFadeTicker();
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
    this.renderLinks();
    if (!fromServer) {
      this.transport.postRest('/api/items', { action: 'move', id, x, y });
      this.emit('item:move', { id, x, y });
    }
  }

  private resizeItem(id: string, width: number, height: number, fromServer = false): void {
    const w = Math.max(160, width);
    const h = Math.max(96, height);
    this.state.items = this.state.items.map((i) => (i.id === id ? { ...i, width: w, height: h } : i));
    const escaped = typeof CSS !== 'undefined' && CSS.escape ? CSS.escape(id) : id.replace(/"/g, '\\"');
    const el = this.itemsLayerEl.querySelector<HTMLElement>(`[data-item-id="${escaped}"]`);
    if (el) {
      el.style.width = `${w}px`;
      el.style.height = `${h}px`;
    }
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
      this.transport.postRest('/api/links', link, 'POST');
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
    if (next) {
      this.state.toolbarVisible = true;
    } else {
      this.state.toolbarVisible = false;
      this.state.layersHudOpen = false;
      this.state.sessionsDrawerOpen = false;
      this.draftPoints = [];
      this.activePointerId = null;
      this.panDrag = null;
      this.moveMarkDrag = null;
      this.worldEl.querySelector('.sl-inline-text-editor')?.remove();
      this.renderDraft();
    }
    this.updatePointerMode();
    this.renderChrome();
    this.emit('mode:interactive', { interactive: this.state.interactive });
  }

  private applyCameraTransform(): void {
    this.worldEl.style.transform = cameraTransformCss(this.state.camera);
  }

  private renderMarks(): void {
    const material = this.visibleMaterial();
    this.marksSvgEl.innerHTML = '';

    for (const path of material.paths) {
      this.marksSvgEl.appendChild(this.renderMaterialPath(path));
    }
    this.marksSvgEl.appendChild(this.draftGroupEl);
  }

  private renderMaterialPath(path: MarkMaterialPath): SVGGElement {
    const g = document.createElementNS(SVG_NS, 'g');
    const layerPath = path.layerPath || '/workspace/default';
    const layer = this.layerByPath(layerPath);
    const layerAlpha = this.layerOpacity(layerPath);
    const fadeAlpha = this.markFadeOpacity(path.operation);
    const effectiveAlpha = Math.max(0, Math.min(1, layerAlpha * fadeAlpha));

    g.setAttribute('data-mark-ref', path.ref);
    if (path.madeBy) g.setAttribute('data-made-by', path.madeBy);
    g.setAttribute('data-layer-path', layerPath);
    g.setAttribute('opacity', String(effectiveAlpha));
    g.style.opacity = String(effectiveAlpha);
    applyLayerLookToElement(g, layer);
    if (path.ref === this.state.selectedMarkRef) g.setAttribute('class', 'sl-mark-selected');

    let points = path.coordinateSet.points;
    if (this.moveMarkDrag && this.moveMarkDrag.ref === path.ref) {
      const { curDx, curDy } = this.moveMarkDrag;
      points = points.map((p) => ({
        ...p,
        values: [(p.values[0] ?? 0) + curDx, (p.values[1] ?? 0) + curDy],
      }));
    }

    const stroke = strokeForStyle(path.style);
    const strokeWidth = path.style?.strokeWidth ?? 3;
    const opacity = path.style?.strokeOpacity ?? 1;

    if (path.text) {
      const anchor = points[0];
      const textEl = document.createElementNS(SVG_NS, 'text');
      textEl.setAttribute('x', String(anchor?.values[0] ?? 0));
      textEl.setAttribute('y', String(anchor?.values[1] ?? 0));
      textEl.setAttribute('fill', stroke);
      textEl.setAttribute('fill-opacity', String(opacity));
      textEl.setAttribute('font-family', path.text.fontFamily ?? path.style?.fontFamily ?? 'var(--font-sans)');
      textEl.setAttribute('font-size', String(path.text.fontSize ?? path.style?.fontSize ?? 28));
      textEl.setAttribute('font-weight', String(path.text.fontWeight ?? 500));
      textEl.setAttribute('dominant-baseline', 'hanging');
      textEl.textContent = path.text.content;
      g.appendChild(textEl);
      return g;
    }

    const p = document.createElementNS(SVG_NS, 'path');
    p.setAttribute('d', pointsToSvgD(points, path.coordinateSet.closed));
    p.setAttribute('fill', 'none');
    p.setAttribute('stroke', stroke);
    p.setAttribute('stroke-width', String(strokeWidth));
    p.setAttribute('stroke-opacity', String(opacity));
    p.setAttribute('stroke-linecap', 'round');
    p.setAttribute('stroke-linejoin', 'round');
    p.setAttribute('vector-effect', 'non-scaling-stroke');
    g.appendChild(p);

    if (path.head) {
      for (const [tip, end] of computeHeadSegments(points, path.head)) {
        const wing = document.createElementNS(SVG_NS, 'path');
        wing.setAttribute('d', pointsToSvgD([tip, end], false));
        wing.setAttribute('fill', 'none');
        wing.setAttribute('stroke', stroke);
        wing.setAttribute('stroke-width', String(strokeWidth));
        wing.setAttribute('stroke-opacity', String(opacity));
        wing.setAttribute('stroke-linecap', 'round');
        wing.setAttribute('stroke-linejoin', 'round');
        wing.setAttribute('vector-effect', 'non-scaling-stroke');
        g.appendChild(wing);
      }
    }

    return g;
  }

  private renderDraft(): void {
    this.draftGroupEl.innerHTML = '';
    if (this.draftPoints.length < 2) return;
    const tool = this.activeTool();
    if (toolErases(tool)) return;
    const mapped = mapPointsForTool(tool, this.draftPoints);
    const style = this.state.styles.find((s) => s.id === this.state.selectedStyleId) ?? null;
    const stroke = strokeForStyle(style);
    const width = style?.id === 'style:highlighter' ? (style.strokeWidth ?? 14) : this.state.strokeWidth;
    const opacity = style?.strokeOpacity ?? 1;

    const activeLayer = this.layerByPath(this.state.activeLayerPath);
    const layerAlpha = this.layerOpacity(this.state.activeLayerPath);
    this.draftGroupEl.style.opacity = String(layerAlpha);
    applyLayerLookToElement(this.draftGroupEl, activeLayer);

    const p = document.createElementNS(SVG_NS, 'path');
    p.setAttribute('d', pointsToSvgD(mapped, toolEmitsClosedSet(tool)));
    p.setAttribute('fill', 'none');
    p.setAttribute('stroke', stroke);
    p.setAttribute('stroke-width', String(width));
    p.setAttribute('stroke-opacity', String(opacity));
    p.setAttribute('stroke-linecap', 'round');
    p.setAttribute('stroke-linejoin', 'round');
    p.setAttribute('vector-effect', 'non-scaling-stroke');
    this.draftGroupEl.appendChild(p);

    const head = toolHeadSpec(tool);
    if (head) {
      for (const [tip, end] of computeHeadSegments(mapped, head)) {
        const wing = document.createElementNS(SVG_NS, 'path');
        wing.setAttribute('d', pointsToSvgD([tip, end], false));
        wing.setAttribute('fill', 'none');
        wing.setAttribute('stroke', stroke);
        wing.setAttribute('stroke-width', String(width));
        wing.setAttribute('stroke-opacity', String(opacity));
        wing.setAttribute('stroke-linecap', 'round');
        wing.setAttribute('stroke-linejoin', 'round');
        wing.setAttribute('vector-effect', 'non-scaling-stroke');
        this.draftGroupEl.appendChild(wing);
      }
    }
  }

  private visibleItemsForRender(): PlacedItemRecord[] {
    const nowMs = Date.now();
    return this.activeItemsForRender().filter((item) => {
      if (!this.isLayerVisible(item.layer_path)) return false;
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
      return this.itemFadeOpacity(item, nowMs) > 0;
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

  private renderItems(): void {
    for (const cleanup of this.itemCleanups) {
      try {
        cleanup();
      } catch {
        // ignore cleanup errors
      }
    }
    this.itemCleanups = [];
    this.itemsLayerEl.innerHTML = '';
    const nowMs = Date.now();
    const visibleItems = this.visibleItemsForRender();
    const collapsedIds = this.computeCollapsedItemIds(visibleItems, nowMs);

    for (const item of visibleItems) {
      const layer = this.layerByPath(item.layer_path);
      const layerAlpha = this.layerOpacity(item.layer_path);
      const fadeAlpha = this.itemFadeOpacity(item, nowMs);
      const effectiveAlpha = Math.max(0, Math.min(1, layerAlpha * fadeAlpha));
      const isCollapsed = collapsedIds.has(item.id);

      const card = document.createElement('div');
      card.className = `sl-item-card${this.state.selectedItemId === item.id ? ' is-selected' : ''}${isCollapsed ? ' is-collapsed-pill' : ''}`;
      card.dataset.itemId = item.id;
      card.dataset.itemKind = item.kind;
      card.dataset.layerPath = item.layer_path;
      card.dataset.layerOpacity = String(effectiveAlpha);
      card.dataset.fadeOpacity = String(fadeAlpha);
      card.dataset.collapsed = isCollapsed ? 'true' : 'false';
      card.style.left = `${item.x}px`;
      card.style.top = `${item.y}px`;
      card.style.width = isCollapsed ? 'auto' : `${item.width}px`;
      card.style.height = isCollapsed ? 'auto' : `${item.height}px`;
      card.style.opacity = String(effectiveAlpha);
      if (item.z_index) card.style.zIndex = String(item.z_index);
      applyLayerLookToElement(card, layer);

      if (isCollapsed) {
        const pillBtn = document.createElement('button');
        pillBtn.type = 'button';
        pillBtn.className = 'sl-clutter-pill-btn';
        pillBtn.dataset.testid = 'collapsed-item-pill';
        pillBtn.textContent = `${item.title || item.kind} · ${item.made_by}`;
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
        if (!this.state.interactive) return;
        this.state.selectedItemId = item.id;
        this.state.selectedMarkRef = null;
        this.syncItemSelectionClasses();
      });

      // Subtle interactive header: drag to move + made_by + kind + title + close
      const header = document.createElement('div');
      header.className = 'sl-item-header';

      const meta = document.createElement('div');
      meta.className = 'sl-item-meta';
      const titleSpan = document.createElement('span');
      titleSpan.className = 'sl-item-title';
      titleSpan.textContent = item.title || item.kind;
      const badgeSpan = document.createElement('span');
      badgeSpan.className = 'sl-item-badge';
      badgeSpan.textContent = `${item.kind} · ${item.made_by}`;
      meta.append(titleSpan, badgeSpan);

      const actions = document.createElement('div');
      actions.className = 'sl-item-actions';

      const whyBtn = document.createElement('button');
      whyBtn.type = 'button';
      whyBtn.className = `sl-item-action-btn${this.openWhyItemId === item.id ? ' is-active' : ''}`;
      whyBtn.dataset.testid = 'item-why-btn';
      whyBtn.dataset.itemId = item.id;
      whyBtn.title = 'Ask why this item was placed here';
      whyBtn.textContent = 'Why?';
      whyBtn.addEventListener('click', (e) => {
        e.stopPropagation();
        if (this.openWhyItemId === item.id) {
          this.openWhyItemId = null;
          this.renderItems();
          return;
        }
        this.openWhyItemId = item.id;
        this.openCommentsItemId = null;
        this.renderItems();
        void this.getItemWhy(item.id).then(() => {
          if (this.openWhyItemId === item.id) this.renderItems();
        });
      });

      const comments = this.state.commentsByItem[item.id] ?? [];
      const commentsBtn = document.createElement('button');
      commentsBtn.type = 'button';
      commentsBtn.className = `sl-item-action-btn${this.openCommentsItemId === item.id ? ' is-active' : ''}`;
      commentsBtn.dataset.testid = 'item-comments-toggle';
      commentsBtn.dataset.itemId = item.id;
      commentsBtn.title = 'Comment thread';
      commentsBtn.textContent = comments.length > 0 ? `Comments (${comments.length})` : 'Comment';
      commentsBtn.addEventListener('click', (e) => {
        e.stopPropagation();
        this.openCommentsItemId = this.openCommentsItemId === item.id ? null : item.id;
        if (this.openCommentsItemId) this.openWhyItemId = null;
        this.renderItems();
      });

      const closeBtn = document.createElement('button');
      closeBtn.type = 'button';
      closeBtn.className = 'sl-item-close';
      closeBtn.title = 'Remove item';
      closeBtn.textContent = '×';
      closeBtn.addEventListener('click', (e) => {
        e.stopPropagation();
        this.removeItem(item.id);
      });

      actions.append(whyBtn, commentsBtn, closeBtn);
      header.append(meta, actions);

      // Header pointer drag to move item in world coordinates with pointer capture
      header.addEventListener('pointerdown', (e) => {
        if (!this.state.interactive || (e.button !== 0 && e.button !== undefined)) return;
        if (this.isLayerLocked(item.layer_path)) return;
        if ((e.target as HTMLElement).closest('button')) return;
        e.preventDefault();
        e.stopPropagation();

        this.state.selectedItemId = item.id;
        this.state.selectedMarkRef = null;
        this.syncItemSelectionClasses();
        card.classList.add('is-dragging');

        const pointerId = e.pointerId;
        try {
          if (pointerId != null) header.setPointerCapture?.(pointerId);
        } catch {
          // ignore
        }

        const startClientX = e.clientX ?? 0;
        const startClientY = e.clientY ?? 0;
        const baseX = item.x;
        const baseY = item.y;
        let finished = false;

        const onMove = (ev: PointerEvent) => {
          if (pointerId != null && ev.pointerId != null && ev.pointerId !== pointerId) return;
          const dx = ((ev.clientX ?? startClientX) - startClientX) / this.state.camera.zoom;
          const dy = ((ev.clientY ?? startClientY) - startClientY) / this.state.camera.zoom;
          this.moveItem(item.id, baseX + dx, baseY + dy, true);
        };
        const onUp = (ev: PointerEvent) => {
          if (finished || (pointerId != null && ev.pointerId != null && ev.pointerId !== pointerId)) return;
          finished = true;
          card.classList.remove('is-dragging');
          try {
            if (pointerId != null) header.releasePointerCapture?.(pointerId);
          } catch {
            // ignore
          }
          header.removeEventListener('pointermove', onMove);
          header.removeEventListener('pointerup', onUp);
          header.removeEventListener('pointercancel', onUp);
          window.removeEventListener('pointermove', onMove);
          window.removeEventListener('pointerup', onUp);
          window.removeEventListener('pointercancel', onUp);
          const dx = ((ev.clientX ?? startClientX) - startClientX) / this.state.camera.zoom;
          const dy = ((ev.clientY ?? startClientY) - startClientY) / this.state.camera.zoom;
          this.moveItem(item.id, baseX + dx, baseY + dy, false);
        };
        header.addEventListener('pointermove', onMove);
        header.addEventListener('pointerup', onUp);
        header.addEventListener('pointercancel', onUp);
        window.addEventListener('pointermove', onMove);
        window.addEventListener('pointerup', onUp);
        window.addEventListener('pointercancel', onUp);
      });

      const body = document.createElement('div');
      body.className = 'sl-item-body';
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
          onPatchScreen: (id, ops, actor, note) => this.patchScreenItem(id, ops, actor, note),
          onRevertScreen: (id, targetId, actor) => this.revertScreenItem(id, targetId, actor),
          onImproveRequested: (id, prompt, headId) => {
            this.emit('screen:improve', { item_id: id, prompt, head_version_id: headId });
            this.transport.sendWs({ type: 'screen:improve', item_id: id, prompt, head_version_id: headId });
          },
          onScreenAction: (id, action, detail) => {
            this.emit('screen:action', { item_id: id, action, detail });
            this.transport.sendWs({ type: 'screen:action', item_id: id, action, detail });
            if (action === 'decision:respond' && typeof detail.decision_id === 'string' && typeof detail.choice_id === 'string') {
              this.respondDecision(
                detail.decision_id,
                detail.choice_id,
                typeof detail.modality === 'string' ? detail.modality : 'click',
                this.state.actor,
              );
            }
          },
        });
        if (cleanup) this.itemCleanups.push(cleanup);
        card.dataset.rendererOwner = rendererOwner;
      }

      // Bottom-right resize handle with pointer capture
      const resizeHandle = document.createElement('div');
      resizeHandle.className = 'sl-item-resize';
      resizeHandle.dataset.testid = 'item-resize-handle';
      resizeHandle.title = 'Resize';
      resizeHandle.addEventListener('pointerdown', (e) => {
        if (!this.state.interactive || (e.button !== 0 && e.button !== undefined)) return;
        if (this.isLayerLocked(item.layer_path)) return;
        e.preventDefault();
        e.stopPropagation();

        const pointerId = e.pointerId;
        try {
          if (pointerId != null) resizeHandle.setPointerCapture?.(pointerId);
        } catch {
          // ignore
        }

        const startX = e.clientX ?? 0;
        const startY = e.clientY ?? 0;
        const baseW = item.width;
        const baseH = item.height;
        let finished = false;

        const onMove = (ev: PointerEvent) => {
          if (pointerId != null && ev.pointerId != null && ev.pointerId !== pointerId) return;
          const dw = ((ev.clientX ?? startX) - startX) / this.state.camera.zoom;
          const dh = ((ev.clientY ?? startY) - startY) / this.state.camera.zoom;
          this.resizeItem(item.id, baseW + dw, baseH + dh, true);
        };
        const onUp = (ev: PointerEvent) => {
          if (finished || (pointerId != null && ev.pointerId != null && ev.pointerId !== pointerId)) return;
          finished = true;
          try {
            if (pointerId != null) resizeHandle.releasePointerCapture?.(pointerId);
          } catch {
            // ignore
          }
          resizeHandle.removeEventListener('pointermove', onMove);
          resizeHandle.removeEventListener('pointerup', onUp);
          resizeHandle.removeEventListener('pointercancel', onUp);
          window.removeEventListener('pointermove', onMove);
          window.removeEventListener('pointerup', onUp);
          window.removeEventListener('pointercancel', onUp);
          const dw = ((ev.clientX ?? startX) - startX) / this.state.camera.zoom;
          const dh = ((ev.clientY ?? startY) - startY) / this.state.camera.zoom;
          this.resizeItem(item.id, baseW + dw, baseH + dh, false);
        };
        resizeHandle.addEventListener('pointermove', onMove);
        resizeHandle.addEventListener('pointerup', onUp);
        resizeHandle.addEventListener('pointercancel', onUp);
        window.addEventListener('pointermove', onMove);
        window.addEventListener('pointerup', onUp);
        window.addEventListener('pointercancel', onUp);
      });

      card.append(header);

      if (this.openWhyItemId === item.id) {
        const whyBox = document.createElement('div');
        whyBox.className = 'sl-item-why-tooltip';
        whyBox.dataset.testid = 'item-why-tooltip';
        whyBox.dataset.itemId = item.id;
        const cachedWhy = this.whyTextByItem.get(item.id);
        whyBox.textContent =
          cachedWhy ??
          (item.reason ? `Why: ${item.reason}` : 'Loading recorded step reason…');
        card.appendChild(whyBox);
      }

      if (this.openCommentsItemId === item.id) {
        const popover = document.createElement('div');
        popover.className = 'sl-item-comments-popover';
        popover.dataset.testid = 'item-comments-popover';
        popover.dataset.itemId = item.id;
        popover.addEventListener('pointerdown', (e) => e.stopPropagation());

        const listEl = document.createElement('div');
        listEl.className = 'sl-item-comments-list';
        if (comments.length === 0) {
          const empty = document.createElement('div');
          empty.className = 'sl-item-comment-row';
          empty.textContent = 'No comments yet.';
          listEl.appendChild(empty);
        } else {
          for (const c of comments) {
            const row = document.createElement('div');
            row.className = 'sl-item-comment-row';
            row.dataset.commentId = c.id;
            const author = document.createElement('span');
            author.className = 'sl-item-comment-author';
            author.textContent = c.made_by;
            const txt = document.createElement('span');
            txt.textContent = c.text;
            row.append(author, txt);
            listEl.appendChild(row);
          }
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
      this.itemsLayerEl.appendChild(card);
    }
    this.renderLinks();
  }

  private respondDecision(
    decisionId: string,
    choiceId: string,
    modality = 'click',
    actor = this.state.actor,
  ): void {
    const payload = {
      decision_id: decisionId,
      choice_id: choiceId,
      modality,
      actor,
    };
    this.transport.postRest('/api/decisions/respond', payload);
    this.transport.sendWs({ type: 'decision:respond', ...payload });
    this.emit('decision:respond', payload);
  }

  private renderChrome(): void {
    this.toolbar.render({
      visible: this.state.toolbarVisible && this.state.interactive,
      dock: this.state.toolbarDock,
      position: this.state.toolbarPosition,
      tools: this.state.tools,
      styles: this.state.styles,
      selectedToolId: this.state.selectedToolId,
      selectedStyleId: this.state.selectedStyleId,
      strokeWidth: this.state.strokeWidth,
      textFontFamily: this.state.textFontFamily,
      textFontSize: this.state.textFontSize,
    });
    const makers = new Set<string>();
    const kinds = new Set<string>();
    for (const it of this.state.items) {
      if (it.made_by) makers.add(it.made_by);
      if (it.kind) kinds.add(it.kind);
    }
    for (const op of this.state.operations) {
      if (op.madeBy) makers.add(op.madeBy);
      if (op.toolRef) kinds.add(op.toolRef);
    }

    this.layersHud.render({
      visible: this.state.interactive,
      camera: this.state.camera,
      interactive: this.state.interactive,
      open: this.state.interactive && this.state.layersHudOpen,
      sessionsOpen: this.state.interactive && this.state.sessionsDrawerOpen,
      layers: this.state.layers,
      activeLayerPath: this.state.activeLayerPath,
      soloLayerPath: this.state.soloLayerPath,
      selectedLayerPaths: this.state.selectedLayerPaths,
      sessions: this.state.sessions,
      replay: this.state.replay,
      liveOperationCount: this.state.operations.length,
      filters: this.state.filters,
      availableMakers: [...makers].sort(),
      availableKinds: [...kinds].sort(),
    });
  }

  private renderAll(): void {
    this.applyCameraTransform();
    this.updatePointerMode();
    this.renderItems();
    this.renderMarks();
    this.renderChrome();
  }

  private applyStatePatch(snap: Record<string, unknown>, fromServer = false): void {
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
      this.state.operations = [...readMarkOperationRecords(snap.operations)];
      this.seq = Math.max(this.seq, this.state.operations.length);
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
    if (typeof snap.activeLayerPath === 'string') {
      this.state.activeLayerPath = snap.activeLayerPath;
    }
    if (Array.isArray(snap.selectedLayerPaths)) {
      const set = new Set((snap.selectedLayerPaths as unknown[]).filter((p): p is string => typeof p === 'string'));
      this.state.selectedLayerPaths = [...set];
      this.state.layers = this.state.layers.map((l) => ({ ...l, selected: set.has(l.path) }));
    }
    if (Array.isArray(snap.sessions)) {
      this.state.sessions = snap.sessions as SessionSnapshotRecord[];
    }
    if (Array.isArray(snap.items)) {
      this.state.items = [];
      for (const raw of snap.items as Array<Partial<PlacedItemRecord> & { kind: string }>) {
        this.putItem(raw, true);
      }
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
      if (typeof snap.layersHudOpen === 'boolean') {
        this.state.layersHudOpen = snap.layersHudOpen;
      }
      if (typeof snap.sessionsDrawerOpen === 'boolean') {
        this.state.sessionsDrawerOpen = snap.sessionsDrawerOpen;
      }
      if (typeof snap.interactive === 'boolean') {
        this.state.interactive = snap.interactive;
        if (!snap.interactive) {
          this.state.toolbarVisible = false;
          this.state.layersHudOpen = false;
          this.state.sessionsDrawerOpen = false;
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
    if (snap.camera && typeof snap.camera === 'object') {
      const cam = snap.camera as Partial<{ pan_x: number; pan_y: number; zoom: number }>;
      this.state.camera = {
        pan_x: cam.pan_x ?? this.state.camera.pan_x,
        pan_y: cam.pan_y ?? this.state.camera.pan_y,
        zoom: cam.zoom ?? this.state.camera.zoom,
      };
    }
    if (snap.followActorId === null || typeof snap.followActorId === 'string') {
      this.state.followActorId = snap.followActorId;
    }
    if (snap.cursors && typeof snap.cursors === 'object' && !Array.isArray(snap.cursors)) {
      this.state.cursors = structuredClone(snap.cursors as Record<string, ActorCursorRecord>);
    }
    this.renderAll();
  }

  private handleServerMessage(msg: Record<string, unknown>): void {
    const type = String(msg.type ?? '');
    if (type === 'state' && msg.state && typeof msg.state === 'object') {
      this.applyStatePatch(msg.state as Record<string, unknown>, true);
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
    }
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
  }

  createBridge(): XdiveLayerBridge {
    return {
      setInteractive: (interactive) => this.setInteractive(interactive),
      getInteractive: () => this.state.interactive,
      setState: (partial) => this.applyStatePatch(partial),
      getState: () => structuredClone(this.state),
      pushOperation: (op) => this.appendOperation(op, true),
      pushStyle: (style) => this.saveCustomStyle(style, true),
      pushTool: (tool) => this.saveCustomTool(tool, true),
      putItem: (item) => this.putItem(item, false),
      moveItem: (id, x, y) => this.moveItem(id, x, y, false),
      resizeItem: (id, w, h) => this.resizeItem(id, w, h, false),
      removeItem: (id) => this.removeItem(id, false),
      linkItems: (fromId, toId, label) => this.linkItems(fromId, toId, label ?? '', false),
      unlinkItems: (linkId) => this.unlinkItems(linkId, false),
      addComment: (itemId, text, parentCommentId) => this.addComment(itemId, text, parentCommentId ?? null, false),
      getItemWhy: (itemId, question) => this.getItemWhy(itemId, question),
      setFilters: (partial) => this.setFilters(partial),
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
      respondDecision: (decisionId, choiceId, modality, actor) => this.respondDecision(decisionId, choiceId, modality, actor),
      reviseDraftLine: (draftId, lineSelector, newText, actor) => this.reviseDraftLine(draftId, lineSelector, newText, actor),
      setSpeechFocus: (utterance, keywords, nowMs) => this.setSpeechFocus(utterance, keywords, nowMs),
      getClutterMetrics: () => this.getClutterMetrics(),
      syncWindowBounds: (windowId, newFrame, scrollDX, scrollDY) =>
        this.syncWindowBounds(windowId, newFrame, scrollDX ?? 0, scrollDY ?? 0, false),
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
        this.state.camera = resetCamera();
        this.applyCameraTransform();
        this.renderChrome();
      },
      getCamera: () => ({ ...this.state.camera }),
      setFollowActor: (actorId) => this.setFollowActor(actorId),
      pushCursor: (cursor) => this.handleActorCursor(cursor),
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
