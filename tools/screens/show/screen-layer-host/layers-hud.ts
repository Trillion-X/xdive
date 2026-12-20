// tools/screens/show/screen-layer-host/layers-hud.ts
//
// Floating top-right Stacked Layers Algebra & Sessions/Replay HUD.
// Supports:
//   - Zoom % pill + 1:1 reset + Interactive toggle
//   - Per-layer opacity slider (0%–100%) updating marks & items live without breaking drag
//   - Multi-select checkboxes + Merge selected + View all (restores all hidden/soloed layers)
//   - Per-layer look_ref / accent indicator inheriting screen-look tokens
//   - Compact Sessions / Replay drawer emitting session:save, session:list, session:replay

import type { CanvasCamera } from '../../../graph-canvas/show/types.ts';
import { applyLayerLookToElement } from './theme.ts';
import type {
  FilterTimeWindow,
  LayerRecord,
  ReplayState,
  ScreenLayerFilterState,
  SessionSnapshotRecord,
} from './types.ts';

export interface LayersHudCallbacks {
  onZoomBy: (factor: number) => void;
  onResetCamera: () => void;
  onToggleInteractive: () => void;
  onToggleHudOpen: () => void;
  onToggleSessionsOpen: () => void;
  onSelectActiveLayer: (path: string) => void;
  onToggleLayerVisibility: (path: string) => void;
  onSoloLayer: (path: string) => void;
  onSetLayerOpacity: (path: string, opacity: number, committed: boolean) => void;
  onToggleLayerSelect: (path: string, selected: boolean) => void;
  onMergeSelectedLayers: () => void;
  onViewAllLayers: () => void;
  onCreateLayer: (name: string) => void;
  onSaveSession: (name?: string) => void;
  onListSessions: () => void;
  onReplaySession: (sessionId: string, opts?: { positionRatio?: number; play?: boolean }) => void;
  onExitReplay: () => void;
  onUpdateFilters?: (partial: Partial<ScreenLayerFilterState>) => void;
}

export interface LayersHudState {
  visible?: boolean;
  camera: CanvasCamera;
  interactive: boolean;
  open: boolean;
  sessionsOpen: boolean;
  layers: readonly LayerRecord[];
  activeLayerPath: string;
  soloLayerPath: string | null;
  selectedLayerPaths: readonly string[];
  sessions: readonly SessionSnapshotRecord[];
  replay: ReplayState;
  liveOperationCount: number;
  filters?: ScreenLayerFilterState;
  availableMakers?: readonly string[];
  availableKinds?: readonly string[];
}

const SVG_NS = 'http://www.w3.org/2000/svg';

type HudIconName = 'minus' | 'plus' | 'eye' | 'eye-off' | 'play' | 'pause';

function createHudIcon(name: HudIconName, size = 13): SVGSVGElement {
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

  const add = (tag: string, attrs: Record<string, string>) => {
    const el = document.createElementNS(SVG_NS, tag);
    for (const [k, v] of Object.entries(attrs)) el.setAttribute(k, v);
    svg.appendChild(el);
  };

  if (name === 'minus') {
    add('line', { x1: '5', y1: '12', x2: '19', y2: '12' });
  } else if (name === 'plus') {
    add('line', { x1: '12', y1: '5', x2: '12', y2: '19' });
    add('line', { x1: '5', y1: '12', x2: '19', y2: '12' });
  } else if (name === 'eye') {
    add('path', { d: 'M2 12s3.5-7 10-7 10 7 10 7-3.5 7-10 7-10-7-10-7Z' });
    add('circle', { cx: '12', cy: '12', r: '3' });
  } else if (name === 'eye-off') {
    add('path', { d: 'M9.88 9.88a3 3 0 1 0 4.24 4.24' });
    add('path', { d: 'M10.73 5.08A10.43 10.43 0 0 1 12 5c6.5 0 10 7 10 7a13.16 13.16 0 0 1-1.67 2.68' });
    add('path', { d: 'M6.61 6.61A13.53 13.53 0 0 0 2 12s3.5 7 10 7a9.74 9.74 0 0 0 5.39-1.61' });
    add('line', { x1: '2', y1: '2', x2: '22', y2: '22' });
  } else if (name === 'play') {
    add('polygon', { points: '7 4 20 12 7 20 7 4' });
  } else if (name === 'pause') {
    add('rect', { x: '6', y: '4', width: '4', height: '16', rx: '1' });
    add('rect', { x: '14', y: '4', width: '4', height: '16', rx: '1' });
  }
  return svg;
}

function createHudSep(): HTMLSpanElement {
  const sep = document.createElement('span');
  sep.className = 'sl-hud-sep';
  sep.setAttribute('aria-hidden', 'true');
  return sep;
}

function formatSessionTimestamp(iso: string): string {
  try {
    const d = new Date(iso);
    if (Number.isNaN(d.getTime())) return iso;
    return d.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
  } catch {
    return iso;
  }
}

export class StackedLayersHud {
  readonly root: HTMLDivElement;
  private callbacks: LayersHudCallbacks;

  constructor(callbacks: LayersHudCallbacks) {
    this.callbacks = callbacks;
    this.root = document.createElement('div');
    this.root.className = 'sl-layers-hud';
    this.root.dataset.testid = 'stacked-layers-hud';
    this.root.dataset.noDrag = 'true';
    this.root.hidden = true;
    this.root.setAttribute('aria-hidden', 'true');

    // Never let HUD interactions leak down to the drawing canvas.
    this.root.addEventListener('pointerdown', (e) => {
      e.stopPropagation();
    });
  }

  render(state: LayersHudState): void {
    const visible = state.visible ?? state.interactive;
    this.root.hidden = !visible;
    this.root.setAttribute('aria-hidden', visible ? 'false' : 'true');
    this.root.innerHTML = '';
    if (!visible) return;

    // Top compact bar: zoom % pill + 1:1 reset + interactive badge + layers toggle + sessions toggle
    const bar = document.createElement('div');
    bar.className = 'sl-hud-bar';

    const zoomOut = document.createElement('button');
    zoomOut.type = 'button';
    zoomOut.className = 'sl-hud-btn is-icon';
    zoomOut.title = 'Zoom out';
    zoomOut.setAttribute('aria-label', 'Zoom out');
    zoomOut.appendChild(createHudIcon('minus'));
    zoomOut.addEventListener('click', () => this.callbacks.onZoomBy(0.8));

    const zoomPill = document.createElement('button');
    zoomPill.type = 'button';
    zoomPill.className = 'sl-zoom-pill';
    zoomPill.dataset.testid = 'camera-zoom-reset';
    zoomPill.title = 'Reset camera to 1:1 (0, 0, 100%)';
    zoomPill.textContent = `${Math.round(state.camera.zoom * 100)}% · 1:1`;
    zoomPill.addEventListener('click', () => this.callbacks.onResetCamera());

    const zoomIn = document.createElement('button');
    zoomIn.type = 'button';
    zoomIn.className = 'sl-hud-btn is-icon';
    zoomIn.title = 'Zoom in';
    zoomIn.setAttribute('aria-label', 'Zoom in');
    zoomIn.appendChild(createHudIcon('plus'));
    zoomIn.addEventListener('click', () => this.callbacks.onZoomBy(1.25));

    const modeBtn = document.createElement('button');
    modeBtn.type = 'button';
    modeBtn.className = `sl-mode-pill${state.interactive ? ' is-interactive' : ''}`;
    modeBtn.dataset.testid = 'interactive-toggle';
    modeBtn.title = state.interactive ? 'Switch to click-through (Esc)' : 'Enable interactive drawing';
    modeBtn.textContent = state.interactive ? 'Interactive' : 'Click-through';
    modeBtn.addEventListener('click', () => this.callbacks.onToggleInteractive());

    const layersBtn = document.createElement('button');
    layersBtn.type = 'button';
    layersBtn.className = `sl-hud-btn${state.open ? ' is-active' : ''}`;
    layersBtn.dataset.testid = 'layers-toggle';
    layersBtn.title = 'Toggle stacked layers panel';
    layersBtn.textContent = `Layers (${state.layers.length})`;
    layersBtn.addEventListener('click', () => this.callbacks.onToggleHudOpen());

    const sessionsBtn = document.createElement('button');
    sessionsBtn.type = 'button';
    sessionsBtn.className = `sl-hud-btn${state.sessionsOpen ? ' is-active' : ''}`;
    sessionsBtn.dataset.testid = 'sessions-toggle';
    sessionsBtn.title = 'Toggle sessions & replay drawer';
    sessionsBtn.textContent = state.replay.active ? 'Replay' : 'Sessions';
    sessionsBtn.addEventListener('click', () => this.callbacks.onToggleSessionsOpen());

    bar.append(zoomOut, zoomPill, zoomIn, createHudSep(), modeBtn, createHudSep(), layersBtn, sessionsBtn);
    this.root.appendChild(bar);

    if (state.open) {
      this.renderLayersPanel(state);
    }

    if (state.sessionsOpen) {
      this.renderSessionsPanel(state);
    }
  }

  private renderLayersPanel(state: LayersHudState): void {
    const selectedSet = new Set(state.selectedLayerPaths);
    const selectedCount = state.layers.filter((l) => selectedSet.has(l.path)).length;

    const panel = document.createElement('div');
    panel.className = 'sl-layers-panel';
    panel.dataset.testid = 'layers-list';

    // Action bar: View all + Merge selected
    const actionsRow = document.createElement('div');
    actionsRow.className = 'sl-layers-actions';

    const viewAllBtn = document.createElement('button');
    viewAllBtn.type = 'button';
    viewAllBtn.className = 'sl-action-btn';
    viewAllBtn.dataset.testid = 'layers-view-all';
    viewAllBtn.title = 'Show all layers and clear solo';
    viewAllBtn.textContent = 'View all';
    viewAllBtn.addEventListener('click', () => this.callbacks.onViewAllLayers());

    const mergeBtn = document.createElement('button');
    mergeBtn.type = 'button';
    mergeBtn.className = `sl-action-btn${selectedCount >= 2 ? ' is-primary' : ''}`;
    mergeBtn.dataset.testid = 'layers-merge-selected';
    mergeBtn.disabled = selectedCount < 2;
    mergeBtn.title = selectedCount >= 2
      ? `Merge ${selectedCount} selected layers`
      : 'Select 2 or more layers to merge';
    mergeBtn.textContent = selectedCount >= 2 ? `Merge selected (${selectedCount})` : 'Merge selected';
    mergeBtn.addEventListener('click', () => {
      if (selectedCount >= 2) this.callbacks.onMergeSelectedLayers();
    });

    actionsRow.append(viewAllBtn, mergeBtn);
    panel.appendChild(actionsRow);

    if (this.callbacks.onUpdateFilters && state.filters) {
      panel.appendChild(this.renderFilterBar(state));
    }

    const list = document.createElement('div');
    list.className = 'sl-layers-items';

    for (const layer of state.layers) {
      const isActive = layer.path === state.activeLayerPath;
      const isSolo = state.soloLayerPath === layer.path;
      const isSelected = selectedSet.has(layer.path);
      const effectivelyVisible = state.soloLayerPath ? isSolo : layer.visible;
      const opacity = typeof layer.opacity === 'number' && Number.isFinite(layer.opacity)
        ? Math.max(0, Math.min(1, layer.opacity))
        : 1;
      const opacityPct = Math.round(opacity * 100);

      const row = document.createElement('div');
      row.className = `sl-layer-row${isActive ? ' is-active' : ''}${isSelected ? ' is-selected' : ''}${!effectivelyVisible ? ' is-hidden' : ''}`;
      row.dataset.layerPath = layer.path;
      applyLayerLookToElement(row, layer);

      const topRow = document.createElement('div');
      topRow.className = 'sl-layer-top';

      // Multi-select checkbox
      const checkbox = document.createElement('input');
      checkbox.type = 'checkbox';
      checkbox.className = 'sl-layer-check';
      checkbox.checked = isSelected;
      checkbox.dataset.testid = 'layer-select-checkbox';
      checkbox.dataset.layerPath = layer.path;
      checkbox.setAttribute('aria-label', `Select layer ${layer.name || layer.path}`);
      checkbox.addEventListener('change', (e) => {
        e.stopPropagation();
        this.callbacks.onToggleLayerSelect(layer.path, checkbox.checked);
      });

      const lookDot = document.createElement('span');
      lookDot.className = 'sl-layer-look-dot';
      lookDot.title = layer.look_ref ? `Look: ${layer.look_ref}` : 'Workspace look';

      const selectBtn = document.createElement('button');
      selectBtn.type = 'button';
      selectBtn.className = 'sl-layer-select';
      selectBtn.addEventListener('click', () => this.callbacks.onSelectActiveLayer(layer.path));

      const nameEl = document.createElement('span');
      nameEl.className = 'sl-layer-name';
      nameEl.textContent = layer.name || layer.path;

      const actorEl = document.createElement('span');
      actorEl.className = 'sl-layer-actor';
      actorEl.textContent = layer.look_ref ? `${layer.made_by} · ${layer.look_ref}` : layer.made_by;

      selectBtn.append(nameEl, actorEl);

      const visBtn = document.createElement('button');
      visBtn.type = 'button';
      visBtn.className = 'sl-mini-btn is-icon';
      visBtn.dataset.testid = 'layer-visibility-btn';
      visBtn.dataset.layerPath = layer.path;
      visBtn.title = effectivelyVisible ? 'Hide layer' : 'Show layer';
      visBtn.setAttribute('aria-label', effectivelyVisible ? 'Hide layer' : 'Show layer');
      visBtn.appendChild(createHudIcon(effectivelyVisible ? 'eye' : 'eye-off', 13));
      visBtn.addEventListener('click', (e) => {
        e.stopPropagation();
        this.callbacks.onToggleLayerVisibility(layer.path);
      });

      const soloBtn = document.createElement('button');
      soloBtn.type = 'button';
      soloBtn.className = `sl-mini-btn${isSolo ? ' is-active' : ''}`;
      soloBtn.dataset.testid = 'layer-solo-btn';
      soloBtn.dataset.layerPath = layer.path;
      soloBtn.title = isSolo ? 'Exit solo' : 'Solo this layer';
      soloBtn.textContent = 'S';
      soloBtn.addEventListener('click', (e) => {
        e.stopPropagation();
        this.callbacks.onSoloLayer(layer.path);
      });

      topRow.append(checkbox, lookDot, selectBtn, visBtn, soloBtn);

      // Per-layer opacity slider (0%–100%)
      const opacityRow = document.createElement('div');
      opacityRow.className = 'sl-layer-opacity-row';

      const opacityLabel = document.createElement('span');
      opacityLabel.className = 'sl-layer-opacity-label';
      opacityLabel.textContent = 'Opacity';

      const opacitySlider = document.createElement('input');
      opacitySlider.type = 'range';
      opacitySlider.min = '0';
      opacitySlider.max = '100';
      opacitySlider.step = '1';
      opacitySlider.value = String(opacityPct);
      opacitySlider.className = 'sl-layer-opacity-slider';
      opacitySlider.dataset.testid = 'layer-opacity-slider';
      opacitySlider.dataset.layerPath = layer.path;
      opacitySlider.setAttribute('aria-label', `Opacity for ${layer.name || layer.path}`);

      const opacityVal = document.createElement('span');
      opacityVal.className = 'sl-layer-opacity-val';
      opacityVal.dataset.testid = 'layer-opacity-value';
      opacityVal.dataset.layerPath = layer.path;
      opacityVal.textContent = `${opacityPct}%`;

      opacitySlider.addEventListener('input', (e) => {
        e.stopPropagation();
        const pct = Math.max(0, Math.min(100, Math.round(Number(opacitySlider.value) || 0)));
        opacityVal.textContent = `${pct}%`;
        this.callbacks.onSetLayerOpacity(layer.path, pct / 100, false);
      });
      opacitySlider.addEventListener('change', (e) => {
        e.stopPropagation();
        const pct = Math.max(0, Math.min(100, Math.round(Number(opacitySlider.value) || 0)));
        opacityVal.textContent = `${pct}%`;
        this.callbacks.onSetLayerOpacity(layer.path, pct / 100, true);
      });

      opacityRow.append(opacityLabel, opacitySlider, opacityVal);

      row.append(topRow, opacityRow);
      list.appendChild(row);
    }

    const createForm = document.createElement('form');
    createForm.className = 'sl-layer-create';
    const input = document.createElement('input');
    input.type = 'text';
    input.className = 'sl-mini-input';
    input.placeholder = 'New layer name…';
    input.setAttribute('aria-label', 'New layer name');
    const addBtn = document.createElement('button');
    addBtn.type = 'submit';
    addBtn.className = 'sl-action-btn is-primary';
    addBtn.textContent = '+ Layer';
    createForm.addEventListener('submit', (e) => {
      e.preventDefault();
      const name = input.value.trim();
      if (!name) return;
      this.callbacks.onCreateLayer(name);
      input.value = '';
    });
    createForm.append(input, addBtn);

    panel.append(list, createForm);
    this.root.appendChild(panel);
  }

  private renderFilterBar(state: LayersHudState): HTMLDivElement {
    const filters = state.filters ?? { madeBy: null, kind: null, timeWindow: 'all' as FilterTimeWindow, layerPath: null };
    const bar = document.createElement('div');
    bar.className = 'sl-filter-bar';
    bar.dataset.testid = 'layers-filter-bar';

    const rowTop = document.createElement('div');
    rowTop.className = 'sl-filter-row';

    // Maker dropdown
    const makerSel = document.createElement('select');
    makerSel.className = 'sl-filter-select';
    makerSel.dataset.testid = 'filter-maker';
    makerSel.setAttribute('aria-label', 'Filter by maker');
    const allMakersOpt = document.createElement('option');
    allMakersOpt.value = '';
    allMakersOpt.textContent = 'All makers';
    makerSel.appendChild(allMakersOpt);
    for (const maker of state.availableMakers ?? []) {
      const opt = document.createElement('option');
      opt.value = maker;
      opt.textContent = maker;
      if (filters.madeBy === maker) opt.selected = true;
      makerSel.appendChild(opt);
    }
    makerSel.addEventListener('change', () => {
      this.callbacks.onUpdateFilters?.({ madeBy: makerSel.value || null });
    });

    // Kind select
    const kindSel = document.createElement('select');
    kindSel.className = 'sl-filter-select';
    kindSel.dataset.testid = 'filter-kind';
    kindSel.setAttribute('aria-label', 'Filter by kind');
    const allKindsOpt = document.createElement('option');
    allKindsOpt.value = '';
    allKindsOpt.textContent = 'All kinds';
    kindSel.appendChild(allKindsOpt);
    for (const kind of state.availableKinds ?? []) {
      const opt = document.createElement('option');
      opt.value = kind;
      opt.textContent = kind;
      if (filters.kind === kind) opt.selected = true;
      kindSel.appendChild(opt);
    }
    kindSel.addEventListener('change', () => {
      this.callbacks.onUpdateFilters?.({ kind: kindSel.value || null });
    });

    rowTop.append(makerSel, kindSel);

    const rowBottom = document.createElement('div');
    rowBottom.className = 'sl-filter-row';

    // Layer filter
    const layerSel = document.createElement('select');
    layerSel.className = 'sl-filter-select';
    layerSel.dataset.testid = 'filter-layer';
    layerSel.setAttribute('aria-label', 'Filter by layer');
    const allLayersOpt = document.createElement('option');
    allLayersOpt.value = '';
    allLayersOpt.textContent = 'All layers';
    layerSel.appendChild(allLayersOpt);
    for (const l of state.layers) {
      const opt = document.createElement('option');
      opt.value = l.path;
      opt.textContent = l.name || l.path;
      if (filters.layerPath === l.path) opt.selected = true;
      layerSel.appendChild(opt);
    }
    layerSel.addEventListener('change', () => {
      this.callbacks.onUpdateFilters?.({ layerPath: layerSel.value || null });
    });

    // Time window chips: 5m / 1h / all
    const timeGroup = document.createElement('div');
    timeGroup.className = 'sl-filter-time-group';
    const windows: FilterTimeWindow[] = ['5m', '1h', 'all'];
    for (const win of windows) {
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = `sl-mini-btn${filters.timeWindow === win ? ' is-active' : ''}`;
      btn.dataset.testid = `filter-time-${win}`;
      btn.textContent = win;
      btn.title = win === 'all' ? 'Show all times' : `Last ${win}`;
      btn.addEventListener('click', () => {
        this.callbacks.onUpdateFilters?.({ timeWindow: win });
      });
      timeGroup.appendChild(btn);
    }

    rowBottom.append(layerSel, timeGroup);

    const hasActive = Boolean(
      filters.madeBy || filters.kind || filters.layerPath || filters.timeWindow !== 'all',
    );
    if (hasActive) {
      const resetBtn = document.createElement('button');
      resetBtn.type = 'button';
      resetBtn.className = 'sl-mini-btn';
      resetBtn.dataset.testid = 'filter-reset';
      resetBtn.textContent = 'Clear';
      resetBtn.addEventListener('click', () => {
        this.callbacks.onUpdateFilters?.({ madeBy: null, kind: null, timeWindow: 'all', layerPath: null });
      });
      rowBottom.appendChild(resetBtn);
    }

    bar.append(rowTop, rowBottom);
    return bar;
  }

  private renderSessionsPanel(state: LayersHudState): void {
    const panel = document.createElement('div');
    panel.className = 'sl-sessions-panel';
    panel.dataset.testid = 'sessions-drawer';

    const header = document.createElement('div');
    header.className = 'sl-panel-header';

    const title = document.createElement('span');
    title.className = 'sl-panel-title';
    title.textContent = 'Sessions & replay';

    const refreshBtn = document.createElement('button');
    refreshBtn.type = 'button';
    refreshBtn.className = 'sl-mini-btn';
    refreshBtn.dataset.testid = 'session-list-btn';
    refreshBtn.title = 'Refresh saved sessions';
    refreshBtn.textContent = 'Refresh';
    refreshBtn.addEventListener('click', () => this.callbacks.onListSessions());

    header.append(title, refreshBtn);

    // Save current session form
    const saveForm = document.createElement('form');
    saveForm.className = 'sl-session-save-form';

    const nameInput = document.createElement('input');
    nameInput.type = 'text';
    nameInput.className = 'sl-mini-input';
    nameInput.dataset.testid = 'session-name-input';
    nameInput.placeholder = 'Session name…';
    nameInput.setAttribute('aria-label', 'Session name');

    const saveBtn = document.createElement('button');
    saveBtn.type = 'submit';
    saveBtn.className = 'sl-action-btn is-primary';
    saveBtn.dataset.testid = 'session-save-btn';
    saveBtn.textContent = 'Save session';

    saveForm.addEventListener('submit', (e) => {
      e.preventDefault();
      this.callbacks.onSaveSession(nameInput.value.trim() || undefined);
      nameInput.value = '';
    });
    saveForm.append(nameInput, saveBtn);

    // Saved sessions list
    const list = document.createElement('div');
    list.className = 'sl-sessions-list';
    list.dataset.testid = 'sessions-list';

    if (state.sessions.length === 0) {
      const empty = document.createElement('div');
      empty.className = 'sl-sessions-empty';
      empty.textContent = 'No saved sessions yet.';
      list.appendChild(empty);
    } else {
      for (const session of state.sessions) {
        const isReplaying = state.replay.active && state.replay.sessionId === session.id;
        const row = document.createElement('div');
        row.className = `sl-session-row${isReplaying ? ' is-active' : ''}`;
        row.dataset.sessionId = session.id;

        const meta = document.createElement('div');
        meta.className = 'sl-session-meta';

        const nameEl = document.createElement('span');
        nameEl.className = 'sl-session-name';
        nameEl.textContent = session.name;

        const infoEl = document.createElement('span');
        infoEl.className = 'sl-session-info';
        infoEl.textContent = `${session.event_count} ops · ${formatSessionTimestamp(session.created_at)}`;

        meta.append(nameEl, infoEl);

        const replayBtn = document.createElement('button');
        replayBtn.type = 'button';
        replayBtn.className = `sl-mini-btn${isReplaying ? ' is-active' : ''}`;
        replayBtn.dataset.testid = 'session-replay-select';
        replayBtn.dataset.sessionId = session.id;
        replayBtn.textContent = isReplaying ? 'Active' : 'Replay';
        replayBtn.addEventListener('click', () => {
          this.callbacks.onReplaySession(session.id, { positionRatio: 1, play: false });
        });

        row.append(meta, replayBtn);
        list.appendChild(row);
      }
    }

    // Timeline scrubber controls
    const replayBox = document.createElement('div');
    replayBox.className = 'sl-replay-controls';
    replayBox.dataset.testid = 'session-replay-controls';

    const activeSessionId = state.replay.sessionId ?? state.sessions[0]?.id ?? 'live';
    const total = state.replay.active ? state.replay.totalEvents : state.liveOperationCount;
    const currentIndex = state.replay.active ? state.replay.atIndex : total;
    const ratioPct = total > 0 ? Math.round((currentIndex / total) * 100) : 100;

    const replayBar = document.createElement('div');
    replayBar.className = 'sl-replay-bar';

    const playBtn = document.createElement('button');
    playBtn.type = 'button';
    playBtn.className = `sl-mini-btn is-icon${state.replay.playing ? ' is-active' : ''}`;
    playBtn.dataset.testid = 'session-replay-play';
    playBtn.title = state.replay.playing ? 'Pause replay' : 'Play session timeline';
    playBtn.setAttribute('aria-label', state.replay.playing ? 'Pause replay' : 'Play session timeline');
    playBtn.appendChild(createHudIcon(state.replay.playing ? 'pause' : 'play', 12));
    playBtn.addEventListener('click', () => {
      this.callbacks.onReplaySession(activeSessionId, {
        positionRatio: state.replay.playing ? state.replay.positionRatio : 0,
        play: !state.replay.playing,
      });
    });

    const scrubber = document.createElement('input');
    scrubber.type = 'range';
    scrubber.min = '0';
    scrubber.max = '100';
    scrubber.step = '1';
    scrubber.value = String(ratioPct);
    scrubber.className = 'sl-replay-scrubber';
    scrubber.dataset.testid = 'session-replay-scrubber';
    scrubber.setAttribute('aria-label', 'Session replay timeline');

    const readout = document.createElement('span');
    readout.className = 'sl-replay-readout';
    readout.dataset.testid = 'session-replay-readout';
    readout.textContent = `${currentIndex} / ${total}`;

    scrubber.addEventListener('input', () => {
      const pct = Math.max(0, Math.min(100, Number(scrubber.value) || 0));
      const nextIdx = total > 0 ? Math.round((pct / 100) * total) : 0;
      readout.textContent = `${nextIdx} / ${total}`;
      this.callbacks.onReplaySession(activeSessionId, { positionRatio: pct / 100, play: false });
    });

    replayBar.append(playBtn, scrubber, readout);

    if (state.replay.active) {
      const liveBtn = document.createElement('button');
      liveBtn.type = 'button';
      liveBtn.className = 'sl-mini-btn';
      liveBtn.dataset.testid = 'session-replay-live';
      liveBtn.textContent = 'Live';
      liveBtn.addEventListener('click', () => this.callbacks.onExitReplay());
      replayBar.appendChild(liveBtn);
    }

    replayBox.appendChild(replayBar);

    panel.append(header, saveForm, list, replayBox);
    this.root.appendChild(panel);
  }
}
