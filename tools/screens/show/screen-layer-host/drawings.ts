// tools/screens/show/screen-layer-host/drawings.ts
//
// What you draw becomes something you can give away: the sheet of paper you draw on, the picture of it for an AI, and the page
// that comes back. A drawing and a page are things on the layer like a note is, so they're kept and hidden with the others.

import type { MarkMaterialPath } from '../../../addressed-marks/read-data/addressed-marks.ts';
import { inDots, paint, pen, type Stroke, type View } from './ink.ts';
import { inkOf, inPaintOrder } from './ribbon.ts';
import { isArea } from './pen.ts';
import { turn } from './motion.ts';
import { el, iconButton } from './parts.ts';
import { Sheet, layPaper, type SheetShown } from './sheet.ts';
import type { Box, Given, PlacedItemRecord, Receiver } from './types.ts';

/** What the drawings need from the page they're on. */
export interface Around {
  /** The part of all screens that this page shows, and whether it speaks for the others. None in a browser. */
  screen: { here: Box; main: boolean } | null;
  isDrawing(): boolean;
  items(): readonly PlacedItemRecord[];
  /** Every line that wasn't erased, also one on a sheet that lies aside. */
  lines(): readonly MarkMaterialPath[];
  /** Whether nothing hides it: its layer shows, and its maker, and it hasn't faded. */
  shows(path: MarkMaterialPath): boolean;
  isYours(maker?: string): boolean;
  put(item: Partial<PlacedItemRecord> & { kind: string }): void;
  remove(id: string): void;
  stroke(path: MarkMaterialPath): Stroke | null;
  /** A thin line, a shape or words, as they stand on the screen. */
  plain(draw: CanvasRenderingContext2D, path: MarkMaterialPath, edge: boolean): void;
  box(path: MarkMaterialPath): Box;
  tell(type: string, what: Record<string, unknown>): void;
  changed(): void;
  /** A page has come, and in a browser nobody else puts the pen away for it. */
  rest(): void;
}

/** The clear picture for cutting out a piece has at most this many dots on its longer side. */
const MOST_DOTS = 2000;
/** The room a sheet leaves to what is around it: a little, below for the drawing bar, and at the sides. */
const ROOM = { near: 11, bottom: 88, side: 0.09 };

/** How long somebody has to say that they have it, in thousandths of a second. */
const ON_ITS_WAY = 20_000;

/** A drawing, or what is left to say about one that is gone. */
type Home = Pick<PlacedItemRecord, 'id' | 'data'>;

/** Which line belongs to which drawing. */
interface Belongs {
  items: readonly PlacedItemRecord[];
  homeOf(path: MarkMaterialPath): Home | undefined;
  /** Whether it's on this drawing. What you rubbed out without a sheet may be on several. */
  isOn(path: MarkMaterialPath, drawing: Home): boolean;
  /** The drawings whose page is there. */
  answered: ReadonlySet<string>;
}

const bodyOf = (path: MarkMaterialPath) => path.operation.body.raw as { on?: string; rubs?: boolean };
const isPaint = (path: MarkMaterialPath) => !bodyOf(path).rubs;
/** It was rubbed over the bare screen, so it took from everything that lay there. */
const isLooseRub = (path: MarkMaterialPath) => !isPaint(path) && !bodyOf(path).on;
const boxOf = ({ x, y, width, height }: Pick<PlacedItemRecord,'x'|'y'|'width'|'height'>): Box => [x, y, width, height];
export type PicturePose = { ref: string; offset: [number,number]; scale: number; angle: number };
type Picture = {
  picture_place: Pick<PlacedItemRecord,'x'|'y'|'width'|'height'>;
  picture_pose?: PicturePose;
};
const meet = (a: Box, b: Box) => a[0] < b[0] + b[2] && b[0] < a[0] + a[2] && a[1] < b[1] + b[3] && b[1] < a[1] + a[3];
const shared = (a: Box, b: Box) =>
  Math.max(0, Math.min(a[0] + a[2], b[0] + b[2]) - Math.max(a[0], b[0])) * Math.max(0, Math.min(a[1] + a[3], b[1] + b[3]) - Math.max(a[1], b[1]));
const version = (page: PlacedItemRecord) => Number(page.data.version ?? 1);

/** What this Mac has seen of each page, also before a restart. */
const SEEN_KEY = 'sl:pages-seen:v1';
function seenBefore(): Record<string, number> {
  try {
    return JSON.parse(window.localStorage.getItem(SEEN_KEY) ?? '{}') as Record<string, number>;
  } catch {
    return {};
  }
}

function around(boxes: readonly Box[], more: number): Box {
  const [left, top] = [Math.min(...boxes.map((box) => box[0])) - more, Math.min(...boxes.map((box) => box[1])) - more];
  return [
    Math.floor(left), Math.floor(top),
    Math.ceil(Math.max(...boxes.map((box) => box[0] + box[2])) + more - left), Math.ceil(Math.max(...boxes.map((box) => box[1] + box[3])) + more - top),
  ];
}

export class Drawings {
  /** The sheet you draw on. It lies over the things on the layer and under the lines. */
  readonly paper = el('div', 'sl-paper', { hidden: true, data: { testid: 'paper' } });
  /** The pages that came back, when no app gives them a window. */
  readonly pages = el('div', 'sl-pages');
  receiver: Receiver | null = null;
  /** The drawing on its way to an AI, and the name of the AI once it has it. */
  handed: { id: string; name?: string } | null = null;
  /** What the menu bar and the Dock take at each edge of this screen: top, right, bottom, left. */
  taken: [number, number, number, number] = [37, 0, 0, 0];
  /** Since when the pen is out. What you drew before belongs to another time. */
  private since = '';
  private wasNew = false;
  private told = new Map<string, string>();
  /** Which version of each page has been seen, and which one stands in its window. */
  private seen = new Map<string, number>();
  private standing = new Map<string, number>();
  /** What this page gave away, and what's true of it once somebody has it. The pages on the other screens hear of it, and one has to write it down. */
  private gave = new Map<string, Picture & { refs: string[]; given_at: string; page?: string }>();
  private known: Belongs | null = null;
  private frames = new Map<string, { root: HTMLElement; frame: HTMLIFrameElement; sheet: Sheet | null; shows: string }>();

  constructor(private page: Around) {}

  // The sheet

  /** The sheet on this screen: the newest one no page has come for. */
  sheet(): PlacedItemRecord | undefined {
    const { items, answered } = this.belongs();
    return items.filter((item) =>
      item.kind === 'drawing' && Number(item.data.paper) > 0 && this.page.isYours(item.made_by) && this.isHere(boxOf(item)) && !answered.has(item.id)).at(-1);
  }

  /** The sheet, while it lies there. It's only there while you draw. */
  lying(): PlacedItemRecord | undefined {
    const sheet = this.page.isDrawing() ? this.sheet() : undefined;
    return sheet?.data.away ? undefined : sheet;
  }

  /** How many sheets lie there now: none, one you can see through, or two. */
  sheets(): 0 | 1 | 2 {
    const sheet = this.lying();
    return !sheet ? 0 : Number(sheet.data.paper) === 1 ? 1 : 2;
  }

  /** One more sheet. The third time you put them aside, with what you drew on them. */
  pull(view: Box): void {
    const sheet = this.sheet();
    if (!sheet) {
      const [top, right, bottom, left] = this.taken;
      const side = Math.max(Math.round(view[2] * ROOM.side), left + ROOM.near, right + ROOM.near);
      this.page.put({
        id: this.name(), kind: 'drawing', title: 'Drawing', x: view[0] + side, y: view[1] + top + ROOM.near,
        width: view[2] - side * 2, height: view[3] - top - ROOM.near - ROOM.bottom - bottom,
        // It slides in under what you've just drawn, so that's on it now.
        data: { paper: 1, refs: this.withRubs(this.newLines()).map((path) => path.operation.id) },
      });
    } else if (sheet.data.away) this.page.put({ ...sheet, data: { ...sheet.data, away: false, paper: 1 } });
    else if (Number(sheet.data.paper) === 1) this.page.put({ ...sheet, data: { ...sheet.data, paper: 2 } });
    else if (this.linesOf(sheet).length === 0) this.page.remove(sheet.id);
    else this.page.put({ ...sheet, data: { ...sheet.data, away: true } });
    this.page.changed();
  }

  /** The sheet that something new is on, as soon as it reaches over it. */
  under(box: Box): string | undefined {
    const sheet = this.lying();
    return sheet && meet(boxOf(sheet), box) ? sheet.id : undefined;
  }

  /** Tells of each line whether it isn't on the screen now: a sheet covers it, its own sheet lies aside, or the page made from it is there. */
  away(): (path: MarkMaterialPath) => boolean {
    const sheet = this.lying();
    const { homeOf, isOn, answered } = this.belongs();
    return (path) => {
      const isHere = sheet !== undefined && isOn(path, sheet);
      if (sheet && (isHere || meet(boxOf(sheet), this.page.box(path)))) return !isHere;
      const home = homeOf(path);
      // What you rubbed out without a sheet stays rubbed out, also when the lines you meant are on a page by now.
      if (!home || isLooseRub(path)) return false;
      return Number(home.data.paper) > 0 || answered.has(home.id);
    };
  }

  /** Looked up once, and again only when a thing on the layer changed: for thousands of lines, one by one takes too long. */
  private belongs(): Belongs {
    const items = this.page.items();
    if (this.known?.items === items) return this.known;
    const drawings = items.filter((item) => item.kind === 'drawing');
    const answered = new Set(drawings.filter((item) => this.answer(item)).map((item) => item.id));
    const byId = new Map(drawings.map((item) => [item.id, item]));
    const given = new Map<string, PlacedItemRecord[]>();
    for (const item of drawings) {
      // A drawing without paper that nobody took is only lines again.
      if (!(Number(item.data.paper) > 0 || this.isGiven(item) || answered.has(item.id))) continue;
      for (const ref of refsOf(item)) {
        const others = given.get(ref);
        if (others) others.push(item);
        else given.set(ref, [item]);
      }
    }
    const homeOf = (path: MarkMaterialPath): Home | undefined => {
      const { on } = bodyOf(path);
      const by = given.get(path.operation.id)?.at(-1);
      // A sheet that is gone took its lines with it.
      const sheet: Home | undefined = on ? byId.get(on) ?? { id: on, data: { paper: 1 } } : undefined;
      // What you drew on it after you gave it away isn't on the page that came, so it stays where it is.
      return sheet && (sheet === by || !answered.has(sheet.id)) ? sheet : by;
    };
    const isOn = (path: MarkMaterialPath, { id }: Home) =>
      homeOf(path)?.id === id || (isLooseRub(path) && (given.get(path.operation.id)?.some((item) => item.id === id) ?? false));
    this.known = { items, answered, homeOf, isOn };
    return this.known;
  }

  /** Somebody has it, or it's on its way to them. */
  private isGiven({ id, data }: Home): boolean {
    return Boolean(data.to_actor_id) || id === this.handed?.id;
  }

  /** The page that says it answers this drawing. In the app it counts once its window stands there. */
  private answer({ id }: Home): PlacedItemRecord | undefined {
    return this.page.items().find((item) => item.kind === 'page' && (!this.page.screen || this.standing.get(item.id) === version(item))
      && Array.isArray(item.data.answers) && item.data.answers.includes(id));
  }

  // Giving it away

  drawingIsOpen(isOpen: boolean): void {
    if (isOpen) this.since = new Date().toISOString();
    this.draw();
  }

  /** Whether there's something nobody has yet. */
  isNew(): boolean {
    return this.newLines().length > 0;
  }

  canGive(): boolean {
    return this.toGive().lines.length > 0;
  }

  /** The drawing for an AI: its picture, where it is, and the words in it. Asking for it sends it on its way. */
  async give(): Promise<Given | null> {
    const { sheet, lines } = this.toGive();
    if (lines.length === 0) return null;
    const paint = lines.filter(isPaint);
    const ink = around(paint.map(path => this.painted(path)), sheet ? 0 : 8);
    const box = sheet ? around([boxOf(sheet),ink],0) : ink;
    const [x, y, width, height] = box;
    const again = sheet ?? this.nobodys(lines);
    const paper = Number(sheet?.data.paper ?? 0);
    // On white paper you begin something new. In the app a page may lie under other windows, so the app says which one you see.
    const below = paper === 2 || this.page.screen ? undefined
      : this.page.items().find((item) => item.kind === 'page' && shared(boxOf(item), box) > width * height * 0.6);
    const id = again?.id ?? this.name();
    const handed = { id };
    [this.handed, this.known] = [handed, null];
    window.setTimeout(() => {
      if (this.handed === handed) this.notGiven(id);
    }, ON_ITS_WAY);
    const anchor = paint[0];
    const picture: Picture = {
      picture_place: {x,y,width,height},
      picture_pose: anchor && {ref:anchor.ref,offset:anchor.offset ?? [0,0],scale:anchor.scale ?? 1,angle:anchor.rotationDeg ?? 0},
    };
    const news = { ...picture, refs: lines.map(path => path.operation.id), given_at: new Date().toISOString(),
      ...(below ? { page: below.id } : {}) };
    this.gave.set(id, news);
    // Somebody may have it already, as it was before. That stays true until somebody has this one.
    this.page.put({
      title: 'Drawing', ...again, id, kind: 'drawing', ...(sheet ?? {x,y,width,height}),
      data: again?.data.to_actor_id ? again.data : { paper, ...news },
    });
    return {
      id, place: { x, y, width, height }, paper: paper === 2,
      picture: this.pictureOf(lines, box, this.ground(lines, paper > 0)).toDataURL('image/png'),
      clear: this.pictureOf(lines, box, null).toDataURL('image/png'),
      words: lines.flatMap((path) => (path.text ? [path.text.content] : [])),
    };
  }

  /** Where the marks in the sent picture lie now, using the same scale and turn as its first line. */
  replyPose(id: string, sent?: PicturePose) {
    const item = this.page.items().find(one => one.id === id && one.kind === 'drawing');
    const then = sent ?? (item?.data as Partial<Picture> | undefined)?.picture_pose;
    if (!then || !Number.isFinite(then.scale) || then.scale <= 0 || !Number.isFinite(then.angle) ||
        !Array.isArray(then.offset) || then.offset.length!==2 || !then.offset.every(Number.isFinite)) return;
    const now = this.page.lines().find(line => line.ref === then.ref);
    if (!now) return;
    const scale = (now.scale ?? 1)/then.scale, angle = (now.rotationDeg ?? 0)-then.angle;
    const [x,y] = turn(then.offset,{origin:[0,0],scale,angle});
    const [a,b] = now.offset ?? [0,0];
    return {scale, rotation_deg:angle, origin:[0,0], offset:[a-x,b-y], group:now.group};
  }

  /** Somebody has it now. */
  given(id: string, who: Receiver): void {
    [this.handed, this.known] = [{ id, name: who.name }, null];
    const news = this.gave.get(id);
    const item = news && this.page.items().find((one) => one.id === id);
    if (item) this.page.put({ ...item, data: { ...item.data, ...news, to_actor_id: who.id, to: who.name } });
  }

  /** Nobody has it: it's yours to give again. */
  notGiven(id: string): void {
    if (this.handed?.id !== id || this.handed.name) return;
    [this.handed, this.known] = [null, null];
    this.page.changed();
  }

  /** The app looked: this page can be seen under the drawing, so that one is to change. */
  drawnOn(id: string, page: string): void {
    const news = this.gave.get(id);
    if (news) news.page = page;
  }

  /** The app says this version of a page stands in its window now, or that none does. Until then your drawing stays where it is. */
  stands(id: string, now: number): void {
    this.standing.set(id, now);
    this.known = null;
    if (now > 0) {
      const there = this.page.items().filter((item) => item.kind === 'page').map((item) => item.id);
      const seen = Object.fromEntries(Object.entries({ ...seenBefore(), [id]: now }).filter(([page]) => there.includes(page)));
      try {
        window.localStorage.setItem(SEEN_KEY, JSON.stringify(seen));
      } catch {
        // Nowhere to keep it: after a restart the page comes once more as a new one.
      }
    }
    this.page.changed();
  }

  private linesOf(sheet: Home): MarkMaterialPath[] {
    const { isOn } = this.belongs();
    return this.page.lines().filter((path) => isOn(path, sheet));
  }

  /** What nobody has yet: on the sheet what came since you gave it away, else what you drew since the pen is out. */
  private newLines(): MarkMaterialPath[] {
    const sheet = this.lying();
    if (!sheet) return this.own().filter((path) => this.isFresh(path));
    const given = new Set(this.handed?.id === sheet.id ? this.gave.get(sheet.id)?.refs : sheet.data.to_actor_id ? refsOf(sheet) : []);
    return this.linesOf(sheet).filter((path) => !given.has(path.operation.id) && this.page.shows(path));
  }

  private isFresh(path: MarkMaterialPath): boolean {
    return (path.operation.createdAt ?? '') >= this.since && !this.belongs().homeOf(path);
  }

  /** Your lines right on this screen, without a sheet, as far as you can see them. */
  private own(): MarkMaterialPath[] {
    const { homeOf } = this.belongs();
    const isAway = this.away();
    return this.page.lines().filter((path) => isPaint(path) && !Number(homeOf(path)?.data.paper)
      && this.page.isYours(path.madeBy) && this.isHere(this.page.box(path)) && this.page.shows(path) && !isAway(path));
  }

  private toGive(): { sheet?: PlacedItemRecord; lines: MarkMaterialPath[] } {
    const sheet = this.lying();
    const lines = sheet ? this.linesOf(sheet).filter((path) => this.page.shows(path)) : [];
    if (lines.some(isPaint)) return { sheet, lines };
    const own = this.own();
    const news = own.filter((path) => this.isFresh(path));
    const again = new Set(refsOf(this.nobodys(own)));
    return { lines: this.withRubs([news, own.filter((path) => again.has(path.operation.id)), own].find((some) => some.length > 0) ?? []) };
  }

  /** The drawing without paper that nobody took, if these lines are in it. It's still the same one. */
  private nobodys(lines: readonly MarkMaterialPath[]): PlacedItemRecord | undefined {
    const refs = new Set(lines.map((path) => path.operation.id));
    const { items, answered } = this.belongs();
    return items.filter((item) => item.kind === 'drawing' && !Number(item.data.paper) && !this.isGiven(item) && !answered.has(item.id)
      && refsOf(item).some((ref) => refs.has(ref))).at(-1);
  }

  /** These lines, and what was rubbed out of them since. */
  private withRubs(lines: readonly MarkMaterialPath[]): MarkMaterialPath[] {
    if (lines.length === 0) return [];
    const box = around(lines.map((path) => this.painted(path)), 0);
    const { homeOf } = this.belongs();
    const [all, every] = [new Set(lines), this.page.lines()];
    return every.slice(every.indexOf(lines[0]!)).filter((path) =>
      all.has(path) || (!isPaint(path) && (isLooseRub(path) || !Number(homeOf(path)?.data.paper)) && meet(this.painted(path), box)));
  }

  /** The box of a line as wide as it is painted. */
  private painted(path: MarkMaterialPath): Box {
    const [x, y, width, height] = this.page.box(path);
    const more = path.text ? 0 : (path.style?.strokeWidth ?? 3) / 2;
    return [x - more, y - more, width + more * 2, height + more * 2];
  }

  private pictureOf(lines: readonly MarkMaterialPath[], [left, top, width, height]: Box, ground: string | null): HTMLCanvasElement {
    // On the first picture an AI draws back, one dot for each point of the drawing.
    const scale = ground ? 1 : Math.min(2, MOST_DOTS / Math.max(width, height));
    const view: View = { left, top, width, height, scale };
    const within = inDots(view);
    const picture = el('canvas', '', { width: within.width, height: within.height });
    const draw = pen(picture);
    if (ground) {
      draw.fillStyle = ground;
      draw.fillRect(0, 0, within.width, within.height);
    }
    // The eraser takes from the lines, never from the ground.
    const over = ground && !lines.every(isPaint) ? el('canvas', '', { width: within.width, height: within.height }) : picture;
    const hand = pen(over);
    const plain = (path:MarkMaterialPath, edge:boolean) => {
      hand.save();
      hand.setTransform(view.scale, 0, 0, view.scale, -within.left, -within.top);
      this.page.plain(hand, path, edge);
      hand.restore();
    };
    inPaintOrder(lines.map(path => ({path})), ({path}) => {
      if (inkOf(path) && !path.text && !isArea(path) && !path.operation.body.raw.brush) plain(path,true);
    }, ({path}) => {
      const stroke = this.page.stroke(path);
      if (stroke?.rubs) return;
      if (stroke) paint(hand, { ...stroke, shows: 1 }, view.scale, within);
      else plain(path,false);
    });
    if (over !== picture) draw.drawImage(over, 0, 0);
    return picture;
  }

  /** White, but dark for what was drawn in white over something dark. On paper it's always white. */
  private ground(lines: readonly MarkMaterialPath[], isOnPaper: boolean): string {
    const lights = lines.flatMap((path) => {
      const [red, green, blue] = this.page.stroke(path)?.colour ?? [0, 0, 0];
      return isPaint(path) ? [(red * 0.3 + green * 0.59 + blue * 0.11) / 255] : [];
    });
    return !isOnPaper && lights.length > 0 && lights.reduce((sum, one) => sum + one, 0) / lights.length > 0.82 ? '#17171b' : '#ffffff';
  }

  // The page that comes back

  /** The sheet for a page: the picture of what you gave away for it, and the first line. */
  private sheetOf(page: PlacedItemRecord): SheetShown | null {
    const drawing = this.page.items().find((item) => item.kind === 'drawing' && item.id === page.id.replace(/^page:/, 'drawing:'));
    if (!drawing || version(page) > 1) return null;
    const refs = new Set(refsOf(drawing));
    const lines = this.page.lines().filter((path) => refs.has(path.operation.id) && this.page.shows(path));
    if (lines.length === 0) return null;
    const [left, top, width, height] = boxOf((drawing.data as Partial<Picture>).picture_place ?? drawing);
    const first = lines.find((path) => !path.text && isPaint(path));
    const way = first && this.page.stroke(first)?.ways[0];
    const touches = way ?? first?.coordinateSet.points.map(({ values }) => ({ x: values[0] ?? 0, y: values[1] ?? 0, at: undefined }));
    return {
      lines: this.pictureOf(lines, [left, top, width, height], null).toDataURL('image/png'),
      first: touches ? {
        touches: touches.map(({ x, y, at }) => ({ x: (x - left) / width, y: (y - top) / height, ...(at === undefined ? {} : { at }) })),
        width: (first!.style?.strokeWidth ?? 3) / width,
      } : null,
    };
  }

  /** What was there before is no news, and it stands there until the app says otherwise. A page that came while xDive was away is new in the app. */
  know(items: ReadonlyArray<Partial<PlacedItemRecord>>): void {
    const before = this.page.screen ? seenBefore() : null;
    for (const { id, kind, data } of items) {
      if (kind !== 'page' || !id) continue;
      const now = Number(data?.version ?? 1), seen = before ? Math.min(now, before[id] ?? 0) : now;
      this.seen.set(id, seen);
      if (seen > 0) this.standing.set(id, now);
    }
  }

  /** Everything here as it is now: the sheet, the pages, and what the app has to know. */
  draw(shown: readonly PlacedItemRecord[] = this.page.items()): void {
    // A page that was taken away is a new one when it comes back.
    const there = new Set(this.page.items().map((item) => item.id));
    for (const versions of [this.seen, this.standing]) for (const id of versions.keys()) if (!there.has(id)) versions.delete(id);
    this.drawPaper();
    this.showPages(shown.filter((item) => item.kind === 'page'));
    const isNew = this.isNew();
    // You drew more, or the page is there: from now on the button is for the next one.
    if (this.handed && (this.belongs().answered.has(this.handed.id) || (this.handed.name && isNew))) [this.handed, this.known] = [null, null];
    if (isNew !== this.wasNew) this.page.tell('drawing:new', { isNew });
    this.wasNew = isNew;
  }

  private drawPaper(): void {
    const sheet = this.lying();
    const was = this.paper.dataset.sheet;
    if (!sheet) {
      this.paper.hidden = true;
      delete this.paper.dataset.sheet;
      return;
    }
    Object.assign(this.paper.style, { left: `${sheet.x}px`, top: `${sheet.y}px`, width: `${sheet.width}px`, height: `${sheet.height}px` });
    const shows = `${sheet.width} ${sheet.height} ${sheet.data.paper} ${devicePixelRatio}`;
    if (this.paper.dataset.shows !== shows) {
      const scale = Math.min(2, devicePixelRatio || 1);
      const canvas = el('canvas', '', { width: Math.round(sheet.width * scale), height: Math.round(sheet.height * scale) });
      layPaper(canvas.getContext('2d')!, canvas.width, canvas.height, scale, Number(sheet.data.paper) === 1 ? 0.72 : 1);
      this.paper.replaceChildren(canvas);
      this.paper.dataset.shows = shows;
    }
    this.paper.dataset.sheets = String(sheet.data.paper);
    this.paper.hidden = false;
    if (was !== sheet.id) this.paper.animate(
      matchMedia('(prefers-reduced-motion: reduce)').matches ? [{ opacity: 0 }, { opacity: 1 }] : [{ translate: '0 -108%' }, { translate: '0 0' }],
      { duration: 300, easing: 'cubic-bezier(0.2, 0.8, 0.2, 1)' },
    );
    this.paper.dataset.sheet = sheet.id;
  }

  private showPages(pages: readonly PlacedItemRecord[]): void {
    if (this.page.screen) return this.tellPages(pages);
    const there = new Set(pages.map((page) => page.id));
    for (const [id, one] of this.frames) {
      if (there.has(id)) continue;
      one.sheet?.stop();
      one.root.remove();
      this.frames.delete(id);
    }
    for (const page of pages) this.showPage(page);
  }

  /** In the app a page is a window. The page of the main screen speaks for all of them. */
  private tellPages(pages: readonly PlacedItemRecord[]): void {
    if (!this.page.screen!.main) return;
    const there = new Map(pages.map((page) => [page.id, page]));
    for (const id of this.told.keys()) {
      if (there.has(id)) continue;
      this.told.delete(id);
      this.page.tell('page:gone', { id });
    }
    for (const [id, page] of there) {
      const { url, source } = page.data;
      // Where it stands is the window's to say, or it would be told its own steps.
      const now = JSON.stringify([url, version(page), page.title, page.made_by]);
      if (this.told.get(id) === now) continue;
      this.told.set(id, now);
      const isNew = this.isNewPage(page);
      this.page.tell('page:there', {
        id, url, title: page.title ?? '', made_by: page.made_by, source, version: version(page),
        x: page.x, y: page.y, width: page.width, height: page.height, isNew, sheet: isNew ? this.sheetOf(page) : null,
      });
    }
  }

  /** Nobody has seen this version yet. An older one that comes back is no news. */
  private isNewPage(page: PlacedItemRecord): boolean {
    const seen = this.seen.get(page.id) ?? 0;
    this.seen.set(page.id, Math.max(seen, version(page)));
    return version(page) > seen;
  }

  /** In a browser it's a closed frame, right where you drew. */
  private showPage(page: PlacedItemRecord): void {
    let one = this.frames.get(page.id);
    if (!one) {
      const frame = el('iframe', '', { title: page.title || 'Page', data: { testid: 'page-frame' } });
      frame.setAttribute('sandbox', 'allow-scripts allow-forms allow-popups allow-pointer-lock allow-modals');
      const again = iconButton('Paper', 'Cover it again', () => {
        const { sheet } = this.frames.get(page.id)!;
        sheet?.cover();
      }, { data: { testid: 'cover-again' } });
      const root = el('div', 'sl-page', { data: { itemId: page.id } }, frame, el('div', 'sl-page-top', {}, again,
        iconButton('Close', 'Close', () => this.page.remove(page.id), { data: { testid: 'close-page' } })));
      this.pages.append(root);
      one = { root, frame, sheet: null, shows: '' };
      this.frames.set(page.id, one);
    }
    Object.assign(one.root.style, { left: `${page.x}px`, top: `${page.y}px`, width: `${page.width}px`, height: `${page.height}px` });
    const shows = `${page.data.url} ${version(page)}`;
    if (one.shows === shows) return;
    one.shows = shows;
    const { frame, root } = one;
    const isNew = this.isNewPage(page);
    const drawn = isNew ? this.sheetOf(page) : null;
    if (isNew && this.page.isDrawing() && !this.isNew()) queueMicrotask(() => this.page.rest());
    if (drawn) {
      const sheet = new Sheet({
        open: (open) => {
          root.classList.toggle('is-covered', open < 1);
          frame.contentWindow?.postMessage({ open }, '*');
        },
      });
      one.sheet = sheet;
      root.append(sheet.root);
      root.classList.add('is-covered', 'has-sheet');
      void sheet.show(drawn).then(() => {
        const isThere = () => void sheet.run();
        if (document.hasFocus()) window.setTimeout(isThere, 900);
        else window.addEventListener('pointermove', isThere, { once: true });
      });
    }
    frame.src = String(page.data.url ?? 'about:blank');
  }

  private isHere(box: Box): boolean {
    return !this.page.screen || meet(this.page.screen.here, box);
  }

  private name(): string {
    return `drawing:${Array.from(crypto.getRandomValues(new Uint8Array(8)), (one) => (one % 36).toString(36)).join('')}`;
  }
}

const refsOf = (drawing?: Home): string[] => (Array.isArray(drawing?.data.refs) ? drawing.data.refs.map(String) : []);
