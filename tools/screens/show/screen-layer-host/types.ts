// tools/screens/show/screen-layer-host/types.ts
//
// Shared runtime types for the composable Screen-Layer Host.

import type {
  MarkOperationRecord,
  MarkStyleRecord,
  MarkToolRecord,
  MarkTarget,
} from '../../../addressed-marks/read-data/addressed-marks.ts';
import type { CanvasCamera } from '../../../graph-canvas/show/types.ts';

export type ToolbarDockEdge = 'bottom' | 'top' | 'left' | 'right' | 'floating';

export interface ToolbarPosition {
  x: number;
  y: number;
}

export interface LayerRecord {
  path: string;
  name: string;
  made_by: string;
  visible: boolean;
  locked?: boolean;
  opacity?: number;
  selected?: boolean;
  order?: number;
  parent_id?: string | null;
  blend_mode?: string;
  look_ref?: string;
  accent?: string;
  theme?: Record<string, unknown>;
  merged_from_layers?: string[];
  silenced?: boolean;
}

export interface SessionSnapshotRecord {
  id: string;
  name: string;
  created_at: string;
  event_count: number;
  duration_ms: number;
  operations: Record<string, unknown>[];
  items: PlacedItemRecord[];
  layers: LayerRecord[];
  camera: CanvasCamera;
}

export interface ReplayState {
  active: boolean;
  sessionId: string | null;
  playing: boolean;
  atIndex: number;
  totalEvents: number;
  positionRatio: number;
  atMs: number;
  durationMs: number;
}

export interface RecipeVersionTree {
  rootId: string;
  headId: string;
  heads: string[];
  versions: Record<string, RecipeVersionNode>;
  childrenByParent: Record<string, string[]>;
}

export interface RecipeVersionNode {
  id: string;
  parentId: string | null;
  revertedToId?: string;
  actor: string;
  createdAt: string;
  note: string;
  kind: 'root' | 'patch' | 'revert';
  ops: unknown[];
  depth: number;
  recipe: unknown;
}

export interface ItemLinkRecord {
  id: string;
  from_id: string;
  to_id: string;
  label?: string;
  made_by?: string;
  created_at?: string;
}

export interface ItemCommentRecord {
  id: string;
  item_id: string;
  text: string;
  made_by: string;
  parent_comment_id?: string | null;
  created_at: string;
}

export interface ItemFadePolicy {
  hold_ms: number;
  fade_ms: number;
  tick_ms: number;
}

export type FilterTimeWindow = 'all' | '5m' | '1h';

export interface ScreenLayerFilterState {
  madeBy: string | null;
  kind: string | null;
  timeWindow: FilterTimeWindow;
  layerPath: string | null;
}

export interface ItemCropSpec {
  x: number;
  y: number;
  width: number;
  height: number;
  unit?: 'ratio' | 'px' | string;
}

export interface ItemMediaAnchor {
  media_ref: string;
  time_ms: number;
  duration_ms?: number;
}

export interface ItemReactionSummary {
  item_id: string;
  reactions: Record<string, string[]>;
  votes: Record<string, number>;
  score: number;
}

export interface SpotlightState {
  item_id: string | null;
  dim_opacity: number;
}

export interface SpatialAudioParams {
  item_id: string;
  layer_path: string;
  center: { x: number; y: number };
  viewport: { width: number; height: number };
  pan: number;
  elevation: number;
  gain: number;
  silenced: boolean;
  effective_gain: number;
}

export interface AudioLogEntry {
  kind: 'sfx' | 'mood' | 'cue' | 'spatial';
  name: string;
  layer_path: string;
  played: boolean;
  suppressed_reason: string | null;
  pan: number;
  gain: number;
  at: string;
}

export interface ReactionBurstEvent {
  id: string;
  emoji: string;
  made_by: string;
  item_id?: string | null;
  layer_path: string;
  x: number;
  y: number;
  count: number;
  at: string;
}

export interface ItemPinnedReasonRecord {
  id: string;
  item_id: string;
  action_id?: string | null;
  reason: string;
  evidence?: string[];
  made_by: string;
  created_at: string;
}

export interface ItemSeenRecord {
  actor_id: string;
  first_seen_at: string;
  last_seen_at: string;
  count: number;
  surface?: string;
}

export interface SingleFocusState {
  enabled: boolean;
  layer_path: string | null;
  focused_item_id: string | null;
  queue: string[];
  index: number;
  hidden_count?: number;
}

export interface LowVisionState {
  zoom: number;
  high_contrast: boolean;
  speak_descriptions: boolean;
  last_description?: Record<string, unknown> | null;
}

export interface ReadAloudState {
  item_id: string | null;
  words: Array<{ index: number; word: string; start: number; end: number }>;
  word_index: number;
  rate_wpm: number;
  playing: boolean;
  dyslexia_font: boolean;
  active_word?: { index: number; word: string; start: number; end: number } | null;
}

export interface KillSwitchState {
  engaged: boolean;
  engaged_by: string | null;
  engaged_at: string | null;
  reason: string;
  item_id: string | null;
}

export interface PlacedItemRecord {
  id: string;
  kind: string;
  layer_path: string;
  made_by: string;
  title?: string;
  x: number;
  y: number;
  width: number;
  height: number;
  rotation_deg?: number;
  crop?: ItemCropSpec | null;
  locked?: boolean;
  locked_by?: string | null;
  last_acted_by?: string | null;
  last_input_modality?: string | null;
  media_anchor?: ItemMediaAnchor | null;
  reactions?: Record<string, string[]>;
  votes?: Record<string, number>;
  pinned_reasons?: ItemPinnedReasonRecord[];
  seen_by?: ItemSeenRecord[];
  z_index?: number;
  selected?: boolean;
  reason?: string;
  step_id?: string;
  job_id?: string;
  ttl_mode?: 'job' | 'age' | string;
  fade_policy?: ItemFadePolicy;
  created_at?: string;
  updated_at?: string;
  data: Record<string, unknown>;
  /** Optional append-only recipe version tree for interactive screen/widget items. */
  version_tree?: RecipeVersionTree;
}

export type PointerStyleMode = 'standard' | 'stretchy_arm';

export interface StickerCatalogEntry {
  id: string;
  slug: string;
  pack_id?: string;
  label: string;
  category: string;
  tags?: string[];
  media_kind?: string;
  animated?: boolean;
  file?: string;
  asset_url?: string;
  url?: string;
  mime?: string;
  transparent?: boolean;
  default_size?: { width: number; height: number };
  data_uri?: string;
}

export interface ActorCursorRecord {
  actor_id: string;
  x: number;
  y: number;
  updated_at?: number;
  label?: string;
  poking?: boolean;
}

export interface ClutterBudgetPolicy {
  max_visible_items: number;
  active_speech_focus_window_ms: number;
  auto_collapse_unrelated: boolean;
  min_keyword_length?: number;
}

export interface SpeechFocusState {
  utterance: string;
  keywords: string[];
  actor: string | null;
  updated_at_ms: number;
}

export interface ClutterMetrics {
  totalItems: number;
  expandedItems: number;
  collapsedPills: number;
  maxVisibleItems: number;
  budgetRespected: boolean;
  activeUtterance: string;
  activeKeywords: string[];
}

export interface ScreenLayerState {
  target: MarkTarget;
  interactive: boolean;
  camera: CanvasCamera;
  followActorId: string | null;
  cursors: Record<string, ActorCursorRecord>;
  layers: LayerRecord[];
  activeLayerPath: string;
  soloLayerPath: string | null;
  selectedLayerPaths: string[];
  actor: string;
  styles: MarkStyleRecord[];
  tools: MarkToolRecord[];
  operations: MarkOperationRecord[];
  items: PlacedItemRecord[];
  links: ItemLinkRecord[];
  commentsByItem: Record<string, ItemCommentRecord[]>;
  filters: ScreenLayerFilterState;
  makers: MakersShown;
  defaultMarkFade: ItemFadePolicy | null;
  selectedToolId: string;
  selectedStyleId: string;
  strokeWidth: number;
  textFontFamily: string;
  textFontSize: number;
  selectedItemId: string | null;
  selectedMarkRef: string | null;
  toolbarVisible: boolean;
  toolbarDock: ToolbarDockEdge;
  toolbarPosition: ToolbarPosition | null;
  panel: DrawingPanel | null;
  sessions: SessionSnapshotRecord[];
  replay: ReplayState;
  themeId: string;
  themeScheme: 'dark' | 'light';
  clutterBudget: ClutterBudgetPolicy;
  speechFocus: SpeechFocusState;
  expandedItemIds: string[];
  selectedItemIds: string[];
  spotlight: SpotlightState;
  mediaPlaybackByRef: Record<string, number>;
  reactionsByItem: Record<string, ItemReactionSummary>;
  silencedLayers: Record<string, boolean>;
  workMoodByLayer: Record<string, string>;
  killSwitch: KillSwitchState;
  singleFocus: SingleFocusState;
  lowVision: LowVisionState;
  readAloud: ReadAloudState;
  pointerStyle: PointerStyleMode;
}

/** What is open at the drawing bar. */
export type DrawingPanel = 'pens' | 'stickers' | 'more' | 'layers' | 'replay';

/** Whose things show: each maker by name, and everybody else. `people`: the faces at the drawing bar. */
export interface MakersShown {
  others: boolean;
  by: Record<string, boolean>;
  people?: PersonHere[];
  names?: Record<string, string>;
}

/** Somebody whose things are here. `makers`: the names they made them under. */
export interface PersonHere {
  id: string;
  name: string;
  isYou: boolean;
  face: string;
  shown: boolean;
  makers: string[];
}

/** Left, top, width and height, in the points all screens share. */
export type Box = [number, number, number, number];

/** The screen this page lies on, whether it is the main one, and every screen there is now. */
export interface OwnScreen {
  sharedHistory?: boolean;
  here: Box;
  main: boolean;
  all: Box[];
}

/** Who gets a drawing: an AI, its name and its picture. */
export interface Receiver {
  id: string;
  name: string;
  face: string;
}

/** A drawing on its way to an AI. `place` is in the points all screens share, the pictures are PNGs as links. */
export interface Given {
  id: string;
  place: { x: number; y: number; width: number; height: number };
  /** On a sheet nobody can see through, so what lies under it doesn't matter. */
  paper: boolean;
  picture: string;
  /** The same on clear ground. */
  clear: string;
  words: string[];
}

/** Something on its way to the service: a line, a note, a layer. */
export interface Saving {
  path: string;
  body: Record<string, unknown>;
  method: 'POST' | 'PATCH' | 'DELETE';
}

/** One thing on the layer. `kind` is an item's kind, or `mark` for a line. */
export interface MadeThing {
  id: string;
  by: string;
  kind: string;
}

export interface BridgeEvent {
  type: string;
  payload: Record<string, unknown>;
}

export type BridgeEventListener = (event: BridgeEvent) => void;

export interface XdiveLayerBridge {
  /** What the menu bar and the Dock take at each edge of this screen: top, right, bottom, left. The bar and the sheet stand beside them. */
  setTaken(taken: [number, number, number, number]): void;
  setLoudness(share: number): void;
  setInteractive(interactive: boolean): void;
  getInteractive(): boolean;
  setState(partial: Record<string, unknown>): void;
  getState(): ScreenLayerState;
  editInk(by: string, request: Record<string, unknown>): unknown;
  clearInk(by: string, ids: string[], area?: [number, number, number, number]): number;
  dismissInk(): void;
  restAt(x?: number, y?: number): void;
  turnInk(kind:string,scale:number,angle:number): void;
  pullInk(kind:string,x:number,y:number,at:number): void;
  carryInk(move: import('./hand.ts').Carry): void;
  inkFrame(rows: import('./pen.ts').PenFrame[]): void;
  pushOperation(operation: Record<string, unknown>): void;
  pushStyle(style: Record<string, unknown>): void;
  pushTool(tool: Record<string, unknown>): void;
  putItem(item: Partial<PlacedItemRecord> & { kind: string }): PlacedItemRecord;
  moveItem(id: string, x: number, y: number): void;
  resizeItem(id: string, width: number, height: number): void;
  removeItem(id: string): void;
  linkItems(fromId: string, toId: string, label?: string): ItemLinkRecord;
  unlinkItems(linkId: string): void;
  addComment(itemId: string, text: string, parentCommentId?: string | null): ItemCommentRecord;
  getItemWhy(itemId: string, question?: string): Promise<Record<string, unknown>>;
  setFilters(partial: Partial<ScreenLayerFilterState>): void;
  setMakers(makers: MakersShown): void;
  whose(): MadeThing[];
  /** What you drew, for an AI. Asking for it gives it away. */
  drawing(): Promise<Given | null>;
  /** This AI has it now. */
  given(id: string, who: Receiver): void;
  /** The service took your answer to a question. The app tells it too, for a page that has no line to the service just now. */
  answered(decision: Record<string, unknown>): void;
  /** Nobody has it: it's yours to give again. */
  notGiven(id: string): void;
  /** This page can be seen under the drawing, so that one is to change. */
  drawnOn(id: string, page: string): void;
  /** This version of a page stands in its window now. */
  stands(id: string, version: number): void;
  setReceiver(who: Receiver | null): void;
  /** What the service doesn't have yet, with the words you were writing: the app gives it to the page that comes after this one. */
  unsaved(): Saving[];
  /** True once it's taken over. */
  save(more: Saving[]): boolean;
  takeAway(makers: string[]): void;
  inkHistory(back: boolean, again: boolean): void;
  inkStep(key: number, result: import('./steps.ts').StepResult): void;
  undo(): boolean;
  redo(): boolean;
  finishJob(jobId: string): string[];
  setDefaultMarkFade(fade: ItemFadePolicy | null): void;
  setLayers(layers: LayerRecord[]): void;
  setActiveLayer(layerPath: string): void;
  toggleLayer(layerPath: string): void;
  setLayerOpacity(layerPath: string, opacity: number): void;
  selectLayers(layerPaths: string[]): void;
  mergeSelectedLayers(targetName?: string): LayerRecord | null;
  viewAllLayers(): void;
  setLayerLook(
    layerPath: string,
    look: { look_ref?: string; accent?: string; theme?: Record<string, unknown> },
  ): void;
  setToolbarPosition(pos: ToolbarPosition | null, dock?: ToolbarDockEdge): void;
  saveSession(name?: string): SessionSnapshotRecord;
  listSessions(): SessionSnapshotRecord[];
  replaySession(
    sessionId: string,
    options?: { positionRatio?: number; atIndex?: number; atMs?: number; play?: boolean },
  ): void;
  exitReplay(): void;
  patchScreenItem(itemId: string, ops: unknown[], actor?: string, note?: string): RecipeVersionNode;
  revertScreenItem(itemId: string, targetVersionId: string, actor?: string): RecipeVersionNode;
  respondDecision(itemId: string, choiceId: string, modality?: string): void;
  reviseDraftLine(draftId: string, lineSelector: number | string, newText: string, actor?: string): void;
  setSpeechFocus(utterance: string, keywords?: string[], nowMs?: number): ClutterMetrics;
  getClutterMetrics(): ClutterMetrics;
  syncWindowBounds(
    windowId: string,
    newFrame: { x: number; y: number; width: number; height: number },
    scrollDX?: number,
    scrollDY?: number,
  ): number;
  rotateItem(id: string, rotationDeg: number): void;
  cropItem(id: string, crop: ItemCropSpec | null): void;
  lockItem(id: string, locked: boolean, actor?: string): boolean;
  pinToMediaMoment(id: string, mediaRef: string, timeMs: number, durationMs?: number): void;
  setMediaPlaybackTime(mediaRef: string, timeMs: number | null): void;
  reactToItem(itemId: string, reaction: string, actor?: string, vote?: number): ItemReactionSummary;
  setSpotlight(itemId: string | null, dimOpacity?: number): SpotlightState;
  autoArrange(layout: 'grid' | 'flow' | 'timeline', opts?: { layerPath?: string; columns?: number }): number;
  searchAcrossLayers(query: string, mode?: 'all' | 'words' | 'look' | 'sound'): { items: PlacedItemRecord[]; total: number };
  setLayerSilence(layerPath: string, silenced: boolean): boolean;
  isLayerSilenced(layerPath?: string): boolean;
  setWorkMood(mood: string, layerPath?: string): { mood: string; layer_path: string; played: boolean };
  getWorkMood(layerPath?: string): string | null;
  triggerSoundEffect(eventType: string, opts?: { layerPath?: string; itemId?: string }): AudioLogEntry;
  emitAudioCue(cue: string, opts?: { layerPath?: string; itemId?: string; pan?: number; panTo?: number }): AudioLogEntry;
  getSpatialAudioParams(itemId: string): SpatialAudioParams | null;
  triggerReactionBurst(opts: { emoji?: string; itemId?: string; x?: number; y?: number; count?: number; layerPath?: string }): ReactionBurstEvent;
  setSingleFocus(opts: { enabled?: boolean; itemId?: string | null; step?: 'next' | 'prev'; layerPath?: string }): SingleFocusState;
  setLowVision(opts: { zoom?: number; highContrast?: boolean }): LowVisionState;
  setReadAloud(opts: Partial<ReadAloudState>): ReadAloudState;
  getAudioLog(): AudioLogEntry[];
  setCamera(camera: Partial<CanvasCamera>): void;
  resetCamera(): void;
  getCamera(): CanvasCamera;
  setFollowActor(actorId: string | null): void;
  pushCursor(cursor: ActorCursorRecord): void;
  placeSticker(sticker: {
    id?: string;
    sticker_id?: string;
    src?: string;
    title?: string;
    x?: number;
    y?: number;
    width?: number;
    height?: number;
    rotation_deg?: number;
    layer_path?: string;
    made_by?: string;
  }): PlacedItemRecord | null;
  setPointerStyle(style: PointerStyleMode): void;
  getPointerStyle(): PointerStyleMode;
  setTheme(theme: string | Record<string, unknown>): void;
  registerLook(id: string, theme: Record<string, unknown>): void;
  getTheme(): { id: string; scheme: 'dark' | 'light'; palette: Record<string, string> };
  onEvent(listener: BridgeEventListener): () => void;
}
