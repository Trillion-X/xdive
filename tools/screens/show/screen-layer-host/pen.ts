import type { MarkMaterialPath } from '../../../addressed-marks/read-data/addressed-marks.ts';

/** The native hand supplies geometry once and whenever its target moves.
 * Between those updates only the distance travelled and the opacity change. */
export interface PenFrame {
  id: string;
  batch?: string;
  by: string;
  name: string;
  lines?: [number, number][][];
  labels?: [string, number, number, number, number?][];
  areas?: [number, number, number, number][];
  cover?: boolean;
  color?: string;
  width?: number;
  layer?: string;
  part: number;
  alpha: number;
  save: boolean;
  gone?: boolean;
}

export function penBody(frame: PenFrame) {
  const { lines = [], labels = [], areas = [], color, width, cover } = frame;
  // A swipe's middle guides the cursor. The area itself is the ink.
  const sets = areas.length ? [] : lines.filter(points => points.length).map(points => ({ points: points.map(values => ({ values })) }));
  const blocks = areas.map(([x,y,w,h]) => ({
    closed: true, points: [[x,y],[x+w,y],[x+w,y+h],[x,y+h]].map(values => ({values})),
  }));
  const words = labels.map(([content,x,y,font_size,max_width]) => ({points:[{values:[x,y]}], text:{content,font_size,max_width}}));
  return {
    coordinate_sets: [...sets, ...blocks, ...words],
    style: {
      stroke: color, stroke_width: areas.length ? 0 : width,
      ...(areas.length ? {fill:color, fill_opacity:cover ? 1 : 0.32} : {}),
    },
    effects: {},
  };
}

/** A highlight fills one row at a time, from left to right. */
export function areaShare({operation,coordinateSet}: MarkMaterialPath) {
  if (!coordinateSet.closed || !operation.raw.transient || operation.raw.cover) return 1;
  const areas = operation.body.coordinateSets.filter(set => set.closed);
  const index = areas.findIndex(set => set.id === coordinateSet.id);
  return Math.max(0,Math.min(1, Number(operation.raw.part ?? 1)*areas.length-index));
}
