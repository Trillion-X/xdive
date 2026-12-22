// tools/screens/show/coordinator-desk/CoordinatorDeskApp.tsx
//
// Thin Multiplayer Presence, Voice & External-Harness Coordination UI.
// Separation of concerns: xdive is NOT a rival agent harness — it coordinates
// external harnesses (Claude Code, Codex, T3, Hermes, Antigravity, Skydive)
// connected via `xdive-daemon mcp` + read-only live context pointers.
//
// Composed strictly from canonical `tools/ui` primitives & Screen Look tokens:
//   - Live Presence Strip : Connected external harnesses + read-only context pointers
//   - Human-in-the-Loop   : DecisionActionCard (1-click Approve / Hold / Jump to Surface)
//   - Live Transcript     : tools/ui ChatThread + ActorIdentityBadge + RecordChipProvider
//   - Thin Composer       : DeskComposer (@mention steering + hands-free voice wavelength)
//   - Live Transport      : tools/screens LiveBridgeTransport (WS /ws + REST + WKScriptMessageHandler)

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

export interface DeskCoordinatorInfo {
  id: string;
  name: string;
  provider?: string | null;
  model?: string | null;
  endpoint?: string | null;
  ready?: boolean;
  tts_ready?: boolean;
}

export interface DeskContextSummary {
  mounts_count: number;
  mcp_connected?: number;
}

export interface XdiveDeskBridge {
  setState: (snapshot: Record<string, unknown>) => void;
  pushEvent: (event: Partial<DeskEventRecord>) => void;
  setActors: (actors: DeskActorRecord[]) => void;
  setDecisions: (decisions: DeskDecisionRecord[]) => void;
  setCoordinator?: (coordinator: Partial<DeskCoordinatorInfo>) => void;
  setContextSummary?: (summary: Partial<DeskContextSummary>) => void;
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
  worker: { label: 'Harnesses', icon: 'Bot', colour: 'indigo' },
};

const MAX_EVENTS = 256;

const RAW_ID_PREFIX_RE = /^(?:present:|actor:|worker[:_-]|t3-|cli:|mcp[:_-]|agent[:_-]|subagent[:_-])+/i;
const RAW_HEX_SUFFIX_RE = /[-_:][0-9a-f]{6,}$/i;
const PURE_HEX_ID_RE = /^[0-9a-f]{8,}$/i;
const INTERNAL_MCP_SOCKET_RE = /^mcp_[0-9a-f]{8,}$/i;

function humanizeActorLabel(raw: string | null | undefined, fallback = 'Harness'): string {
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
        : humanizeActorLabel(actorId, 'Harness');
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
      made_by: typeof d.made_by === 'string' ? humanizeActorLabel(d.made_by, 'Harness') : 'Harness',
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
    const friendly = humanizeActorLabel(explicitName ?? id, 'Harness');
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

export function CoordinatorDeskApp() {
  const [events, setEvents] = useState<DeskEventRecord[]>([]);
  const [actors, setActors] = useState<DeskActorRecord[]>([]);
  const [decisions, setDecisions] = useState<DeskDecisionRecord[]>([]);
  const [coordinatorInfo, setCoordinatorInfo] = useState<DeskCoordinatorInfo | null>(null);
  const [contextSummary, setContextSummary] = useState<DeskContextSummary>({ mounts_count: 0 });
  const [voice, setVoice] = useState<DeskVoiceState>({ listening: false, live: false });
  const [targetActorIds, setTargetActorIds] = useState<string[]>([]);
  const [optimisticStatus, setOptimisticStatus] = useState<string | null>(null);
  const [showResolved, setShowResolved] = useState(false);

  const transportRef = useRef<LiveBridgeTransport | null>(null);
  const statusTimerRef = useRef<number | null>(null);
  const scrollBodyRef = useRef<HTMLDivElement | null>(null);
  const voiceSignalChannel = useMemo(() => createVoiceSignalChannel(), []);
  const isNativeHost = Boolean(
    typeof window !== 'undefined' && window.webkit?.messageHandlers?.xdiveLayer?.postMessage,
  );

  const flashStatus = useCallback((message: string, durationMs = 4000) => {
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

  // Load read-only pointer count lazily once when served over HTTP from xdive-daemon.
  useEffect(() => {
    if (typeof window === 'undefined') return;
    if (window.location.protocol !== 'http:' && window.location.protocol !== 'https:') return;
    let cancelled = false;
    fetch('/v1/coordinator/context', { headers: { Accept: 'application/json' } })
      .then((res) => (res.ok ? res.json() : null))
      .then((data) => {
        if (cancelled || !data || typeof data !== 'object') return;
        const count = typeof (data as Record<string, unknown>).mounts_count === 'number'
          ? ((data as Record<string, unknown>).mounts_count as number)
          : 0;
        setContextSummary((prev) => ({ ...prev, mounts_count: count }));
      })
      .catch(() => {});
    return () => {
      cancelled = true;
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
      setContextSummary: (summary) => {
        if (!summary || typeof summary !== 'object') return;
        setContextSummary((prev) => ({
          mounts_count: typeof summary.mounts_count === 'number' ? summary.mounts_count : prev.mounts_count,
          mcp_connected: typeof summary.mcp_connected === 'number' ? summary.mcp_connected : prev.mcp_connected,
        }));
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

  // Thin multiplayer identity: prefer the active connected external harness or clean "Coordinator" label —
  // never suppress external harnesses (Claude Code, Codex, T3, Hermes, Antigravity, Skydive).
  const activeHeaderTitle = useMemo(() => {
    const raw = coordinatorInfo?.name?.trim();
    if (raw && !/^swarm\b/i.test(raw)) return raw;
    return 'Coordinator';
  }, [coordinatorInfo?.name]);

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
      flashStatus(`${choice.label} sent`);

      if (choiceKind === 'jump_to_worker' && decision.worker_id) {
        focusWorker(decision.worker_id, true);
      }
    },
    [flashStatus, focusWorker],
  );

  const handleSend = useCallback(
    async (draft: DeskComposerDraft): Promise<void> => {
      const text = draft.text.trim();
      if (!text) return;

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
        mentions: draft.mentions,
      };
      setEvents((prev) => upsertDeskEvent(prev, optimistic));
      requestAnimationFrame(() => {
        const scroller = scrollBodyRef.current;
        if (scroller) {
          scroller.scrollTo({ top: scroller.scrollHeight, behavior: 'smooth' });
        }
      });

      if (mergedTargets.length > 0) {
        const names = mergedTargets
          .map((id) => actorsById.get(id)?.name ?? humanizeActorLabel(id))
          .join(', ');
        flashStatus(`Sent to ${names}`, 3500);
      } else {
        flashStatus('Sent via xdive-daemon', 3500);
      }

      const payload: Record<string, unknown> = {
        id: clientEventId,
        text,
        mentions: draft.mentions,
        target_actor_ids: mergedTargets,
      };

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
    },
    [actorsById, flashStatus, isNativeHost, targetActorIds],
  );

  const mentionOptions = useMemo<MentionOption[]>(() => {
    return actors.map((actor) => ({
      kind: 'worker',
      value: actor.id,
      label: actor.name,
      detail: actor.working_on || (actor.speaking ? 'Speaking' : 'Connected via MCP'),
    }));
  }, [actors]);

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
        attachment,
      };
    });
  }, [actorsById, events, focusWorker, openSourceRef]);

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

  const connectedCount = contextSummary.mcp_connected ?? actors.length;
  const pointersCount = contextSummary.mounts_count;

  const composerElement = (
    <DeskComposer
      onSend={handleSend}
      mentions={mentionOptions}
      mentionKinds={MENTION_KINDS}
      context={targetContexts}
      onRemoveContext={removeTargetContext}
      voiceActive={isVoiceActive}
      voiceLabel={voice.label}
      voiceSignalChannel={voiceSignalChannel}
      onToggleVoice={toggleVoice}
      placeholder={actors.length > 0 ? 'Steer an @harness or speak live…' : 'Speak live or connect an AI harness…'}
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
        {/* Standalone browser header (native WKWebView already renders the window chrome) */}
        {!isNativeHost ? (
          <Card
            variant="surface"
            padding="sm"
            layout="row"
            role="toolbar"
            aria-label={activeHeaderTitle}
            data-slot="desk-status-pill"
            className="w-full shrink-0 justify-between"
          >
            <Container layout="horizontal" alignItems="center" gap="sm" flex={1} minWidth="0">
              <Text as="span" variant="heading" weight="semibold" truncate>
                {activeHeaderTitle}
              </Text>
              <Badge variant="muted-outline" size="sm">
                <span>{`${connectedCount} MCP`}</span>
              </Badge>
              {pointersCount > 0 ? (
                <Badge variant="muted-outline" size="sm">
                  <span>{`${pointersCount} ${pointersCount === 1 ? 'pointer' : 'pointers'}`}</span>
                </Badge>
              ) : null}
            </Container>
          </Card>
        ) : null}

        {/* Presence + Decisions + Live Stream */}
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
                <Container layout="vertical" gap="none" flex={1} minWidth="0">
                  <Text as="span" variant="body" weight="semibold" truncate className="text-[13.5px]">
                    {connectedCount > 0
                      ? `${connectedCount} ${connectedCount === 1 ? 'harness' : 'harnesses'} live on MCP`
                      : 'Ready for external harnesses'}
                  </Text>
                  <Text as="span" variant="caption" color="muted" truncate className="text-[12px]">
                    {pointersCount > 0
                      ? `${pointersCount} read-only context ${pointersCount === 1 ? 'pointer' : 'pointers'} · xdive-daemon mcp`
                      : 'xdive-daemon mcp · zero copy drift'}
                  </Text>
                </Container>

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
                  {actors.slice(0, 6).map((actor) => (
                    <Container
                      key={actor.id}
                      layout="horizontal"
                      alignItems="center"
                      gap="xs"
                      width="full"
                    >
                      <Button
                        type="button"
                        variant="ghost"
                        size="sm"
                        className="min-w-0 flex-1 justify-start gap-2 px-2 !rounded-lg"
                        onClick={() => focusWorker(actor.id, false)}
                      >
                        <ActorIdentityBadge
                          name={actor.name}
                          actorId={actor.id}
                          provider={actor.provider}
                          avatarUrl={actor.avatar_url}
                          size={18}
                          showProvider
                          speaking={Boolean(actor.speaking)}
                        />
                        <Text as="span" variant="body" weight="semibold" truncate className="text-[13px]">
                          {actor.name}
                        </Text>
                        <Text as="span" variant="caption" color="muted" truncate className="min-w-0 flex-1 text-left text-[12px]">
                          {actor.working_on || 'On call'}
                        </Text>
                      </Button>
                      <Button
                        type="button"
                        variant="ghost"
                        size="icon-xs"
                        aria-label={`Open ${actor.name} surface`}
                        onClick={() => focusWorker(actor.id, true)}
                      >
                        <NamedIcon name="PictureInPicture2" size="xs" strokeWidth={2} aria-hidden="true" />
                      </Button>
                    </Container>
                  ))}
                </Container>
              ) : (
                <Text as="p" variant="body" color="muted" className="text-[13px] leading-relaxed">
                  Connect Claude Code, Codex, T3, Hermes, Antigravity, or Skydive via xdive-daemon mcp, or tap Talk.
                </Text>
              )}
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
