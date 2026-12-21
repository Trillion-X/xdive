export type TransportMode = 'local_only' | 'tailscale_p2p' | 'cloud_sync' | 'hybrid_failover';

export type DeltaOperation =
  | 'add_layer'
  | 'update_cursor'
  | 'pin_card'
  | 'voice_state'
  | 'dissolve_actor';

export interface XdivePoint {
  x: number;
  y: number;
}

export interface CubicBezierCurve {
  p0: XdivePoint;
  p1: XdivePoint;
  p2: XdivePoint;
  p3: XdivePoint;
}

export interface XdiveActor {
  actorId: string;
  actorKind?: 'person' | 'ai' | 'script' | string;
  label?: string;
  color?: string;
  role?: 'owner' | 'member' | 'read-only' | 'subscriber' | string;
  metadata?: Record<string, unknown>;
}

export interface XdiveCardGeometryLine {
  type: 'line';
  from: XdivePoint;
  to: XdivePoint;
  lineWidth?: number;
}

export interface XdiveCardGeometryCircle {
  type: 'circle';
  center: XdivePoint;
  radius?: number;
  lineWidth?: number;
}

export type XdiveCardGeometry = XdiveCardGeometryLine | XdiveCardGeometryCircle;

export interface PinCardInput {
  cardId?: string;
  layerId?: string;
  actorId?: string;
  actorKind?: string;
  kind?: 'card' | 'annotation' | 'swing_plane' | 'voice_cue' | 'highlight' | string;
  title?: string;
  body?: string;
  x?: number;
  y?: number;
  color?: string;
  geometry?: XdiveCardGeometry | null;
  expiresAt?: number | null;
  metadata?: Record<string, unknown>;
}

export interface PinnedCard extends Required<Pick<PinCardInput, 'cardId' | 'layerId' | 'actorId' | 'actorKind' | 'kind' | 'title' | 'body' | 'x' | 'y' | 'color'>> {
  madeBy: string;
  geometry: XdiveCardGeometry | null;
  expiresAt: number | null;
  metadata: Record<string, unknown>;
  pinnedAt: number;
}

export interface ApprovalRequestInput {
  requestId?: string;
  actorId?: string;
  actorKind?: string;
  action: string;
  summary?: string;
  target?: string | null;
  metadata?: Record<string, unknown>;
  timeoutMs?: number;
}

export interface ApprovalRequest {
  requestId: string;
  actorId: string;
  actorKind: string;
  action: string;
  summary: string;
  target: string | null;
  metadata: Record<string, unknown>;
  requestedAt: number;
}

export type ApprovalDecision = 'allow' | 'stop';

export interface ApprovalResolution {
  requestId: string;
  decision: ApprovalDecision;
  decidedBy: string;
  decidedAt: number;
  reason: string | null;
  request: ApprovalRequest;
}

export interface ApprovalControls {
  allow: (opts?: { decidedBy?: string; reason?: string }) => ApprovalResolution | null;
  stop: (opts?: { decidedBy?: string; reason?: string }) => ApprovalResolution | null;
}

export interface VoiceStateInput {
  actorId?: string;
  actorKind?: string;
  state?: 'idle' | 'listening' | 'speaking' | 'muted' | 'cue';
  cue?: string | null;
  level?: number;
  transcriptSummary?: string | null;
}

export interface GestureEventInput {
  actorId?: string;
  actorKind?: string;
  gesture: string;
  x?: number | null;
  y?: number | null;
  dy?: number;
  targetId?: string | null;
  params?: Record<string, unknown>;
}

export interface CloudStoreAdapter {
  providerKind?: string;
  appendDelta(roomId: string, signedEnvelope: Record<string, unknown>): Promise<{ seq: number; storedAt: number }>;
  pullDeltas(roomId: string, opts?: { sinceSeq?: number; limit?: number }): Promise<Array<{ seq: number; storedAt?: number; envelope: Record<string, unknown> }>>;
  saveSnapshot(roomId: string, signedSnapshot: Record<string, unknown>): Promise<{ version: number; storedAt: number }>;
  loadLatestSnapshot(roomId: string): Promise<Record<string, unknown> | null>;
}

export interface MountXdiveLayerOptions {
  container?: HTMLElement | null;
  document?: Document | null;
  transport?: TransportMode | Record<string, unknown>;
  transportOptions?: Record<string, unknown>;
  roomId?: string;
  spaceId?: string;
  secret?: string | null;
  localAddress?: string;
  localActor?: XdiveActor;
  actors?: XdiveActor[];
  zIndex?: number;
  interpolationMs?: number;
  autoStartLoop?: boolean;
  requestAnimationFrameImpl?: ((cb: FrameRequestCallback) => number) | null;
  cancelAnimationFrameImpl?: ((handle: number) => void) | null;
  nowFn?: () => number;
  onApprovalRequest?: (
    request: ApprovalRequest,
    controls: ApprovalControls
  ) => ApprovalDecision | { decision: ApprovalDecision; decidedBy?: string; reason?: string } | Promise<ApprovalDecision | { decision: ApprovalDecision; decidedBy?: string; reason?: string } | void> | void;
  policy?: Record<string, unknown>;
}

export interface XdiveLayerInstance {
  readonly mounted: boolean;
  readonly transport: Record<string, unknown>;
  readonly roomSecret: string | null;
  readonly localActor: XdiveActor;
  readonly overlayElement: HTMLElement | null;
  readonly canvasElement: HTMLCanvasElement | null;
  registerActor(actor: XdiveActor): XdiveActor | null;
  getActors(): XdiveActor[];
  getLayers(): Array<Record<string, unknown>>;
  getCards(viewerActorId?: string): PinnedCard[];
  getCursors(viewerActorId?: string): Array<Record<string, unknown>>;
  getVoiceStates(): Array<Record<string, unknown>>;
  getPendingApprovals(): ApprovalRequest[];
  addLayer(input: { layerId?: string; actorId?: string; actorKind?: string; title?: string; kind?: string; metadata?: Record<string, unknown> }): Promise<Record<string, unknown>>;
  updateCursor(input: { actorId?: string; actorKind?: string; x: number; y: number; pinched?: boolean; label?: string; color?: string; timestamp?: number }): Promise<Record<string, unknown>>;
  pinCard(input: PinCardInput): Promise<{ cardId: string; receipt: Record<string, unknown>; card: PinnedCard | undefined }>;
  unpinCard(cardId: string): boolean;
  emitVoiceState(input: VoiceStateInput): Promise<Record<string, unknown>>;
  emitGesture(input: GestureEventInput): Record<string, unknown>;
  dissolveActor(targetActorId: string, opts?: { reason?: string; requestedBy?: string }): Promise<Record<string, unknown>>;
  setActorVisibility(targetActorId: string, visible: boolean): { viewerActorId: string; targetActorId: string; visible: boolean };
  setActorVisibility(viewerActorId: string, targetActorId: string, visible: boolean): { viewerActorId: string; targetActorId: string; visible: boolean };
  isActorVisible(viewerActorId: string, targetActorId: string): boolean;
  getVisibilityMatrix(): Record<string, Record<string, boolean>>;
  requestApproval(input: ApprovalRequestInput): Promise<ApprovalResolution>;
  resolveApproval(requestId: string, decision: ApprovalDecision, opts?: { decidedBy?: string; reason?: string }): ApprovalResolution | null;
  renderFrame(nowMs?: number): { frame: number; cursors: Array<Record<string, unknown>>; cards: PinnedCard[] };
  on(event: string, handler: (payload: any) => void): () => void;
  off(event: string, handler: (payload: any) => void): void;
  unmount(): boolean;
}

export function evaluateCubicBezier(p0: XdivePoint, p1: XdivePoint, p2: XdivePoint, p3: XdivePoint, t: number): XdivePoint;
export function evaluateCubicBezierTangent(p0: XdivePoint, p1: XdivePoint, p2: XdivePoint, p3: XdivePoint, t: number): { vx: number; vy: number };
export function buildCursorBezierCurve(from: XdivePoint, to: XdivePoint, prevVelocity?: { vx: number; vy: number }, durationMs?: number): CubicBezierCurve;

export class CursorInterpolator {
  constructor(opts?: { interpolationMs?: number; maxTrailPoints?: number });
  upsertTarget(actorId: string, input: { x: number; y: number; pinched?: boolean; label?: string; color?: string; actorKind?: string; nowMs?: number }): Record<string, unknown>;
  step(nowMs?: number): Array<Record<string, unknown>>;
  getCursor(actorId: string): Record<string, unknown> | null;
  remove(actorId: string): boolean;
  clear(): void;
}

export function mountXdiveLayer(options?: MountXdiveLayerOptions): XdiveLayerInstance;
export function createSyncTransport(options?: Record<string, unknown>): Record<string, unknown>;
export function classifyPeerAddress(address: string): { ok: boolean; host: string | null; network: string; reason: string };
export function issueRoomCapabilityToken(params: Record<string, unknown>): string;
export function verifyRoomCapabilityToken(token: string, opts?: Record<string, unknown>): Record<string, unknown>;
export function assertNoHeavyComputeLeak(delta: Record<string, unknown>, policy?: Record<string, unknown>): { ok: boolean; op: string; byteLength: number };

export class InMemoryCloudStoreAdapter implements CloudStoreAdapter {
  providerKind: string;
  appendDelta(roomId: string, signedEnvelope: Record<string, unknown>): Promise<{ seq: number; storedAt: number }>;
  pullDeltas(roomId: string, opts?: { sinceSeq?: number; limit?: number }): Promise<Array<{ seq: number; storedAt?: number; envelope: Record<string, unknown> }>>;
  saveSnapshot(roomId: string, signedSnapshot: Record<string, unknown>): Promise<{ version: number; storedAt: number }>;
  loadLatestSnapshot(roomId: string): Promise<Record<string, unknown> | null>;
}

export class HttpRelayStoreAdapter implements CloudStoreAdapter {
  providerKind: string;
  constructor(opts: { baseUrl: string; headers?: Record<string, string>; fetchImpl?: typeof fetch });
  appendDelta(roomId: string, signedEnvelope: Record<string, unknown>): Promise<{ seq: number; storedAt: number }>;
  pullDeltas(roomId: string, opts?: { sinceSeq?: number; limit?: number }): Promise<Array<{ seq: number; storedAt?: number; envelope: Record<string, unknown> }>>;
  saveSnapshot(roomId: string, signedSnapshot: Record<string, unknown>): Promise<{ version: number; storedAt: number }>;
  loadLatestSnapshot(roomId: string): Promise<Record<string, unknown> | null>;
}

export class PostgresRelayStoreAdapter implements CloudStoreAdapter {
  providerKind: string;
  constructor(opts: { query: (sql: string, params: unknown[]) => Promise<{ rows: Array<Record<string, unknown>> }>; tablePrefix?: string });
  ensureSchemaSql(): string;
  appendDelta(roomId: string, signedEnvelope: Record<string, unknown>): Promise<{ seq: number; storedAt: number }>;
  pullDeltas(roomId: string, opts?: { sinceSeq?: number; limit?: number }): Promise<Array<{ seq: number; storedAt?: number; envelope: Record<string, unknown> }>>;
  saveSnapshot(roomId: string, signedSnapshot: Record<string, unknown>): Promise<{ version: number; storedAt: number }>;
  loadLatestSnapshot(roomId: string): Promise<Record<string, unknown> | null>;
}
