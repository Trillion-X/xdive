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

export interface ActorCursorRecord {
  actor_id: string;
  x: number;
  y: number;
  updated_at?: number;
  label?: string;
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
  layersHudOpen: boolean;
  sessionsDrawerOpen: boolean;
  sessions: SessionSnapshotRecord[];
  replay: ReplayState;
  themeId: string;
  themeScheme: 'dark' | 'light';
  clutterBudget: ClutterBudgetPolicy;
  speechFocus: SpeechFocusState;
  expandedItemIds: string[];
}

export interface BridgeEvent {
  type: string;
  payload: Record<string, unknown>;
}

export type BridgeEventListener = (event: BridgeEvent) => void;

export interface XdiveLayerBridge {
  setInteractive(interactive: boolean): void;
  getInteractive(): boolean;
  setState(partial: Record<string, unknown>): void;
  getState(): ScreenLayerState;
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
  respondDecision(decisionId: string, choiceId: string, modality?: string, actor?: string): void;
  reviseDraftLine(draftId: string, lineSelector: number | string, newText: string, actor?: string): void;
  setSpeechFocus(utterance: string, keywords?: string[], nowMs?: number): ClutterMetrics;
  getClutterMetrics(): ClutterMetrics;
  syncWindowBounds(
    windowId: string,
    newFrame: { x: number; y: number; width: number; height: number },
    scrollDX?: number,
    scrollDY?: number,
  ): number;
  setCamera(camera: Partial<CanvasCamera>): void;
  resetCamera(): void;
  getCamera(): CanvasCamera;
  setFollowActor(actorId: string | null): void;
  pushCursor(cursor: ActorCursorRecord): void;
  setTheme(theme: string | Record<string, unknown>): void;
  registerLook(id: string, theme: Record<string, unknown>): void;
  getTheme(): { id: string; scheme: 'dark' | 'light'; palette: Record<string, string> };
  onEvent(listener: BridgeEventListener): () => void;
}
