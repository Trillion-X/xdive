import type { MarkMaterialPath as Path } from '../../../addressed-marks/read-data/addressed-marks.ts';
import type { CanvasCamera } from '../../../graph-canvas/show/types.ts';
import { el, iconButton, wordButton } from './parts.ts';
import type { Ink, Stroke } from './ink.ts';
import type { Box } from './types.ts';
import { cut, inPaintOrder, penOf } from './ribbon.ts';
import { areaShare } from './pen.ts';

type Point = readonly number[];
export type Line = { path: Path; box: Box; group: SVGGElement; stroke: Stroke | null };
type Place = { x: number; y: number; width: number; height: number };

function gap([x,y,w,h]: Box, [a,b,c,d]: Box) {
  return Math.hypot(Math.max(0, x-a-c, a-x-w), Math.max(0, y-b-d, b-y-h));
}

function distance([x=0,y=0]: Point, [a=0,b=0]: Point, [c=0,d=0]: Point) {
  const u = c-a, v = d-b;
  const share = Math.max(0, Math.min(1, ((x-a)*u + (y-b)*v) / (u*u + v*v || 1)));
  return Math.hypot(x-a-u*share, y-b-v*share);
}

export function awayFrom({ points, closed }: Path['coordinateSet'], x: number, y: number) {
  let least = Infinity;
  for (const [i,p] of points.entries()) {
    const next = points[i+1] ?? (closed ? points[0] : p);
    least = Math.min(least, distance([x,y], p.values, next!.values));
  }
  return least;
}

function edges({path,box:[x,y,w,h]}: Line) {
  if (path.text) return [[x,y],[x+w,y],[x+w,y+h],[x,y+h],[x,y]];
  const {points,closed} = path.coordinateSet;
  const way = points.map(p => p.values);
  if (closed || way.length === 1) way.push(way[0]!);
  return way;
}

function crosses(a: Point, b: Point, c: Point, d: Point) {
  const side = ([x=0,y=0]: Point,[u=0,v=0]: Point,[p=0,q=0]: Point) => (u-x)*(q-y)-(v-y)*(p-x);
  return side(a,b,c)*side(a,b,d) < 0 && side(c,d,a)*side(c,d,b) < 0;
}

function near(first: Line, second: Line, reach: number) {
  const a = first.path, b = second.path;
  // A cover hides something from friends. Nothing else takes it along.
  if (a.operation.raw.cover || b.operation.raw.cover) return a.operation.id === b.operation.id;
  if (a.operation.id === b.operation.id || a.group && a.group === b.group) return true;
  if (a.madeBy !== b.madeBy || gap(first.box,second.box) > reach) return false;
  const elapsed = Date.parse(a.operation.createdAt ?? '') - Date.parse(b.operation.createdAt ?? '');
  if (!(Math.abs(elapsed) <= 60000)) return false;
  const one = edges(first), two = edges(second);
  for (let i = 1; i < one.length; i++) {
    const p = one[i-1]!, q = one[i]!;
    for (let j = 1; j < two.length; j++) {
      const r = two[j-1]!, s = two[j]!;
      if (crosses(p,q,r,s) || distance(p,r,s) <= reach || distance(q,r,s) <= reach ||
          distance(r,p,q) <= reach || distance(s,p,q) <= reach) return true;
    }
  }
  return false;
}

// The brush grows with the picture. A thin line stays the same width on screen.
function halfWidth({path,stroke,group}: Line, zoom: number) {
  const pen=penOf(group);
  if (pen) return pen.half*zoom;
  return path.text ? 0 : stroke ? stroke.width*zoom/2 : (path.style?.strokeWidth ?? 3)/2;
}

/** Keep distant drawings apart. When the screen is full, join the closest boxes first. */
function places(lines: Line[], {pan_x,pan_y,zoom}: CanvasCamera): Place[] {
  const boxes: Place[] = [];
  for (const line of lines) {
    const [x,y,w,h] = line.box;
    const pad = 12 + halfWidth(line,zoom);
    let left = x*zoom+pan_x-pad, top = y*zoom+pan_y-pad;
    let right = left+w*zoom+pad*2, bottom = top+h*zoom+pad*2;
    if (right < 0 || bottom < 0 || left > innerWidth || top > innerHeight) continue;
    let closest = 0, least = Infinity;
    for (let i = boxes.length-1; i >= 0; i--) {
      const b = boxes[i]!;
      const dx = Math.max(0,b.x-right,left-b.x-b.width), dy = Math.max(0,b.y-bottom,top-b.y-b.height);
      if (dx || dy) {
        if (dx*dx+dy*dy < least) { closest = i; least = dx*dx+dy*dy }
        continue;
      }
      boxes.splice(i,1);
      left = Math.min(left,b.x); top = Math.min(top,b.y);
      right = Math.max(right,b.x+b.width); bottom = Math.max(bottom,b.y+b.height);
    }
    if (boxes.length === 40) {
      const b = boxes.splice(closest,1)[0]!;
      left = Math.min(left,b.x); top = Math.min(top,b.y);
      right = Math.max(right,b.x+b.width); bottom = Math.max(bottom,b.y+b.height);
    }
    boxes.push({x:left,y:top,width:right-left,height:bottom-top});
  }
  return boxes;
}

/** Only the bit already drawn can be pointed at. */
function visible(line: Line) {
  const set=line.path.coordinateSet;
  const length=penOf(line.group)?.shown ?? parseFloat(line.group.getAttribute('stroke-dasharray') ?? '');
  if (!Number.isFinite(length)) return set;
  return {...set, points:cut(set.points,length), closed:false};
}

function buttonPlace(line: Line, lines: Line[], x: number, y: number, {zoom,pan_x,pan_y}: CanvasCamera) {
  const [a,b,w,h] = line.box;
  const pad = 10 + halfWidth(line,zoom);
  const left = a*zoom+pan_x-pad-28, right = (a+w)*zoom+pan_x+pad;
  const top = b*zoom+pan_y-pad-28, bottom = (b+h)*zoom+pan_y+pad;
  // The arrow hangs down to the right of its tip.
  const clear = x+20;
  // A long slant leaves room by the pointer. Keep the middle of a ring clear.
  const set = line.path.coordinateSet;
  const start = set.points[0]?.values, end = set.points.at(-1)?.values;
  const ring = set.closed || (start && end && Math.hypot(start[0]!-end[0]!,start[1]!-end[1]!) < Math.max(w,h)/4);
  const options = [[x+10,top],[right,y-38],[left,y-38],[clear,bottom],
    [x-38,top],[Math.max(right,clear),y+10],[left,y+10],[x-38,bottom]] as [number,number][];
  if (!ring && !line.path.text && w*zoom>60 && h*zoom>60) {
    for (const dx of [1,-1]) for (const dy of [-1,1]) {
      const u = dx+dy > 1 ? clear+14 : x+dx*(14+pad), v = y+dy*(14+pad);
      if (awayFrom(set,(u-pan_x)/zoom,(v-pan_y)/zoom)*zoom >= pad+14) options.push([u-14,v-14]);
    }
  }
  const fits = options.filter(([u,v]) => u >= 0 && v >= 0 && u+28 <= innerWidth && v+28 <= innerHeight);
  const score = ([u,v]: [number,number]) => Math.hypot(u+14-x,v+14-y) + (u<x ? 6 : 0) + (v>y ? 6 : 0);
  const cards=lines.filter(l=>l.path.text?.box || l.path.text?.step);
  const free=fits.filter(([u,v]) => cards.every(({box:[a,b,w,h]}) =>
    u+28<=a*zoom+pan_x || u>=(a+w)*zoom+pan_x || v+28<=b*zoom+pan_y-2 || v>=(b+h)*zoom+pan_y));
  return (free.length ? free : fits).sort((a,b) => score(a)-score(b))[0] ?? [x+10,y-38] as [number,number];
}

const reduced = () => matchMedia('(prefers-reduced-motion: reduce)').matches;

const over = (node: Element, x: number, y: number) => {
  const r = node.getBoundingClientRect();
  return x >= r.left && x <= r.right && y >= r.top && y <= r.bottom;
};

/** All lines run back from their end to their beginning, and words fade. */
function unwind(lift: HTMLElement, wipe?: (part: number) => void) {
  const groups=Array.from(lift.querySelectorAll<SVGGElement>('[data-mark-ref]'));
  const pens=groups.flatMap(group=>penOf(group) ?? []);
  const paths = groups.filter(group=>!penOf(group)).flatMap(group=>Array.from(group.querySelectorAll('path'), p => {
    const len = p.getTotalLength();
    return {p,len,drawn:parseFloat(p.parentElement?.getAttribute('stroke-dasharray') ?? '') || len};
  }));
  const words = lift.querySelectorAll('text, rect, [data-mark-ref] > path[stroke][fill]:not([fill="none"])');
  const start = performance.now();
  const step = (now: number) => {
    const part = 1-(now-start)/240;
    if (part <= 0) lift.remove();
    if (!lift.isConnected) return;
    for (const pen of pens) pen.draw(Math.min(1,part)*pen.shown);
    for (const {p,len,drawn} of paths) p.style.strokeDasharray = (Math.min(1,part)*drawn)+' '+(len+1);
    words.forEach(node => node.setAttribute('opacity',String(Math.min(1,part))));
    wipe?.(Math.min(1,part));
    requestAnimationFrame(step);
  };
  requestAnimationFrame(step);
}

interface Editor {
  ink: Ink;
  world: HTMLElement;
  viewport: HTMLElement;
  camera(): CanvasCamera;
  report(boxes: Place[], buttons: Place[], focused: boolean): void;
  remove(paths: Path[]): () => void;
  name(path: Path): string | undefined;
}

/** The hand at rest. It holds the lines themselves, so a moving target never leaves a copy behind. */
export class DrawingHand {
  private lines: Line[] = [];
  private strokes: Stroke[] = [];
  private boxes: Place[] = [];
  private known = new Map<string, Set<string>>();
  private offer = el('div','sl-ink-offer');
  private controls = el('div','sl-ink-actions',{},this.offer);
  private close?: HTMLButtonElement;
  private waiting = 0;
  private resting?: [number,number];
  private leaving = 0;
  private ending = 0;
  private until = 0;
  private held?: { ref: string; refs: Set<string>; x: number; y: number };
  private lift?: HTMLDivElement;
  private wipe?: (part: number) => void;
  private returns = new Map<SVGGElement,Comment>();
  private previous = '';

  constructor(private editor: Editor) {
    editor.viewport.append(this.controls);
    this.controls.addEventListener('focusin',() => this.report());
    this.controls.addEventListener('focusout',() => this.report());
  }

  private report() {
    const buttons = Array.from(this.controls.querySelectorAll('button'), b => b.getBoundingClientRect().toJSON());
    const focused = this.controls.contains(document.activeElement);
    const signature = JSON.stringify([this.boxes,buttons,focused]);
    if (signature !== this.previous) {
      this.previous = signature;
      this.editor.report(this.boxes,buttons,focused);
    }
  }

  moved() {
    if (!this.lines.length) return;
    this.known.clear();
    this.boxes = places(this.lines,this.editor.camera());
    this.drop();
  }

  update(lines: Line[], strokes: Stroke[]) {
    this.returns.clear();
    this.lines = lines;
    if (!lines.length) this.forget();
    this.strokes = strokes;
    this.known.clear();
    this.boxes = places(lines,this.editor.camera());
    if (this.held) {
      const line = lines.find(l => l.path.ref === this.held!.ref);
      if (!line || !this.hit(this.held.x,this.held.y,8,this.held.refs)) {
        this.drop();
      } else {
        this.held.refs = this.together(line);
        this.raise(this.held.refs);
      }
    }
    if (!this.held) this.editor.ink.show(strokes);
    this.progress();
    this.report();
  }

  hit(x: number, y: number, radius: number, only?: Set<string>) {
    const {zoom,pan_x,pan_y} = this.editor.camera();
    const px = (x-pan_x)/zoom, py = (y-pan_y)/zoom;
    let best = radius/zoom, found: Line | undefined;
    for (const line of this.lines) {
      const {path,box,group} = line;
      if (only && !only.has(path.ref) || group.style.opacity === '0') continue;
      const half = halfWidth(line,zoom)/zoom;
      const share = areaShare(path);
      const outside = gap(share < 1 ? [box[0],box[1],box[2]*share,box[3]] : box,[px,py,0,0]);
      if (outside > best+half) continue;
      const away = path.text || (path.style?.fill && path.coordinateSet.closed) ? outside :
        Math.max(0, awayFrom(visible(line),px,py)-half);
      if (away <= best) { found = line; best = away }
    }
    return found;
  }

  private together(first: Line) {
    const cached = this.known.get(first.path.ref);
    if (cached) return cached;
    const reach = 32/this.editor.camera().zoom;
    const refs = new Set([first.path.ref]), pending = [first];
    // The same operation or group can reach the far side of the screen.
    const byKey = new Map<string,Line[]>(), cells = new Map<string,Line[]>();
    const keys = (l: Line) => ['op:'+l.path.operation.id,...(l.path.group ? ['group:'+l.path.group] : [])];
    const around = ({box:[x,y,w,h]}: Line, margin: number) => {
      if (w>4096 || h>4096) return ['large'];
      const keys = [];
      for (let a=Math.floor((x-margin)/64); a<=Math.floor((x+w+margin)/64); a++) {
        for (let b=Math.floor((y-margin)/64); b<=Math.floor((y+h+margin)/64); b++) keys.push(a+','+b);
      }
      return keys;
    };
    const add = (map: Map<string,Line[]>, key: string, line: Line) => {
      const rows = map.get(key) ?? [];
      rows.push(line);
      map.set(key,rows);
    };
    for (const line of this.lines) {
      for (const key of keys(line)) add(byKey,key,line);
      for (const cell of around(line,0)) add(cells,cell,line);
    }
    for (const line of pending) {
      const visit = (other: Line) => {
        if (refs.has(other.path.ref) || !near(line,other,reach)) return;
        refs.add(other.path.ref);
        pending.push(other);
      };
      for (const key of keys(line)) {
        byKey.get(key)?.forEach(visit);
        byKey.delete(key);
      }
      const nearby = around(line,reach);
      if (nearby[0] === 'large') this.lines.forEach(visit);
      else for (const cell of [...nearby,'large']) cells.get(cell)?.forEach(visit);
    }
    for (const ref of refs) this.known.set(ref,refs);
    return refs;
  }

  private stay() {
    clearTimeout(this.leaving);
    this.leaving = 0;
  }

  /** What it says goes after six seconds, but not from under the pointer. */
  private last() {
    clearTimeout(this.ending);
    this.ending = window.setTimeout(() => {
      this.until = this.ending = 0;
      this.offer.replaceChildren();
      this.report();
    },Math.max(400,this.until-performance.now()));
  }

  /** A pen can reach a pointer that has not moved. */
  progress() {
    if (this.resting && !this.waiting && !this.held && this.hit(...this.resting,8)) this.point(...this.resting);
  }

  private forget() {
    clearTimeout(this.waiting);
    this.waiting = 0;
    this.resting = undefined;
  }

  /** The pointer is here. Without a place, it's gone. */
  point(x?: number,y?: number) {
    this.forget();
    const here = x != null && y != null;
    if (this.until) {
      if (here && over(this.offer,x,y)) {
        clearTimeout(this.ending);
        this.ending = 0;
        return;
      }
      if (!this.ending) this.last();
    }
    if (here && this.close && over(this.close,x,y)) return this.stay();
    if (this.held) {
      if (here && this.hit(x,y,8,this.held.refs)) {
        this.stay();
        if (Math.hypot(this.held.x-x,this.held.y-y) <= 120) return;
      } else if (!this.leaving) this.leaving = window.setTimeout(() => this.drop(),400);
    }
    if (here && this.lines.length) {
      this.resting = [x,y];
      this.waiting = window.setTimeout(() => {
        this.waiting = 0;
        this.reach(x,y);
      },70);
    }
  }

  private reach(x: number,y: number) {
    const line = this.hit(x,y,8);
    if (!line) return;
    this.stay();
    const {ref} = line.path, isNew = !this.held?.refs.has(ref);
    if (isNew) this.drop();
    const held = this.held = {ref,refs:this.held?.refs ?? this.together(line),x,y};
    const close = this.close ??= iconButton('Close','Take it off',() => this.take(),{className:'sl-ink-close'});
    const [left,top] = buttonPlace(line,this.lines,x,y,this.editor.camera());
    close.style.left = Math.max(0,Math.min(left,innerWidth-28))+'px';
    close.style.top = Math.max(0,Math.min(top,innerHeight-28))+'px';
    if (isNew) this.controls.append(close);
    this.report();
    if (!isNew) return;
    // Let the X paint first when lifting means repainting a collection of brush lines.
    if (this.lines.filter(l => l.stroke && held.refs.has(l.path.ref)).length > 1) {
      requestAnimationFrame(() => requestAnimationFrame(() => {
        if (this.held === held && !this.lift) this.raise(held.refs);
      }));
    } else this.raise(held.refs);
  }

  private raise(refs: Set<string>) {
    const lines = this.lines.filter(l => refs.has(l.path.ref) && !l.path.operation.raw.cover);
    if (!lines.length) { this.editor.ink.show(this.strokes); return }
    const lift = this.lift ??= el('div','sl-lift');
    const svg = document.createElementNS('http://www.w3.org/2000/svg','svg');
    svg.classList.add('sl-marks-svg');
    const move = (group:SVGGElement) => {
      const place = document.createComment('');
      group.replaceWith(place);
      this.returns.set(group,place);
      svg.append(group);
    }
    inPaintOrder(lines, ({group}) => {
      const pen=penOf(group);
      if (pen) move(pen.edge);
    }, ({group}) => move(group));
    lift.replaceChildren(svg);
    const painted = new Set(lines.flatMap(l => l.stroke ? [l.stroke] : []));
    this.wipe = this.editor.ink.separate(this.strokes,painted,lift);
    if (!lift.isConnected) {
      this.editor.world.append(lift);
      lift.style.setProperty('--rise', -2/this.editor.camera().zoom+'px');
    }
  }

  /** It lies down again, and the X goes. */
  private drop() {
    this.forget();
    this.stay();
    this.held = undefined;
    this.close?.remove();
    this.close = undefined;
    if (this.lift) {
      for (const [group,place] of this.returns) place.replaceWith(group);
      this.returns.clear();
      this.lift.remove();
      this.lift = this.wipe = undefined;
      this.editor.ink.separate(this.strokes,new Set(),this.editor.world);
    }
    this.report();
  }

  dismiss(leavingDesktop = false) {
    clearTimeout(this.ending);
    this.until = this.ending = 0;
    this.controls.querySelectorAll(leavingDesktop ? 'button' : 'button:enabled').forEach(b => b.remove());
    this.editor.world.querySelectorAll('.sl-lift').forEach(l => l !== this.lift && l.remove());
    this.drop();
  }

  /** The second press of a double click still lands here, and does nothing. */
  private spend(button: HTMLButtonElement) {
    const {left,top,width,height} = button.getBoundingClientRect();
    button.disabled = true;
    // Another offer can replace this one before the second press.
    Object.assign(button.style,{position:'fixed',left:left+'px',top:top+'px',width:width+'px',height:height+'px',zIndex:1});
    this.controls.append(button);
    window.setTimeout(() => { button.remove(); this.report() },500);
  }

  private remove(refs: Set<string>): () => void {
    if (!this.lift && !reduced()) this.raise(refs);
    const {lift,wipe} = this;
    this.held = this.lift = this.wipe = this.close = undefined;
    this.forget();
    this.stay();
    const back = this.editor.remove(this.lines.filter(l => refs.has(l.path.ref)).map(l => l.path));
    if (reduced()) lift?.remove();
    else if (lift) unwind(lift,wipe);
    this.until = performance.now()+6000;
    this.last();
    return back;
  }

  private take() {
    const {held,close} = this, line = this.lines.find(l => l.path.ref === held?.ref);
    if (!held || !close || !line) return this.drop();
    const {left,right,top} = close.getBoundingClientRect();
    this.spend(close);
    const hasRestorable = (refs: Set<string>) => this.lines.some(l => refs.has(l.path.ref) && !l.path.operation.raw.cover);
    let canRestore = hasRestorable(held.refs);
    const restore = [this.remove(held.refs)];
    const back = wordButton('Put it back',() => {
      this.spend(back);
      this.dismiss();
      for (const put of restore.reverse()) put();
    });
    this.offer.replaceChildren();
    if (canRestore) this.offer.append(back);
    const name = this.editor.name(line.path);
    const rest = () => new Set(this.lines.filter(l => l.path.madeBy === line.path.madeBy && !l.path.operation.raw.cover).map(l => l.path.ref));
    if (name && rest().size) {
      const all = wordButton('Take off everything '+Array.from(name).slice(0,16).join('')+' drew',() => {
        this.drop();
        this.spend(all);
        const others = rest();
        const moreRestorable = hasRestorable(others);
        restore.push(this.remove(others));
        if (!canRestore && moreRestorable) {
          canRestore = true;
          this.offer.prepend(back);
          this.report();
        }
      });
      this.offer.append(all);
    }
    if (!this.offer.childElementCount) {
      this.until = 0;
      clearTimeout(this.ending);
      this.ending = 0;
      this.report();
      return;
    }
    // Beside the X, so that nothing new lies under the pointer.
    const fits = right+8+this.offer.offsetWidth <= innerWidth, {style} = this.offer;
    this.offer.classList.toggle('is-left',!fits);
    style.top = top+'px';
    style.left = fits ? right+8+'px' : 'auto';
    style.right = fits ? 'auto' : innerWidth-left+8+'px';
    this.report();
  }
}
