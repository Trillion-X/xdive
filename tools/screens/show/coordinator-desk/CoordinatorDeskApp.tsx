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

export interface XdiveDeskBridge {
  setState: (snapshot: Record<string, unknown>) => void;
  pushEvent: (event: Partial<DeskEventRecord>) => void;
  setActors: (actors: DeskActorRecord[]) => void;
  setDecisions: (decisions: DeskDecisionRecord[]) => void;
  setVoiceState: (voice: DeskVoiceState) => void;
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

function humanizeActorLabel(raw: string | null | undefined, fallback = 'Neon'): string {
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
    ? humanizeActorLabel(raw.actor_name, mine ? 'You' : 'Neon')
    : mine
      ? 'You'
      : actorId === 'coordinator' || actorId === 'assistant'
        ? 'Neon'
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
      made_by: typeof d.made_by === 'string' ? humanizeActorLabel(d.made_by, 'Neon') : 'Neon',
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

export function CoordinatorDeskApp() {
  const [events, setEvents] = useState<DeskEventRecord[]>([]);
  const [actors, setActors] = useState<DeskActorRecord[]>([]);
  const [decisions, setDecisions] = useState<DeskDecisionRecord[]>([]);
  const [leadMode, setLeadMode] = useState<DeskLeadMode>({ enabled: false, leader_actor_id: null });
  const [voice, setVoice] = useState<DeskVoiceState>({ listening: false, live: false });
  const [targetActorIds, setTargetActorIds] = useState<string[]>([]);
  const [replying, setReplying] = useState<{ id: string; name: string; text: string; decisionId?: string } | null>(null);
  const [optimisticStatus, setOptimisticStatus] = useState<string | null>(null);
  const [showResolved, setShowResolved] = useState(false);

  const transportRef = useRef<LiveBridgeTransport | null>(null);
  const autoActivatedRef = useRef(false);
  const statusTimerRef = useRef<number | null>(null);
  const scrollBodyRef = useRef<HTMLDivElement | null>(null);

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
      setVoiceState: (nextVoice) => setVoice(nextVoice),
      setTheme: (theme) => {
        applyScreenLookTheme(theme);
      },
      focusWorkerContext: (actorId) => focusWorker(actorId, false),
    };
    return () => {
      delete window.xdiveDeskBridge;
    };
  }, [applySnapshot, focusWorker]);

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

  const primaryActor = useMemo(() => {
    if (actors.length === 0) return null;
    if (leadMode.enabled && leadMode.leader_actor_id) {
      const lead = actors.find((a) => a.id === leadMode.leader_actor_id);
      if (lead) return lead;
    }
    const speaking = actors.find((a) => a.speaking);
    if (speaking) return speaking;
    if (targetActorIds.length > 0) {
      const targeted = actors.find((a) => a.id === targetActorIds[0]);
      if (targeted) return targeted;
    }
    const neon = actors.find((a) => a.name.toLowerCase() === 'neon');
    if (neon) return neon;
    const working = actors.find((a) => Boolean(a.working_on));
    if (working) return working;
    return actors[0];
  }, [actors, leadMode.enabled, leadMode.leader_actor_id, targetActorIds]);

  // L083 Default-On Coordinator Auto-Activation: if a coordinator actor is connected
  // and lead_mode has not been activated yet, activate it automatically once.
  useEffect(() => {
    if (autoActivatedRef.current) return;
    if (leadMode.enabled) {
      autoActivatedRef.current = true;
      return;
    }
    const candidate = actors.find((a) => a.name.toLowerCase() === 'neon') ?? primaryActor;
    if (!candidate) return;
    autoActivatedRef.current = true;
    setLeadMode({ enabled: true, leader_actor_id: candidate.id });
    transportRef.current?.postRest('/v1/space-layers/lead-mode', {
      enabled: true,
      leader_actor_id: candidate.id,
    });
  }, [actors, leadMode.enabled, primaryActor]);

  const pendingDecisions = useMemo(() => {
    const sortOrder = (d: DeskDecisionRecord) => {
      const raw = d.metadata?.sort_order;
      return typeof raw === 'number' && Number.isFinite(raw) ? raw : 999;
    };
    return decisions
      .filter((d) => d.status === 'pending' || d.status === 'open')
      .slice()
      .sort((a, b) => sortOrder(a) - sortOrder(b));
  }, [decisions]);

  const resolvedDecisions = useMemo(
    () => decisions.filter((d) => d.status !== 'pending' && d.status !== 'open'),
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

      transportRef.current?.postRest('/api/decisions/respond', payload);
      transportRef.current?.sendWs({ type: 'decision:respond', ...payload });
      transportRef.current?.sendNative({ type: 'decision:respond', payload });
      flashStatus(`${choice.label} sent`);

      if (choiceKind === 'jump_to_worker' && decision.worker_id) {
        focusWorker(decision.worker_id, true);
      }
    },
    [flashStatus, focusWorker],
  );

  const handleQuickReplyDecision = useCallback((decision: DeskDecisionRecord) => {
    setReplying({
      id: `decision:${decision.decision_id}`,
      name: decision.made_by || 'Neon',
      text: decision.title,
      decisionId: decision.decision_id,
    });
  }, []);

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
          ? actorsById.get(mergedTargets[0]!)?.name ?? primaryActor?.name ?? 'Neon'
          : primaryActor?.name ?? 'Neon';
      flashStatus(`Sent to ${recipientName}…`, 6000);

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

      const hasNativeHost = Boolean(window.webkit?.messageHandlers?.xdiveLayer?.postMessage);
      if (hasNativeHost) {
        transportRef.current?.sendNative({ type: 'desk:send', payload });
      } else {
        transportRef.current?.postRest('/v1/desk/send', payload);
        transportRef.current?.sendWs({ type: 'desk:send', ...payload });
      }
      setReplying(null);
    },
    [actorsById, flashStatus, primaryActor?.name, replying, targetActorIds],
  );

  const mentionOptions = useMemo<MentionOption[]>(() => {
    const workers: MentionOption[] = actors.map((actor) => ({
      kind: 'worker',
      value: actor.id,
      label: actor.name,
      detail: actor.working_on || (actor.speaking ? 'Speaking' : 'Active'),
    }));
    const hasNeon = workers.some((w) => w.label.toLowerCase() === 'neon');
    return hasNeon
      ? workers
      : [
          { kind: 'coordinator', value: 'coordinator', label: 'Neon', detail: 'Coordinator' },
          ...workers,
        ];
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

  const toggleVoice = useCallback((active: boolean) => {
    setVoice((prev) => ({ ...prev, listening: active, live: active ? prev.live : false }));
    transportRef.current?.sendNative({ type: 'desk:mic', payload: { active } });
  }, []);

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

  const latestVoiceLine = useMemo(() => {
    for (let i = events.length - 1; i >= 0; i -= 1) {
      const ev = events[i];
      if (ev.modality === 'voice' && ev.text.trim()) {
        return ev.text.trim();
      }
    }
    return voice.label || (voice.live ? 'Listening live…' : 'Listening…');
  }, [events, voice.label, voice.live]);

  const activeName = primaryActor?.name ?? 'Neon';
  const activeAvatar = primaryActor?.avatar_url ?? null;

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
      voiceLabel={latestVoiceLine}
      onToggleVoice={toggleVoice}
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
        {/* Dead-minimal top bar: overlapping Character Avatar + Provider AI Icon + name */}
        <Card
          variant="surface"
          padding="sm"
          layout="row"
          role="toolbar"
          aria-label={isVoiceActive ? 'Live voice control' : activeName}
          data-slot="desk-status-pill"
          className="w-full shrink-0 justify-between"
        >
          <Container layout="horizontal" alignItems="center" gap="sm" flex={1} minWidth="0">
            <ActorIdentityBadge
              name={activeName}
              actorId={primaryActor?.id}
              provider={primaryActor?.provider}
              avatarUrl={activeAvatar}
              size={26}
              showProvider
              speaking={isVoiceActive || Boolean(primaryActor?.speaking)}
            />
            <Text
              as="span"
              variant="heading"
              weight="semibold"
              truncate
            >
              {activeName}
            </Text>
          </Container>

          {isVoiceActive ? (
            <Container layout="horizontal" alignItems="center" gap="xs" className="shrink-0">
              <Badge variant="muted-outline" size="sm">esc</Badge>
              <Button
                type="button"
                variant="secondary"
                size="sm"
                onClick={() => toggleVoice(false)}
              >
                End
              </Button>
            </Container>
          ) : null}
        </Card>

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
            <Container
              layout="vertical"
              alignItems="center"
              justifyContent="center"
              flex={1}
              minHeight="0"
              width="full"
              gap="sm"
            >
              <ActorIdentityBadge
                name={activeName}
                actorId={primaryActor?.id}
                provider={primaryActor?.provider}
                avatarUrl={activeAvatar}
                size={34}
                showProvider
              />
              <Text as="span" variant="caption" color="muted">
                Ask {activeName} anything
              </Text>
            </Container>
          ) : null}
        </div>

        <div className="shrink-0 w-full">
          {composerElement}
        </div>
      </Container>
    </RecordChipProvider>
  );
}
