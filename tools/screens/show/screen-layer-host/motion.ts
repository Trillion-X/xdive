import type { Box } from './types.ts';

export type Pair = [number,number];
export type Turn = { origin: Pair; scale: number; angle: number };
export type Sample = { x:number; y:number; at:number };

export function turn([x,y]:Pair, {origin:[u,v],scale,angle}:Turn):Pair {
  const r = angle*Math.PI/180, a = Math.cos(r)*scale, b = Math.sin(r)*scale;
  return [u+(x-u)*a-(y-v)*b,v+(x-u)*b+(y-v)*a];
}

export function bounds(boxes:Box[]): Box {
  let left=Infinity, top=Infinity, right=-Infinity, bottom=-Infinity;
  for (const [x,y,w,h] of boxes) {
    left=Math.min(left,x); top=Math.min(top,y);
    right=Math.max(right,x+w); bottom=Math.max(bottom,y+h);
  }
  return [left,top,right-left,bottom-top];
}

/** The last outer edge along the swing. A seam between displays is never a bin. */
export function flight(samples: Sample[], [x,y,w,h]: Box, screens: Box[]) {
  const end=samples.at(-1)!, start=samples[0]!, next=samples[1] ?? start;
  const share=Math.max(0,(end.at-80-start.at)/(next.at-start.at || 1));
  const vx=(end.x-start.x-(next.x-start.x)*share)/80, vy=(end.y-start.y-(next.y-start.y)*share)/80;
  if (Math.hypot(vx,vy)<1.2) return;
  const cx=x+w/2, cy=y+h/2;
  // Pulling something back from the edge is a move, even when the hand is quick.
  const [left,top,width,height]=bounds(screens);
  if ((cx-left-width/2)*vx+(cy-top-height/2)*vy<0) return;
  const interval=(p:number,v:number,lo:number,hi:number) => {
    if (!v) return p>=lo && p<=hi ? [-Infinity,Infinity] : [Infinity,-Infinity];
    return v>0 ? [(lo-p)/v,(hi-p)/v] : [(hi-p)/v,(lo-p)/v];
  };
  let leaves=-Infinity, gone=0;
  for (const [a,b,width,height] of screens) {
    const last=(u:number,v:number)=>{
      const [l,r]=interval(cx,vx,a-u,a+width+u), [t,d]=interval(cy,vy,b-v,b+height+v);
      return Math.max(l!,t!)<=Math.min(r!,d!) ? Math.min(r!,d!) : -Infinity;
    };
    leaves=Math.max(leaves,last(0,0));
    gone=Math.max(gone,last(w/2+24,h/2+24));
  }
  if (!Number.isFinite(leaves) || leaves>400 || gone<=0) return;
  return {vx,vy,gone,edge:[cx+vx*leaves,cy+vy*leaves] as Pair};
}
