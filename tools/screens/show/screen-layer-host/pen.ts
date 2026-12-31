import type { MarkMaterialPath } from '../../../addressed-marks/read-data/addressed-marks.ts';

import { inkOf, type PenInk } from './ribbon.ts';
import { drawIcon } from './parts.ts';
import type { Box } from './types.ts';
import type { Colour } from './brush.ts';
import type { PicturePose } from './drawings.ts';

/** The native hand supplies geometry once and whenever its target moves.
 * Between those updates only the distance travelled and the opacity change. */
export interface PenFrame {
  id: string;
  batch?: string;
  by: string;
  name: string;
  lines?: [number, number][][];
  labels?: [string, number, number, number, number?, number?, 'step'?][];
  ink?: PenInk;
  areas?: [number, number, number, number][];
  cover?: boolean;
  on?: string;
  picture_pose?: PicturePose;
  follows?: boolean;
  color?: string;
  width?: number;
  layer?: string;
  part: number;
  alpha: number;
  save: boolean;
  gone?: boolean;
}

export function penBody(frame: PenFrame) {
  const { lines = [], labels = [], areas = [], color, width, cover, on, ink } = frame;
  // A swipe's middle guides the cursor. The area itself is the ink.
  const sets = areas.length ? [] : lines.filter(points => points.length).map(points => ({ points: points.map(values => ({ values })) }));
  const blocks = areas.map(([x,y,w,h]) => ({
    closed: true, points: [[x,y],[x+w,y],[x+w,y+h],[x,y+h]].map(values => ({values})),
  }));
  const words = labels.map(([content,x,y,font_size,max_width,height,kind]) => ({
    points:[{values:[x,y]}],
    text:{content,font_size,max_width,...(ink ? {height,box:kind!=='step',step:kind==='step'} : {})},
  }));
  return {
    ...(ink ? {ink} : {}),
    ...(on ? {on} : {}),
    coordinate_sets: [...sets, ...blocks, ...words],
    style: {
      stroke: color, stroke_width: areas.length ? 0 : ink ? ink.width ?? 3.4 : width,
      ...(areas.length ? {fill:color, fill_opacity:cover ? 1 : 0.32} : {}),
    },
    effects: {} as Record<string, unknown>,
  };
}

/** A highlight fills one row at a time, from left to right. */
export function areaShare({operation,coordinateSet}: MarkMaterialPath) {
  if (!coordinateSet.closed || !operation.raw.transient || operation.raw.cover) return 1;
  const areas = operation.body.coordinateSets.filter(set => set.closed);
  const index = areas.findIndex(set => set.id === coordinateSet.id);
  return Math.max(0,Math.min(1, Number(operation.raw.part ?? 1)*areas.length-index));
}

function light([r,g,b]: Colour) {
  const linear=(v:number) => v<=10 ? v/3294.6 : ((v/255+0.055)/1.055)**2.4;
  return 0.2126*linear(r)+0.7152*linear(g)+0.0722*linear(b)>0.3;
}

export function isArea(path: MarkMaterialPath) {
  return Boolean(inkOf(path) && path.coordinateSet.closed && (path.operation.raw.cover || path.style?.fill && path.style.fill!=='none'));
}

let nextShadow = 0;

/** The same corners, lettering and colours on screen and in the picture. */
export function panel(target: SVGGElement | CanvasRenderingContext2D, path: MarkMaterialPath,
  [x,y,w,h]: Box, stroke: string, rgb: Colour | undefined, words?: {rows:string[];step:number}) {
  const svg=target instanceof SVGGElement ? target : null;
  const draw=target instanceof CanvasRenderingContext2D ? target : null;
  const style = draw && getComputedStyle(document.documentElement);
  const tone = (name:string) => style ? style.getPropertyValue('--sl-pen-'+name) : 'var(--sl-pen-'+name+')';
  const add = <K extends keyof SVGElementTagNameMap>(tag:K, attrs:Record<string,string|number>) => {
    const node=document.createElementNS('http://www.w3.org/2000/svg',tag);
    for (const [key,value] of Object.entries(attrs)) node.setAttribute(key,String(value));
    svg!.append(node);
    return node;
  };
  const dot=path.text?.step, cover=path.operation.raw.cover;
  const middle=x+w/2, centre=y+h/2;
  const border=words ? dot ? 2 : 1.5 : 0;
  const line=dot ? '#fff' : stroke;
  const fill=words ? dot ? stroke : tone('card') : cover ? tone('cover') : stroke;
  const radius=words ? Math.min(15,h/2,w/2) : cover ? 6 : 4;
  const opacity=words || cover ? 1 : path.style?.fillOpacity ?? 0.32;
  const left=x+border/2, top=y+border/2, width=w-border, height=h-border, rx=radius-border/2;
  const shadows: [number,number,string][] = dot ? [[1.25,3.5,'rgba(0,0,0,0.3)']] : [[4,10,tone('shade')],[1,2,tone('near')]];
  if (svg) {
    const rect=add('rect',{x:left,y:top,width,height,rx,fill,'fill-opacity':opacity,stroke:line,'stroke-width':border});
    if (words) {
      // WebKit paints a shadow on an SVG shape with a filter in the drawing.
      const id = 'sl-pen-shadow-'+(++nextShadow);
      const filter = add('filter',{id,filterUnits:'userSpaceOnUse',x:x-32,y:y-32,width:w+64,height:h+68});
      for (const [dy,r,shade] of shadows) {
        const angle=(path.rotationDeg ?? 0)*Math.PI/180;
        filter.append(add('feDropShadow',{dx:dy*Math.sin(angle),dy:dy*Math.cos(angle),stdDeviation:r,'flood-color':shade}));
      }
      rect.setAttribute('filter','url(#'+id+')');
    }
  } else if (draw) {
    draw.globalAlpha=opacity;
    draw.beginPath();
    draw.roundRect(left,top,width,height,rx);
    draw.fillStyle=fill;
    if (words) for (const [y,r,shade] of shadows) {
      draw.save();
      draw.shadowColor=shade;
      const {a,b}=draw.getTransform();
      draw.shadowBlur=r*Math.hypot(a,b)*2;
      draw.shadowOffsetY=y*Math.hypot(a,b);
      draw.fill();
      draw.restore();
    }
    else draw.fill();
    if (border) {
      draw.strokeStyle=line;
      draw.lineWidth=border;
      draw.stroke();
    }
  }
  if (!words) {
    if (!cover || h<=13*1.3 || w<=26) return;
    const eye=drawIcon('EyeOff'), colour=tone('eye');
    if (svg) {
      for (const [key,value] of Object.entries({x:middle-6.5,y:centre-6.5,width:13,height:13,stroke:colour,'stroke-width':2})) eye.setAttribute(key,String(value));
      svg.append(eye);
    } else if (draw) {
      draw.translate(middle-6.5,centre-6.5);
      draw.scale(13/24,13/24);
      draw.strokeStyle=colour;
      draw.lineWidth=2;
      draw.lineJoin=draw.lineCap='round';
      draw.stroke(new Path2D(eye.firstElementChild!.getAttribute('d')!));
    }
    return;
  }
  const colour=dot ? light(rgb!) ? '#17171A' : '#fff' : tone('words');
  const size=dot ? Math.max(6.5,Math.min(13,30/words.rows[0]!.length)) : path.text?.fontSize ?? 14;
  const weight=dot ? 700 : 500;
  const u=dot ? middle : x+11;
  const first=centre-(words.rows.length-1)*words.step/2+size*0.35;
  if (draw) {
    draw.font=weight+' '+size+'px system-ui';
    draw.textAlign=dot ? 'center' : 'left';
    draw.fillStyle=colour;
  }
  words.rows.forEach((row,i) => {
    const v=first+i*words.step;
    if (svg) add('text',{x:u,y:v,fill:colour,'font-family':'var(--font-sans)','font-size':size,
      'font-weight':weight,'text-anchor':dot ? 'middle' : 'start'}).textContent=row;
    else draw!.fillText(row,u,v);
  });
}
