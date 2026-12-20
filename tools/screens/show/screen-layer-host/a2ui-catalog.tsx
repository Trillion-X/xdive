// tools/screens/show/screen-layer-host/a2ui-catalog.tsx
//
// Canonical Level-2 A2UI v0.9 React catalog for xdive Screen-Layer Host,
// registered through the real `createCatalog` primitive from `../a2ui.ts`
// (CopilotKit React A2uiSurface + @a2ui/web_core/v0_9 + Zod 3) and styled
// strictly with `screen-look` CSS tokens.

import React, { useState } from 'react';
import { z } from 'zod';
import { CommonSchemas } from '@a2ui/web_core/v0_9';
import { createCatalog } from '../a2ui.ts';

export const XDIVE_A2UI_CATALOG_ID = 'urn:xdive:screen-layer:v0.9';

const SourceRefSchema = z.object({
  id: z.string().optional(),
  refId: z.string().optional(),
  label: z.string().optional(),
  title: z.string().optional(),
  path: z.string().optional(),
  url: z.string().optional(),
  excerpt: z.string().optional(),
  kind: z.string().optional(),
  line: z.union([z.number(), z.string()]).optional(),
});

const DecisionChoiceSchema = z.object({
  id: z.string(),
  label: z.string(),
  kind: z.string().optional(),
  variant: z.string().optional(),
  shortcut: z.string().optional(),
  description: z.string().optional(),
  disabled: z.boolean().optional(),
  metadata: z.record(z.unknown()).optional(),
});

const ActionItemSchema = z.object({
  id: z.string().optional(),
  label: z.string(),
  actionName: z.string().optional(),
  variant: z.string().optional(),
  disabled: z.boolean().optional(),
  context: z.record(z.unknown()).optional(),
});

const KeyValueEntrySchema = z.object({
  key: z.string().optional(),
  label: z.string().optional(),
  value: z.union([z.string(), z.number(), z.boolean()]).optional(),
  tone: z.string().optional(),
});

const TableColumnSchema = z.union([
  z.string(),
  z.object({
    key: z.string(),
    label: z.string().optional(),
    align: z.string().optional(),
  }),
]);

type ResolvedChildEntry = string | { id: string; basePath?: string };

function renderChildList(
  list: unknown,
  renderChild: (id: string, basePath?: string) => React.ReactNode,
): React.ReactNode {
  if (!Array.isArray(list) || list.length === 0) return null;
  return (list as ResolvedChildEntry[]).map((entry, idx) => {
    if (typeof entry === 'string') {
      return <React.Fragment key={`${entry}:${idx}`}>{renderChild(entry)}</React.Fragment>;
    }
    if (entry && typeof entry === 'object' && typeof entry.id === 'string') {
      return (
        <React.Fragment key={`${entry.id}:${entry.basePath ?? idx}`}>
          {renderChild(entry.id, entry.basePath)}
        </React.Fragment>
      );
    }
    return null;
  });
}

function safeImageHref(raw: unknown): string {
  const s = String(raw ?? '').trim();
  if (/^(?:https?:|data:image\/|blob:|\/|\.)/i.test(s)) return s;
  return '';
}

function toText(value: unknown, fallback = ''): string {
  if (value === undefined || value === null) return fallback;
  return String(value);
}

export const xdiveCatalogDefinitions = {
  Card: {
    description: 'Elevated container styled with screen-look surface tokens.',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      subtitle: CommonSchemas.DynamicString.optional(),
      tone: z.string().optional(),
      child: CommonSchemas.ComponentId.optional(),
      children: CommonSchemas.ChildList.optional(),
    }),
  },
  Column: {
    description: 'Vertical flex stack of child components.',
    props: z.object({
      children: CommonSchemas.ChildList.optional(),
      gap: z.union([z.number(), z.string()]).optional(),
    }),
  },
  Row: {
    description: 'Horizontal flex row of child components.',
    props: z.object({
      children: CommonSchemas.ChildList.optional(),
      gap: z.union([z.number(), z.string()]).optional(),
      align: z.string().optional(),
      justify: z.string().optional(),
    }),
  },
  Stack: {
    description: 'Composable flex stack supporting vertical or horizontal layout.',
    props: z.object({
      children: CommonSchemas.ChildList.optional(),
      direction: z.enum(['vertical', 'horizontal']).optional(),
      gap: z.union([z.number(), z.string()]).optional(),
    }),
  },
  Heading: {
    description: 'Section or card heading rendered with display typography.',
    props: z.object({
      text: CommonSchemas.DynamicString.optional(),
      label: CommonSchemas.DynamicString.optional(),
      level: z.number().int().min(1).max(6).optional(),
    }),
  },
  Text: {
    description: 'Body or muted text line bound to literals or data model paths.',
    props: z.object({
      text: CommonSchemas.DynamicValue.optional(),
      value: CommonSchemas.DynamicValue.optional(),
      variant: z.string().optional(),
      muted: z.boolean().optional(),
    }),
  },
  Badge: {
    description: 'Compact pill indicator with optional semantic tone.',
    props: z.object({
      text: CommonSchemas.DynamicString.optional(),
      label: CommonSchemas.DynamicString.optional(),
      tone: z.string().optional(),
    }),
  },
  Metric: {
    description: 'Key metric readout with label, numeric/string value, and optional delta.',
    props: z.object({
      label: CommonSchemas.DynamicString.optional(),
      value: CommonSchemas.DynamicValue.optional(),
      delta: CommonSchemas.DynamicString.optional(),
      unit: CommonSchemas.DynamicString.optional(),
    }),
  },
  Progress: {
    description: 'Determinate progress bar with optional label.',
    props: z.object({
      value: CommonSchemas.DynamicNumber.optional(),
      max: CommonSchemas.DynamicNumber.optional(),
      label: CommonSchemas.DynamicString.optional(),
    }),
  },
  Button: {
    description: 'Interactive button dispatching an A2UI action event.',
    props: z.object({
      label: CommonSchemas.DynamicString.optional(),
      text: CommonSchemas.DynamicString.optional(),
      variant: z.string().optional(),
      disabled: CommonSchemas.DynamicBoolean.optional(),
      action: CommonSchemas.Action.optional(),
      actionName: z.string().optional(),
      context: z.record(z.unknown()).optional(),
    }),
  },
  TextField: {
    description: 'Single-line or multi-line text input with reactive A2UI data binding.',
    props: z.object({
      label: CommonSchemas.DynamicString.optional(),
      value: CommonSchemas.DynamicString.optional(),
      placeholder: CommonSchemas.DynamicString.optional(),
      multiline: z.boolean().optional(),
    }),
  },
  Checkbox: {
    description: 'Boolean checkbox control with reactive A2UI data binding and toggle event.',
    props: z.object({
      label: CommonSchemas.DynamicString.optional(),
      checked: CommonSchemas.DynamicBoolean.optional(),
      value: CommonSchemas.DynamicBoolean.optional(),
    }),
  },
  Slider: {
    description: 'Numeric range slider with live value readout and reactive A2UI binding.',
    props: z.object({
      label: CommonSchemas.DynamicString.optional(),
      value: CommonSchemas.DynamicNumber.optional(),
      min: z.number().optional(),
      max: z.number().optional(),
      step: z.number().optional(),
    }),
  },
  Divider: {
    description: 'Hairline horizontal separator with optional center label.',
    props: z.object({
      label: CommonSchemas.DynamicString.optional(),
    }),
  },
  Image: {
    description: 'Embedded image constrained to card bounds.',
    props: z.object({
      src: CommonSchemas.DynamicString.optional(),
      url: CommonSchemas.DynamicString.optional(),
      alt: CommonSchemas.DynamicString.optional(),
      caption: CommonSchemas.DynamicString.optional(),
    }),
  },
  DecisionCard: {
    description: 'Unified decision & proactive-next-step card with source citations and open DATA choices.',
    props: z.object({
      decisionId: z.string().optional(),
      title: CommonSchemas.DynamicString.optional(),
      summary: CommonSchemas.DynamicString.optional(),
      madeBy: CommonSchemas.DynamicString.optional(),
      workerId: z.string().optional(),
      rulePattern: z.string().optional(),
      status: CommonSchemas.DynamicString.optional(),
      chosenId: CommonSchemas.DynamicString.optional(),
      confidence: CommonSchemas.DynamicNumber.optional(),
      sourceRefs: z.array(SourceRefSchema).optional(),
      choices: z.array(DecisionChoiceSchema).optional(),
      children: CommonSchemas.ChildList.optional(),
    }),
  },
  SourceCitation: {
    description: 'Clickable provenance citation referencing a file, line, URL, or trace.',
    props: z.object({
      refId: z.string().optional(),
      label: CommonSchemas.DynamicString.optional(),
      title: CommonSchemas.DynamicString.optional(),
      path: CommonSchemas.DynamicString.optional(),
      url: CommonSchemas.DynamicString.optional(),
      excerpt: CommonSchemas.DynamicString.optional(),
      kind: z.string().optional(),
      line: z.union([z.number(), z.string()]).optional(),
    }),
  },
  DataTable: {
    description: 'Structured tabular data display.',
    props: z.object({
      caption: CommonSchemas.DynamicString.optional(),
      columns: z.array(TableColumnSchema).optional(),
      rows: z.array(z.union([z.array(z.unknown()), z.record(z.unknown())])).optional(),
      emptyText: CommonSchemas.DynamicString.optional(),
    }),
  },
  DiffView: {
    description: 'Unified or before/after code/text diff preview.',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      filename: CommonSchemas.DynamicString.optional(),
      before: CommonSchemas.DynamicString.optional(),
      after: CommonSchemas.DynamicString.optional(),
      unified: CommonSchemas.DynamicString.optional(),
      hunks: z.array(z.string()).optional(),
    }),
  },
  DraftPreview: {
    description: 'Outbound draft preview (message, email, PR comment, command) before approval.',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      channel: CommonSchemas.DynamicString.optional(),
      to: CommonSchemas.DynamicString.optional(),
      subject: CommonSchemas.DynamicString.optional(),
      body: CommonSchemas.DynamicString.optional(),
      status: CommonSchemas.DynamicString.optional(),
    }),
  },
  CodeBlock: {
    description: 'Monospace code block with language badge and copy button.',
    props: z.object({
      code: CommonSchemas.DynamicString.optional(),
      language: z.string().optional(),
      filename: CommonSchemas.DynamicString.optional(),
      copyable: z.boolean().optional(),
    }),
  },
  KeyValueList: {
    description: 'Compact key-value metadata grid.',
    props: z.object({
      items: z.array(KeyValueEntrySchema).optional(),
      entries: z.array(KeyValueEntrySchema).optional(),
    }),
  },
  ActionBar: {
    description: 'Horizontal action bar hosting buttons or open DATA action entries.',
    props: z.object({
      actions: z.array(ActionItemSchema).optional(),
      children: CommonSchemas.ChildList.optional(),
      align: z.string().optional(),
    }),
  },
  Alert: {
    description: 'Inline status callout banner (info, success, warning, error).',
    props: z.object({
      title: CommonSchemas.DynamicString.optional(),
      message: CommonSchemas.DynamicString.optional(),
      text: CommonSchemas.DynamicString.optional(),
      severity: z.string().optional(),
      tone: z.string().optional(),
    }),
  },
};

export const XDIVE_A2UI_COMPONENT_NAMES = Object.freeze(Object.keys(xdiveCatalogDefinitions));

export const xdiveA2UICatalog = createCatalog(
  xdiveCatalogDefinitions,
  {
    Card: ({ props, children }) => {
      const tone = props.tone ? ` is-tone-${props.tone}` : '';
      return (
        <div className={`sl-a2ui-card${tone}`} data-a2ui-component="Card">
          {props.title ? <div className="sl-a2ui-card-title">{toText(props.title)}</div> : null}
          {props.subtitle ? <div className="sl-a2ui-muted">{toText(props.subtitle)}</div> : null}
          {props.child ? children(props.child) : null}
          {renderChildList(props.children, children)}
        </div>
      );
    },

    Column: ({ props, children }) => (
      <div
        className="sl-a2ui-col"
        data-a2ui-component="Column"
        style={props.gap !== undefined ? { gap: typeof props.gap === 'number' ? `${props.gap}px` : props.gap } : undefined}
      >
        {renderChildList(props.children, children)}
      </div>
    ),

    Row: ({ props, children }) => (
      <div
        className="sl-a2ui-row"
        data-a2ui-component="Row"
        style={{
          ...(props.gap !== undefined ? { gap: typeof props.gap === 'number' ? `${props.gap}px` : props.gap } : {}),
          ...(props.align ? { alignItems: props.align } : {}),
          ...(props.justify ? { justifyContent: props.justify } : {}),
        }}
      >
        {renderChildList(props.children, children)}
      </div>
    ),

    Stack: ({ props, children }) => {
      const cls = props.direction === 'horizontal' ? 'sl-a2ui-row' : 'sl-a2ui-col';
      return (
        <div
          className={cls}
          data-a2ui-component="Stack"
          style={props.gap !== undefined ? { gap: typeof props.gap === 'number' ? `${props.gap}px` : props.gap } : undefined}
        >
          {renderChildList(props.children, children)}
        </div>
      );
    },

    Heading: ({ props }) => {
      const text = toText(props.text ?? props.label ?? '');
      const lvl = props.level ?? 3;
      const cls = `sl-a2ui-heading sl-a2ui-h${lvl}`;
      return (
        <div className={cls} role="heading" aria-level={lvl} data-a2ui-component="Heading">
          {text}
        </div>
      );
    },

    Text: ({ props }) => {
      const text = toText(props.text ?? props.value ?? '');
      const isMuted = props.muted || props.variant === 'muted' || props.variant === 'caption';
      return (
        <div
          className={isMuted ? 'sl-a2ui-muted' : 'sl-a2ui-text'}
          data-a2ui-component="Text"
        >
          {text}
        </div>
      );
    },

    Badge: ({ props }) => {
      const tone = props.tone ? ` is-tone-${props.tone}` : '';
      return (
        <span className={`sl-a2ui-badge${tone}`} data-a2ui-component="Badge">
          {toText(props.text ?? props.label ?? '')}
        </span>
      );
    },

    Metric: ({ props }) => (
      <div className="sl-a2ui-metric" data-a2ui-component="Metric">
        {props.label ? <div className="sl-a2ui-metric-label">{toText(props.label)}</div> : null}
        <div className="sl-a2ui-metric-row">
          <div className="sl-a2ui-metric-value">
            {toText(props.value ?? '')}
            {props.unit ? <span className="sl-a2ui-metric-unit">{toText(props.unit)}</span> : null}
          </div>
          {props.delta ? <span className="sl-a2ui-badge">{toText(props.delta)}</span> : null}
        </div>
      </div>
    ),

    Progress: ({ props }) => {
      const rawVal = Number(props.value ?? 0);
      const max = Number(props.max ?? 100) || 100;
      const pct = Math.max(0, Math.min(100, (rawVal / max) * 100));
      return (
        <div className="sl-a2ui-col" data-a2ui-component="Progress">
          {props.label ? <div className="sl-a2ui-muted">{toText(props.label)}</div> : null}
          <div className="sl-a2ui-progress" role="progressbar" aria-valuenow={rawVal} aria-valuemax={max}>
            <div className="sl-a2ui-progress-fill" style={{ width: `${pct}%` }} />
          </div>
        </div>
      );
    },

    Button: ({ props, dispatch }) => {
      const label = toText(props.label ?? props.text ?? 'Action');
      const variant = props.variant ? ` is-variant-${props.variant}` : '';
      return (
        <button
          type="button"
          className={`sl-a2ui-btn${variant}`}
          data-a2ui-component="Button"
          data-no-drag="true"
          disabled={Boolean(props.disabled)}
          onClick={(e) => {
            e.stopPropagation();
            if (typeof props.action === 'function') {
              (props.action as () => void)();
            } else {
              dispatch?.({
                event: {
                  name: props.actionName || 'click',
                  context: { label, ...(props.context ?? {}) },
                },
              });
            }
          }}
        >
          {label}
        </button>
      );
    },

    TextField: ({ props, dispatch }) => {
      const boundValue = toText(props.value ?? '');
      const [localVal, setLocalVal] = useState(boundValue);
      const setter = (props as Record<string, unknown>).setValue as ((v: string) => void) | undefined;
      const displayed = props.value !== undefined ? boundValue : localVal;

      const handleChange = (next: string) => {
        setLocalVal(next);
        setter?.(next);
        dispatch?.({ event: { name: 'input', context: { value: next, label: props.label ?? '' } } });
      };

      return (
        <label className="sl-a2ui-field" data-a2ui-component="TextField" data-no-drag="true">
          {props.label ? <span className="sl-a2ui-field-label">{toText(props.label)}</span> : null}
          {props.multiline ? (
            <textarea
              className="sl-a2ui-input sl-a2ui-textarea"
              value={displayed}
              placeholder={toText(props.placeholder ?? '')}
              onChange={(e) => handleChange(e.target.value)}
            />
          ) : (
            <input
              type="text"
              className="sl-a2ui-input"
              value={displayed}
              placeholder={toText(props.placeholder ?? '')}
              onChange={(e) => handleChange(e.target.value)}
            />
          )}
        </label>
      );
    },

    Checkbox: ({ props, dispatch }) => {
      const initial = Boolean(props.checked ?? props.value ?? false);
      const [localChecked, setLocalChecked] = useState(initial);
      const isBound = props.checked !== undefined || props.value !== undefined;
      const checked = isBound ? initial : localChecked;
      const setChecked = (props as Record<string, unknown>).setChecked as ((v: boolean) => void) | undefined;
      const setValue = (props as Record<string, unknown>).setValue as ((v: boolean) => void) | undefined;

      return (
        <label className="sl-a2ui-check" data-a2ui-component="Checkbox" data-no-drag="true">
          <input
            type="checkbox"
            checked={checked}
            onChange={(e) => {
              const next = e.target.checked;
              setLocalChecked(next);
              setChecked?.(next);
              setValue?.(next);
              dispatch?.({ event: { name: 'toggle', context: { checked: next, label: props.label ?? '' } } });
            }}
          />
          <span>{toText(props.label ?? '')}</span>
        </label>
      );
    },

    Slider: ({ props, dispatch }) => {
      const initial = Number(props.value ?? 50);
      const [localNum, setLocalNum] = useState(initial);
      const val = props.value !== undefined ? initial : localNum;
      const setValue = (props as Record<string, unknown>).setValue as ((v: number) => void) | undefined;

      return (
        <label className="sl-a2ui-field" data-a2ui-component="Slider" data-no-drag="true">
          <span className="sl-a2ui-field-label">
            {toText(props.label ?? 'Value')}: {val}
          </span>
          <input
            type="range"
            min={props.min ?? 0}
            max={props.max ?? 100}
            step={props.step ?? 1}
            value={val}
            onChange={(e) => {
              const num = Number(e.target.value);
              setLocalNum(num);
              setValue?.(num);
              dispatch?.({ event: { name: 'slide', context: { value: num, label: props.label ?? '' } } });
            }}
          />
        </label>
      );
    },

    Divider: ({ props }) => (
      <div className="sl-a2ui-divider-wrap" data-a2ui-component="Divider">
        <hr className="sl-a2ui-divider" />
        {props.label ? <span className="sl-a2ui-muted">{toText(props.label)}</span> : null}
      </div>
    ),

    Image: ({ props }) => {
      const src = safeImageHref(props.src ?? props.url ?? '');
      return (
        <figure className="sl-a2ui-figure" data-a2ui-component="Image">
          {src ? <img className="sl-a2ui-img" src={src} alt={toText(props.alt ?? '')} /> : null}
          {props.caption ? <figcaption className="sl-a2ui-muted">{toText(props.caption)}</figcaption> : null}
        </figure>
      );
    },

    DecisionCard: ({ props, children, dispatch }) => {
      const decisionId = props.decisionId || 'decision:inline';
      const status = toText(props.status ?? 'pending');
      const isResolved = status !== 'pending' && status !== 'open';
      const choices = Array.isArray(props.choices) ? props.choices : [];
      const sourceRefs = Array.isArray(props.sourceRefs) ? props.sourceRefs : [];

      return (
        <div
          className={`sl-a2ui-decision${isResolved ? ' is-resolved' : ''}`}
          data-a2ui-component="DecisionCard"
          data-decision-id={decisionId}
          data-decision-status={status}
          data-no-drag="true"
        >
          <div className="sl-a2ui-decision-head">
            <div className="sl-a2ui-card-title">{toText(props.title ?? 'Decision Required')}</div>
            <div className="sl-a2ui-row">
              {props.madeBy ? <span className="sl-a2ui-badge">{toText(props.madeBy)}</span> : null}
              {props.workerId ? <span className="sl-a2ui-badge is-tone-info">{props.workerId}</span> : null}
              {typeof props.confidence === 'number' ? (
                <span className="sl-a2ui-badge">{Math.round(props.confidence * 100)}%</span>
              ) : null}
              <span className={`sl-a2ui-badge is-tone-${isResolved ? 'success' : 'warning'}`}>
                {status}
              </span>
            </div>
          </div>

          {props.summary ? <div className="sl-a2ui-text">{toText(props.summary)}</div> : null}

          {renderChildList(props.children, children)}

          {sourceRefs.length > 0 ? (
            <div className="sl-a2ui-citations" data-testid="decision-source-refs">
              {sourceRefs.map((ref, idx) => {
                const label = ref.label || ref.title || ref.path || ref.url || `source:${idx + 1}`;
                return (
                  <button
                    key={`${ref.id ?? ref.refId ?? label}:${idx}`}
                    type="button"
                    className="sl-a2ui-citation"
                    data-a2ui-component="SourceCitation"
                    onClick={(e) => {
                      e.stopPropagation();
                      dispatch?.({
                        event: {
                          name: 'source:open',
                          context: { decision_id: decisionId, ...ref },
                        },
                      });
                    }}
                  >
                    <span className="sl-a2ui-citation-label">{label}</span>
                    {ref.line !== undefined ? <span className="sl-a2ui-muted">:{ref.line}</span> : null}
                  </button>
                );
              })}
            </div>
          ) : null}

          {choices.length > 0 ? (
            <div className="sl-a2ui-decision-choices" data-testid="decision-choices">
              {choices.map((choice) => {
                const isChosen = props.chosenId === choice.id;
                const variant = choice.variant || (choice.kind === 'approve' ? 'primary' : 'secondary');
                return (
                  <button
                    key={choice.id}
                    type="button"
                    className={`sl-a2ui-btn is-variant-${variant}${isChosen ? ' is-chosen' : ''}`}
                    data-decision-choice={choice.id}
                    data-decision-kind={choice.kind ?? choice.id}
                    disabled={Boolean(choice.disabled)}
                    onClick={(e) => {
                      e.stopPropagation();
                      dispatch?.({
                        event: {
                          name: 'decision:respond',
                          context: {
                            decision_id: decisionId,
                            choice_id: choice.id,
                            choice_label: choice.label,
                            choice_kind: choice.kind ?? choice.id,
                            worker_id: props.workerId ?? null,
                            rule_pattern: props.rulePattern ?? null,
                            modality: 'click',
                          },
                        },
                      });
                    }}
                  >
                    <span>{choice.label}</span>
                    {choice.shortcut ? <span className="sl-a2ui-kbd">{choice.shortcut}</span> : null}
                  </button>
                );
              })}
            </div>
          ) : null}
        </div>
      );
    },

    SourceCitation: ({ props, dispatch }) => {
      const label = toText(props.label ?? props.title ?? props.path ?? props.url ?? 'Source');
      return (
        <button
          type="button"
          className="sl-a2ui-citation"
          data-a2ui-component="SourceCitation"
          data-no-drag="true"
          onClick={(e) => {
            e.stopPropagation();
            dispatch?.({
              event: {
                name: 'source:open',
                context: {
                  ref_id: props.refId ?? null,
                  label,
                  path: props.path ?? null,
                  url: props.url ?? null,
                  line: props.line ?? null,
                },
              },
            });
          }}
        >
          <span className="sl-a2ui-citation-label">{label}</span>
          {props.line !== undefined ? <span className="sl-a2ui-muted">:{props.line}</span> : null}
          {props.excerpt ? <span className="sl-a2ui-citation-excerpt">{toText(props.excerpt)}</span> : null}
        </button>
      );
    },

    DataTable: ({ props }) => {
      const rawCols = Array.isArray(props.columns) ? props.columns : [];
      const cols = rawCols.map((c) =>
        typeof c === 'string' ? { key: c, label: c } : { key: c.key, label: c.label ?? c.key },
      );
      const rows = Array.isArray(props.rows) ? props.rows : [];
      return (
        <div className="sl-a2ui-table-wrap" data-a2ui-component="DataTable" data-no-drag="true">
          {props.caption ? <div className="sl-a2ui-muted">{toText(props.caption)}</div> : null}
          <table className="sl-a2ui-table">
            {cols.length > 0 ? (
              <thead>
                <tr>
                  {cols.map((c) => (
                    <th key={c.key}>{c.label}</th>
                  ))}
                </tr>
              </thead>
            ) : null}
            <tbody>
              {rows.length === 0 ? (
                <tr>
                  <td colSpan={Math.max(1, cols.length)} className="sl-a2ui-muted">
                    {toText(props.emptyText ?? 'No rows')}
                  </td>
                </tr>
              ) : (
                rows.map((row, rIdx) => (
                  <tr key={rIdx}>
                    {Array.isArray(row)
                      ? row.map((cell, cIdx) => <td key={cIdx}>{toText(cell)}</td>)
                      : cols.map((c) => <td key={c.key}>{toText((row as Record<string, unknown>)[c.key])}</td>)}
                  </tr>
                ))
              )}
            </tbody>
          </table>
        </div>
      );
    },

    DiffView: ({ props }) => {
      const lines: string[] = [];
      if (props.unified) {
        lines.push(...toText(props.unified).split('\n'));
      } else if (Array.isArray(props.hunks) && props.hunks.length > 0) {
        for (const h of props.hunks) lines.push(...String(h).split('\n'));
      } else {
        if (props.before) {
          for (const l of toText(props.before).split('\n')) lines.push(`- ${l}`);
        }
        if (props.after) {
          for (const l of toText(props.after).split('\n')) lines.push(`+ ${l}`);
        }
      }
      return (
        <div className="sl-a2ui-diff" data-a2ui-component="DiffView" data-no-drag="true">
          {props.title || props.filename ? (
            <div className="sl-a2ui-diff-head">
              {toText(props.title ?? props.filename ?? 'Diff')}
            </div>
          ) : null}
          <pre className="sl-code-pre">
            {lines.map((line, i) => {
              const cls = line.startsWith('+')
                ? 'sl-diff-add'
                : line.startsWith('-')
                  ? 'sl-diff-del'
                  : 'sl-diff-ctx';
              return (
                <div key={i} className={cls}>
                  {line}
                </div>
              );
            })}
          </pre>
        </div>
      );
    },

    DraftPreview: ({ props }) => (
      <div className="sl-a2ui-draft" data-a2ui-component="DraftPreview" data-no-drag="true">
        <div className="sl-a2ui-row">
          {props.title ? <div className="sl-a2ui-card-title">{toText(props.title)}</div> : null}
          {props.channel ? <span className="sl-a2ui-badge">{toText(props.channel)}</span> : null}
          {props.status ? <span className="sl-a2ui-badge">{toText(props.status)}</span> : null}
        </div>
        {props.to ? <div className="sl-a2ui-muted">To: {toText(props.to)}</div> : null}
        {props.subject ? <div className="sl-a2ui-text">Subject: {toText(props.subject)}</div> : null}
        {props.body ? <pre className="sl-a2ui-draft-body">{toText(props.body)}</pre> : null}
      </div>
    ),

    CodeBlock: ({ props }) => {
      const code = toText(props.code ?? '');
      const [copied, setCopied] = useState(false);
      return (
        <div className="sl-code-wrap sl-a2ui-code" data-a2ui-component="CodeBlock" data-no-drag="true">
          <div className="sl-code-bar">
            <span className="sl-code-lang">{props.filename || props.language || 'code'}</span>
            {props.copyable !== false ? (
              <button
                type="button"
                className="sl-mini-btn"
                onClick={(e) => {
                  e.stopPropagation();
                  navigator.clipboard?.writeText(code).catch(() => {});
                  setCopied(true);
                  setTimeout(() => setCopied(false), 1200);
                }}
              >
                {copied ? 'Copied' : 'Copy'}
              </button>
            ) : null}
          </div>
          <pre className="sl-code-pre">
            <code>{code}</code>
          </pre>
        </div>
      );
    },

    KeyValueList: ({ props }) => {
      const list = Array.isArray(props.items)
        ? props.items
        : Array.isArray(props.entries)
          ? props.entries
          : [];
      return (
        <dl className="sl-a2ui-kv" data-a2ui-component="KeyValueList" data-no-drag="true">
          {list.map((entry, idx) => (
            <div className="sl-a2ui-kv-row" key={`${entry.key ?? entry.label ?? idx}:${idx}`}>
              <dt className="sl-a2ui-muted">{entry.label ?? entry.key ?? ''}</dt>
              <dd className="sl-a2ui-text">{toText(entry.value ?? '')}</dd>
            </div>
          ))}
        </dl>
      );
    },

    ActionBar: ({ props, children, dispatch }) => {
      const actions = Array.isArray(props.actions) ? props.actions : [];
      return (
        <div
          className="sl-a2ui-row sl-a2ui-action-bar"
          data-a2ui-component="ActionBar"
          data-no-drag="true"
          style={props.align ? { justifyContent: props.align } : undefined}
        >
          {actions.map((act, idx) => (
            <button
              key={`${act.id ?? act.label}:${idx}`}
              type="button"
              className={`sl-a2ui-btn${act.variant ? ` is-variant-${act.variant}` : ''}`}
              disabled={Boolean(act.disabled)}
              onClick={(e) => {
                e.stopPropagation();
                dispatch?.({
                  event: {
                    name: act.actionName || act.id || 'action',
                    context: { id: act.id ?? null, label: act.label, ...(act.context ?? {}) },
                  },
                });
              }}
            >
              {act.label}
            </button>
          ))}
          {renderChildList(props.children, children)}
        </div>
      );
    },

    Alert: ({ props }) => {
      const tone = props.severity || props.tone || 'info';
      return (
        <div className={`sl-a2ui-alert is-tone-${tone}`} role="status" data-a2ui-component="Alert">
          {props.title ? <div className="sl-a2ui-alert-title">{toText(props.title)}</div> : null}
          <div className="sl-a2ui-text">{toText(props.message ?? props.text ?? '')}</div>
        </div>
      );
    },
  },
  { catalogId: XDIVE_A2UI_CATALOG_ID },
);
