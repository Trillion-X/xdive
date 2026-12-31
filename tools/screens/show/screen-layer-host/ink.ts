// tools/screens/show/screen-layer-host/ink.ts
//
// Everything drawn with a brush, on one canvas over the screen. A line that is done is painted once and stays. When one goes, moves
// or comes back, only its place is painted again. The line under your hand has a canvas of its own until you lift it.

import { areaOf, colourIn, follow, press } from './brush.ts';
import type { Area, Brush, Colour, Dab, Touch } from './brush.ts';
import { el } from './parts.ts';

/** One line of a brush. */
export interface Stroke {
  /** Another one as soon as it looks different. */
  key: string;
  scale?: number;
  angle?: number;
  offset?: [number,number];
  cuts?: Stroke[];
  /** The ways of the brush: one for a line, and one more for the head of an arrow. */
  ways: ReadonlyArray<readonly Touch[]>;
  width: number;
  brush: Brush;
  colour: Colour;
  isClosed: boolean;
  /** An eraser: it takes away what was painted before it. */
  rubs: boolean;
  /** How much of it shows, from 0 to 1: it is fading, or its layer is. */
  shows: number;
}

/** The part of the world a canvas shows, in points, and how many of its dots one point has. */
export interface View {
  left: number;
  top: number;
  width: number;
  height: number;
  scale: number;
}

type Place = Pick<Area, 'left' | 'top' | 'width' | 'height'>;

const meets = (a: Place, b: Place) => a.left < b.left + b.width && b.left < a.left + a.width && a.top < b.top + b.height && b.top < a.top + a.height;

/** Both, and what lies between them. */
function around(a: Place, b: Place): Place {
  const [left, top] = [Math.min(a.left, b.left), Math.min(a.top, b.top)];
  return { left, top, width: Math.max(a.left + a.width, b.left + b.width) - left, height: Math.max(a.top + a.height, b.top + b.height) - top };
}

function inside(place: Place, within: Place): Place {
  const [left, top] = [Math.max(place.left, within.left), Math.max(place.top, within.top)];
  return {
    left, top,
    width: Math.max(0, Math.min(place.left + place.width, within.left + within.width) - left),
    height: Math.max(0, Math.min(place.top + place.height, within.top + within.height) - top),
  };
}

/** In dots, counted from the middle of the world, so the grain of the paper lies still wherever the canvas is. */
export function inDots({ left, top, width, height, scale }: View): Place {
  return {
    left: Math.round(left * scale), top: Math.round(top * scale),
    width: Math.max(1, Math.round(width * scale)), height: Math.max(1, Math.round(height * scale)),
  };
}

function placeOf(stroke: Stroke, scale: number): Place {
  let [left, top, right, bottom] = [Infinity, Infinity, -Infinity, -Infinity];
  for (const way of stroke.ways) {
    for (const { x, y } of way) {
      [left, top, right, bottom] = [Math.min(left, x), Math.min(top, y), Math.max(right, x), Math.max(bottom, y)];
    }
  }
  const more = stroke.width / 2 + 2;
  [left, top] = [Math.floor((left - more) * scale), Math.floor((top - more) * scale)];
  return { left, top, width: Math.ceil((right + more) * scale) - left, height: Math.ceil((bottom + more) * scale) - top };
}

export const bigger = (dabs: readonly Dab[], scale: number): Dab[] =>
  dabs.map(({ x, y, half, touch, way }) => ({ x: x * scale, y: y * scale, half: half * scale, touch, way: way * scale }));

export function pressAll(area: Area, dabs: readonly Dab[], brush: Brush, scale: number): void {
  if (dabs.length === 1) press(area, dabs[0]!, dabs[0]!, brush, scale);
  for (let index = 1; index < dabs.length; index += 1) press(area, dabs[index - 1]!, dabs[index]!, brush, scale);
}

/** To paint on. What is there is read each time, so it's kept where that is quick. */
export const pen = (canvas: HTMLCanvasElement): CanvasRenderingContext2D => canvas.getContext('2d', { willReadFrequently: true })!;

/** A part of a picture, as a picture of its own. */
function cut(from: ImageData, left: number, top: number, { width, height }: Place): ImageData {
  const part = new ImageData(width, height);
  for (let y = 0; y < height; y += 1) {
    const at = ((y + top) * from.width + left) * 4;
    part.data.set(from.data.subarray(at, at + width * 4), y * width * 4);
  }
  return part;
}

/**
 * Lays what was touched on a picture, in its colour, or takes it away there. `over`: what the picture was before.
 * The colours are mixed here: Safari draws late, and when lines come in a row from one canvas, it draws the last one for all of them.
 */
export function lay(into: CanvasRenderingContext2D, area: Area, colour: Colour, brush: Brush, scale: number, within: Place, { rubs, shows = 1, over, offset, cuts, scale:size, angle }: { scale?:number; angle?:number; offset?: Stroke["offset"]; cuts?: Stroke[]; rubs?: boolean; shows?: number; over?: ImageData | null } = {}): void {
  const [left, top] = [area.left - within.left, area.top - within.top];
  const there = over ? cut(over, left, top, area) : into.getImageData(left, top, area.width, area.height);
  const { data } = there;
  const news = new Uint8ClampedArray(data.length);
  const paper = offset ? {...area, left:area.left-offset[0]*scale, top:area.top-offset[1]*scale} : area;
  colourIn(paper, colour, brush, scale*(size ?? 1), news, null, angle);
  for (const cut of cuts ?? []) {
    if (!meets(area,placeOf(cut,scale))) continue;
    const mask = {...area, touched:new Uint8Array(area.touched.length)};
    for (const way of cut.ways) pressAll(mask,bigger(follow(way,cut.width,cut.brush,'closed').dabs,scale),cut.brush,scale);
    const pixels = new Uint8ClampedArray(data.length);
    const [dx,dy] = cut.offset ?? [0,0];
    colourIn({...mask,left:mask.left-dx*scale,top:mask.top-dy*scale},cut.colour,cut.brush,scale,pixels);
    for (let i=3;i<news.length;i+=4) news[i] = news[i]! * (1-pixels[i]! / 255);
  }
  for (let at = 3; at < data.length; at += 4) {
    if (news[at] === 0) continue;
    const more = (news[at]! / 255) * shows;
    const stays = (data[at]! / 255) * (1 - more);
    data[at] = (rubs ? stays : more + stays) * 255;
    if (rubs) continue;
    for (let one = at - 3; one < at; one += 1) data[one] = (news[one]! * more + data[one]! * stays) / (more + stays);
  }
  into.putImageData(there, left, top);
}

/** Paints a line. `within`: what the picture shows, in dots. `only`: nothing outside this. */
export function paint(into: CanvasRenderingContext2D, stroke: Stroke, scale: number, within: Place, only: Place = within): void {
  const ways = stroke.ways.map((touches) => bigger(follow(touches, stroke.width, stroke.brush, stroke.isClosed ? 'closed' : 'lifted').dabs, scale));
  const area = areaOf(ways.flat(), only);
  if (!area) return;
  for (const dabs of ways) pressAll(area, dabs, stroke.brush, scale);
  lay(into, area, stroke.colour, stroke.brush, scale, within, stroke);
}

/** How long it paints before the page may do something else, in thousandths of a second. */
const TURN = 10;

export class Ink {
  /** Both canvases, to stand between the things and the words. */
  readonly root = el('div', 'sl-ink', { 'aria-hidden': 'true' });
  private still = el('canvas');
  private live = el('canvas');
  private view: View | null = null;
  private painted: readonly Stroke[] = [];
  private jobs: Array<() => void> = [];
  private isWaiting = false;
  /** The line under your hand: what was touched, how much of it stays, and its end, which may still change. */
  private hand: { area: Area; settled: number; end: Area | null; place: Place } | null = null;
  /** Where the eraser under your hand took paint so far. */
  private bare: Place | null = null;

  constructor() {
    this.root.append(this.still, this.live);
  }

  /** Which part of the world to show. Another one, or another size: everything is painted again. */
  look(view: View): void {
    const was = this.view;
    if (was && (['left', 'top', 'width', 'height', 'scale'] as const).every((side) => was[side] === view[side])) return;
    this.view = view;
    Object.assign(this.root.style, { left: `${view.left}px`, top: `${view.top}px`, width: `${view.width}px`, height: `${view.height}px` });
    const strokes = this.painted;
    [this.painted, this.jobs] = [[], []];
    this.clear(this.still);
    this.lifted();
    this.show(strokes);
  }

  /** These lines, in this order, and no others. */
  show(strokes: readonly Stroke[]): void {
    const { view, painted } = this;
    this.painted = strokes;
    if (!view) return;
    let same = 0;
    while (same < painted.length && same < strokes.length && painted[same]!.key === strokes[same]!.key) same += 1;
    if (same === painted.length && same === strokes.length) return;
    if (strokes.slice(same).some((stroke) => stroke.rubs)) this.bare = null;  // it's rubbed out for good
    if (strokes.length === 0) {
      this.jobs = [() => this.clear(this.still)];
      this.work();
      return;
    }
    const within = inDots(view);
    const canvas = this.sized(this.still, within);
    const { scale } = view;
    if (same === painted.length) {
      for (const stroke of strokes.slice(same)) this.jobs.push(() => paint(canvas, stroke, scale, within));
      this.work();
      return;
    }
    const [before, after] = [new Set(painted.map((one) => one.key)), new Set(strokes.map((one) => one.key))];
    let changed = [...painted.filter((one) => !after.has(one.key)), ...strokes.filter((one) => !before.has(one.key))];
    if (changed.length === 0) changed = [...painted.slice(same)];  // only the order is another one
    const places: Place[] = [];
    for (const stroke of changed) {
      let place = placeOf(stroke, scale);
      for (let index = places.length - 1; index >= 0; index -= 1) {
        if (meets(place, places[index]!)) place = around(place, places.splice(index, 1)[0]!);
      }
      places.push(place);
    }
    for (const place of places) this.again(place, view);
    this.work();
  }

  /** Exchange the paint underneath and the lifted picture in one frame. Each keeps the rubs above its lines. */
  separate(strokes: Stroke[], picked: Set<Stroke>, layer: HTMLElement) {
    const view = this.view;
    this.show(picked.size ? strokes.filter(s => !picked.has(s)) : strokes);
    while (this.jobs.length) this.jobs.shift()!();
    if (!view || !picked.size) return;
    const {scale} = view;
    // The same picture crosses the seam. Include paint just beyond this display too.
    const whole = [...picked].map(s => placeOf(s,scale)).reduce(around);
    const bounds = whole.width*whole.height <= 16777216 && Math.max(whole.width,whole.height)<=16384
      ? whole : inside(whole,inDots(view));
    if (!bounds.width || !bounds.height) return;
    const canvas = el('canvas','',{width:bounds.width,height:bounds.height});
    const ctx = pen(canvas);
    Object.assign(canvas.style,{position:'absolute',left:bounds.left/scale+'px',top:bounds.top/scale+'px',
      width:bounds.width/scale+'px',height:bounds.height/scale+'px'});
    for (const stroke of strokes) if (picked.has(stroke)) {
      paint(ctx,stroke,scale,bounds);
    }
    layer.prepend(canvas);
    const picture = el('canvas','',{width:bounds.width,height:bounds.height});
    picture.getContext('2d')!.drawImage(canvas,0,0);
    const ways = [...picked].flatMap(s => s.ways.map(way => {
      const path = new Path2D();
      let length = 0;
      for (const [i,p] of way.entries()) {
        const last = way[i-1] ?? p;
        length += Math.hypot(p.x-last.x,p.y-last.y);
        path.lineTo(p.x,p.y);
      }
      return {path,length,width:s.width+4};
    }));
    return (part: number) => {
      ctx.clearRect(0,0,canvas.width,canvas.height);
      ctx.save();
      ctx.setTransform(scale,0,0,scale,-bounds.left,-bounds.top);
      ctx.lineCap = ctx.lineJoin = 'round';
      for (const {path,length,width} of ways) {
        ctx.lineWidth = width;
        ctx.setLineDash([part*length,length+1]);
        ctx.stroke(path);
      }
      ctx.restore();
      ctx.globalCompositeOperation = 'source-in';
      ctx.drawImage(picture,0,0);
      ctx.globalCompositeOperation = 'source-over';
    };
  }

  /** Paints one place anew, with every line that comes through it. */
  private again(place: Place, view: View): void {
    const [within, { scale }] = [inDots(view), view];
    const canvas = this.sized(this.still, within);
    const only = inside(place, within);
    if (only.width === 0 || only.height === 0) return;
    this.jobs.push(() => canvas.clearRect(only.left - within.left, only.top - within.top, only.width, only.height));
    for (const stroke of this.painted) {
      if (meets(placeOf(stroke, scale), only)) this.jobs.push(() => paint(canvas, stroke, scale, within, only));
    }
  }

  /** The line under your hand. `grows`: it only got longer since the last time. */
  under(stroke: Stroke, grows: boolean): void {
    const { view } = this;
    if (!view) return;
    const { scale } = view;
    const within = inDots(view);
    const followed = stroke.ways.map((touches) => follow(touches, stroke.width, stroke.brush, stroke.isClosed ? 'closed' : 'down'));
    if (stroke.rubs) {
      // It takes from the picture itself, piece by piece. When you lift it, it's a line like the others.
      const dabs = bigger(followed[0]!.dabs, scale).slice(Math.max(0, (this.hand?.settled ?? 0) - 1));
      const area = areaOf(dabs, within);
      if (!area) return;
      pressAll(area, dabs, stroke.brush, scale);
      if (this.still.width > 0) lay(pen(this.still), area, stroke.colour, stroke.brush, scale, within, stroke);
      this.hand = { area, settled: followed[0]!.dabs.length, end: null, place: area };
      this.bare = this.bare ? around(this.bare, area) : area;
      return;
    }
    const canvas = this.sized(this.live, within);
    let { hand } = this;
    if (!grows) {
      if (hand) canvas.clearRect(hand.place.left - within.left, hand.place.top - within.top, hand.place.width, hand.place.height);
      const ways = followed.map(({ dabs }) => bigger(dabs, scale));
      const area = areaOf(ways.flat(), within);
      if (!area) return;
      for (const dabs of ways) pressAll(area, dabs, stroke.brush, scale);
      this.colour(canvas, area, area, null, stroke, within, scale);
      this.hand = { area, settled: 0, end: null, place: area };
      return;
    }
    const dabs = bigger(followed[0]!.dabs, scale);
    const { settled } = followed[0]!;
    hand ??= { area: { ...within, touched: new Uint8Array(within.width * within.height) }, settled: 0, end: null, place: within };
    const news = dabs.slice(Math.max(0, hand.settled - 1), settled);
    if (hand.settled < settled) pressAll(hand.area, news, stroke.brush, scale);
    const last = dabs.slice(Math.max(0, settled - 1));
    const end = areaOf(last, within);
    if (end) pressAll(end, last, stroke.brush, scale);
    const touched = [areaOf(news, within), hand.end, end].filter((one): one is Area => Boolean(one));
    if (touched.length > 0) this.colour(canvas, hand.area, touched.reduce<Place>(around, touched[0]!), end, stroke, within, scale);
    this.hand = { ...hand, settled, end };
  }

  /** You lifted the brush. The line under your hand goes as soon as it is painted with the others. A rub that wasn't finished gives the paint back. */
  lifted(): void {
    const { bare, view } = this;
    [this.hand, this.bare] = [null, null];
    if (bare && view && this.painted.length > 0) {
      this.again(bare, view);
      this.work();
    }
    if (this.live.width === 0) return;
    const gone = this.live;
    this.live = el('canvas');
    this.root.append(this.live);
    this.jobs.push(() => {
      this.clear(gone);
      gone.remove();
    });
    this.work();
  }

  /** One place of the line under your hand, in its colour. */
  private colour(canvas: CanvasRenderingContext2D, all: Area, place: Place, end: Area | null, stroke: Stroke, within: Place, scale: number): void {
    const part: Area = all === place ? all : { ...place, touched: new Uint8Array(place.width * place.height) };
    if (part !== all) {
      for (let y = 0; y < place.height; y += 1) {
        const from = (y + place.top - all.top) * all.width + place.left - all.left;
        part.touched.set(all.touched.subarray(from, from + place.width), y * place.width);
      }
    }
    const picture = new ImageData(place.width, place.height);
    colourIn(part, stroke.colour, stroke.brush, scale, picture.data, end);
    canvas.putImageData(picture, place.left - within.left, place.top - within.top);
    this.live.style.opacity = String(stroke.shows);
  }

  private sized(canvas: HTMLCanvasElement, { width, height }: Place): CanvasRenderingContext2D {
    if (canvas.width !== width) canvas.width = width;
    if (canvas.height !== height) canvas.height = height;
    return canvas === this.still ? pen(canvas) : canvas.getContext('2d')!;
  }

  /** An empty canvas takes no memory. */
  private clear(canvas: HTMLCanvasElement): void {
    if (canvas.width > 0) canvas.width = 0;
    if (canvas.height > 0) canvas.height = 0;
  }

  /** One after another. After a while the page gets a turn, so a full screen comes back without standing still. */
  private work(): void {
    if (this.isWaiting) return;
    const until = performance.now() + TURN;
    while (this.jobs.length > 0) {
      this.jobs.shift()!();
      if (performance.now() < until || this.jobs.length === 0) continue;
      this.isWaiting = true;
      const goOn = () => {
        this.isWaiting = false;
        this.work();
      };
      // Nobody sees it now, so there is no next picture to wait for. It's done when somebody looks.
      if (document.hidden) setTimeout(goOn);
      else requestAnimationFrame(goOn);
      return;
    }
  }
}
