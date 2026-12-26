// tools/screens/show/screen-layer-host/parts.ts
//
// What the drawing bar and its panels are made of: one way to make an element, one family of icons, one icon button.
// How they look is in screen-layer-host.css, which takes every colour, corner and shadow from the screen look.

const SVG_NS = 'http://www.w3.org/2000/svg';

/** One family: 24 by 24, one thin line. A pen's row of data names its own. */
const ICONS: Record<string, string> = {
  Brush: 'M9.06 11.9l8.07-8.06a2.85 2.85 0 1 1 4.03 4.03l-8.06 8.08M7.07 14.94c-1.66 0-3 1.35-3 3.02 0 1.33-2.5 1.52-2 2.02 1.08 1.1 2.49 2.02 4 2.02 2.2 0 4-1.8 4-4.04a3.01 3.01 0 0 0-3-3.02Z',
  Paper: 'M6 3h12a1 1 0 0 1 1 1v11l-5 6H6a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1ZM14 21v-5a1 1 0 0 1 1-1h4',
  Pencil: 'M17 3a2.85 2.85 0 1 1 4 4L7.5 20.5 2 22l1.5-5.5ZM15 5l4 4',
  Minus: 'M5 19 19 5',
  ArrowUpRight: 'M6 18 18 6M9 6h9v9',
  Square: 'M6 5h12a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2Z',
  Circle: 'M12 4a8 8 0 1 0 0 16a8 8 0 1 0 0-16Z',
  Highlighter: 'M9 11l-6 6v3h9l3-3M22 12l-4.6 4.6a2 2 0 0 1-2.8 0l-5.2-5.2a2 2 0 0 1 0-2.8L14 4',
  Type: 'M5 6V4h14v2M12 4v16M9 20h6',
  MousePointer2: 'M5 4l6.5 16 2.3-6.2L20 11.5Z',
  Eraser: 'M7 20h12M5.5 13.5 13 6a2.12 2.12 0 0 1 3 0l3.5 3.5a2.12 2.12 0 0 1 0 3L12 20H7.5l-2-2a2.12 2.12 0 0 1 0-3ZM10 9l5.5 5.5',
  Hexagon: 'M12 3l7.5 4.33v8.66L12 20.33 4.5 16V7.33Z',
  AddShape: 'M17 10.5V7.25L10.5 3.5 4 7.25v7.5l6.5 3.75 2.5-1.44M17.5 13.5v7M14 17h7',
  Sticker: 'M15.5 3H5a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h14a2 2 0 0 0 2-2V8.5ZM14 3v4a2 2 0 0 0 2 2h4M9 11h.01M14 11h.01M9 15c.9 1 2 1.5 3 1.5s2.1-.5 3-1.5',
  Undo: 'M9 14 4 9l5-5M4 9h10.5a5.5 5.5 0 0 1 0 11H11',
  Trash: 'M4 7h16M9 7V4.5h6V7M6 7l1 13h10l1-13M10 11v5M14 11v5',
  More: 'M5 11.5a.5.5 0 1 0 0 1a.5.5 0 1 0 0-1ZM12 11.5a.5.5 0 1 0 0 1a.5.5 0 1 0 0-1ZM19 11.5a.5.5 0 1 0 0 1a.5.5 0 1 0 0-1Z',
  Close: 'M6 6l12 12M18 6 6 18',
  Plus: 'M12 5v14M5 12h14',
  Less: 'M5 12h14',
  Layers: 'M12 3 3 8l9 5 9-5ZM3 13l9 5 9-5',
  Replay: 'M3 12a9 9 0 1 0 3-6.7L3 8M3 3v5h5',
  Eye: 'M2 12s3.5-7 10-7 10 7 10 7-3.5 7-10 7S2 12 2 12ZM12 9a3 3 0 1 0 0 6a3 3 0 1 0 0-6Z',
  EyeOff: 'M9.9 9.9a3 3 0 1 0 4.2 4.2M10.7 5.1A10.4 10.4 0 0 1 12 5c6.5 0 10 7 10 7a13.2 13.2 0 0 1-1.7 2.7M6.6 6.6A13.5 13.5 0 0 0 2 12s3.5 7 10 7a9.7 9.7 0 0 0 5.4-1.6M2 2l20 20',
  Play: 'M7 4l13 8-13 8Z',
  Pause: 'M7 5v14M17 5v14',
};

export function drawIcon(name: string): SVGSVGElement {
  const svg = document.createElementNS(SVG_NS, 'svg');
  for (const [key, value] of Object.entries({
    viewBox: '0 0 24 24', width: '16', height: '16', fill: 'none', stroke: 'currentColor',
    'stroke-width': '1.5', 'stroke-linecap': 'round', 'stroke-linejoin': 'round', 'aria-hidden': 'true',
  })) svg.setAttribute(key, value);
  const path = document.createElementNS(SVG_NS, 'path');
  path.setAttribute('d', ICONS[name] ?? ICONS.Pencil!);
  svg.append(path);
  return svg;
}

type Kid = Node | string | null | undefined | false;
type Made<K extends keyof HTMLElementTagNameMap> = HTMLElementTagNameMap[K];
type Props = Record<string, unknown> & { data?: Record<string, string> };

/** An element, its class, what it is and does (`onclick`, `aria-label`, `data`, …), and what is in it. */
export function el<K extends keyof HTMLElementTagNameMap>(tag: K, className = '', props: Props = {}, ...kids: Kid[]): Made<K> {
  const made = document.createElement(tag);
  if (className) made.className = className;
  for (const [name, value] of Object.entries(props)) {
    if (value === undefined) continue;
    if (name === 'data') Object.assign(made.dataset, value);
    else if (name.startsWith('on')) made.addEventListener(name.slice(2), value as EventListener);
    else if (name.includes('-') || name === 'role' || name === 'list') made.setAttribute(name, String(value));
    else (made as unknown as Record<string, unknown>)[name] = value;
  }
  made.append(...kids.filter((kid): kid is Node | string => Boolean(kid)));
  return made;
}

/** A button with an icon. Its name is what a screen reader says, and what you read when you rest on it. */
export function iconButton(icon: string | Node, name: string, press: () => void, props: Props & { on?: boolean } = {}): HTMLButtonElement {
  const { on, ...more } = props;
  return el(
    'button',
    `sl-tool-btn${on ? ' is-active' : ''}`,
    { type: 'button', title: name, 'aria-label': name, ...(on === undefined ? {} : { 'aria-pressed': on }), onclick: press, ...more },
    typeof icon === 'string' ? drawIcon(icon) : icon,
  );
}

export function wordButton(words: string, press: () => void, props: Props & { on?: boolean; main?: boolean } = {}): HTMLButtonElement {
  const { on, main, ...more } = props;
  const look = `sl-action-btn${main ? ' is-primary' : ''}${on ? ' is-active' : ''}`;
  return el('button', look, { type: 'button', ...(on === undefined ? {} : { 'aria-pressed': on }), onclick: press, ...more }, words);
}

export function divider(): HTMLSpanElement {
  return el('span', 'sl-divider', { 'aria-hidden': 'true' });
}

/** The pointer as the pen's own tip: as thick as the line it draws, in its colour, with an edge that shows on anything. */
export function penPointer(colour: string, width: number): string {
  const size = Math.max(6, Math.min(120, width));
  const canvas = el('canvas', '', { width: (size + 6) * 2, height: (size + 6) * 2 });
  const draw = canvas.getContext('2d');
  if (!draw) return 'crosshair';
  const middle = size + 6;
  for (const [radius, fill] of [[size / 2 + 2, 'rgba(0, 0, 0, 0.35)'], [size / 2 + 1.5, 'white'], [size / 2, colour]] as const) {
    draw.beginPath();
    draw.arc(middle, middle, radius * 2, 0, Math.PI * 2);
    // Through a brush or an eraser you see what's under it.
    draw.globalCompositeOperation = 'destination-out';
    draw.fillStyle = 'black';
    draw.fill();
    draw.globalCompositeOperation = 'source-over';
    draw.fillStyle = fill;
    draw.fill();
  }
  return `-webkit-image-set(url("${canvas.toDataURL()}") 2x) ${middle / 2} ${middle / 2}, crosshair`;
}

const TO_THE_END = ['pointermove', 'pointerup', 'pointercancel'] as const;

/** Follows a press on `handle` until it is let go. `to` hears how far it went, and whether that was the end. */
export function onDrag(handle: HTMLElement, mayStart: (e: PointerEvent) => boolean, to: (dx: number, dy: number, isDone: boolean) => void): void {
  handle.addEventListener('pointerdown', (down) => {
    if (down.button || !mayStart(down)) return;
    down.preventDefault();
    down.stopPropagation();
    try {
      handle.setPointerCapture(down.pointerId);  // also over a page inside a card
    } catch {
      // A press that a test makes has no pointer to hold.
    }
    const follow = (e: PointerEvent) => {
      if (e.pointerId !== down.pointerId) return;
      const isDone = e.type !== 'pointermove';
      if (isDone) for (const kind of TO_THE_END) window.removeEventListener(kind, follow);
      to(e.clientX - down.clientX, e.clientY - down.clientY, isDone);
    };
    for (const kind of TO_THE_END) window.addEventListener(kind, follow);
  });
}

/** The page goes away under the hand, and no pointerup comes. Another window in front isn't that: the hand goes on. */
export function onInterruption(stop: () => void, signal?: AbortSignal): void {
  window.addEventListener('pagehide', stop, { signal });
  document.addEventListener('visibilitychange', () => { if (document.hidden) stop(); }, { signal });
}
