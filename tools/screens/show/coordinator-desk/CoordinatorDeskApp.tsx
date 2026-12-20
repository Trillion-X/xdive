// tools/screens/show/coordinator-desk/CoordinatorDeskApp.tsx
//
// Streaming Coordinator Desk UI composed strictly from canonical owners:
//   - Conversation stream : tools/ui ChatThread + DisplayMark + RecordChipProvider
//   - Message input       : tools/ui Composer (@worker mentions, files, links, native mic)
//   - One-press approvals : tools/screens A2uiSurface + xdiveA2UICatalog (DecisionCard)
//   - Live transport      : tools/screens LiveBridgeTransport (WS /ws + REST + WKScriptMessageHandler)
//
// ZERO custom chat chrome, ZERO custom approval buttons, ZERO inline CSS.

import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { MessageProcessor } from '@a2ui/web_core/v0_9';
import { A2uiSurface } from '../vendor/a2ui-renderer/src/react-renderer/a2ui-react/A2uiSurface';
import { ChatThread } from '../../../ui/show/chat/ChatThread';
import type { ChatAttachment, ChatEntry, ChatSpeaker } from '../../../ui/show/chat/chat-groups';
import { Composer, type ComposerContext, type ComposerDraft } from '../../../ui/show/composer/Composer';
import { Container } from '../../../ui/show/container';
import { Card } from '../../../ui/show/card';
import { Badge } from '../../../ui/show/badge';
import { Button } from '../../../ui/show/button';
import { Text } from '../../../ui/show/text';
import { NamedIcon } from '../../../ui/show/icon';
import { DisplayMark } from '../../../ui/show/display-mark';
import { RecordChipProvider, type RecordChipKinds } from '../../../ui/show/record-chip';
import type { MentionOption } from '../../../ui/show/mention-picker';
import { EmptyState } from '../../../ui/show/empty-state';
import { LiveBridgeTransport } from '../screen-layer-host/bridge.ts';
import { XDIVE_A2UI_CATALOG_ID, xdiveA2UICatalog } from '../screen-layer-host/a2ui-catalog.tsx';
import { applyScreenLookTheme } from '../screen-layer-host/theme.ts';

export interface DeskSourceRef {
  id?: string;
  refId?: string;
  label?: string;
  title?: string;
  path?: string;
  url?: string;
  line?: number | string;
}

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
}

export interface DeskDecisionChoice {
  id: string;
  label: string;
  kind?: string;
  variant?: string;
  shortcut?: string;
  description?: string;
  disabled?: boolean;
}

export interface DeskDecisionRecord {
  decision_id: string;
  item_id?: string;
  title: string;
  summary?: string;
  made_by?: string;
  worker_id?: string | null;
  rule_pattern?: string;
  confidence?: number;
  status: string;
  chosen_id?: string | null;
  source_refs?: DeskSourceRef[];
  choices?: DeskDecisionChoice[];
}

export interface DeskVoiceState {
  listening: boolean;
  live: boolean;
  label?: string;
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
    ? raw.actor_name.trim()
    : mine
      ? 'You'
      : actorId === 'coordinator'
        ? 'Coordinator'
        : actorId;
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
  // When a live voice turn updates in-place before sealing, reuse the trailing partial
  // bubble from the same speaker/modality if no stable id matched yet.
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
      made_by: typeof d.made_by === 'string' ? d.made_by : undefined,
      worker_id: typeof d.worker_id === 'string' ? d.worker_id : null,
      rule_pattern: typeof d.rule_pattern === 'string' ? d.rule_pattern : undefined,
      confidence: typeof d.confidence === 'number' ? d.confidence : undefined,
      status: String(d.status ?? 'pending'),
      chosen_id: typeof d.chosen_id === 'string' ? d.chosen_id : null,
      source_refs: Array.isArray(d.source_refs) ? (d.source_refs as DeskSourceRef[]) : [],
      choices: Array.isArray(d.choices) ? (d.choices as DeskDecisionChoice[]) : [],
    }))
    .filter((d) => d.decision_id.length > 0);
}

function normalizeActors(raw: unknown): DeskActorRecord[] {
  if (!Array.isArray(raw)) return [];
  return raw
    .filter((a): a is Record<string, unknown> => Boolean(a && typeof a === 'object'))
    .map((a) => ({
      id: String(a.id ?? a.actor_id ?? a.name ?? ''),
      name: String(a.name ?? a.id ?? 'Worker'),
      working_on: typeof a.working_on === 'string' ? a.working_on : null,
      speaking: Boolean(a.speaking),
      provider: typeof a.provider === 'string' ? a.provider : null,
      on_call: typeof a.on_call === 'boolean' ? a.on_call : null,
    }))
    .filter((a) => a.id.length > 0);
}

interface DecisionSurfaceCardProps {
  decision: DeskDecisionRecord;
  onAction: (name: string, context: Record<string, unknown>) => void;
}

function DecisionSurfaceCard({ decision, onAction }: DecisionSurfaceCardProps) {
  const onActionRef = useRef(onAction);
  onActionRef.current = onAction;

  const surface = useMemo(() => {
    const surfaceId = `desk-decision:${decision.decision_id}`;
    const processor = new MessageProcessor([xdiveA2UICatalog], (action) => {
      const name = String(action?.name ?? 'action');
      const ctx = action?.context && typeof action.context === 'object'
        ? (action.context as Record<string, unknown>)
        : {};
      onActionRef.current(name, ctx);
    });
    processor.processMessages([
      { version: 'v0.9', createSurface: { surfaceId, catalogId: XDIVE_A2UI_CATALOG_ID } },
      {
        version: 'v0.9',
        updateComponents: {
          surfaceId,
          components: [
            {
              id: 'root',
              component: 'DecisionCard',
              decisionId: decision.decision_id,
              title: decision.title,
              summary: decision.summary ?? '',
              madeBy: decision.made_by ?? '',
              ...(decision.worker_id ? { workerId: decision.worker_id } : {}),
              ...(decision.rule_pattern ? { rulePattern: decision.rule_pattern } : {}),
              ...(typeof decision.confidence === 'number' ? { confidence: decision.confidence } : {}),
              status: decision.status,
              ...(decision.chosen_id ? { chosenId: decision.chosen_id } : {}),
              ...(decision.source_refs?.length ? { sourceRefs: decision.source_refs } : {}),
              ...(decision.choices?.length ? { choices: decision.choices } : {}),
            },
          ],
        },
      },
    ]);
    return processor.model.getSurface(surfaceId);
  }, [decision]);

  if (!surface) return null;
  return (
    <Card variant="surface" padding="xs" width="full">
      <A2uiSurface surface={surface} />
    </Card>
  );
}

export function CoordinatorDeskApp() {
  const [events, setEvents] = useState<DeskEventRecord[]>([]);
  const [actors, setActors] = useState<DeskActorRecord[]>([]);
  const [decisions, setDecisions] = useState<DeskDecisionRecord[]>([]);
  const [voice, setVoice] = useState<DeskVoiceState>({ listening: false, live: false });
  const [targetActorIds, setTargetActorIds] = useState<string[]>([]);
  const [replying, setReplying] = useState<{ id: string; name: string; text: string } | null>(null);

  const transportRef = useRef<LiveBridgeTransport | null>(null);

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
  }, []);

  const handleServerMessage = useCallback((message: Record<string, unknown>) => {
    const type = typeof message.type === 'string' ? message.type : '';
    if (type === 'state' && message.state && typeof message.state === 'object') {
      applySnapshot(message.state as Record<string, unknown>);
      return;
    }
    if (type === 'desk:event' && message.event && typeof message.event === 'object') {
      const normalized = normalizeEvent(message.event as Partial<DeskEventRecord>);
      if (normalized) setEvents((prev) => upsertDeskEvent(prev, normalized));
      return;
    }
    if (type === 'actors.updated' && Array.isArray(message.actors)) {
      setActors(normalizeActors(message.actors));
      return;
    }
    if (type === 'decision:resolved' || type === 'decision:updated' || type === 'decision.updated') {
      const updated = (message.decision ?? (message.value as Record<string, unknown> | undefined)?.decision) as
        | Record<string, unknown>
        | undefined;
      if (updated && typeof updated === 'object') {
        const [parsed] = normalizeDecisions([updated]);
        if (parsed) {
          setDecisions((prev) => {
            const idx = prev.findIndex((d) => d.decision_id === parsed.decision_id);
            if (idx < 0) return [...prev, parsed];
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
        if (normalized) setEvents((prev) => upsertDeskEvent(prev, normalized));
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

  const eventsById = useMemo(() => {
    const map = new Map<string, DeskEventRecord>();
    for (const ev of events) map.set(ev.id, ev);
    return map;
  }, [events]);

  const pendingDecisions = useMemo(
    () => decisions.filter((d) => d.status === 'pending' || d.status === 'open'),
    [decisions],
  );

  const handleA2uiAction = useCallback((name: string, context: Record<string, unknown>) => {
    const transport = transportRef.current;
    if (!transport) return;

    if (name === 'decision:respond') {
      const decisionId = String(context.decision_id ?? '');
      const choiceId = String(context.choice_id ?? '');
      const choiceKind = String(context.choice_kind ?? choiceId);
      const workerId = typeof context.worker_id === 'string' ? context.worker_id : null;

      if (decisionId && choiceId) {
        const payload: Record<string, unknown> = {
          decision_id: decisionId,
          choice_id: choiceId,
          choice_kind: choiceKind,
          worker_id: workerId,
          rule_pattern: context.rule_pattern ?? null,
          modality: String(context.modality ?? 'click'),
        };
        setDecisions((prev) =>
          prev.map((d) =>
            d.decision_id === decisionId
              ? {
                  ...d,
                  status: choiceKind === 'jump_to_worker' ? d.status : choiceKind,
                  chosen_id: choiceId,
                }
              : d,
          ),
        );
        transport.postRest('/api/decisions/respond', payload);
        transport.sendWs({ type: 'decision:respond', ...payload });
        transport.sendNative({ type: 'decision:respond', payload });
      }
      if (choiceKind === 'jump_to_worker' && workerId) {
        focusWorker(workerId, true);
      }
      return;
    }

    if (name === 'source:open') {
      transport.sendNative({ type: 'source:open', payload: context });
      return;
    }

    transport.sendNative({ type: name, payload: context });
  }, [focusWorker]);

  const handleSend = useCallback(async (draft: ComposerDraft): Promise<void> => {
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
      reply_to: replying?.id ?? null,
      mentions: draft.mentions,
      source_refs: draft.links.map((url) => ({ label: url, url })),
    };
    setEvents((prev) => upsertDeskEvent(prev, optimistic));

    const payload: Record<string, unknown> = {
      id: clientEventId,
      text,
      mentions: draft.mentions,
      links: draft.links,
      file_names: draft.files.map((f) => f.name),
      target_actor_ids: mergedTargets,
      reply_to: replying?.id ?? null,
    };

    const hasNativeHost = Boolean(window.webkit?.messageHandlers?.xdiveLayer?.postMessage);
    if (hasNativeHost) {
      transportRef.current?.sendNative({ type: 'desk:send', payload });
    } else {
      transportRef.current?.postRest('/v1/desk/send', payload);
      transportRef.current?.sendWs({ type: 'desk:send', ...payload });
    }
    setReplying(null);
  }, [replying, targetActorIds]);

  const mentionOptions = useMemo<MentionOption[]>(() => {
    const workers: MentionOption[] = actors.map((actor) => ({
      kind: 'worker',
      value: actor.id,
      label: actor.name,
      detail: actor.working_on || actor.provider || (actor.speaking ? 'Speaking' : 'Live surface'),
    }));
    return [
      { kind: 'coordinator', value: 'coordinator', label: 'Coordinator', detail: 'Live coordinator' },
      ...workers,
    ];
  }, [actors]);

  const targetContexts = useMemo<ComposerContext[]>(() => {
    return targetActorIds.map((id) => {
      const actor = actorsById.get(id);
      return {
        id,
        label: `@${actor?.name ?? id}`,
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
          kind: 'Worker surface',
          title: worker?.name ?? ev.worker_id,
          detail: worker?.working_on ?? 'Jump directly to live surface',
          icon: 'Monitor',
          openLabel: 'Open worker surface',
          open: () => focusWorker(ev.worker_id as string, true),
        };
      } else if (primaryRef) {
        const label = primaryRef.label || primaryRef.title || primaryRef.path || primaryRef.url || 'Source';
        attachment = {
          kind: 'Source',
          title: label,
          detail: primaryRef.line !== undefined ? `Line ${primaryRef.line}` : primaryRef.path || primaryRef.url,
          icon: 'FileText',
          openLabel: 'Open source',
          open: () =>
            transportRef.current?.sendNative({
              type: 'source:open',
              payload: primaryRef as Record<string, unknown>,
            }),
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
  }, [actorsById, events, eventsById, focusWorker]);

  const markOf = useCallback((speaker: ChatSpeaker) => {
    const actor = actorsById.get(speaker.id);
    const isCoordinator = speaker.id === 'coordinator' || speaker.id === 'assistant';
    return (
      <DisplayMark
        size="md"
        spec={{
          name: speaker.name,
          glyph: isCoordinator ? 'Sparkles' : 'Bot',
          shape: 'tile',
          badge: actor?.speaking ? { kind: 'dot', tone: 'online', label: 'Speaking' } : undefined,
        }}
      />
    );
  }, [actorsById]);

  const composerSlot = (
    <Container layout="vertical" gap="xs" width="full">
      {pendingDecisions.length > 0 ? (
        <Container
          layout="vertical"
          gap="xs"
          width="full"
          role="region"
          aria-label="Pending approvals"
          data-slot="desk-approval-tray"
        >
          {pendingDecisions.map((decision) => (
            <DecisionSurfaceCard
              key={decision.decision_id}
              decision={decision}
              onAction={handleA2uiAction}
            />
          ))}
        </Container>
      ) : null}
      <Composer
        onSend={handleSend}
        mentions={mentionOptions}
        mentionKinds={MENTION_KINDS}
        context={targetContexts}
        onRemoveContext={removeTargetContext}
        words={{
          placeholder: 'Message coordinator or @mention a worker…',
          draw: { screen: '' },
        }}
      />
    </Container>
  );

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
        gap="none"
        position="fixed"
        inset="0"
        height="full"
        width="full"
        overflow="hidden"
        background="primary"
        data-slot="coordinator-desk"
      >
        <Container
          layout="horizontal"
          alignItems="center"
          justifyContent="between"
          gap="xs"
          padding="sm"
          border="bottom"
          background="secondary"
          overflow="x-auto"
          role="toolbar"
          aria-label="Live workers"
          data-slot="desk-worker-strip"
        >
          <Container layout="horizontal" alignItems="center" gap="xs" overflow="x-auto">
            {actors.length === 0 ? (
              <Badge variant="muted" size="sm">
                <NamedIcon name="Radio" size="xs" aria-hidden="true" />
                <Text as="span" variant="caption" color="muted">No live workers yet</Text>
              </Badge>
            ) : (
              actors.map((actor) => {
                const targeted = targetActorIds.includes(actor.id);
                return (
                  <Button
                    key={actor.id}
                    type="button"
                    variant={targeted ? 'secondary' : 'ghost'}
                    size="sm"
                    active={targeted}
                    onClick={() => focusWorker(actor.id, true)}
                    title={actor.working_on || `Jump to ${actor.name}`}
                  >
                    <NamedIcon
                      name={actor.speaking ? 'Volume2' : 'Monitor'}
                      size="xs"
                      aria-hidden="true"
                    />
                    <Text as="span" variant="caption" weight="medium">{actor.name}</Text>
                    {actor.speaking ? (
                      <Badge variant="success" size="sm">Live</Badge>
                    ) : actor.working_on ? (
                      <Badge variant="neutral" size="sm">Active</Badge>
                    ) : null}
                  </Button>
                );
              })
            )}
          </Container>

          <Container layout="horizontal" alignItems="center" gap="xs">
            {voice.listening || voice.live ? (
              <Badge variant="success" size="sm">
                <NamedIcon name="Mic" size="xs" aria-hidden="true" />
                {voice.label || (voice.live ? 'Voice live' : 'Listening')}
              </Badge>
            ) : null}
            {pendingDecisions.length > 0 ? (
              <Badge variant="warning" size="sm">
                {pendingDecisions.length} pending
              </Badge>
            ) : null}
          </Container>
        </Container>

        <Container layout="vertical" gap="none" flex={1} minHeight="0" width="full" overflow="hidden">
          <ChatThread
            entries={chatEntries}
            ariaLabel="Coordinator Desk"
            markOf={markOf}
            replying={
              replying
                ? {
                    name: replying.name,
                    text: replying.text,
                    onCancel: () => setReplying(null),
                  }
                : null
            }
            empty={
              <EmptyState
                icon={<NamedIcon name="Sparkles" size="md" aria-hidden="true" />}
                title="Coordinator Desk"
                description="Speak or type below. Mention @worker or click any live worker above to jump straight to its surface."
              />
            }
            composer={composerSlot}
          />
        </Container>
      </Container>
    </RecordChipProvider>
  );
}
