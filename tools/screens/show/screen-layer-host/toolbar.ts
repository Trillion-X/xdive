// tools/screens/show/screen-layer-host/toolbar.ts
//
// Dockable/draggable DATA-driven MarkToolbar backed by addressed-marks records.
// Zero hardcoded tool/shape/color lists: tools come from MarkToolRecord rows,
// styles come from MarkStyleRecord rows, custom colors and custom N-gon polygons
// save live as canonical DATA records.

import type {
  MarkStyleRecord,
  MarkToolRecord,
} from '../../../addressed-marks/read-data/addressed-marks.ts';

const STROKE_WIDTH_CHOICES = [2, 3, 6, 12] as const;

const SYSTEM_FONTS = [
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

const ICON_GLYPHS: Record<string, string> = {
  Pencil: '✎',
  Minus: '╱',
  ArrowUpRight: '↗',
  Square: '□',
  Circle: '○',
  Highlighter: '🖍',
  Type: 'T',
  MousePointer2: '↖',
  Eraser: '⌫',
  Hexagon: '⬡',
};

export interface ToolbarCallbacks {
  onSelectTool: (toolId: string) => void;
  onSelectStyle: (styleId: string) => void;
  onSelectWidth: (width: number) => void;
  onSaveStyle: (style: { id: string; label: string; stroke: string; stroke_width: number; glow: false; order: number }) => void;
  onSaveTool: (tool: { id: string; label: string; icon: string; order: number; body: Record<string, unknown> }) => void;
  onTextFontChange: (fontFamily: string) => void;
  onTextSizeChange: (fontSize: number) => void;
  onUndo: () => void;
  onClearAll: () => void;
  onDone: () => void;
}

export interface ToolbarRenderState {
  visible: boolean;
  tools: readonly MarkToolRecord[];
  styles: readonly MarkStyleRecord[];
  selectedToolId: string;
  selectedStyleId: string;
  strokeWidth: number;
  textFontFamily: string;
  textFontSize: number;
}

export class ScreenLayerToolbar {
  readonly root: HTMLDivElement;
  private dock: 'bottom' | 'top' | 'left' | 'right' | 'floating' = 'bottom';
  private floatPos = { x: 140, y: 120 };
  private colorPopoverOpen = false;
  private shapePopoverOpen = false;
  private draftColor = '#38bdf8';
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
  }

  private styleSwatchColor(style: MarkStyleRecord): string {
    if (style.stroke) return style.stroke;
    if (style.strokeToken) return `var(${style.strokeToken})`;
    return 'var(--color-info)';
  }

  private applyPlacement(): void {
    this.root.dataset.dock = this.dock;
    if (this.dock === 'floating') {
      this.root.style.left = `${this.floatPos.x}px`;
      this.root.style.top = `${this.floatPos.y}px`;
      this.root.style.right = 'auto';
      this.root.style.bottom = 'auto';
      this.root.style.transform = 'none';
    } else {
      this.root.style.left = '';
      this.root.style.top = '';
      this.root.style.right = '';
      this.root.style.bottom = '';
      this.root.style.transform = '';
    }
  }

  render(state: ToolbarRenderState): void {
    this.lastState = state;
    this.root.hidden = !state.visible;
    this.root.setAttribute('aria-hidden', state.visible ? 'false' : 'true');
    this.root.innerHTML = '';
    if (!state.visible) {
      this.colorPopoverOpen = false;
      this.shapePopoverOpen = false;
      return;
    }
    this.applyPlacement();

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
      colorInput.value = this.draftColor;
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
      saveBtn.textContent = 'Save Color';
      saveBtn.addEventListener('click', () => {
        const hex = this.draftColor;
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
      saveBtn.textContent = 'Save Shape';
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

    // Main pill bar
    const pill = document.createElement('div');
    pill.className = 'sl-toolbar-pill';

    // Grip for dragging into floating mode
    const grip = document.createElement('button');
    grip.type = 'button';
    grip.className = 'sl-grip';
    grip.title = 'Drag toolbar';
    grip.textContent = '⋮⋮';
    grip.addEventListener('pointerdown', (e) => {
      e.preventDefault();
      e.stopPropagation();
      const rect = this.root.getBoundingClientRect();
      this.dock = 'floating';
      this.floatPos = { x: rect.left, y: rect.top };
      this.applyPlacement();
      const startX = e.clientX;
      const startY = e.clientY;
      const baseX = this.floatPos.x;
      const baseY = this.floatPos.y;
      const onMove = (ev: PointerEvent) => {
        this.floatPos = { x: baseX + (ev.clientX - startX), y: baseY + (ev.clientY - startY) };
        this.applyPlacement();
      };
      const onUp = () => {
        window.removeEventListener('pointermove', onMove);
        window.removeEventListener('pointerup', onUp);
      };
      window.addEventListener('pointermove', onMove);
      window.addEventListener('pointerup', onUp);
    });
    pill.appendChild(grip);

    // Dock cycle button
    const dockBtn = document.createElement('button');
    dockBtn.type = 'button';
    dockBtn.className = 'sl-tool-btn';
    dockBtn.title = 'Cycle dock edge';
    dockBtn.textContent = '⊞';
    dockBtn.addEventListener('click', () => {
      const order: Array<'bottom' | 'left' | 'top' | 'right'> = ['bottom', 'left', 'top', 'right'];
      const curIdx = order.indexOf(this.dock as 'bottom');
      this.dock = order[(curIdx + 1) % order.length]!;
      this.applyPlacement();
    });
    pill.appendChild(dockBtn);

    pill.appendChild(this.divider());

    // DATA-driven tools
    for (const tool of state.tools) {
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = `sl-tool-btn${tool.id === activeTool?.id ? ' is-active' : ''}`;
      btn.dataset.toolId = tool.id;
      btn.title = tool.label ?? tool.id;
      btn.setAttribute('aria-label', tool.label ?? tool.id);
      const glyph = ICON_GLYPHS[tool.icon ?? ''] ?? (tool.label?.slice(0, 2) || '•');
      btn.textContent = glyph;
      btn.addEventListener('click', () => this.callbacks.onSelectTool(tool.id));
      pill.appendChild(btn);
    }

    // Add custom N-gon shape trigger
    const addShapeBtn = document.createElement('button');
    addShapeBtn.type = 'button';
    addShapeBtn.className = `sl-tool-btn${this.shapePopoverOpen ? ' is-active' : ''}`;
    addShapeBtn.dataset.testid = 'open-shape-menu';
    addShapeBtn.title = 'Add custom N-gon shape';
    addShapeBtn.textContent = '+⬡';
    addShapeBtn.addEventListener('click', () => {
      this.shapePopoverOpen = !this.shapePopoverOpen;
      this.colorPopoverOpen = false;
      if (this.lastState) this.render(this.lastState);
    });
    pill.appendChild(addShapeBtn);

    pill.appendChild(this.divider());

    // Stroke widths [2, 3, 6, 12]
    for (const width of STROKE_WIDTH_CHOICES) {
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = `sl-tool-btn${state.strokeWidth === width ? ' is-active' : ''}`;
      btn.dataset.strokeWidth = String(width);
      btn.title = `Stroke ${width}px`;
      const dot = document.createElement('span');
      dot.className = 'sl-width-dot';
      const px = Math.min(14, Math.max(4, width));
      dot.style.width = `${px}px`;
      dot.style.height = `${px}px`;
      btn.appendChild(dot);
      btn.addEventListener('click', () => this.callbacks.onSelectWidth(width));
      pill.appendChild(btn);
    }

    pill.appendChild(this.divider());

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
      pill.appendChild(btn);
    }

    // Add custom color/style trigger
    const addColorBtn = document.createElement('button');
    addColorBtn.type = 'button';
    addColorBtn.className = `sl-tool-btn${this.colorPopoverOpen ? ' is-active' : ''}`;
    addColorBtn.dataset.testid = 'open-color-menu';
    addColorBtn.title = 'Save custom color style';
    addColorBtn.textContent = '+🎨';
    addColorBtn.addEventListener('click', () => {
      this.colorPopoverOpen = !this.colorPopoverOpen;
      this.shapePopoverOpen = false;
      if (this.lastState) this.render(this.lastState);
    });
    pill.appendChild(addColorBtn);

    pill.appendChild(this.divider());

    // Undo (append-only hide_refs)
    const undoBtn = document.createElement('button');
    undoBtn.type = 'button';
    undoBtn.className = 'sl-tool-btn';
    undoBtn.dataset.testid = 'mark-undo';
    undoBtn.title = 'Undo last mark (append-only)';
    undoBtn.textContent = '↶';
    undoBtn.addEventListener('click', () => this.callbacks.onUndo());
    pill.appendChild(undoBtn);

    // Clear All (append-only hide_refs)
    const clearBtn = document.createElement('button');
    clearBtn.type = 'button';
    clearBtn.className = 'sl-tool-btn';
    clearBtn.dataset.testid = 'mark-clear';
    clearBtn.title = 'Clear visible marks';
    clearBtn.textContent = '✕';
    clearBtn.addEventListener('click', () => this.callbacks.onClearAll());
    pill.appendChild(clearBtn);

    // Done button
    const doneBtn = document.createElement('button');
    doneBtn.type = 'button';
    doneBtn.className = 'sl-action-btn';
    doneBtn.textContent = 'Done';
    doneBtn.addEventListener('click', () => this.callbacks.onDone());
    pill.appendChild(doneBtn);

    this.root.appendChild(pill);
  }

  private divider(): HTMLSpanElement {
    const d = document.createElement('span');
    d.className = 'sl-divider';
    return d;
  }
}
