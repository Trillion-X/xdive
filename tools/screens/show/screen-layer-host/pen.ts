/** The native hand supplies geometry once and whenever its target moves.
 * Between those updates only the distance travelled and the opacity change. */
export interface PenFrame {
  id: string;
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
  const sets = lines.filter(points => points.length).map(points => ({ points: points.map(values => ({ values })) }));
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
