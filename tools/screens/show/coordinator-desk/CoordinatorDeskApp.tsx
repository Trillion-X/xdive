// tools/screens/show/coordinator-desk/CoordinatorDeskApp.tsx
//
// Streaming Coordinator Desk UI composed strictly from canonical tools/ui
// primitives, Screen Look CSS custom properties, and xdive's concentric
// rounded-rectangle visual system:
//   - Dead-minimal top bar: overlapping Character Avatar + Provider AI Icon + name
//   - Action Proofs       : DecisionActionCard (14px cards, 8px buttons & framed icon buttons)
//   - Conversation Stream : tools/ui ChatThread + ActorIdentityBadge + RecordChipProvider
//   - Minimal Composer    : DeskComposer (14px tray, 8px framed 30x30 tools & Send button)
//   - Live Transport      : tools/screens LiveBridgeTransport (WS /ws + REST + WKScriptMessageHandler)
//
// ZERO raw hex, ZERO raw rgba, ZERO pill buttons, ZERO bare floating icons, ZERO jargon labels.

import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { ChatThread } from '../../../ui/show/chat/ChatThread';
import type { ChatAttachment, ChatEntry, ChatSpeaker } from '../../../ui/show/chat/chat-groups';
import { Container } from '../../../ui/show/container';
import { Card } from '../../../ui/show/card';
import { Badge } from '../../../ui/show/badge';
import { Button } from '../../../ui/show/button';
import { Text } from '../../../ui/show/text';
import { NamedIcon } from '../../../ui/show/icon';
import { RecordChipProvider, type RecordChipKinds } from '../../../ui/show/record-chip';
import type { MentionOption } from '../../../ui/show/mention-picker';
import { LiveBridgeTransport } from '../screen-layer-host/bridge.ts';
import { applyScreenLookTheme } from '../screen-layer-host/theme.ts';
import { ActorIdentityBadge } from './ActorIdentityBadge.tsx';
import {
  DecisionActionCard,
  type DeskDecisionChoice,
  type DeskDecisionRecord,
  type DeskSourceRef,
} from './DecisionActionCard.tsx';
import {
  DeskComposer,
  type DeskComposerContextChip,
  type DeskComposerDraft,
} from './DeskComposer.tsx';
import { createVoiceSignalChannel, type DeskVoiceSignal } from './DeskThreadsWave.tsx';

export type { DeskSourceRef, DeskDecisionChoice, DeskDecisionRecord };

export interface DeskMention {
  kind: string;
  value: string;
  label: string;
}

export interface DeskEventRecord {
  id: string;
  seq?: number;
  ts_iso: string;
  actor_id: string;
  actor_name: string;
  mine: boolean;
  modality?: string;
  text: string;
  partial?: boolean;
  worker_id?: string | null;
  decision_id?: string | null;
  reply_to?: string | null;
  source_refs?: DeskSourceRef[];
  mentions?: DeskMention[];
}

export interface DeskActorRecord {
  id: string;
  name: string;
  working_on?: string | null;
  speaking?: boolean;
  provider?: string | null;
  on_call?: boolean | null;
  avatar_url?: string | null;
}

export interface DeskVoiceState {
  listening: boolean;
  live: boolean;
  label?: string;
}

interface DeskLeadMode {
  enabled: boolean;
  leader_actor_id: string | null;
}

export interface DeskCoordinatorInfo {
  id: string;
  name: string;
  provider?: string | null;
  model?: string | null;
  endpoint?: string | null;
  ready?: boolean;
  tts_ready?: boolean;
}

export interface XdiveDeskBridge {
  setState: (snapshot: Record<string, unknown>) => void;
  pushEvent: (event: Partial<DeskEventRecord>) => void;
  setActors: (actors: DeskActorRecord[]) => void;
  setDecisions: (decisions: DeskDecisionRecord[]) => void;
  setCoordinator?: (coordinator: Partial<DeskCoordinatorInfo>) => void;
  setVoiceState: (voice: DeskVoiceState) => void;
  setVoiceSignal?: (signal: DeskVoiceSignal) => void;
  setStatusNotice?: (message: string) => void;
  setTheme: (theme: string | Record<string, unknown>) => void;
  focusWorkerContext: (actorId: string) => void;
}

declare global {
  interface Window {
    xdiveDeskBridge?: XdiveDeskBridge;
    webkit?: {
      messageHandlers?: {
        xdiveLayer?: { postMessage?: (msg: unknown) => void };
      };
    };
  }
}

const MENTION_KINDS: RecordChipKinds = {
  worker: { label: 'Workers', icon: 'Bot', colour: 'indigo' },
  coordinator: { label: 'Coordinator', icon: 'Sparkles', colour: 'amber' },
};

const MAX_EVENTS = 256;

const RAW_ID_PREFIX_RE = /^(?:present:|actor:|worker[:_-]|t3-|cli:|mcp[:_-]|agent[:_-]|subagent[:_-])+/i;
const RAW_HEX_SUFFIX_RE = /[-_:][0-9a-f]{6,}$/i;
const PURE_HEX_ID_RE = /^[0-9a-f]{8,}$/i;
const INTERNAL_MCP_SOCKET_RE = /^mcp_[0-9a-f]{8,}$/i;

function humanizeActorLabel(raw: string | null | undefined, fallback = 'Coordinator'): string {
  const trimmed = typeof raw === 'string' ? raw.trim() : '';
  if (!trimmed) return fallback;
  if (PURE_HEX_ID_RE.test(trimmed)) return fallback;
  if (/\s/.test(trimmed) && !RAW_ID_PREFIX_RE.test(trimmed)) {
    return trimmed;
  }
  const hasMachineShape =
    RAW_ID_PREFIX_RE.test(trimmed) ||
    RAW_HEX_SUFFIX_RE.test(trimmed) ||
    trimmed.includes('#') ||
    /^[a-z0-9]+(?:[-_:][a-z0-9]+)+$/i.test(trimmed);
  if (!hasMachineShape) return trimmed;

  let cleaned = trimmed;
  const hashIdx = cleaned.indexOf('#');
  if (hashIdx >= 0) {
    const tail = cleaned.slice(hashIdx + 1).trim();
    cleaned = tail && !PURE_HEX_ID_RE.test(tail) ? tail : cleaned.slice(0, hashIdx);
  }
  cleaned = cleaned.replace(RAW_ID_PREFIX_RE, '');
  cleaned = cleaned.replace(RAW_HEX_SUFFIX_RE, '');
  if (cleaned.includes(':')) {
    const parts = cleaned.split(':').filter(Boolean);
    cleaned = parts[parts.length - 1] ?? cleaned;
  }
  cleaned = cleaned.replace(/[-_]+/g, ' ').trim();
  if (!cleaned || PURE_HEX_ID_RE.test(cleaned)) return fallback;
  return cleaned.replace(/\b[a-z]/g, (ch) => ch.toUpperCase());
}

function normalizeEvent(raw: Partial<DeskEventRecord>): DeskEventRecord | null {
  const text = typeof raw.text === 'string' ? raw.text : '';
  if (!text && !raw.source_refs?.length && !raw.worker_id) return null;
  const mine = Boolean(raw.mine);
  const actorId = typeof raw.actor_id === 'string' && raw.actor_id.trim()
    ? raw.actor_id.trim()
    : mine
      ? 'user'
      : 'coordinator';
  const actorName = typeof raw.actor_name === 'string' && raw.actor_name.trim()
    ? humanizeActorLabel(raw.actor_name, mine ? 'You' : 'Coordinator')
    : mine
      ? 'You'
      : actorId === 'coordinator' || actorId === 'assistant' || actorId === 'coordinator:local'
        ? 'Coordinator'
        : humanizeActorLabel(actorId, 'Worker');
  return {
    id: typeof raw.id === 'string' && raw.id.trim()
      ? raw.id.trim()
      : `desk:${Date.now()}:${Math.random().toString(36).slice(2, 8)}`,
    seq: typeof raw.seq === 'number' ? raw.seq : undefined,
    ts_iso: typeof raw.ts_iso === 'string' && raw.ts_iso.trim()
      ? raw.ts_iso
      : new Date().toISOString(),
    actor_id: actorId,
    actor_name: actorName,
    mine,
    modality: typeof raw.modality === 'string' ? raw.modality : 'typed',
    text,
    partial: Boolean(raw.partial),
    worker_id: raw.worker_id ?? null,
    decision_id: raw.decision_id ?? null,
    reply_to: raw.reply_to ?? null,
    source_refs: Array.isArray(raw.source_refs) ? raw.source_refs : [],
    mentions: Array.isArray(raw.mentions) ? raw.mentions : [],
  };
}

function upsertDeskEvent(
  prev: DeskEventRecord[],
  incoming: DeskEventRecord,
): DeskEventRecord[] {
  const byId = prev.findIndex((ev) => ev.id === incoming.id);
  if (byId >= 0) {
    const next = prev.slice();
    next[byId] = { ...next[byId], ...incoming };
    return next;
  }
  if (incoming.modality === 'voice') {
    for (let i = prev.length - 1; i >= 0; i -= 1) {
      const candidate = prev[i];
      if (candidate.partial && candidate.actor_id === incoming.actor_id && candidate.modality === 'voice') {
        const next = prev.slice();
        next[i] = { ...candidate, ...incoming };
        return next;
      }
      if (!candidate.partial) break;
    }
  }
  const appended = [...prev, incoming];
  return appended.length > MAX_EVENTS ? appended.slice(appended.length - MAX_EVENTS) : appended;
}

function normalizeDecisions(raw: unknown): DeskDecisionRecord[] {
  if (!Array.isArray(raw)) return [];
  return raw
    .filter((d): d is Record<string, unknown> => Boolean(d && typeof d === 'object'))
    .map((d) => ({
      decision_id: String(d.decision_id ?? d.id ?? ''),
      item_id: typeof d.item_id === 'string' ? d.item_id : undefined,
      title: String(d.title ?? 'Decision Required'),
      summary: typeof d.summary === 'string' ? d.summary : '',
      made_by: typeof d.made_by === 'string' ? humanizeActorLabel(d.made_by, 'Coordinator') : 'Coordinator',
      worker_id: typeof d.worker_id === 'string' ? d.worker_id : null,
      rule_pattern: typeof d.rule_pattern === 'string' ? d.rule_pattern : undefined,
      confidence: typeof d.confidence === 'number' ? d.confidence : undefined,
      status: String(d.status ?? 'pending'),
      chosen_id: typeof d.chosen_id === 'string' ? d.chosen_id : null,
      source_refs: Array.isArray(d.source_refs) ? (d.source_refs as DeskSourceRef[]) : [],
      choices: Array.isArray(d.choices) ? (d.choices as DeskDecisionChoice[]) : [],
      metadata: d.metadata && typeof d.metadata === 'object'
        ? (d.metadata as Record<string, unknown>)
        : undefined,
    }))
    .filter((d) => d.decision_id.length > 0);
}

function normalizeActors(raw: unknown): DeskActorRecord[] {
  if (!Array.isArray(raw)) return [];
  const parsed: DeskActorRecord[] = [];
  for (const item of raw) {
    if (!item || typeof item !== 'object') continue;
    const a = item as Record<string, unknown>;
    const id = String(a.id ?? a.actor_id ?? a.name ?? '').trim();
    if (!id) continue;
    const explicitName = [a.display_name, a.name, a.chosen, a.given]
      .find((v): v is string => typeof v === 'string' && v.trim().length > 0)
      ?.trim();
    const workingOn = typeof a.working_on === 'string' && a.working_on.trim() ? a.working_on.trim() : null;
    if (!explicitName && !workingOn && INTERNAL_MCP_SOCKET_RE.test(id)) {
      continue;
    }
    const avatarUrl = [a.avatar_url, a.avatar, a.image]
      .find((v): v is string => typeof v === 'string' && /^(?:https?:|data:image\/|\/)/i.test(v.trim()))
      ?.trim() ?? null;
    const friendly = humanizeActorLabel(explicitName ?? id, 'Worker');
    parsed.push({
      id,
      name: friendly,
      working_on: workingOn,
      speaking: Boolean(a.speaking),
      provider: typeof a.provider === 'string' ? a.provider : null,
      on_call: typeof a.on_call === 'boolean' ? a.on_call : null,
      avatar_url: avatarUrl,
    });
  }
  const byName = new Map<string, DeskActorRecord>();
  for (const actor of parsed) {
    const key = actor.name.toLowerCase();
    const existing = byName.get(key);
    if (!existing) {
      byName.set(key, actor);
      continue;
    }
    const score = (rec: DeskActorRecord) =>
      (rec.speaking ? 8 : 0) +
      (rec.working_on ? 4 : 0) +
      (rec.avatar_url ? 2 : 0) +
      (rec.id.includes('#') ? 1 : 0);
    if (score(actor) > score(existing)) {
      byName.set(key, actor);
    }
  }
  return Array.from(byName.values());
}

function normalizeLeadMode(raw: unknown): DeskLeadMode | null {
  if (!raw || typeof raw !== 'object') return null;
  const obj = raw as Record<string, unknown>;
  return {
    enabled: Boolean(obj.enabled),
    leader_actor_id:
      typeof obj.leader_actor_id === 'string' && obj.leader_actor_id.trim()
        ? obj.leader_actor_id.trim()
        : null,
  };
}

function normalizeCoordinator(raw: unknown): DeskCoordinatorInfo | null {
  if (!raw || typeof raw !== 'object') return null;
  const obj = raw as Record<string, unknown>;
  const name = typeof obj.name === 'string' && obj.name.trim() ? obj.name.trim() : null;
  const id = typeof obj.id === 'string' && obj.id.trim() ? obj.id.trim() : 'coordinator:local';
  if (!name) return null;
  return {
    id,
    name: humanizeActorLabel(name, 'Coordinator'),
    provider: typeof obj.provider === 'string' && obj.provider.trim() ? obj.provider.trim() : null,
    model: typeof obj.model === 'string' && obj.model.trim() ? obj.model.trim() : null,
    endpoint: typeof obj.endpoint === 'string' && obj.endpoint.trim() ? obj.endpoint.trim() : null,
    ready: typeof obj.ready === 'boolean' ? obj.ready : undefined,
    tts_ready: typeof obj.tts_ready === 'boolean' ? obj.tts_ready : undefined,
  };
}

function shortModelName(raw?: string | null): string | null {
  if (!raw) return null;
  const trimmed = raw.trim();
  if (!trimmed) return null;
  const tail = trimmed.includes('/') ? trimmed.slice(trimmed.lastIndexOf('/') + 1) : trimmed;
  return tail.replace(/-MLX-\d+bit$/i, '').replace(/-\d+bit$/i, '');
}

export function CoordinatorDeskApp() {
  const [events, setEvents] = useState<DeskEventRecord[]>([]);
  const [actors, setActors] = useState<DeskActorRecord[]>([]);
  const [decisions, setDecisions] = useState<DeskDecisionRecord[]>([]);
  const [leadMode, setLeadMode] = useState<DeskLeadMode>({ enabled: false, leader_actor_id: null });
  const [coordinatorInfo, setCoordinatorInfo] = useState<DeskCoordinatorInfo | null>(null);
  const [voice, setVoice] = useState<DeskVoiceState>({ listening: false, live: false });
  const [targetActorIds, setTargetActorIds] = useState<string[]>([]);
  const [replying, setReplying] = useState<{ id: string; name: string; text: string; decisionId?: string } | null>(null);
  const [optimisticStatus, setOptimisticStatus] = useState<string | null>(null);
  const [showResolved, setShowResolved] = useState(false);

  const transportRef = useRef<LiveBridgeTransport | null>(null);
  const statusTimerRef = useRef<number | null>(null);
  const scrollBodyRef = useRef<HTMLDivElement | null>(null);
  const voiceSignalChannel = useMemo(() => createVoiceSignalChannel(), []);
  const isNativeHost = Boolean(
    typeof window !== 'undefined' && window.webkit?.messageHandlers?.xdiveLayer?.postMessage,
  );

  const flashStatus = useCallback((message: string, durationMs = 4500) => {
    setOptimisticStatus(message);
    if (statusTimerRef.current !== null) {
      window.clearTimeout(statusTimerRef.current);
    }
    statusTimerRef.current = window.setTimeout(() => {
      setOptimisticStatus(null);
      statusTimerRef.current = null;
    }, durationMs);
  }, []);

  useEffect(() => {
    return () => {
      if (statusTimerRef.current !== null) {
        window.clearTimeout(statusTimerRef.current);
      }
    };
  }, []);

  const applySnapshot = useCallback((snapshot: Record<string, unknown>) => {
    if (Array.isArray(snapshot.desk_events)) {
      const normalized = snapshot.desk_events
        .map((ev) => (ev && typeof ev === 'object' ? normalizeEvent(ev as Partial<DeskEventRecord>) : null))
        .filter((ev): ev is DeskEventRecord => ev !== null);
      setEvents(normalized.slice(-MAX_EVENTS));
    }
    if (Array.isArray(snapshot.actors)) {
      setActors(normalizeActors(snapshot.actors));
    }
    if (Array.isArray(snapshot.decisions)) {
      setDecisions(normalizeDecisions(snapshot.decisions));
    }
    const parsedLead = normalizeLeadMode(snapshot.lead_mode);
    if (parsedLead) {
      setLeadMode(parsedLead);
    }
    const parsedCoordinator = normalizeCoordinator(snapshot.coordinator);
    if (parsedCoordinator) {
      setCoordinatorInfo(parsedCoordinator);
    }
  }, []);

  const handleServerMessage = useCallback((message: Record<string, unknown>) => {
    const type = typeof message.type === 'string' ? message.type : '';
    if (type === 'state' && message.state && typeof message.state === 'object') {
      applySnapshot(message.state as Record<string, unknown>);
      return;
    }
    if (type === 'desk:event' && message.event && typeof message.event === 'object') {
      const normalized = normalizeEvent(message.event as Partial<DeskEventRecord>);
      if (normalized) {
        setEvents((prev) => upsertDeskEvent(prev, normalized));
        if (!normalized.mine) {
          setOptimisticStatus(null);
        }
      }
      return;
    }
    if (type === 'actors.updated' && Array.isArray(message.actors)) {
      setActors(normalizeActors(message.actors));
      return;
    }
    if (type === 'lead_mode') {
      const parsedLead = normalizeLeadMode(message.lead_mode ?? message);
      if (parsedLead) setLeadMode(parsedLead);
      return;
    }
    if (type === 'coordinator:updated') {
      const parsedCoord = normalizeCoordinator(message.coordinator ?? message);
      if (parsedCoord) setCoordinatorInfo(parsedCoord);
      if (message.state && typeof message.state === 'object') {
        applySnapshot(message.state as Record<string, unknown>);
      }
      return;
    }
    if (type === 'decision:deleted' || type === 'decisions:cleared' || type === 'desk:cleared') {
      if (message.state && typeof message.state === 'object') {
        applySnapshot(message.state as Record<string, unknown>);
      }
      return;
    }
    if (
      type === 'decision:created' ||
      type === 'decision:resolved' ||
      type === 'decision:updated' ||
      type === 'decision.updated'
    ) {
      const updated = (message.decision ?? (message.value as Record<string, unknown> | undefined)?.decision) as
        | Record<string, unknown>
        | undefined;
      if (updated && typeof updated === 'object') {
        const [parsed] = normalizeDecisions([updated]);
        if (parsed) {
          setDecisions((prev) => {
            const idx = prev.findIndex((d) => d.decision_id === parsed.decision_id);
            if (idx < 0) return [parsed, ...prev];
            const next = prev.slice();
            next[idx] = parsed;
            return next;
          });
        }
      }
      if (message.state && typeof message.state === 'object') {
        applySnapshot(message.state as Record<string, unknown>);
      }
    }
  }, [applySnapshot]);

  useEffect(() => {
    const transport = new LiveBridgeTransport({
      onServerSnapshot: applySnapshot,
      onServerMessage: handleServerMessage,
    });
    transportRef.current = transport;
    transport.start();
    return () => {
      transport.stop();
      transportRef.current = null;
    };
  }, [applySnapshot, handleServerMessage]);

  const focusWorker = useCallback((actorId: string, openSurface = true) => {
    if (!actorId) return;
    setTargetActorIds((prev) => (prev.includes(actorId) ? prev : [...prev, actorId]));
    if (openSurface) {
      transportRef.current?.sendNative({
        type: 'worker:focus',
        payload: { actor_id: actorId, open_surface: true },
      });
    }
  }, []);

  const removeTargetContext = useCallback((id: string) => {
    setTargetActorIds((prev) => prev.filter((item) => item !== id));
  }, []);

  useEffect(() => {
    window.xdiveDeskBridge = {
      setState: applySnapshot,
      pushEvent: (raw) => {
        const normalized = normalizeEvent(raw);
        if (normalized) {
          setEvents((prev) => upsertDeskEvent(prev, normalized));
          if (!normalized.mine) setOptimisticStatus(null);
        }
      },
      setActors: (nextActors) => setActors(normalizeActors(nextActors)),
      setDecisions: (nextDecisions) => setDecisions(normalizeDecisions(nextDecisions)),
      setCoordinator: (nextCoord) => {
        const parsed = normalizeCoordinator(nextCoord);
        if (parsed) setCoordinatorInfo(parsed);
      },
      setVoiceState: (nextVoice) => {
        setVoice(nextVoice);
        if (!nextVoice.listening && !nextVoice.live) {
          voiceSignalChannel.push({ level: 0, bands: [] });
        }
      },
      setVoiceSignal: (nextSignal) => {
        if (nextSignal && typeof nextSignal === 'object') {
          voiceSignalChannel.push({
            level: typeof nextSignal.level === 'number' ? nextSignal.level : 0,
            bands: Array.isArray(nextSignal.bands) ? nextSignal.bands : [],
          });
        }
      },
      setStatusNotice: (message) => {
        if (typeof message === 'string' && message.trim()) {
          flashStatus(message.trim(), 3200);
        }
      },
      setTheme: (theme) => {
        applyScreenLookTheme(theme);
      },
      focusWorkerContext: (actorId) => focusWorker(actorId, false),
    };
    return () => {
      delete window.xdiveDeskBridge;
    };
  }, [applySnapshot, flashStatus, focusWorker, voiceSignalChannel]);

  const actorsById = useMemo(() => {
    const map = new Map<string, DeskActorRecord>();
    for (const actor of actors) map.set(actor.id, actor);
    return map;
  }, [actors]);

  const actorsByName = useMemo(() => {
    const map = new Map<string, DeskActorRecord>();
    for (const actor of actors) map.set(actor.name.toLowerCase(), actor);
    return map;
  }, [actors]);

  const eventsById = useMemo(() => {
    const map = new Map<string, DeskEventRecord>();
    for (const ev of events) map.set(ev.id, ev);
    return map;
  }, [events]);

  // Single canonical Coordinator actor/identity — strictly bound to actual Coordinator model/provider
  // (never hijacked by an Antigravity subagent or generic Swarm name).
  const primaryActor = useMemo(() => {
    const externalClientHarnesses = new Set([
      'antigravity', 'agy', 'cursor', 'cursor-agent', 'windsurf',
      'zed', 't3-code', 'opencode', 'open-code', 'pi', 'pi-agent', 'aider', 'goose',
    ]);
    const modelStr = (coordinatorInfo?.model ?? '').toLowerCase();
    const inferredModelProvider = modelStr.includes('qwen')
      ? 'qwen'
      : modelStr.includes('claude')
        ? 'claude'
        : modelStr.includes('gpt') || modelStr.includes('o1') || modelStr.includes('o3')
          ? 'openai'
          : modelStr.includes('gemini')
            ? 'gemini'
            : modelStr.includes('deepseek')
              ? 'deepseek'
              : null;
    const rawCoordProvider = (coordinatorInfo?.provider ?? '').trim().toLowerCase();
    const safeCoordProvider =
      rawCoordProvider && !externalClientHarnesses.has(rawCoordProvider)
        ? rawCoordProvider
        : null;
    if (coordinatorInfo) {
      const cleanName =
        coordinatorInfo.name && !/^swarm\b/i.test(coordinatorInfo.name)
          ? coordinatorInfo.name
          : 'Coordinator';
      return {
        id: coordinatorInfo.id,
        name: cleanName,
        provider: inferredModelProvider ?? safeCoordProvider ?? 'qwen',
        working_on: null,
        speaking: false,
        on_call: true,
        avatar_url: null,
      } satisfies DeskActorRecord;
    }
    return {
      id: 'coordinator:local',
      name: 'Coordinator',
      provider: inferredModelProvider ?? 'qwen',
      working_on: null,
      speaking: false,
      on_call: true,
      avatar_url: null,
    } satisfies DeskActorRecord;
  }, [coordinatorInfo]);

  const pendingDecisions = useMemo(() => {
    const sortOrder = (d: DeskDecisionRecord) => {
      const raw = d.metadata?.sort_order;
      return typeof raw === 'number' && Number.isFinite(raw) ? raw : 999;
    };
    return decisions
      .filter((d) => !d.chosen_id && (d.status === 'pending' || d.status === 'open'))
      .slice()
      .sort((a, b) => sortOrder(a) - sortOrder(b));
  }, [decisions]);

  const resolvedDecisions = useMemo(
    () => decisions.filter((d) => Boolean(d.chosen_id) || (d.status !== 'pending' && d.status !== 'open')),
    [decisions],
  );

  const openSourceRef = useCallback((ref: DeskSourceRef, decisionId?: string) => {
    const payload: Record<string, unknown> = {
      ...(decisionId ? { decision_id: decisionId } : {}),
      ...ref,
    };
    const hasNative = Boolean(window.webkit?.messageHandlers?.xdiveLayer?.postMessage);
    if (hasNative) {
      transportRef.current?.sendNative({ type: 'source:open', payload });
      return;
    }
    if (ref.url && /^https?:\/\//i.test(ref.url)) {
      window.open(ref.url, '_blank', 'noopener,noreferrer');
    }
  }, []);

  const handleDecisionChoice = useCallback(
    (decision: DeskDecisionRecord, choice: DeskDecisionChoice) => {
      const choiceKind = choice.kind || choice.id;
      const payload: Record<string, unknown> = {
        decision_id: decision.decision_id,
        choice_id: choice.id,
        choice_kind: choiceKind,
        worker_id: decision.worker_id ?? null,
        rule_pattern: decision.rule_pattern ?? null,
        modality: 'click',
      };

      setDecisions((prev) =>
        prev.map((d) =>
          d.decision_id === decision.decision_id
            ? {
                ...d,
                status: choiceKind === 'jump_to_worker' ? d.status : choiceKind,
                chosen_id: choice.id,
              }
            : d,
        ),
      );

      transportRef.current?.postRest(
        `/api/decisions/${encodeURIComponent(decision.decision_id)}/respond`,
        payload,
      );
      transportRef.current?.sendNative({ type: 'decision:respond', payload });
      flashStatus(`${choice.label} running…`);

      if (choiceKind === 'jump_to_worker' && decision.worker_id) {
        focusWorker(decision.worker_id, true);
      }
    },
    [flashStatus, focusWorker],
  );

  const handleQuickReplyDecision = useCallback((decision: DeskDecisionRecord) => {
    setReplying({
      id: `decision:${decision.decision_id}`,
      name: decision.made_by || primaryActor?.name || 'Coordinator',
      text: decision.title,
      decisionId: decision.decision_id,
    });
  }, [primaryActor?.name]);

  const handleSend = useCallback(
    async (draft: DeskComposerDraft): Promise<void> => {
      const text = draft.text.trim();
      if (!text && draft.links.length === 0 && draft.files.length === 0) return;

      const mentionedWorkerIds = draft.mentions
        .filter((m) => m.kind === 'worker')
        .map((m) => m.value);
      const mergedTargets = Array.from(new Set([...targetActorIds, ...mentionedWorkerIds]));
      const clientEventId = `desk:user:${Date.now()}:${Math.random().toString(36).slice(2, 7)}`;

      const optimistic: DeskEventRecord = {
        id: clientEventId,
        ts_iso: new Date().toISOString(),
        actor_id: 'user',
        actor_name: 'You',
        mine: true,
        modality: 'typed',
        text,
        partial: false,
        worker_id: mergedTargets.length === 1 ? mergedTargets[0] : null,
        decision_id: replying?.decisionId ?? null,
        reply_to: replying && !replying.decisionId ? replying.id : null,
        mentions: draft.mentions,
        source_refs: draft.links.map((url) => ({ label: url, url })),
      };
      setEvents((prev) => upsertDeskEvent(prev, optimistic));
      requestAnimationFrame(() => {
        const scroller = scrollBodyRef.current;
        if (scroller) {
          scroller.scrollTo({ top: scroller.scrollHeight, behavior: 'smooth' });
        }
      });

      const recipientName =
        mergedTargets.length === 1
          ? actorsById.get(mergedTargets[0]!)?.name ?? primaryActor?.name ?? 'Coordinator'
          : primaryActor?.name ?? 'Coordinator';
      flashStatus(`Thinking…`, 8000);

      const payload: Record<string, unknown> = {
        id: clientEventId,
        text,
        mentions: draft.mentions,
        links: draft.links,
        file_names: draft.files.map((f) => f.name),
        target_actor_ids: mergedTargets,
        decision_id: replying?.decisionId ?? null,
        reply_to: replying && !replying.decisionId ? replying.id : null,
      };

      // Always route via REST to pure-Rust xdive-daemon Coordinator runtime when hosted on HTTP,
      // AND fall back cleanly to native WKWebView bridge (`desk:send`) when running on file:// fallback
      // so messages NEVER hang silently on "Thinking…"
      const postedHttp = Boolean(
        typeof window !== 'undefined' &&
          (window.location.protocol === 'http:' || window.location.protocol === 'https:'),
      );
      if (postedHttp) {
        transportRef.current?.postRest('/v1/desk/send', payload);
      }
      if (isNativeHost && (!postedHttp || mergedTargets.length > 0)) {
        transportRef.current?.sendNative({ type: 'desk:send', payload });
      }
      setReplying(null);
    },
    [actorsById, flashStatus, isNativeHost, primaryActor?.name, replying, targetActorIds],
  );

  const mentionOptions = useMemo<MentionOption[]>(() => {
    const coordLabel = primaryActor?.name ?? 'Coordinator';
    const workers: MentionOption[] = actors.map((actor) => ({
      kind: 'worker',
      value: actor.id,
      label: actor.name,
      detail: actor.working_on || (actor.speaking ? 'Speaking' : 'Connected'),
    }));
    const hasCoord = workers.some((w) => w.label.toLowerCase() === coordLabel.toLowerCase());
    return hasCoord
      ? workers
      : [
          {
            kind: 'coordinator',
            value: primaryActor?.id ?? 'coordinator:local',
            label: coordLabel,
            detail: shortModelName(coordinatorInfo?.model) ?? 'Coordinator',
          },
          ...workers,
        ];
  }, [actors, coordinatorInfo?.model, primaryActor?.id, primaryActor?.name]);

  const targetContexts = useMemo<DeskComposerContextChip[]>(() => {
    return targetActorIds.map((id) => {
      const actor = actorsById.get(id);
      return {
        id,
        label: `@${actor?.name ?? humanizeActorLabel(id)}`,
        icon: 'Bot',
      };
    });
  }, [actorsById, targetActorIds]);

  const chatEntries = useMemo<ChatEntry[]>(() => {
    return events.map((ev) => {
      const replied = ev.reply_to ? eventsById.get(ev.reply_to) : undefined;
      const primaryRef = ev.source_refs?.[0];
      let attachment: ChatAttachment | undefined;

      if (ev.worker_id) {
        const worker = actorsById.get(ev.worker_id);
        attachment = {
          kind: 'Surface',
          title: worker?.name ?? humanizeActorLabel(ev.worker_id),
          detail: worker?.working_on ?? 'Jump to live surface',
          icon: 'PictureInPicture2',
          openLabel: 'Open surface',
          open: () => focusWorker(ev.worker_id as string, true),
        };
      } else if (primaryRef) {
        const label = primaryRef.label || primaryRef.title || primaryRef.path || primaryRef.url || 'Proof';
        attachment = {
          kind: 'Proof',
          title: label,
          detail: primaryRef.line !== undefined ? `Line ${primaryRef.line}` : primaryRef.path || primaryRef.url,
          icon: 'ExternalLink',
          openLabel: 'Open proof',
          open: () => openSourceRef(primaryRef),
        };
      }

      return {
        id: ev.id,
        speaker: {
          id: ev.actor_id,
          name: ev.actor_name,
          mine: ev.mine,
        },
        text: ev.partial ? `${ev.text} …` : ev.text,
        at: ev.ts_iso,
        mentions: ev.mentions,
        quote: replied ? { name: replied.actor_name, text: replied.text } : undefined,
        attachment,
        onReply: () => setReplying({ id: ev.id, name: ev.actor_name, text: ev.text }),
      };
    });
  }, [actorsById, events, eventsById, focusWorker, openSourceRef]);

  const markOf = useCallback(
    (speaker: ChatSpeaker) => {
      const actor = actorsById.get(speaker.id) ?? actorsByName.get(speaker.name.toLowerCase());
      return (
        <ActorIdentityBadge
          name={speaker.name}
          actorId={speaker.id}
          provider={actor?.provider}
          avatarUrl={actor?.avatar_url}
          size={24}
          showProvider={!speaker.mine}
          speaking={Boolean(actor?.speaking)}
        />
      );
    },
    [actorsById, actorsByName],
  );

  const isVoiceActive = Boolean(voice.listening || voice.live);

  const toggleVoice = useCallback((active: boolean, options?: { cancel?: boolean }) => {
    const cancel = Boolean(options?.cancel);
    setVoice((prev) => ({ ...prev, listening: active, live: active ? prev.live : false }));
    if (!active) {
      voiceSignalChannel.push({ level: 0, bands: [] });
    }
    transportRef.current?.sendNative({
      type: 'desk:mic',
      payload: cancel ? { active: false, cancel: true } : { active },
    });
  }, [voiceSignalChannel]);

  useEffect(() => {
    if (!isVoiceActive) return;
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape') {
        event.preventDefault();
        toggleVoice(false);
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [isVoiceActive, toggleVoice]);

  const activeName = primaryActor?.name ?? 'Coordinator';
  const activeAvatar = primaryActor?.avatar_url ?? null;
  const activeModelLabel = shortModelName(coordinatorInfo?.model);

  const sendStarterPrompt = useCallback(
    (promptText: string) => {
      void handleSend({ text: promptText, files: [], links: [], mentions: [] });
    },
    [handleSend],
  );

  const composerElement = (
    <DeskComposer
      onSend={handleSend}
      mentions={mentionOptions}
      mentionKinds={MENTION_KINDS}
      context={targetContexts}
      onRemoveContext={removeTargetContext}
      replying={
        replying
          ? {
              id: replying.id,
              name: replying.name,
              text: replying.text,
              onCancel: () => setReplying(null),
            }
          : null
      }
      voiceActive={isVoiceActive}
      voiceLabel={voice.label}
      voiceSignalChannel={voiceSignalChannel}
      onToggleVoice={toggleVoice}
      onAttachNative={
        isNativeHost
          ? () => transportRef.current?.sendNative({ type: 'desk:attach', payload: {} })
          : undefined
      }
      placeholder={`Message ${activeName} or @mention…`}
      statusLine={optimisticStatus}
    />
  );

  const decisionTray =
    pendingDecisions.length > 0 || resolvedDecisions.length > 0 ? (
      <div
        role="region"
        aria-label="Needs your call"
        data-slot="desk-approval-tray"
        className="flex w-full shrink-0 flex-col gap-3"
      >
        {pendingDecisions.map((decision) => {
          const makerActor = decision.made_by
            ? actorsByName.get(decision.made_by.toLowerCase())
            : undefined;
          return (
            <DecisionActionCard
              key={decision.decision_id}
              decision={decision}
              makerAvatar={makerActor?.avatar_url}
              makerProvider={makerActor?.provider}
              onChoose={handleDecisionChoice}
              onOpenProof={(dec, ref) => openSourceRef(ref, dec.decision_id)}
              onQuickReply={handleQuickReplyDecision}
              onFocusWorker={(id) => focusWorker(id, true)}
            />
          );
        })}

        {resolvedDecisions.length > 0 ? (
          <div className="flex w-full flex-col gap-3">
            <div className="flex w-full items-center justify-between">
              <Button
                type="button"
                variant="ghost"
                size="sm"
                onClick={() => setShowResolved((prev) => !prev)}
                className="gap-1.5"
              >
                <NamedIcon
                  name={showResolved ? 'ChevronDown' : 'ChevronRight'}
                  size="xs"
                  strokeWidth={2}
                  aria-hidden="true"
                />
                <span>{resolvedDecisions.length} resolved</span>
              </Button>
            </div>
            {showResolved
              ? resolvedDecisions.map((decision) => {
                  const makerActor = decision.made_by
                    ? actorsByName.get(decision.made_by.toLowerCase())
                    : undefined;
                  return (
                    <DecisionActionCard
                      key={decision.decision_id}
                      decision={decision}
                      makerAvatar={makerActor?.avatar_url}
                      makerProvider={makerActor?.provider}
                      onChoose={handleDecisionChoice}
                      onOpenProof={(dec, ref) => openSourceRef(ref, dec.decision_id)}
                      onQuickReply={handleQuickReplyDecision}
                      onFocusWorker={(id) => focusWorker(id, true)}
                    />
                  );
                })
              : null}
          </div>
        ) : null}
      </div>
    ) : null;

  return (
    <RecordChipProvider
      kinds={MENTION_KINDS}
      hrefOf={(kind, value) => (kind === 'worker' ? `#worker:${encodeURIComponent(value)}` : null)}
      open={(href) => {
        if (!href.startsWith('#worker:')) return false;
        const actorId = decodeURIComponent(href.slice('#worker:'.length));
        focusWorker(actorId, true);
        return true;
      }}
    >
      <Container
        layout="vertical"
        gap="md"
        position="fixed"
        inset="0"
        height="full"
        width="full"
        padding="md"
        overflow="hidden"
        background="none"
        data-slot="coordinator-desk"
      >
        {/* Single unified top bar ONLY when opened standalone in browser (native WKWebView already provides the window bar) */}
        {!isNativeHost ? (
          <Card
            variant="surface"
            padding="sm"
            layout="row"
            role="toolbar"
            aria-label={activeName}
            data-slot="desk-status-pill"
            className="w-full shrink-0 justify-between"
          >
            <Container layout="horizontal" alignItems="center" gap="sm" flex={1} minWidth="0">
              <ActorIdentityBadge
                name={activeName}
                actorId={primaryActor?.id}
                provider={primaryActor?.provider}
                avatarUrl={activeAvatar}
                size={24}
                showProvider
                speaking={Boolean(primaryActor?.speaking)}
              />
              <Text
                as="span"
                variant="heading"
                weight="semibold"
                truncate
              >
                {activeName}
              </Text>
              {activeModelLabel ? (
                <Text as="span" variant="caption" color="muted" truncate>
                  {activeModelLabel}
                </Text>
              ) : null}
            </Container>
          </Card>
        ) : null}

        {/* Action Cards + Conversation Stream (single calm scroll, generous spacing) */}
        <div
          ref={scrollBodyRef}
          className="flex min-h-0 flex-1 flex-col gap-3 overflow-y-auto pr-0.5 [&_.chat-thread]:!min-h-0 [&_.chat-thread-column]:!px-1 [&_.chat-thread-column]:!py-1"
          data-slot="desk-scroll-body"
        >
          {decisionTray}

          {events.length > 0 ? (
            <Container layout="vertical" gap="none" width="full" className="shrink-0">
              <ChatThread
                entries={chatEntries}
                ariaLabel="Coordinator Desk"
                markOf={markOf}
                empty={null}
              />
            </Container>
          ) : pendingDecisions.length === 0 ? (
            <Card
              variant="surface"
              padding="sm"
              layout="column"
              data-slot="desk-live-overview"
              className="w-full shrink-0 gap-3"
            >
              <Container layout="horizontal" alignItems="center" justifyContent="between" gap="sm" width="full">
                {isNativeHost ? (
                  <Container layout="horizontal" alignItems="center" gap="sm" flex={1} minWidth="0">
                    <ActorIdentityBadge
                      name={activeName}
                      actorId={primaryActor?.id}
                      provider={primaryActor?.provider}
                      avatarUrl={activeAvatar}
                      size={26}
                      showProvider
                    />
                    <Container layout="vertical" gap="none" flex={1} minWidth="0">
                      <Text as="span" variant="body" weight="semibold" truncate className="text-[13.5px]">
                        {activeName}
                      </Text>
                      <Text as="span" variant="caption" color="muted" truncate className="text-[12.5px]">
                        {activeModelLabel
                          ? `${activeModelLabel} · ${actors.length} ${actors.length === 1 ? 'agent' : 'agents'} connected`
                          : `${actors.length} ${actors.length === 1 ? 'agent' : 'agents'} connected`}
                      </Text>
                    </Container>
                  </Container>
                ) : (
                  <Text as="span" variant="caption" color="muted" truncate className="min-w-0 flex-1">
                    {`${actors.length} ${actors.length === 1 ? 'agent' : 'agents'} connected`}
                  </Text>
                )}
                <Button
                  type="button"
                  variant={isVoiceActive ? 'primary' : 'secondary'}
                  size="sm"
                  className="gap-1.5 shrink-0 !rounded-lg"
                  onClick={() => toggleVoice(!isVoiceActive)}
                >
                  <NamedIcon name={isVoiceActive ? 'Square' : 'AudioLines'} size="xs" strokeWidth={2} aria-hidden="true" />
                  <span>{isVoiceActive ? 'Stop' : 'Talk'}</span>
                </Button>
              </Container>

              {actors.length > 0 ? (
                <Container layout="vertical" gap="xs" width="full" data-slot="desk-connected-agents">
                  {actors.slice(0, 4).map((actor) => (
                    <Button
                      key={actor.id}
                      type="button"
                      variant="ghost"
                      size="sm"
                      className="w-full justify-start gap-2 px-2 !rounded-lg"
                      onClick={() => focusWorker(actor.id, false)}
                    >
                      <ActorIdentityBadge
                        name={actor.name}
                        actorId={actor.id}
                        provider={actor.provider}
                        avatarUrl={actor.avatar_url}
                        size={18}
                        showProvider
                      />
                      <Text as="span" variant="body" weight="semibold" truncate className="text-[13px]">
                        {actor.name}
                      </Text>
                      <Text as="span" variant="caption" color="muted" truncate className="min-w-0 flex-1 text-left text-[12.5px]">
                        {actor.working_on || 'Not working'}
                      </Text>
                    </Button>
                  ))}
                </Container>
              ) : (
                <Text as="p" variant="body" color="muted" className="text-[13.5px] leading-relaxed">
                  Ask a question, steer an agent with @mention, or tap Talk to speak out loud.
                </Text>
              )}

              <Container layout="horizontal" alignItems="center" gap="xs" wrap width="full">
                <Button
                  type="button"
                  variant="secondary"
                  size="sm"
                  className="!rounded-lg"
                  onClick={() => sendStarterPrompt("What's running across connected agents right now?")}
                >
                  Status check
                </Button>
                <Button
                  type="button"
                  variant="secondary"
                  size="sm"
                  className="!rounded-lg"
                  onClick={() => sendStarterPrompt('Summarize any pending decisions or blockers.')}
                >
                  Pending calls
                </Button>
              </Container>
            </Card>
          ) : null}
        </div>

        <div className="shrink-0 w-full">
          {composerElement}
        </div>
      </Container>
    </RecordChipProvider>
  );
}
