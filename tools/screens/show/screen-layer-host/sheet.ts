// tools/screens/show/screen-layer-host/sheet.ts
//
// Your own sheet, over the page an AI made from it. What you drew is on it. Your first line runs over it once more by itself, and
// where it went you see the page. You rub the rest free. The app lays it in the page's window (sheet.html), a browser over a frame.

import { brush, ear, goes, hand, slides } from './sounds/index.ts';
import { areaOf, follow, paper } from './brush.ts';
import type { Brush, Dab, Touch } from './brush.ts';
import { bigger, lay, pen, pressAll } from './ink.ts';
import { el, onInterruption } from './parts.ts';

export interface SheetShown {
  /** What you drew, as a picture on clear ground. */
  lines: string;
  /** Your first line. Everything in shares of the sheet: 0.5 across is its middle. `at`: thousandths of a second. */
  first: { touches: Touch[]; width: number } | null;
}

/** What rubs: a firm, dry brush. The first time only the bumps of the paper go, then all of it. */
const RUB: Brush = { cover: 1, grain: 0.72, edge: 0.4, hairs: 0.16, light: 0.35, thin: 0 };
const WHITE = [255, 255, 255] as const;
/** How wide it rubs, as a share of the sheet's shorter side, and how light a pointer is that nobody presses. */
const WIDE = 0.15;
const LIGHT = 0.16;
/** So much of it has to be open for the rest to slide off. */
const ENOUGH = 0.6;
/** The sheet in little squares, to know how much of it is open. */
const ACROSS = 48;
const DOWN = 30;

const isCalm = () => matchMedia('(prefers-reduced-motion: reduce)').matches;

export class Sheet {
  readonly root = el('div', 'sheet', { tabIndex: 0, role: 'button', 'aria-label': 'Your drawing. Return takes it off the page.', data: { testid: 'sheet' } });
  private picture = el('canvas');
  /** How many dots of the picture one point has. */
  private scale = 1;
  /** As it was before this rub, so that one rub doesn't open more the slower it goes. */
  private before: ImageData | null = null;
  private lines: HTMLImageElement | null = null;
  private first: SheetShown['first'] = null;
  private open = new Float32Array(ACROSS * DOWN);
  private rub: { touches: Touch[]; since: number; id: number; end: Dab[] } | null = null;
  private watching?: AbortController;
  private isGoing = false;
  private isRunning = false;

  constructor(private on: { open: (share: number) => void }) {
    this.root.append(this.picture);
    this.root.addEventListener('pointerdown', (e) => {
      if (e.button || this.isGoing || (this.rub && this.rub.id !== -1)) return;
      e.preventDefault();
      this.root.focus({ preventScroll: true });
      try {
        this.root.setPointerCapture(e.pointerId);
      } catch {
        // A press that a test makes has no pointer to hold.
      }
      this.begin(e, e.pointerId);
    });
    this.root.addEventListener('pointermove', (e) => {
      if (this.isGoing || this.isRunning) return;
      if (!this.rub) this.begin(e, -1);
      if (!this.rub) return;
      const isPressed = this.rub.id === e.pointerId;
      if (!isPressed && this.rub.id !== -1) return;
      const all = e.getCoalescedEvents?.() ?? [];
      this.touch((all.length > 0 ? all : [e]).map((one) => this.at(one, isPressed)));
    });
    const lift = (e: PointerEvent) => {
      if (this.rub && (this.rub.id === e.pointerId || this.rub.id === -1)) this.lift();
    };
    for (const kind of ['pointerup', 'pointercancel', 'pointerleave', 'lostpointercapture'] as const) this.root.addEventListener(kind, lift);
    this.root.addEventListener('keydown', (e) => {
      if (!['Enter', ' ', 'Escape'].includes(e.key)) return;
      e.preventDefault();
      this.slideOff();
    });
    new ResizeObserver(() => {
      if (this.share() === 0) this.whole();  // half rubbed it only gets bigger with the page
    }).observe(this.root);
  }

  /** The whole sheet lies there, with what you drew. */
  async show({ lines, first }: SheetShown): Promise<void> {
    this.first = first;
    void ear.ready(hand);
    const picture = new Image();
    picture.src = lines;
    await picture.decode().catch(() => undefined);
    this.lines = picture.naturalWidth > 0 ? picture : null;
    this.back();
    this.root.focus({ preventScroll: true });
  }

  /** It comes down over the page again, whole, for you or for somebody who should do it themselves. */
  cover(): void {
    this.back();
    void ear.ready(hand);
    ear.once(slides);
    if (!isCalm()) this.root.animate([{ translate: '0 -104%' }, { translate: '0 0' }], { duration: 320, easing: 'cubic-bezier(0.2, 0.8, 0.2, 1)' });
    this.root.focus({ preventScroll: true });
  }

  /** Your first line once more, by itself. Where it goes, the sheet is open. */
  async run(): Promise<void> {
    const { first } = this;
    if (!first || first.touches.length < 2 || this.isGoing || this.isRunning || this.share() > 0) return;
    this.isRunning = true;
    const { width, height } = this.size();
    const whole = Number(first.touches.at(-1)!.at ?? 0);
    const takes = isCalm() ? 0 : Math.min(1500, Math.max(650, whole));
    const all = first.touches.map((touch, index): Touch => ({
      x: touch.x * width, y: touch.y * height,
      at: (whole > 0 ? Number(touch.at ?? 0) / whole : index / (first.touches.length - 1)) * takes,
      press: 0.9,
    }));
    const wide = Math.max(first.width * width * 1.5, Math.min(width, height) * WIDE * 0.7);
    const rub = this.rub = { touches: [all[0]!], since: performance.now(), id: -2, end: [] };
    if (takes) ear.down(brush, { ...all[0]!, width: wide });
    await new Promise<void>((done) => {
      let next = 1;
      const step = () => {
        if (this.rub !== rub) return done();
        const now = performance.now() - rub.since;
        const news: Touch[] = [];
        while (next < all.length && Number(all[next]!.at) <= now) news.push(all[next++]!);
        if (news.length > 0) this.touch(news, wide);
        if (next < all.length) requestAnimationFrame(step);
        else done();
      };
      step();
    });
    this.isRunning = false;
    if (this.rub === rub) this.lift();
  }

  /** What is left of it slides down, and the page is there. */
  slideOff(): void {
    if (this.isGoing) return;
    this.isGoing = true;
    this.stop();
    ear.putAway();
    ear.once(goes);
    const from = this.share();
    const gone = () => {
      this.root.hidden = true;
      this.on.open(1);
    };
    if (isCalm()) return gone();
    const began = performance.now();
    const louder = () => {
      const share = (performance.now() - began) / 520;
      if (share >= 1 || !this.isGoing) return;
      this.on.open(from + (1 - from) * share);
      requestAnimationFrame(louder);
    };
    louder();
    this.root.animate([{ translate: '0 0', rotate: '0deg' }, { translate: '0 108%', rotate: '2deg' }], { duration: 520, easing: 'cubic-bezier(0.5, 0, 0.9, 0.5)', fill: 'forwards' })
      .finished.then(gone, gone);
  }

  /** How much of it is open, from 0 to 1. */
  share(): number {
    return this.open.reduce((sum, one) => sum + one, 0) / this.open.length;
  }

  private back(): void {
    this.stop();
    this.root.getAnimations().forEach((one) => one.cancel());
    this.isGoing = this.isRunning = false;
    this.open.fill(0);
    this.root.hidden = false;
    this.whole();
    this.on.open(0);
  }

  /** In the points it was painted for. A half rubbed sheet is only stretched when its window changes, and your hand has to go with it. */
  private size(): { width: number; height: number } {
    return { width: this.picture.width / this.scale, height: this.picture.height / this.scale };
  }

  /** The paper and what you drew on it, whole. */
  private whole(): void {
    const scale = devicePixelRatio || 1;
    const [across, down] = [Math.round(this.root.clientWidth * scale), Math.round(this.root.clientHeight * scale)];
    if (across === 0 || down === 0) return;
    this.scale = scale;
    Object.assign(this.picture, { width: across, height: down });
    const draw = pen(this.picture);
    layPaper(draw, across, down, scale);
    if (this.lines) draw.drawImage(this.lines, 0, 0, across, down);
    this.keep();
  }

  private keep(): void {
    if (this.picture.width > 0) this.before = pen(this.picture).getImageData(0, 0, this.picture.width, this.picture.height);
  }

  private at(e: PointerEvent, isPressed: boolean): Touch {
    const box = this.root.getBoundingClientRect();
    const { width, height } = this.size();
    return { x: ((e.clientX - box.left) * width) / box.width, y: ((e.clientY - box.top) * height) / box.height, at: e.timeStamp - this.rub!.since, ...(isPressed ? {} : { press: LIGHT }) };
  }

  private begin(e: PointerEvent, id: number): void {
    if (this.rub) this.lift();
    this.rub = { touches: [], since: e.timeStamp, id, end: [] };
    this.watching = new AbortController();
    onInterruption(() => this.lift(), this.watching.signal);
    const point = this.at(e, id !== -1);
    ear.down(hand, point);
    this.touch([point]);
  }

  private touch(news: Touch[], wide = Math.max(36, Math.min(this.size().width, this.size().height) * WIDE)): void {
    const { rub, picture, before, scale } = this;
    if (!rub || !before || picture.width === 0) return;
    ear.move(news);
    rub.touches.push(...news);
    const within = { left: 0, top: 0, width: picture.width, height: picture.height };
    // The whole rub so far, from how it was before: what you go over twice in one go doesn't open twice.
    const dabs = bigger(follow(rub.touches, wide, RUB, 'down').dabs, scale);
    // Where its end was a moment ago, it may not be any more: a hand that turns back cuts the corner.
    const area = areaOf([...dabs, ...rub.end], within);
    if (!area) return;
    rub.end = dabs.slice(-4);
    pressAll(area, dabs, RUB, scale);
    lay(pen(picture), area, WHITE, RUB, scale, within, { rubs: true, over: before });
    this.count(dabs.slice(-news.length * 4 - 4));
    // A long rub is kept now and then, or every step of it would take longer than the one before.
    if (rub.touches.length > 60 && rub.id !== -2) {
      this.keep();
      rub.touches.splice(0, rub.touches.length - 3);
    }
    this.on.open(Math.min(0.99, this.share()));
    if (this.share() >= ENOUGH) this.slideOff();
  }

  stop(): void {
    this.watching?.abort();
    if (this.rub) ear.lift();
    this.rub = null;
  }

  private lift(): void {
    this.stop();
    this.keep();
  }

  /** Which squares are open now. A light touch opens a little. */
  private count(dabs: ReturnType<typeof bigger>): void {
    const [wide, high] = [this.picture.width / ACROSS, this.picture.height / DOWN];
    for (const { x, y, half, touch } of dabs) {
      const reach = half * 0.8;
      for (let row = Math.max(0, Math.floor((y - reach) / high)); row <= Math.min(DOWN - 1, Math.floor((y + reach) / high)); row += 1) {
        for (let column = Math.max(0, Math.floor((x - reach) / wide)); column <= Math.min(ACROSS - 1, Math.floor((x + reach) / wide)); column += 1) {
          if (Math.hypot((column + 0.5) * wide - x, (row + 0.5) * high - y) > reach + wide / 2) continue;
          const at = row * ACROSS + column;
          this.open[at] = Math.max(this.open[at]!, touch > 0.4 ? 1 : touch * 0.5);
        }
      }
    }
  }
}

/** A sheet of paper: warm white, with its bumps, and a hint of what lies under it. */
export function layPaper(draw: CanvasRenderingContext2D, width: number, height: number, scale: number, shows = 0.955): void {
  draw.clearRect(0, 0, width, height);
  draw.globalAlpha = shows;
  draw.fillStyle = '#fffdf8';
  draw.fillRect(0, 0, width, height);
  draw.globalAlpha = 1;
  const bumps = paper();
  const side = Math.sqrt(bumps.length);
  const tile = el('canvas', '', { width: side, height: side });
  const dots = new ImageData(side, side);
  bumps.forEach((bump, at) => dots.data.set([120, 98, 70, Math.round((255 - bump) * 0.055)], at * 4));
  tile.getContext('2d')!.putImageData(dots, 0, 0);
  const pattern = draw.createPattern(tile, 'repeat')!;
  pattern.setTransform(new DOMMatrix().scale(scale / 2));
  draw.fillStyle = pattern;
  draw.fillRect(0, 0, width, height);
}
