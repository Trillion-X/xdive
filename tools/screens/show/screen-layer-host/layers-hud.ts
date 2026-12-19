// tools/screens/show/screen-layer-host/layers-hud.ts
//
// Floating top-right Stacked Layers HUD & GraphCanvas camera controls.
// Displays every actor's layers (space_layer.py compatible), supports toggle
// visibility, solo, create new layer, switch active drawing layer, zoom % pill,
// and 1:1 reset ({ pan_x: 0, pan_y: 0, zoom: 1 }).

import type { CanvasCamera } from '../../../graph-canvas/show/types.ts';
import type { LayerRecord } from './types.ts';

export interface LayersHudCallbacks {
  onZoomBy: (factor: number) => void;
  onResetCamera: () => void;
  onToggleInteractive: () => void;
  onToggleHudOpen: () => void;
  onSelectActiveLayer: (path: string) => void;
  onToggleLayerVisibility: (path: string) => void;
  onSoloLayer: (path: string) => void;
  onCreateLayer: (name: string) => void;
}

export interface LayersHudState {
  visible?: boolean;
  camera: CanvasCamera;
  interactive: boolean;
  open: boolean;
  layers: readonly LayerRecord[];
  activeLayerPath: string;
  soloLayerPath: string | null;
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
  }

  render(state: LayersHudState): void {
    const visible = state.visible ?? state.interactive;
    this.root.hidden = !visible;
    this.root.setAttribute('aria-hidden', visible ? 'false' : 'true');
    this.root.innerHTML = '';
    if (!visible) return;

    // Top compact bar: zoom % pill + 1:1 reset + interactive badge + layers toggle
    const bar = document.createElement('div');
    bar.className = 'sl-hud-bar';

    const zoomOut = document.createElement('button');
    zoomOut.type = 'button';
    zoomOut.className = 'sl-hud-btn';
    zoomOut.title = 'Zoom out';
    zoomOut.textContent = '−';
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
    zoomIn.className = 'sl-hud-btn';
    zoomIn.title = 'Zoom in';
    zoomIn.textContent = '+';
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

    bar.append(zoomOut, zoomPill, zoomIn, modeBtn, layersBtn);
    this.root.appendChild(bar);

    if (!state.open) return;

    // Stacked layers drawer
    const panel = document.createElement('div');
    panel.className = 'sl-layers-panel';
    panel.dataset.testid = 'layers-list';

    const list = document.createElement('div');
    list.className = 'sl-layers-items';

    for (const layer of state.layers) {
      const isActive = layer.path === state.activeLayerPath;
      const isSolo = state.soloLayerPath === layer.path;
      const effectivelyVisible = state.soloLayerPath ? isSolo : layer.visible;

      const row = document.createElement('div');
      row.className = `sl-layer-row${isActive ? ' is-active' : ''}${!effectivelyVisible ? ' is-hidden' : ''}`;
      row.dataset.layerPath = layer.path;

      const selectBtn = document.createElement('button');
      selectBtn.type = 'button';
      selectBtn.className = 'sl-layer-select';
      selectBtn.addEventListener('click', () => this.callbacks.onSelectActiveLayer(layer.path));

      const nameEl = document.createElement('span');
      nameEl.className = 'sl-layer-name';
      nameEl.textContent = layer.name || layer.path;

      const actorEl = document.createElement('span');
      actorEl.className = 'sl-layer-actor';
      actorEl.textContent = layer.made_by;

      selectBtn.append(nameEl, actorEl);

      const visBtn = document.createElement('button');
      visBtn.type = 'button';
      visBtn.className = 'sl-mini-btn';
      visBtn.title = effectivelyVisible ? 'Hide layer' : 'Show layer';
      visBtn.textContent = effectivelyVisible ? '👁' : '◌';
      visBtn.addEventListener('click', (e) => {
        e.stopPropagation();
        this.callbacks.onToggleLayerVisibility(layer.path);
      });

      const soloBtn = document.createElement('button');
      soloBtn.type = 'button';
      soloBtn.className = `sl-mini-btn${isSolo ? ' is-active' : ''}`;
      soloBtn.title = isSolo ? 'Exit solo' : 'Solo this layer';
      soloBtn.textContent = 'S';
      soloBtn.addEventListener('click', (e) => {
        e.stopPropagation();
        this.callbacks.onSoloLayer(layer.path);
      });

      row.append(selectBtn, visBtn, soloBtn);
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
}
