// tools/screens/show/coordinator-desk/DecisionActionCard.tsx
//
// Action-at-Recommendation Proof & Decision card built 100% from canonical
// `tools/ui` primitives (`Card`, `Container`, `Badge`, `Button`, `Text`, `Icon`, `NamedIcon`)
// and Screen Look tokens — ZERO raw hex/rgba, ZERO inline Tailwind visual overrides,
// ONE unified bottom action-bar rhythm matching `ActorHoverGlanceCard.swift`.

import React from 'react';
import { Card } from '../../../ui/show/card';
import { Container } from '../../../ui/show/container';
import { Badge } from '../../../ui/show/badge';
import { Button } from '../../../ui/show/button';
import { Text } from '../../../ui/show/text';
import { Icon, NamedIcon } from '../../../ui/show/icon';
import { ActorIdentityBadge } from './ActorIdentityBadge.tsx';
import { SurfaceWindowsIcon } from './SurfaceWindowsIcon.tsx';

export interface DeskSourceRef {
  id?: string;
  refId?: string;
  label?: string;
  title?: string;
  path?: string;
  url?: string;
  excerpt?: string;
  kind?: string;
  line?: number | string;
}

export interface DeskDecisionChoice {
  id: string;
  label: string;
  kind?: string;
  variant?: string;
  shortcut?: string;
  description?: string;
  disabled?: boolean;
  url?: string;
  metadata?: Record<string, unknown>;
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
  metadata?: Record<string, unknown>;
}

export interface DecisionActionCardProps {
  decision: DeskDecisionRecord;
  makerAvatar?: string | null;
  makerProvider?: string | null;
  onChoose: (decision: DeskDecisionRecord, choice: DeskDecisionChoice) => void;
  onOpenProof: (decision: DeskDecisionRecord, ref: DeskSourceRef) => void;
  onQuickReply: (decision: DeskDecisionRecord) => void;
  onFocusWorker?: (actorId: string) => void;
}

function safeHref(raw: unknown): string | null {
  if (typeof raw !== 'string') return null;
  const trimmed = raw.trim();
  if (/^https?:\/\//i.test(trimmed)) return trimmed;
  return null;
}

function isOpenChoice(choice: DeskDecisionChoice): boolean {
  const kind = (choice.kind ?? '').toLowerCase();
  const id = choice.id.toLowerCase();
  const label = choice.label.toLowerCase();
  return (
    kind === 'open_url' ||
    kind === 'open_proof' ||
    kind === 'open' ||
    id === 'open_live' ||
    id === 'open_proof' ||
    label.startsWith('open ')
  );
}

function resolveChoiceUrl(decision: DeskDecisionRecord, choice: DeskDecisionChoice): string | null {
  const direct =
    safeHref(choice.url) ??
    safeHref(choice.metadata?.url) ??
    safeHref(decision.metadata?.proof_url) ??
    safeHref(decision.metadata?.url);
  if (direct) return direct;
  return decision.source_refs?.map((r) => safeHref(r.url)).find(Boolean) ?? null;
}

function buttonVariantForChoice(
  choice: DeskDecisionChoice,
  index: number,
): 'primary' | 'secondary' | 'danger' {
  const variant = (choice.variant ?? '').toLowerCase();
  const kind = (choice.kind ?? '').toLowerCase();
  const id = choice.id.toLowerCase();

  // Every external proof link button uses the exact same canonical `secondary` Button face.
  if (isOpenChoice(choice)) return 'secondary';
  if (variant === 'danger' || variant === 'destructive' || kind === 'reject' || id === 'reject' || id === 'deny') {
    return 'danger';
  }
  if (variant === 'secondary' || variant === 'outline' || kind === 'hold' || kind === 'pause' || kind === 'keep') {
    return 'secondary';
  }
  if (variant === 'primary' || kind === 'approve' || kind === 'deploy' || kind === 'continue' || index === 0) {
    return 'primary';
  }
  return 'secondary';
}

function iconForChoice(choice: DeskDecisionChoice, index: number): string | 'surface' | null {
  if (isOpenChoice(choice)) return 'ExternalLink';
  const kind = (choice.kind ?? '').toLowerCase();
  const id = choice.id.toLowerCase();
  if (kind === 'approve' || id.startsWith('approve')) return 'Check';
  if (kind === 'deploy' || id.startsWith('deploy')) return 'Rocket';
  if (kind === 'continue' || id.startsWith('continue') || id.startsWith('keep_burning')) return 'Play';
  if (kind === 'pause' || id === 'pause' || kind === 'hold' || id === 'hold') return 'Pause';
  if (kind === 'reject' || id === 'reject' || id === 'deny') return 'X';
  if (kind === 'jump_to_worker') return 'surface';
  return index === 0 ? 'Check' : null;
}

function fallbackChoices(): DeskDecisionChoice[] {
  return [
    { id: 'approve', label: 'Approve', kind: 'approve', variant: 'primary' },
    { id: 'reject', label: 'Reject', kind: 'reject', variant: 'secondary' },
  ];
}

function shortProofLabel(ref: DeskSourceRef): string {
  if (ref.label && ref.label.trim()) return ref.label.trim();
  if (ref.title && ref.title.trim()) return ref.title.trim();
  if (ref.url) {
    try {
      const parsed = new URL(ref.url);
      const path = parsed.pathname === '/' ? '' : parsed.pathname;
      return `${parsed.host}${path}${parsed.search || ''}`;
    } catch {
      return ref.url;
    }
  }
  return ref.path ?? 'Open proof';
}

export function DecisionActionCard({
  decision,
  makerAvatar,
  makerProvider,
  onChoose,
  onOpenProof,
  onQuickReply,
  onFocusWorker,
}: DecisionActionCardProps) {
  const isResolved =
    Boolean(decision.chosen_id) ||
    (decision.status !== 'pending' && decision.status !== 'open');
  const maker = decision.made_by?.trim() || 'Coordinator';
  const choices = decision.choices && decision.choices.length > 0 ? decision.choices : fallbackChoices();
  const proofRefs = (decision.source_refs ?? []).filter((r) => Boolean(r.url || r.path));
  const hasExplicitOpenChoice = choices.some(isOpenChoice);
  const inlineProofRef = !hasExplicitOpenChoice ? proofRefs[0] ?? null : null;
  const chosenChoice = decision.chosen_id
    ? choices.find((c) => c.id === decision.chosen_id)
    : undefined;

  return (
    <Card
      variant="surface"
      padding="sm"
      layout="column"
      data-slot="desk-decision-card"
      data-decision-id={decision.decision_id}
      data-decision-status={decision.status}
      className="w-full shrink-0 gap-2.5"
    >
      {/* Clean identity + title header (actor actions sit on the unified bottom action bar) */}
      <Container layout="horizontal" alignItems="center" gap="sm" width="full">
        <ActorIdentityBadge
          name={maker}
          actorId={decision.worker_id}
          provider={makerProvider}
          avatarUrl={makerAvatar}
          size={22}
          showProvider
        />
        <Text
          as="span"
          variant="heading"
          weight="semibold"
          truncate
          className="min-w-0 flex-1"
        >
          {decision.title}
        </Text>
      </Container>

      {/* Calm human summary */}
      {decision.summary ? (
        <Text
          as="p"
          variant="caption"
          color="muted"
          leading="snug"
          clamp={2}
        >
          {decision.summary}
        </Text>
      ) : null}

      {/* Single unified horizontal bottom action bar: decision choices + proof link + actor actions */}
      <Container
        layout="horizontal"
        alignItems="center"
        justifyContent="between"
        gap="xs"
        width="full"
        data-slot="desk-decision-actions"
      >
        <Container
          layout="horizontal"
          alignItems="center"
          gap="xs"
          wrap
          flex={1}
          minWidth="0"
        >
          {isResolved ? (
            <Badge variant="success" size="sm">
              {chosenChoice?.label ?? decision.status}
            </Badge>
          ) : (
            <>
              {choices.map((choice, idx) => {
                const openAction = isOpenChoice(choice);
                const openUrl = openAction ? resolveChoiceUrl(decision, choice) : null;
                const variant = buttonVariantForChoice(choice, idx);
                const iconName = iconForChoice(choice, idx);

                return (
                  <Button
                    key={choice.id}
                    type="button"
                    variant={variant}
                    size="sm"
                    disabled={Boolean(choice.disabled)}
                    data-choice-id={choice.id}
                    className="gap-1.5 !rounded-lg"
                    onClick={() => {
                      if (openAction && openUrl) {
                        onOpenProof(decision, {
                          label: choice.label,
                          url: openUrl,
                        });
                        return;
                      }
                      onChoose(decision, choice);
                    }}
                  >
                    {iconName === 'surface' ? (
                      <Icon icon={SurfaceWindowsIcon} size="xs" strokeWidth={2} aria-hidden="true" />
                    ) : iconName ? (
                      <NamedIcon name={iconName} size="xs" strokeWidth={2} aria-hidden="true" />
                    ) : null}
                    <span>{choice.label}</span>
                  </Button>
                );
              })}

              {inlineProofRef ? (
                <Button
                  type="button"
                  variant="secondary"
                  size="sm"
                  data-slot="desk-card-proof-btn"
                  className="gap-1.5 !rounded-lg"
                  onClick={() => onOpenProof(decision, inlineProofRef)}
                >
                  <NamedIcon name="ExternalLink" size="xs" strokeWidth={2} aria-hidden="true" />
                  <span className="max-w-[132px] truncate">{shortProofLabel(inlineProofRef)}</span>
                </Button>
              ) : null}
            </>
          )}
        </Container>

        <Container
          layout="horizontal"
          alignItems="center"
          gap="xs"
          className="shrink-0"
          data-slot="desk-card-icon-actions"
        >
          {onFocusWorker && decision.worker_id ? (
            <Button
              type="button"
              variant="secondary"
              size="icon"
              aria-label={`View ${maker} surface`}
              title={`View ${maker} surface`}
              data-slot="desk-card-surface-btn"
              className="!rounded-lg"
              onClick={() => onFocusWorker(decision.worker_id as string)}
            >
              <Icon icon={SurfaceWindowsIcon} size="sm" strokeWidth={1.9} aria-hidden="true" />
            </Button>
          ) : null}
          <Button
            type="button"
            variant="secondary"
            size="icon"
            aria-label={`Message ${maker} about ${decision.title}`}
            title={`Message ${maker}`}
            data-slot="desk-card-reply-btn"
            className="!rounded-lg"
            onClick={() => onQuickReply(decision)}
          >
            <NamedIcon name="MessageSquare" size="sm" strokeWidth={1.9} aria-hidden="true" />
          </Button>
        </Container>
      </Container>
    </Card>
  );
}
