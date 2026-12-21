// tools/screens/show/coordinator-desk/DeskComposer.tsx
//
// Minimal xdive composer composed 100% from canonical `tools/ui` primitives
// (`Card`, `Container`, `Textarea`, `Button`, `Badge`, `Text`, `NamedIcon`,
// `MentionPicker`) and Screen Look tokens — ZERO raw hex/rgba, ZERO inline
// Tailwind visual overrides.

import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { Card } from '../../../ui/show/card';
import { Container } from '../../../ui/show/container';
import { Textarea } from '../../../ui/show/input';
import { Button } from '../../../ui/show/button';
import { Badge } from '../../../ui/show/badge';
import { Text } from '../../../ui/show/text';
import { NamedIcon } from '../../../ui/show/icon';
import { MentionPicker, pickMentions, type MentionOption } from '../../../ui/show/mention-picker';
import type { RecordChipKinds } from '../../../ui/show/record-chip';
import { DeskThreadsWave, type DeskVoiceSignalChannel } from './DeskThreadsWave.tsx';

export interface DeskComposerMention {
  kind: string;
  value: string;
  label: string;
}

export interface DeskComposerDraft {
  text: string;
  files: File[];
  links: string[];
  mentions: DeskComposerMention[];
}

export interface DeskComposerContextChip {
  id: string;
  label: string;
  icon?: string;
}

export interface DeskComposerReply {
  id: string;
  name: string;
  text: string;
  onCancel: () => void;
}

export interface DeskComposerProps {
  onSend: (draft: DeskComposerDraft) => Promise<void> | void;
  mentions: readonly MentionOption[];
  mentionKinds: RecordChipKinds;
  context?: readonly DeskComposerContextChip[];
  onRemoveContext?: (id: string) => void;
  replying?: DeskComposerReply | null;
  voiceActive: boolean;
  voiceLabel?: string;
  voiceSignalChannel: DeskVoiceSignalChannel;
  onToggleVoice: (active: boolean, options?: { cancel?: boolean }) => void;
  onAttachNative?: () => void;
  placeholder?: string;
  statusLine?: string | null;
  disabled?: boolean;
}

const LINK_RE = /^https?:\/\/\S+$/i;

function findActiveMentionQuery(value: string, caret: number): { start: number; query: string } | null {
  const before = value.slice(0, caret);
  const match = /(?:^|\s)@([^\s@]{0,32})$/.exec(before);
  if (!match) return null;
  const query = match[1] ?? '';
  const start = caret - query.length - 1;
  return { start, query };
}

export function DeskComposer({
  onSend,
  mentions,
  mentionKinds,
  context = [],
  onRemoveContext,
  replying,
  voiceActive,
  voiceLabel,
  voiceSignalChannel,
  onToggleVoice,
  onAttachNative,
  placeholder = 'Message Coordinator or @mention…',
  statusLine,
  disabled = false,
}: DeskComposerProps) {
  const [text, setText] = useState('');
  const [files, setFiles] = useState<File[]>([]);
  const [links, setLinks] = useState<string[]>([]);
  const [chosenMentions, setChosenMentions] = useState<DeskComposerMention[]>([]);
  const [busy, setBusy] = useState(false);

  const [mentionTrigger, setMentionTrigger] = useState<{ start: number; query: string } | null>(null);
  const [mentionKind, setMentionKind] = useState<string | null>(null);
  const [highlighted, setHighlighted] = useState(0);

  const textareaRef = useRef<HTMLTextAreaElement | null>(null);
  const fileInputRef = useRef<HTMLInputElement | null>(null);

  const filteredMentions = useMemo(() => {
    if (!mentionTrigger) return [];
    return pickMentions(mentions, mentionKinds, mentionTrigger.query, mentionKind);
  }, [mentionKind, mentionKinds, mentionTrigger, mentions]);

  useEffect(() => {
    setHighlighted(0);
  }, [mentionTrigger?.query, mentionKind]);

  const canSend = !disabled && !busy && (text.trim().length > 0 || files.length > 0 || links.length > 0);

  const updateMentionFromCaret = useCallback((nextText: string, caret: number | null) => {
    if (caret === null) {
      setMentionTrigger(null);
      return;
    }
    setMentionTrigger(findActiveMentionQuery(nextText, caret));
  }, []);

  const insertMention = useCallback(
    (option: MentionOption) => {
      const el = textareaRef.current;
      const caret = el?.selectionStart ?? text.length;
      const start = mentionTrigger?.start ?? caret;
      const token = `@${option.label} `;
      const next = `${text.slice(0, start)}${token}${text.slice(caret)}`;
      setText(next);
      setChosenMentions((prev) =>
        prev.some((m) => m.kind === option.kind && m.value === option.value)
          ? prev
          : [...prev, { kind: option.kind, value: option.value, label: option.label }],
      );
      setMentionTrigger(null);
      setMentionKind(null);
      requestAnimationFrame(() => {
        if (!textareaRef.current) return;
        const pos = start + token.length;
        textareaRef.current.focus();
        textareaRef.current.setSelectionRange(pos, pos);
      });
    },
    [mentionTrigger, text],
  );

  const triggerMentionButton = useCallback(() => {
    const el = textareaRef.current;
    const caret = el?.selectionStart ?? text.length;
    const prefix = caret > 0 && !/\s/.test(text[caret - 1] ?? '') ? ' @' : '@';
    const next = `${text.slice(0, caret)}${prefix}${text.slice(caret)}`;
    const nextCaret = caret + prefix.length;
    setText(next);
    setMentionTrigger({ start: nextCaret - 1, query: '' });
    requestAnimationFrame(() => {
      if (!textareaRef.current) return;
      textareaRef.current.focus();
      textareaRef.current.setSelectionRange(nextCaret, nextCaret);
    });
  }, [text]);

  const handleSubmit = useCallback(async () => {
    if (!canSend) return;
    const trimmed = text.trim();
    const activeMentions = chosenMentions.filter((m) => trimmed.includes(`@${m.label}`));
    const draft: DeskComposerDraft = {
      text: trimmed,
      files: files.slice(),
      links: links.slice(),
      mentions: activeMentions,
    };

    setText('');
    setFiles([]);
    setLinks([]);
    setChosenMentions([]);
    setMentionTrigger(null);
    setBusy(true);
    try {
      await onSend(draft);
    } finally {
      setBusy(false);
      requestAnimationFrame(() => {
        textareaRef.current?.focus();
      });
    }
  }, [canSend, chosenMentions, files, links, onSend, text]);

  const handleKeyDown = useCallback(
    (event: React.KeyboardEvent<HTMLTextAreaElement>) => {
      if (mentionTrigger && filteredMentions.length > 0) {
        if (event.key === 'ArrowDown') {
          event.preventDefault();
          setHighlighted((prev) => (prev + 1) % filteredMentions.length);
          return;
        }
        if (event.key === 'ArrowUp') {
          event.preventDefault();
          setHighlighted((prev) => (prev - 1 + filteredMentions.length) % filteredMentions.length);
          return;
        }
        if (event.key === 'Enter' || event.key === 'Tab') {
          const picked = filteredMentions[highlighted];
          if (picked) {
            event.preventDefault();
            insertMention(picked);
            return;
          }
        }
        if (event.key === 'Escape') {
          event.preventDefault();
          setMentionTrigger(null);
          return;
        }
      }

      if (event.key === 'Enter' && !event.shiftKey && !event.nativeEvent.isComposing) {
        event.preventDefault();
        void handleSubmit();
      }
    },
    [filteredMentions, handleSubmit, highlighted, insertMention, mentionTrigger],
  );

  const handlePaste = useCallback((event: React.ClipboardEvent<HTMLTextAreaElement>) => {
    const pastedFiles = Array.from(event.clipboardData.files ?? []).filter((f) => f.size > 0);
    if (pastedFiles.length > 0) {
      event.preventDefault();
      setFiles((prev) => [...prev, ...pastedFiles]);
      return;
    }
    const pastedText = event.clipboardData.getData('text/plain').trim();
    if (LINK_RE.test(pastedText)) {
      setLinks((prev) => (prev.includes(pastedText) ? prev : [...prev, pastedText]));
    }
  }, []);

  const hasMetaChips = context.length > 0 || files.length > 0 || links.length > 0;

  return (
    <div className="relative w-full" data-slot="desk-composer">
      {/* Floating @mention picker cleanly above the composer */}
      {mentionTrigger && mentions.length > 0 ? (
        <Card
          variant="popover"
          padding="xs"
          data-slot="desk-mention-popover"
          className="absolute inset-x-0 bottom-full z-30 mb-2 max-h-[160px] overflow-y-auto"
        >
          <MentionPicker
            candidates={mentions}
            kinds={mentionKinds}
            query={mentionTrigger.query}
            kind={mentionKind}
            onKindChange={setMentionKind}
            highlighted={highlighted}
            onHighlight={setHighlighted}
            label="Mention"
            allLabel="All"
            onChoose={insertMention}
          />
        </Card>
      ) : null}

      {/* Canonical tools/ui Card composer tray */}
      <Card
        as="form"
        variant="surface"
        padding="none"
        layout="column"
        onSubmit={(event: React.FormEvent) => {
          event.preventDefault();
          void handleSubmit();
        }}
        data-slot="desk-composer-tray"
        className="w-full overflow-hidden transition-colors"
      >
        <input
          ref={fileInputRef}
          type="file"
          multiple
          hidden
          aria-label="Attach files"
          onChange={(event) => {
            const picked = Array.from(event.target.files ?? []).filter((f) => f.size > 0);
            if (picked.length > 0) setFiles((prev) => [...prev, ...picked]);
            event.target.value = '';
          }}
        />

        {/* Optional reply banner inside tray */}
        {replying ? (
          <Container
            layout="horizontal"
            alignItems="center"
            justifyContent="between"
            gap="xs"
            width="full"
            border="bottom"
            background="secondary"
            className="px-3 py-1.5"
          >
            <Container layout="horizontal" alignItems="center" gap="xs" flex={1} minWidth="0" overflow="hidden">
              <NamedIcon name="Reply" size="xs" strokeWidth={2} aria-hidden="true" />
              <Text as="span" variant="caption" weight="semibold" color="primary" className="shrink-0">
                {replying.name}
              </Text>
              <Text as="span" variant="caption" color="muted" truncate>
                {replying.text}
              </Text>
            </Container>
            <Button
              type="button"
              variant="ghost"
              size="icon-xs"
              aria-label="Cancel reply"
              onClick={replying.onCancel}
            >
              <NamedIcon name="X" size="xs" strokeWidth={2} aria-hidden="true" />
            </Button>
          </Container>
        ) : null}

        {/* Optional context chips (@worker, attached files, pasted links) */}
        {hasMetaChips ? (
          <Container layout="horizontal" alignItems="center" gap="xs" wrap width="full" className="px-3 pt-2.5">
            {context.map((chip) => (
              <Badge key={chip.id} variant="muted-outline" size="sm">
                {chip.icon ? <NamedIcon name={chip.icon} size="xs" strokeWidth={2} aria-hidden="true" /> : null}
                <span>{chip.label}</span>
                {onRemoveContext ? (
                  <Button
                    type="button"
                    variant="ghost"
                    size="icon-xs"
                    aria-label={`Remove ${chip.label}`}
                    onClick={() => onRemoveContext(chip.id)}
                  >
                    <NamedIcon name="X" size="xs" strokeWidth={2} aria-hidden="true" />
                  </Button>
                ) : null}
              </Badge>
            ))}
            {files.map((file, idx) => (
              <Badge key={`${file.name}:${idx}`} variant="muted-outline" size="sm">
                <NamedIcon name="FileText" size="xs" strokeWidth={2} aria-hidden="true" />
                <span className="max-w-[120px] truncate">{file.name}</span>
                <Button
                  type="button"
                  variant="ghost"
                  size="icon-xs"
                  aria-label={`Remove ${file.name}`}
                  onClick={() => setFiles((prev) => prev.filter((_, i) => i !== idx))}
                >
                  <NamedIcon name="X" size="xs" strokeWidth={2} aria-hidden="true" />
                </Button>
              </Badge>
            ))}
            {links.map((url) => (
              <Badge key={url} variant="info" size="sm">
                <NamedIcon name="Link2" size="xs" strokeWidth={2} aria-hidden="true" />
                <span className="max-w-[140px] truncate">{url.replace(/^https?:\/\//i, '')}</span>
                <Button
                  type="button"
                  variant="ghost"
                  size="icon-xs"
                  aria-label={`Remove ${url}`}
                  onClick={() => setLinks((prev) => prev.filter((item) => item !== url))}
                >
                  <NamedIcon name="X" size="xs" strokeWidth={2} aria-hidden="true" />
                </Button>
              </Badge>
            ))}
          </Container>
        ) : null}

        {/* Seamless auto-growing tools/ui Textarea — clean padding, readable 13.5px type, zero scrollbar */}
        <div className="w-full px-3.5 pt-3 pb-2">
          <Textarea
            ref={textareaRef}
            borderless
            autoGrow
            maxHeight={120}
            rows={1}
            value={text}
            disabled={disabled || busy}
            placeholder={placeholder}
            aria-label={placeholder}
            onChange={(event) => {
              const nextVal = event.target.value;
              setText(nextVal);
              updateMentionFromCaret(nextVal, event.target.selectionStart);
            }}
            onClick={(event) => {
              updateMentionFromCaret(event.currentTarget.value, event.currentTarget.selectionStart);
            }}
            onKeyUp={(event) => {
              if (event.key === 'ArrowLeft' || event.key === 'ArrowRight') {
                updateMentionFromCaret(event.currentTarget.value, event.currentTarget.selectionStart);
              }
            }}
            onKeyDown={handleKeyDown}
            onPaste={handlePaste}
            className="min-h-[22px] w-full resize-none overflow-hidden px-0.5 py-0 text-[13.5px] leading-[1.45]"
          />
        </div>

        {/* Bottom action rail: canonical Screen Look Threads wavelength ribbon when listening/live */}
        <Container
          layout="horizontal"
          alignItems="center"
          justifyContent="between"
          gap="sm"
          width="full"
          className="px-3 pb-2.5 pt-1"
        >
          {voiceActive ? (
            <Container
              layout="horizontal"
              alignItems="center"
              justifyContent="between"
              gap="sm"
              width="full"
              data-slot="desk-live-voice-rail"
            >
              <Button
                type="button"
                variant="secondary"
                size="icon"
                aria-label="Cancel voice"
                data-slot="desk-mic-cancel-button"
                className="shrink-0 !rounded-lg"
                onClick={() => onToggleVoice(false, { cancel: true })}
              >
                <NamedIcon name="X" size="sm" strokeWidth={2} aria-hidden="true" />
              </Button>

              <DeskThreadsWave
                channel={voiceSignalChannel}
                active={voiceActive}
                ribbonCount={14}
                height={36}
                ariaLabel={voiceLabel ? `Voice active: ${voiceLabel}` : 'Live hands-free voice listening'}
              />

              <Button
                type="button"
                variant="secondary"
                size="icon"
                aria-label="Stop live voice"
                data-slot="desk-mic-stop-button"
                className="shrink-0 !rounded-lg"
                onClick={() => onToggleVoice(false)}
              >
                <NamedIcon name="Square" size="xs" strokeWidth={2.2} aria-hidden="true" />
              </Button>
            </Container>
          ) : (
            <>
              <Container
                layout="horizontal"
                alignItems="center"
                gap="xs"
                flex={1}
                minWidth="0"
                data-slot="desk-composer-tools"
              >
                <Button
                  type="button"
                  variant="secondary"
                  size="icon"
                  aria-label="Mention a worker"
                  disabled={disabled || busy}
                  data-slot="desk-mention-button"
                  className="!rounded-lg"
                  onClick={triggerMentionButton}
                >
                  <NamedIcon name="AtSign" size="sm" strokeWidth={2} aria-hidden="true" />
                </Button>

                <Button
                  type="button"
                  variant="secondary"
                  size="icon"
                  aria-label="Attach file"
                  disabled={disabled || busy}
                  data-slot="desk-attach-button"
                  className="!rounded-lg"
                  onClick={() => {
                    if (onAttachNative) {
                      onAttachNative();
                    } else {
                      fileInputRef.current?.click();
                    }
                  }}
                >
                  <NamedIcon name="Paperclip" size="sm" strokeWidth={2} aria-hidden="true" />
                </Button>

                {statusLine ? (
                  <Text as="span" variant="caption" color="muted" truncate className="pl-1 text-[12.5px]">
                    {statusLine}
                  </Text>
                ) : null}
              </Container>

              <Container layout="horizontal" alignItems="center" gap="xs" className="shrink-0">
                <Button
                  type="button"
                  variant="secondary"
                  size="icon"
                  aria-label="Talk live"
                  aria-pressed={false}
                  data-slot="desk-mic-button"
                  className="!rounded-lg"
                  onClick={() => onToggleVoice(true)}
                >
                  <NamedIcon name="Mic" size="sm" strokeWidth={2} aria-hidden="true" />
                </Button>

                <Button
                  type="submit"
                  variant={canSend ? 'primary' : 'secondary'}
                  size="icon"
                  aria-label="Send message"
                  disabled={!canSend}
                  data-slot="desk-send-button"
                  className="shrink-0 !rounded-lg"
                >
                  <NamedIcon
                    name="ArrowUp"
                    size="sm"
                    strokeWidth={2.4}
                    aria-hidden="true"
                  />
                </Button>
              </Container>
            </>
          )}
        </Container>
      </Card>
    </div>
  );
}
