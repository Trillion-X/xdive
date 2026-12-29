// tools/screens/show/screen-layer-host/panels.ts
//
// What opens from the drawing bar's "More": the size of the view, named layers, and playing back what happened. Only one is
// open at a time.

import { applyLayerLookToElement } from './theme.ts';
import { drawIcon, el, iconButton, wordButton } from './parts.ts';
import type { FilterTimeWindow, LayerRecord, ReplayState, ScreenLayerFilterState, SessionSnapshotRecord } from './types.ts';

export interface PanelCallbacks {
  zoomBy: (factor: number) => void;
  open: (panel: 'layers' | 'replay') => void;
  selectActiveLayer: (path: string) => void;
  toggleLayer: (path: string) => void;
  soloLayer: (path: string) => void;
  setLayerOpacity: (path: string, opacity: number, committed: boolean) => void;
  selectLayer: (path: string, selected: boolean) => void;
  mergeSelectedLayers: () => void;
  hideAllLayers: () => void;
  showAllLayers: () => void;
  createLayer: (name: string) => void;
  filter: (partial: Partial<ScreenLayerFilterState>) => void;
  saveSession: (name?: string) => void;
  /** `isHeld`: the slider is in your hand, so the panel stays as it is until you let go. */
  replay: (sessionId: string, options: { positionRatio: number; play: boolean }, isHeld?: boolean) => void;
  backToNow: () => void;
}

export function morePanel(zoom: number, on: PanelCallbacks): HTMLElement {
  const row = (icon: string, name: 'Layers' | 'Replay', panel: 'layers' | 'replay') =>
    el('button', 'sl-panel-row', { type: 'button', onclick: () => on.open(panel), data: { testid: `open-${panel}` } }, drawIcon(icon), name);
  return el(
    'div', 'sl-panel', { data: { testid: 'more-panel' } },
    el(
      'div', 'sl-panel-row', {}, el('span', 'sl-panel-name', {}, 'Zoom'),
      iconButton('Less', 'Smaller', () => on.zoomBy(0.8)),
      el('span', 'sl-number', { data: { testid: 'zoom' } }, `${Math.round(zoom * 100)}%`),
      iconButton('Plus', 'Bigger', () => on.zoomBy(1.25)),
    ),
    row('Layers', 'Layers', 'layers'),
    row('Replay', 'Replay', 'replay'),
  );
}

export interface LayersShown {
  layers: readonly (LayerRecord & { face?: string })[];
  active: string;
  solo: string | null;
  selected: readonly string[];
  filters: ScreenLayerFilterState;
  /** Everybody who made something here, and every kind of thing: what a filter is called by, and its name. */
  makers: ReadonlyArray<[string, string]>;
  kinds: ReadonlyArray<[string, string]>;
}

export function layersPanel(shown: LayersShown, on: PanelCallbacks): HTMLElement {
  const selected = new Set(shown.selected);
  const count = shown.layers.filter((layer) => selected.has(layer.path)).length;
  const { filters } = shown;
  const pick = (id: string, name: string, everything: string, rows: ReadonlyArray<[string, string]>, now: string | null, set: (value: string | null) => void) => {
    const list = el('select', 'sl-select', { 'aria-label': name, data: { testid: id } }, el('option', '', { value: '' }, everything));
    for (const [value, words] of rows) list.append(el('option', '', { value, selected: value === now }, words));
    list.addEventListener('change', () => set(list.value || null));
    return list;
  };
  const times: Array<[FilterTimeWindow, string]> = [['5m', '5 min'], ['1h', '1 hour'], ['all', 'All']];
  const name = el('input', 'sl-mini-input', { type: 'text', placeholder: 'New layer', 'aria-label': 'Name of a new layer' });
  return el(
    'div', 'sl-panel is-wide', { data: { testid: 'layers-list' } },
    el(
      'div', 'sl-panel-row', {},
      pick('filter-maker', 'By whom', 'Everybody', shown.makers, filters.madeBy, (madeBy) => on.filter({ madeBy })),
      pick('filter-kind', 'What', 'Everything', shown.kinds, filters.kind, (kind) => on.filter({ kind })),
    ),
    el(
      'div', 'sl-panel-row', { role: 'group', 'aria-label': 'From when' },
      ...times.map(([time, words]) => wordButton(words, () => on.filter({ timeWindow: time }), { on: filters.timeWindow === time, data: { testid: `filter-time-${time}` } })),
    ),
    el('div', 'sl-layers-items', {}, ...shown.layers.map((layer) => layerRow(layer, shown, selected.has(layer.path), on))),
    el(
      'div', 'sl-panel-row', {},
      wordButton('Hide all', on.hideAllLayers, { data: { testid: 'layers-hide-all' } }),
      wordButton('Show all', on.showAllLayers, { data: { testid: 'layers-view-all' } }),
      wordButton(count > 1 ? `Merge ${count}` : 'Merge', on.mergeSelectedLayers, { disabled: count < 2, data: { testid: 'layers-merge-selected' } }),
    ),
    el(
      'form', 'sl-panel-row',
      {
        onsubmit: (e: Event) => {
          e.preventDefault();
          if (name.value.trim()) on.createLayer(name.value.trim());
        },
      },
      name, el('button', 'sl-action-btn', { type: 'submit' }, 'Add'),
    ),
  );
}

function layerRow(layer: LayerRecord & { face?: string }, shown: LayersShown, selected: boolean, on: PanelCallbacks): HTMLElement {
  const { path } = layer;
  const name = layer.name || path;
  const isSolo = shown.solo === path;
  const isSeen = shown.solo ? isSolo : layer.visible;
  const data = (testid: string) => ({ testid, layerPath: path });
  const check = el('input', 'sl-layer-check', { type: 'checkbox', checked: selected, 'aria-label': `Pick ${name}`, data: data('layer-select-checkbox') });
  check.addEventListener('change', () => on.selectLayer(path, check.checked));
  const opacity = el('input', 'sl-range', {
    type: 'range', min: '0', max: '100', step: '1', value: String(Math.round((layer.opacity ?? 1) * 100)),
    'aria-label': `How strong ${name} shows`, data: data('layer-opacity-slider'),
  });
  for (const [event, committed] of [['input', false], ['change', true]] as const) {
    opacity.addEventListener(event, () => on.setLayerOpacity(path, Number(opacity.value) / 100, committed));
  }
  const row = el(
    'div', `sl-layer-row${path === shown.active ? ' is-active' : ''}${isSeen ? '' : ' is-hidden'}`, { data: { layerPath: path } },
    el(
      'div', 'sl-panel-row', {}, check,
      el('button', 'sl-layer-select', { type: 'button', 'aria-pressed': path === shown.active, onclick: () => on.selectActiveLayer(path) }, layer.face && el('img', 'sl-layer-face', { src: layer.face, alt: '' }), name),
      iconButton(isSeen ? 'Eye' : 'EyeOff', isSeen ? `Hide ${name}` : `Show ${name}`, () => on.toggleLayer(path), { data: data('layer-visibility-btn') }),
      wordButton('Only', () => on.soloLayer(path), { on: isSolo, 'aria-label': `Only ${name}`, data: data('layer-solo-btn') }),
    ),
    opacity,
  );
  applyLayerLookToElement(row, layer);
  return row;
}

export function replayPanel(sessions: readonly SessionSnapshotRecord[], replay: ReplayState, steps: number, on: PanelCallbacks): HTMLElement {
  const name = el('input', 'sl-mini-input', { type: 'text', placeholder: 'Name', 'aria-label': 'Name to keep this under', data: { testid: 'session-name-input' } });
  const session = replay.sessionId ?? sessions[0]?.id ?? 'live';
  const total = replay.active ? replay.totalEvents : steps;
  const at = replay.active ? replay.atIndex : total;
  const slider = el('input', 'sl-range', {
    type: 'range', min: '0', max: '100', step: '1', value: String(total > 0 ? Math.round((at / total) * 100) : 100),
    'aria-label': 'Where in the replay', data: { testid: 'session-replay-scrubber' },
  });
  for (const [event, isHeld] of [['input', true], ['change', false]] as const) {
    slider.addEventListener(event, () => on.replay(session, { positionRatio: Number(slider.value) / 100, play: false }, isHeld));
  }
  return el(
    'div', 'sl-panel is-wide', { data: { testid: 'sessions-drawer' } },
    el(
      'div', 'sl-panel-row', { data: { testid: 'session-replay-controls' } },
      iconButton(
        replay.playing ? 'Pause' : 'Play', replay.playing ? 'Pause' : 'Play',
        () => on.replay(session, { positionRatio: replay.playing ? replay.positionRatio : 0, play: !replay.playing }),
        { data: { testid: 'session-replay-play' } },
      ),
      slider,
      replay.active && wordButton('Now', on.backToNow, { data: { testid: 'session-replay-live' } }),
    ),
    sessions.length > 0 && el(
      'div', 'sl-layers-items', { data: { testid: 'sessions-list' } },
      ...sessions.map((kept) => el(
        'button', `sl-panel-row${replay.active && replay.sessionId === kept.id ? ' is-active' : ''}`,
        { type: 'button', onclick: () => on.replay(kept.id, { positionRatio: 1, play: false }), data: { testid: 'session-replay-select', sessionId: kept.id } },
        el('span', 'sl-panel-name', {}, kept.name), el('span', 'sl-number', {}, clock(kept.created_at)),
      )),
    ),
    el(
      'form', 'sl-panel-row',
      {
        onsubmit: (e: Event) => {
          e.preventDefault();
          on.saveSession(name.value.trim() || undefined);
        },
      },
      name, el('button', 'sl-action-btn', { type: 'submit', data: { testid: 'session-save-btn' } }, 'Keep'),
    ),
  );
}

function clock(iso: string): string {
  const at = new Date(iso);
  return Number.isNaN(at.getTime()) ? '' : at.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
}
