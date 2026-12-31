import type { MarkMaterialPath as Path } from '../../../addressed-marks/read-data/addressed-marks.ts';
import type { CanvasCamera } from '../../../graph-canvas/show/types.ts';
import { el, iconButton, wordButton } from './parts.ts';
import type { Ink, Stroke } from './ink.ts';
import type { Box } from './types.ts';
import { cut, inPaintOrder, penOf } from './ribbon.ts';
import { bounds, flight, type Pair, type Turn, type Sample } from './motion.ts';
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
  if (a.group || b.group) return false;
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
  let start: number | undefined;
  const step = (now: number) => {
    start ??= now;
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

export type Carry = {
  offer?: {point:Pair; id:string; all?:string};
  answer?: {id:string; all:boolean};
  angle?:number; scale?:number; refs?: string[]; origin?: [number,number]; dx?: number; dy?: number; lean?: number; end?: boolean};

interface Editor {
  atRest(): boolean;
  open(at?: [number,number]): void;
  keep(paths: Path[]): void;
  move(paths: Path[],dx: number,dy: number,pose?:Turn): void;
  screens(): readonly Box[];
  select(ref:string): void;
  carry(move: Carry): void;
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
    this.listen();
    this.controls.addEventListener('focusin',() => this.report());
    this.controls.addEventListener('focusout',() => this.report());
  }

  private open?: [number,number];
  private drag?: {
    start: [number,number]; last: [number,number]; at: number; id: number; ref: string;
    paths: Path[]; pulling: boolean; lean: number; samples:Sample[];
    pick?:string; corner?:Pair; origin?:Pair; pose?:Turn;
  };
  private settle = 0;
  private suppress = false;
  private mirror = false;
  private away?: {id:string; restore: (()=>void)[]; more?:()=>()=>void};

  private handle = el('div','sl-item-resize sl-ink-resize',{
    role:'button', tabIndex:0, 'aria-label':'Make it bigger or turn it',
  });
  private selected?: string;
  private corner?: Pair;
  private flying = 0;
  private timer = 0;
  private wheelScale = 1;

  private extent(refs: Set<string>): Box {
    const {zoom,pan_x,pan_y}=this.editor.camera();
    return bounds(this.lines.filter(l=>refs.has(l.path.ref)).map(l=>{
      const [x,y,w,h]=l.box, pad=halfWidth(l,zoom);
      return [x*zoom+pan_x-pad,y*zoom+pan_y-pad,w*zoom+2*pad,h*zoom+2*pad];
    }));
  }

  private selection() {
    const line=this.lines.find(l=>l.path.ref===this.selected);
    const refs=line && this.together(line);
    if (!refs || !this.available(this.paths(refs))) {
      this.handle.remove();
      return;
    }
    const [x,y,w,h]=this.extent(refs);
    this.corner=[x,y];
    this.handle.style.left=x+w+4+'px';
    this.handle.style.top=y+h+4+'px';
    if (!this.handle.isConnected) this.controls.append(this.handle);
  }

  pick(e: PointerEvent,ref:string) {
    this.pull('down',e.clientX,e.clientY,e.timeStamp,e.pointerId,ref);
    return this.busy;
  }

  private begin(d: NonNullable<DrawingHand['drag']>) {
    const line=this.lines.find(l=>l.path.ref===d.ref);
    if (!line) { this.drag=undefined; return false }
    const {zoom,pan_x,pan_y}=this.editor.camera();
    const [x,y]=d.corner ?? d.start;
    if (!this.held?.refs.has(d.ref)) {
      this.drop();
      this.held={ref:d.ref,refs:this.together(line),x,y};
    }
    d.pulling=true;
    this.editor.keep(d.paths);
    if (!this.lift) this.raise(this.held.refs);
    this.close?.remove();
    this.offer.replaceChildren();
    this.showHand();
    document.body.classList.add('sl-taking');
    this.report();
    d.origin=[(x-pan_x)/zoom,(y-pan_y)/zoom];
    this.display({refs:[...this.held.refs],origin:d.origin});
    return true;
  }

  private display(move:Carry) {
    this.pose(move);
    this.editor.carry(move);
  }

  /** Native magnification and WebKit gestures both measure from the two fingers coming down. */
  gesture(kind:string, scale=1, angle=0) {
    if (kind==='start') {
      if (!this.open || this.busy) return false;
      this.pull('down',...this.open,performance.now(),-2);
    }
    const d=this.drag;
    if (!d || d.id!==-2) return false;
    if (kind==='change' && Number.isFinite(scale+angle)) {
      if (!d.pulling && !this.begin(d)) return false;
      this.transform(d,scale,angle);
    }
    if (kind==='end') this.pull('up',...d.start,performance.now(),-2);
    return true;
  }

  private transform(d: NonNullable<DrawingHand['drag']>,scale:number,angle:number) {
    const size=d.paths[0]?.scale ?? 1;
    scale=Math.min(5,Math.max(0.2,scale*size))/size;
    const total=angle+(d.paths[0]?.rotationDeg ?? 0);
    const off=total-Math.round(total/360)*360;
    if (Math.abs(off)<=3) angle-=off;
    d.pose={origin:d.origin!,scale,angle};
    this.display({scale,angle});
  }

  private throwOut(d: NonNullable<DrawingHand['drag']>,dx:number,dy:number) {
    if (d.pose || !this.held || d.samples.length<2) return false;
    const {zoom,pan_x,pan_y}=this.editor.camera();
    const screens=this.editor.screens().map(([x,y,w,h]):Box=>[x*zoom+pan_x,y*zoom+pan_y,w*zoom,h*zoom]);
    const [x,y,w,h]=this.extent(this.held.refs);
    const ray=flight(d.samples,[x+dx*zoom,y+dy*zoom,w,h],screens);
    if (!ray) return false;
    const {vx,vy,gone,edge}=ray;
    const start=performance.now();
    clearTimeout(this.settle);
    document.body.classList.remove('sl-taking');
    const fly=(now:number)=>{
      const t=Math.max(0,now-start);
      if (t<gone && !reduced()) {
        this.display({dx:dx+vx*t/zoom,dy:dy+vy*t/zoom,lean:0});
        this.flying=requestAnimationFrame(fly);
        return;
      }
      this.flying=0;
      this.editor.carry({end:true});
      this.take(edge);
    };
    this.flying=requestAnimationFrame(fly);
    return true;
  }

  get busy() { return !!this.drag || !!this.flying }

  get overInk() { return !!this.open || !!this.until }

  private available(paths: Path[]) {
    return paths.length > 0 && paths.every(p => !p.windowAnchor && !p.operation.raw.follows &&
      !p.operation.raw.cover && Number(p.operation.raw.part ?? 1) >= 1);
  }

  private paths(refs: Set<string>) {
    return this.lines.filter(l => refs.has(l.path.ref)).map(l => l.path);
  }

  private blocked(x: number,y: number) {
    return !!document.elementFromPoint(x,y)?.closest('button,a,input,textarea,select,[role="button"],[role="slider"],[role="link"],[contenteditable="true"],.sl-toolbar-shell');
  }

  private showHand(at?: [number,number]) {
    if (!at && !this.open) return;
    this.open = at;
    document.body.classList.toggle('sl-can-take',!!at);
    this.editor.open(at);
  }

  private offerHand(x: number, y: number) {
    const held = this.held;
    this.showHand(held && !this.blocked(x,y) && this.available(this.paths(held.refs)) ? [x,y] : undefined);
  }

  /** The app sends only real pulls. In a browser the original click goes to the page. */
  pull(kind: string, x: number, y: number, at: number, id = -1, pick?:string, corner?:Pair) {
    if (kind === 'down') {
      if (this.busy || (!pick && this.blocked(x,y))) return;
      const line = pick ? this.lines.find(l=>l.path.ref===pick) : this.hit(x,y,8);
      if (!line) return;
      const paths = this.paths(this.together(line));
      if (!this.available(paths)) return;
      this.forget();
      this.stay();
      this.drag = {start:[x,y],last:[x,y],at,id,ref:line.path.ref,paths,pulling:false,lean:0,pick,corner,samples:[{x,y,at}]};
      return;
    }
    const d = this.drag;
    if (!d || d.id !== id) return;
    const [u,v] = d.start;
    const {zoom} = this.editor.camera();
    let dx = (x-u)/zoom, dy = (y-v)/zoom;
    if (!d.pulling && Math.hypot(x-u,y-v) >= 4 && !this.begin(d)) return;
    if (d.pulling && d.corner && d.id!==-3) {
      const [a,b]=d.corner;
      this.transform(d,Math.hypot(x-a,y-b)/Math.max(1,Math.hypot(u-a,v-b)),0);
      dx=dy=0;
    } else if (d.pulling && !d.pose) {
      d.samples.push({x,y,at});
      while (d.samples.length>2 && d.samples[1]!.at<=at-80) d.samples.shift();
      const elapsed = Math.max(1,at-d.at);
      const speed = (x-d.last[0])/elapsed;
      d.lean += (Math.max(-5,Math.min(5,speed*4))-d.lean)*(1-Math.exp(-elapsed/90));
      d.at = at;
      d.last = [x,y];
      const move = {dx,dy,lean:reduced() ? 0 : d.lean};
      this.display(move);
      clearTimeout(this.settle);
      this.settle = window.setTimeout(() => {
        d.lean = 0;
        this.display({lean:0});
      },60);
    }
    if (kind !== 'up') return;
    this.drag = undefined;
    if (!d.pulling) {
      if (d.pick) this.editor.select(d.pick);
      return;
    }
    this.suppress = true;
    window.setTimeout(() => { this.suppress = false },0);
    if (this.throwOut(d,dx,dy)) return;
    this.finish();
    this.editor.move(d.paths,dx,dy,d.pose);
    if (d.pick) this.editor.select(d.pick);
    if (!d.corner && this.inside([x,y])) this.reach(x,y);
    if (this.lift && !reduced()) this.lift.animate([
      {transform:'translateY('+(-6/zoom)+'px)',filter:'drop-shadow(0 10px 14px rgb(0 0 0 / 25%))'},
      {transform:'translateY('+(-2/zoom)+'px)',filter:'drop-shadow(0 4px 4px rgb(0 0 0 / 23%))'},
    ],{duration:120,easing:'ease-out'});
  }

  private finish() {
    clearTimeout(this.settle);
    document.body.classList.remove('sl-taking');
    this.editor.carry({end:true});
    this.drop();
  }

  private pose({origin,dx,dy,lean,angle,scale}: Carry) {
    const lift = this.lift;
    if (!lift) return;
    if (origin) {
      lift.style.transformOrigin = origin[0]+'px '+origin[1]+'px';
      lift.classList.add('is-held');
      lift.style.setProperty('--rise',-6/this.editor.camera().zoom+'px');
    }
    if (dx != null) lift.style.translate = dx+'px '+dy+'px';
    if (scale != null) lift.style.scale = String(scale);
    if (angle != null) lift.style.rotate = angle+'deg';
    if (lean != null) lift.style.rotate = lean+'deg';
  }

  /** One page owns the press. The others show the same picture in shared points. */
  carry(move: Carry) {
    if (move.answer && move.answer.id===this.away?.id) {
      const {restore,more}=this.away;
      if (move.answer.all && more) {
        restore.push(more());
        this.away.more=undefined;
      } else if (!move.answer.all) {
        this.away=undefined;
        for (const put of restore.reverse()) put();
      }
      return;
    }
    if (move.offer) {
      const {point:[u,v],id,all}=move.offer;
      const {zoom,pan_x,pan_y}=this.editor.camera();
      const edge:Pair=[u*zoom+pan_x,v*zoom+pan_y];
      if (!this.inside(edge)) return;
      this.until=performance.now()+6000;
      this.last();
      this.buttons(new DOMRect(),edge,()=>this.editor.carry({answer:{id,all:false}}),
        all,()=>this.editor.carry({answer:{id,all:true}}));
      return;
    }
    if (move.refs) {
      this.drop();
      this.mirror = true;
      this.raise(new Set(move.refs));
    }
    if (!this.mirror) return;
    if (move.end) {
      this.mirror = false;
      this.drop();
    } else this.pose(move);
  }

  private handleKey(e: KeyboardEvent) {
    const arrow = ['ArrowUp','ArrowDown','ArrowLeft','ArrowRight'].indexOf(e.key);
    const commit = e.key==='Enter' || e.key===' ';
    if (!this.selected || !this.corner || (arrow<0 && !commit) || (this.busy && this.drag?.id!==-3)) return;
    e.preventDefault();
    e.stopPropagation();
    const corner=this.corner;
    if (commit) {
      if (this.drag?.id===-3) this.pull('up',...corner,e.timeStamp,-3);
      return;
    }
    if (!this.drag) this.pull('down',...corner,e.timeStamp,-3,this.selected,corner);
    const d=this.drag;
    if (!d || (!d.pulling && !this.begin(d))) return;
    const {scale=1,angle=0}=d.pose ?? {};
    this.transform(d,arrow===0 ? scale*1.1 : arrow===1 ? scale/1.1 : scale,
      angle+(arrow===2 ? -15 : arrow===3 ? 15 : 0));
  }

  cancel(): boolean {
    if (!this.busy) return false;
    this.dismiss();
    return true;
  }

  private listen() {
    this.handle.addEventListener('keydown',e=>this.handleKey(e));
    this.handle.addEventListener('blur',()=>{ if (this.drag?.id===-3) this.cancel() });
    this.handle.addEventListener('pointerdown',e=>{
      if (e.button || !this.selected) return;
      e.stopPropagation();
      e.preventDefault();
      this.pull('down',e.clientX,e.clientY,e.timeStamp,e.pointerId,this.selected,this.corner);
      try { this.editor.viewport.setPointerCapture(e.pointerId) } catch { /* already up */ }
    });
    for (const kind of ['start','change','end']) window.addEventListener('gesture'+kind,e=>{
      const event=e as Event & {scale:number;rotation:number};
      if (!this.gesture(kind,event.scale,event.rotation)) return;
      e.preventDefault();
      e.stopImmediatePropagation();
    },{capture:true,passive:false});
    window.addEventListener('wheel',e=>{
      if (!e.ctrlKey || (!this.timer && !this.gesture('start'))) return;
      e.preventDefault();
      e.stopImmediatePropagation();
      this.wheelScale*=Math.exp(-e.deltaY/300);
      this.gesture('change',this.wheelScale);
      clearTimeout(this.timer);
      this.timer=window.setTimeout(()=>{
        this.timer=0;
        this.wheelScale=1;
        this.gesture('end');
      },150);
    },{capture:true,passive:false});
    window.addEventListener('pointerdown',e => {
      if (!this.lines.length || !this.editor.atRest() || e.button !== 0 || !e.isPrimary) return;
      this.pull('down',e.clientX,e.clientY,e.timeStamp,e.pointerId);
    },true);
    window.addEventListener('pointermove',e => {
      if (!this.drag || this.drag.id !== e.pointerId) return;
      this.pull('move',e.clientX,e.clientY,e.timeStamp,e.pointerId);
      if (this.drag?.pulling) { e.preventDefault(); e.stopPropagation() }
    },true);
    window.addEventListener('pointerup',e => {
      if (!this.drag) return;
      this.pull('up',e.clientX,e.clientY,e.timeStamp,e.pointerId);
    },true);
    window.addEventListener('pointercancel',e => {
      if (this.drag?.id === e.pointerId) this.dismiss();
    },true);
    window.addEventListener('click',e => {
      if (this.suppress) { e.preventDefault(); e.stopImmediatePropagation() }
    },true);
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
    this.selection();
    this.boxes = places(this.lines,this.editor.camera());
    this.drop();
  }

  update(lines: Line[], strokes: Stroke[], selected?: string) {
    this.selected=selected;
    const present=this.drag && new Set(lines.map(l=>l.path.ref));
    if (this.drag && this.drag.paths.some(p=>!present!.has(p.ref))) {
      this.drag=undefined;
      this.finish();
      this.showHand();
    }
    this.returns.clear();
    this.lines = lines;
    if (!lines.length) this.forget();
    this.strokes = strokes;
    this.known.clear();
    this.boxes = places(lines,this.editor.camera());
    this.selection();
    if (this.held) {
      const line = lines.find(l => l.path.ref === this.held!.ref);
      if (!line || (!this.busy && !this.hit(this.held.x,this.held.y,8,this.held.refs))) {
        this.drop();
      } else {
        if (!this.busy) this.held.refs = this.together(line);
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
    if (this.held && !this.open && !this.busy && !this.leaving) this.offerHand(this.held.x,this.held.y);
    if (this.resting && !this.waiting && !this.held && this.hit(...this.resting,8)) this.point(...this.resting);
  }

  private forget() {
    clearTimeout(this.waiting);
    this.waiting = 0;
    this.resting = undefined;
  }

  /** The pointer is here. Without a place, it's gone. */
  point(x?: number,y?: number) {
    if (this.busy || this.mirror) return;
    if (this.open && (x == null || y == null || !this.hit(x,y,8,this.held?.refs) || this.blocked(x,y))) this.showHand();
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
        this.offerHand(x,y);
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
    this.offerHand(x,y);
    this.report();
    if (!isNew) return;
    // Let the X paint first when lifting means repainting a collection of brush lines.
    if (held.refs.size>100 || this.lines.filter(l => l.stroke && held.refs.has(l.path.ref)).length > 1) {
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
      this.editor.world.insertBefore(lift,this.editor.world.querySelector(':scope > .sl-marks-svg'));
      lift.style.setProperty('--rise', -2/this.editor.camera().zoom+'px');
    }
  }

  /** It lies down again, and the X goes. */
  private drop() {
    this.showHand();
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
    if (this.flying) cancelAnimationFrame(this.flying);
    if (this.drag?.pulling || this.flying) this.finish();
    this.flying=0;
    this.drag = undefined;
    this.mirror = false;
    clearTimeout(this.timer);
    this.timer=0;
    this.wheelScale=1;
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

  private remove(refs: Set<string>, flown=false): () => void {
    if (!this.lift && !reduced()) this.raise(refs);
    const {lift,wipe} = this;
    this.showHand();
    this.held = this.lift = this.wipe = this.close = undefined;
    this.forget();
    this.stay();
    const back = this.editor.remove(this.lines.filter(l => refs.has(l.path.ref)).map(l => l.path));
    if (reduced() || flown) lift?.remove();
    else if (lift) unwind(lift,wipe);
    this.until = performance.now()+6000;
    this.last();
    return back;
  }

  private take(edge?: Pair) {
    const {held,close} = this, line = this.lines.find(l => l.path.ref === held?.ref);
    if (!held || (!close && !edge) || !line) return this.drop();
    const rect = close?.getBoundingClientRect() ?? new DOMRect();
    if (close && !edge) this.spend(close);
    // A cover that's gone isn't laid down again: what it hid was seen.
    const canReturn = (refs: Set<string>) => this.lines.some(l => refs.has(l.path.ref) && !l.path.operation.raw.cover);
    let returns = canReturn(held.refs);
    const restore = [this.remove(held.refs,!!edge)];
    const name = this.editor.name(line.path);
    const rest = () => new Set(this.lines.filter(l => l.path.madeBy === line.path.madeBy && !l.path.operation.raw.cover).map(l => l.path.ref));
    const all=name && rest().size ? 'Take off everything '+Array.from(name).slice(0,16).join('')+' drew' : undefined;
    const more=()=>{ const others=rest(); returns ||= canReturn(others); return this.remove(others) };
    if (edge && !this.inside(edge)) {
      const {zoom,pan_x,pan_y}=this.editor.camera();
      const id=line.path.ref+':'+performance.now();
      this.away={id,restore,more:all ? more : undefined};
      this.editor.carry({offer:{point:[(edge[0]-pan_x)/zoom,(edge[1]-pan_y)/zoom],id,all}});
      return;
    }
    this.buttons(rect,edge,()=>{for (const put of restore.reverse()) put()},all,()=>restore.push(more()),()=>returns);
  }

  private inside([x,y]:Pair) {
    return x>=-0.01 && x<=innerWidth+0.01 && y>=-0.01 && y<=innerHeight+0.01;
  }

  private buttons({left,right,top}:DOMRect,edge:Pair|undefined,put:()=>void,label:string|undefined,more:()=>void,returns=()=>true) {
    const back = wordButton('Put it back',() => {
      this.spend(back);
      this.dismiss();
      put();
    });
    this.offer.replaceChildren(...returns() ? [back] : []);
    if (label) {
      const all = wordButton(label,() => {
        this.drop();
        this.spend(all);
        more();
        if (returns() && !back.isConnected) {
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
    style.flexDirection=edge && edge[0]>innerWidth/2 ? 'row-reverse' : '';
    if (edge) {
      const {offsetWidth:w,offsetHeight:h}=this.offer;
      style.left=Math.max(12,Math.min(edge[0]-w/2,innerWidth-w-12))+'px';
      style.top=Math.max(12,Math.min(edge[1]-h/2,innerHeight-h-12))+'px';
      style.right='auto';
    }
    this.report();
  }
}
