import type { MarkMaterialPath as Path, MarkCoordinatePoint as Point } from '../../../addressed-marks/read-data/addressed-marks.ts';

export interface PenInk {
  width?: number;
  pressure?: number;
  taper?: number;
  thin_ends?: number;
  edge?: string;
  edge_width?: number;
  shadow?: {colour?: string; radius?: number; y?: number};
}

export function inkOf(path: Path) {
  const ink = path.operation.body.raw.ink;
  return ink && typeof ink === 'object' ? ink as PenInk : undefined;
}

function colour(value: string, strength = 1) {
  const [base, alpha] = value.split('@');
  if (!/^#[\da-f]{6}$/i.test(base!)) return base!;
  const opacity = Math.max(0, Math.min(1, Number(alpha ?? 1)*strength));
  return base + Math.round(opacity*255).toString(16).padStart(2,'0');
}

const distance = (a: Point,b: Point) => Math.hypot(b.values[0]!-a.values[0]!,b.values[1]!-a.values[1]!);

/** How far each line is from the start of this drawing. */
const lengths = new WeakMap<Path['operation']['body'],Map<string,{before:number; length:number; total:number}>>();
export function travel(path: Path) {
  const body = path.operation.body;
  let rows = lengths.get(body);
  if (!rows) {
    rows = new Map();
    let total = 0;
    for (const {id,points} of body.coordinateSets) {
      let length = 0;
      for (let i=1;i<points.length;i++) length += distance(points[i-1]!,points[i]!);
      rows.set(id,{before:total,length,total:0});
      total += length;
    }
    for (const row of rows.values()) row.total = total;
    lengths.set(body,rows);
  }
  return rows.get(path.coordinateSet.id)!;
}

/** Stop between samples, at the same place for painting and pointing. */
export function cut(points: readonly Point[], left: number) {
  for (let i=1;i<points.length;i++) {
    const a=points[i-1]!, b=points[i]!, size=distance(a,b);
    if (size>left) {
      const [x,y]=a.values, [u,v]=b.values, t=left/size;
      const part=points.slice(0,i);
      if (t>0) part.push({values:[x!+(u!-x!)*t,y!+(v!-y!)*t]});
      return part;
    }
    left-=size;
  }
  return points;
}

function half(gone: number, full: number, {width=3.4,pressure=0.2,taper=16,thin_ends=0.55}: PenInk) {
  const end = Math.min(taper,full/3);
  const t = end>0 ? Math.max(0,Math.min(1,gone/end,(full-gone)/end)) : 1;
  const breath = 1+pressure*0.5*(Math.sin(gone/23+0.7)+0.5*Math.sin(gone/9+2.1));
  return width/2*breath*(thin_ends+(1-thin_ends)*t*t*(3-2*t));
}

type Sample = {x:number; y:number; gone:number; radius:number};
function turnsSharply(a: Sample,b: Sample,c: Sample) {
  const x=b.x-a.x, y=b.y-a.y, u=c.x-b.x, v=c.y-b.y;
  return x*u+y*v < 0.866*Math.hypot(x,y)*Math.hypot(u,v);
}

/** Sparse straight lines need samples between their corners for the pen to breathe. */
function samples(points: readonly Point[], ink: PenInk, scale:number) {
  const line: Sample[]=[];
  let gone=0;
  for (const {values:[x=0,y=0]} of points) {
    const a=line.at(-1);
    if (a) {
      const length=Math.hypot(x-a.x,y-a.y);
      if (!length) continue;
      const steps=Math.min(1024,Math.ceil(length/(5*scale)));
      for (let j=1;j<steps;j++) line.push({x:a.x+(x-a.x)*j/steps,y:a.y+(y-a.y)*j/steps,gone:gone+length*j/steps,radius:0});
      gone+=length;
    }
    line.push({x,y,gone,radius:0});
  }
  for (const p of line) p.radius=half(p.gone/scale,gone/scale,ink);
  return line;
}

const round = (n: number) => Math.round(n*100)/100;
const pair = (x:number,y:number) => round(x)+' '+round(y);

/** Each sharp turn joins two round caps. Both pieces wind the same way. */
function ribbon(line: Sample[], wider: number) {
  let d='', from=0;
  for (let i=0;i<line.length;i++) {
    if (i<line.length-1 && (!i || !turnsSharply(line[i-1]!,line[i]!,line[i+1]!))) continue;
    let back='';
    for (let j=from;j<=i;j++) {
      const a=line[Math.max(from,j-1)]!, b=line[Math.min(i,j+1)]!, p=line[j]!;
      const r=p.radius+wider, length=Math.hypot(b.x-a.x,b.y-a.y);
      const x=length ? (a.y-b.y)*r/length : 0, y=length ? (b.x-a.x)*r/length : r;
      const left=pair(p.x+x,p.y+y), right=pair(p.x-x,p.y-y);
      const cap='A'+pair(r,r)+' 0 0 0 ';
      d+=j===from ? 'M'+right+cap+left : 'L'+left;
      if (j===i) d+=cap+right;
      else back='L'+right+back;
    }
    d+=back+'Z';
    from=i;
  }
  return d;
}

const pens=new WeakMap<SVGGElement,{edge:SVGGElement; draw:(length:number)=>void; shown:number; half:number}>();
export const penOf=(group: SVGGElement) => pens.get(group);

export function felt(path: Path, points: readonly Point[], ink: PenInk) {
  const style={...ink,width:path.style?.strokeWidth ?? ink.width ?? 3.4};
  const scale=path.scale ?? 1;
  const line=samples(points,style,scale), full=line.at(-1)?.gone ?? 0;
  const edge=(ink.edge_width ?? 1.4)*scale, shadow=ink.shadow;
  const outline=colour(ink.edge ?? '#FFFFFF@0.92'), shade=colour(shadow?.colour ?? '#000000@0.3',0.32);
  const blur=(shadow?.radius ?? 3.5)*scale, y=(shadow?.y ?? 1.25)*scale;
  function shape(length:number,wider:number) {
    if (length>=full) return ribbon(line,wider);
    if (length<=0) return '';
    const i=line.findIndex(p=>p.gone>=length);
    const a=line[i-1]!, b=line[i]!, t=(length-a.gone)/(b.gone-a.gone);
    return ribbon([...line.slice(0,i),{x:a.x+(b.x-a.x)*t,y:a.y+(b.y-a.y)*t,gone:length,radius:half(length,full,style)}],wider);
  }
  return {
    show(group:SVGGElement, stroke:string) {
      const make = () => document.createElementNS('http://www.w3.org/2000/svg','path');
      const under=document.createElementNS('http://www.w3.org/2000/svg','g');
      under.classList.add('sl-pen-edge');
      under.setAttribute('opacity',group.style.opacity);
      const shadow=make(), border=make(), top=make();
      shadow.setAttribute('fill',shade);
      shadow.setAttribute('stroke',shade);
      shadow.setAttribute('stroke-width',String(blur));
      shadow.setAttribute('stroke-linejoin','round');
      shadow.setAttribute('transform','translate(0 '+y+')');
      border.setAttribute('fill',outline);
      top.setAttribute('fill',stroke);
      top.setAttribute('fill-opacity',String(path.style?.strokeOpacity ?? 1));
      under.append(shadow,border);
      group.append(top);
      let last=-1;
      const pen={edge:under,shown:full,half:style.width/2+edge,draw(length:number) {
        if (last===length) return;
        last=length;
        const outside=shape(length,edge);
        shadow.setAttribute('d',outside);
        border.setAttribute('d',outside);
        top.setAttribute('d',shape(length,0));
      }};
      pens.set(group,pen);
      if (!path.operation.raw.transient) pen.draw(full);
    },
    paint(draw:CanvasRenderingContext2D, under:boolean) {
      const way=new Path2D(shape(full,under ? edge : 0));
      if (under) {
        draw.save();
        draw.translate(0,y);
        draw.fillStyle=draw.strokeStyle=shade;
        draw.lineWidth=blur;
        draw.lineJoin='round';
        draw.fill(way);
        if (blur>0) draw.stroke(way);
        draw.restore();
        draw.fillStyle=outline;
      }
      draw.fill(way);
    },
  };
}

/** All edges of one mark go first. A later mark covers both its edge and its colour. */
export function inPaintOrder<T extends {path:Path}>(lines:readonly T[], edge:(line:T)=>void, top:(line:T)=>void) {
  for (let i=0;i<lines.length;) {
    const id=lines[i]!.path.operation.id;
    let end=i;
    while (end<lines.length && lines[end]!.path.operation.id===id) edge(lines[end++]!);
    while (i<end) top(lines[i++]!);
  }
}
