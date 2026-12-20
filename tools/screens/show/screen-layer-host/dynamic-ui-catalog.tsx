// tools/screens/show/screen-layer-host/dynamic-ui-catalog.tsx
//
// Manifest-driven dynamic factory bridging the REAL `tools/ui` component library
// (`generated-ui-catalog.json`, auto-generated from `tool-registry` `origin/main:tools/ui`)
// into canonical `createCatalog(...)` / `A2uiSurface` (`mountA2UIScreen`).
//
// Responsibilities:
//   1. Compile `declared-props.json` JSON Schema subsets into live Zod 3 schemas
//      (supporting literal constraints + reactive A2UI `{ path }` bindings).
//   2. Provide interactive `screen-look`-tokenized React implementations for all
//      remaining `declared-props.json` primitives (`Container`, `Input`, `Textarea`,
//      `Switch`, `ChoiceTiles`, `CompletionRing`, `ScoreRing`).
//   3. Register EVERY component discovered in `tools/ui/show/` + `index.ts` +
//      `controls.json` into canonical `createCatalog(...)` with archetype-aware
//      interactive React composers (ZERO closed enum!).
//   4. Attach an open runtime resolver to `catalog.components` so even future or
//      kebab-case / family-aliased `tools/ui` names resolve cleanly without falling
//      back to an opaque card or throwing.

import React, { useState } from 'react';
import { z } from 'zod';
import { CommonSchemas } from '@a2ui/web_core/v0_9';
import type { Catalog, ComponentApi } from '@a2ui/web_core/v0_9';
import { createReactComponent } from '../vendor/a2ui-renderer/src/react-renderer/a2ui-react';
import type { ReactComponentImplementation } from '../vendor/a2ui-renderer/src/react-renderer/a2ui-react';
import type {
  CatalogComponentDefinition,
  CatalogDefinitions,
  ComponentRenderer,
} from '../vendor/a2ui-renderer/src/react-renderer/create-catalog';
import rawGeneratedCatalog from './generated-ui-catalog.json';

export type DynamicArchetype =
  | 'container'
  | 'input'
  | 'action'
  | 'metric'
  | 'chart'
  | 'media'
  | 'list'
  | 'badge'
  | 'card';

export interface GeneratedUiComponentEntry {
  f: string; // family directory in tools/ui/show/
  s: string; // relative source path in tools/ui/
  k: DynamicArchetype; // inferred visual archetype
  b?: 1; // exported in tools/ui/index.ts barrel
  d?: 1; // present in tools/ui/declared-props.json
  c?: string; // controls.json control id when matched
  p?: string[]; // extracted prop names
  a?: string; // short description
}

export interface DeclaredPropFieldSchema {
  type?: 'string' | 'number' | 'integer' | 'boolean' | 'array' | 'object';
  enum?: Array<string | number | boolean>;
  minimum?: number;
  maximum?: number;
  maxLength?: number;
  maxItems?: number;
  default?: unknown;
  items?: DeclaredPropFieldSchema;
  properties?: Record<string, DeclaredPropFieldSchema>;
}

export interface DeclaredPartSpec {
  about?: string;
  children?: boolean;
  text_prop?: string;
  required?: string[];
  props?: Record<string, DeclaredPropFieldSchema>;
  events?: Record<string, { prop: string; key?: string; from?: string }>;
  binds?: Record<string, { prop: string; from?: string }>;
}

export interface GeneratedUiCatalogDocument {
  schema_version: number;
  source: {
    repo: string;
    ref: string;
    commit: string;
    ui_path: string;
  };
  stats: {
    total_components: number;
    show_tsx_files: number;
    families_count: number;
    declared_props_count: number;
    barrel_exports_count: number;
    controls_count: number;
  };
  controls: {
    controls: Array<{ id: string; label: string; drawn_at: string }>;
    cards: Record<string, string>;
  };
  declared_props: Record<string, DeclaredPartSpec>;
  families: Array<{ id: string; count: number; about?: string }>;
  components: Record<string, GeneratedUiComponentEntry>;
}

export const GENERATED_UI_CATALOG = rawGeneratedCatalog as unknown as GeneratedUiCatalogDocument;

type ResolvedChildEntry = string | { id: string; basePath?: string };

function renderChildren(
  list: unknown,
  childId: unknown,
  renderChild: (id: string, basePath?: string) => React.ReactNode,
): React.ReactNode {
  const nodes: React.ReactNode[] = [];
  if (typeof childId === 'string' && childId) {
    nodes.push(<React.Fragment key={`single:${childId}`}>{renderChild(childId)}</React.Fragment>);
  }
  if (Array.isArray(list)) {
    (list as ResolvedChildEntry[]).forEach((entry, idx) => {
      if (typeof entry === 'string') {
        nodes.push(<React.Fragment key={`${entry}:${idx}`}>{renderChild(entry)}</React.Fragment>);
      } else if (entry && typeof entry === 'object' && typeof entry.id === 'string') {
        nodes.push(
          <React.Fragment key={`${entry.id}:${entry.basePath ?? idx}`}>
            {renderChild(entry.id, entry.basePath)}
          </React.Fragment>,
        );
      }
    });
  }
  return nodes.length > 0 ? nodes : null;
}

function textOf(value: unknown, fallback = ''): string {
  if (value === undefined || value === null) return fallback;
  if (typeof value === 'string') return value;
  if (typeof value === 'number' || typeof value === 'boolean') return String(value);
  return fallback;
}

function safeHref(raw: unknown): string {
  const s = String(raw ?? '').trim();
  if (/^(?:https?:|data:image\/|blob:|\/|\.)/i.test(s)) return s;
  return '';
}

function humanizeCamel(name: string): string {
  return name.replace(/([a-z0-9])([A-Z])/g, '$1 $2').trim();
}

const GAP_SCALE: Record<string, string> = {
  none: '0px',
  xs: '4px',
  sm: '8px',
  md: '12px',
  lg: '16px',
  xl: '20px',
  '2xl': '24px',
  '3xl': '32px',
};

const TONE_COLOR_TOKEN: Record<string, string> = {
  positive: 'var(--color-success)',
  success: 'var(--color-success)',
  caution: 'var(--color-warning)',
  warning: 'var(--color-warning)',
  critical: 'var(--color-error)',
  error: 'var(--color-error)',
  danger: 'var(--color-error)',
  info: 'var(--color-info)',
  accent: 'var(--accent-primary)',
  neutral: 'var(--text-secondary)',
};

const SEGMENT_TOKENS = [
  'var(--accent-primary)',
  'var(--color-info)',
  'var(--color-success)',
  'var(--color-warning)',
];

// ─── JSON Schema (`declared-props.json`) -> Zod 3 Compiler ───────────────────

const DataBindingPathSchema = z.object({ path: z.string() });

function withDataBinding(schema: z.ZodTypeAny): z.ZodTypeAny {
  return z.union([schema, DataBindingPathSchema]);
}

function compileFieldSchema(field: DeclaredPropFieldSchema, allowDynamic = true): z.ZodTypeAny {
  if (Array.isArray(field.enum) && field.enum.length > 0) {
    const literals = field.enum.map((v) => z.literal(v as string | number | boolean));
    const base =
      literals.length === 1
        ? literals[0]!
        : z.union(literals as [z.ZodLiteral<any>, z.ZodLiteral<any>, ...z.ZodLiteral<any>[]]);
    return allowDynamic ? withDataBinding(base) : base;
  }

  switch (field.type) {
    case 'string': {
      let s = z.string();
      if (typeof field.maxLength === 'number') s = s.max(field.maxLength);
      return allowDynamic ? withDataBinding(s) : s;
    }
    case 'integer': {
      let n = z.number().int();
      if (typeof field.minimum === 'number') n = n.min(field.minimum);
      if (typeof field.maximum === 'number') n = n.max(field.maximum);
      return allowDynamic ? withDataBinding(n) : n;
    }
    case 'number': {
      let n = z.number();
      if (typeof field.minimum === 'number') n = n.min(field.minimum);
      if (typeof field.maximum === 'number') n = n.max(field.maximum);
      return allowDynamic ? withDataBinding(n) : n;
    }
    case 'boolean': {
      const b = z.boolean();
      return allowDynamic ? withDataBinding(b) : b;
    }
    case 'array': {
      const itemSchema = field.items ? compileFieldSchema(field.items, false) : z.unknown();
      let arr = z.array(itemSchema);
      if (typeof field.maxItems === 'number') arr = arr.max(field.maxItems);
      return arr;
    }
    case 'object': {
      if (field.properties && typeof field.properties === 'object') {
        const inner: Record<string, z.ZodTypeAny> = {};
        for (const [k, v] of Object.entries(field.properties)) {
          inner[k] = compileFieldSchema(v, false).optional();
        }
        return z.object(inner).passthrough();
      }
      return z.record(z.unknown());
    }
    default:
      return CommonSchemas.DynamicValue;
  }
}

export function buildDeclaredPartZodSchema(spec: DeclaredPartSpec): z.ZodObject<any> {
  const requiredSet = new Set(Array.isArray(spec.required) ? spec.required : []);
  const shape: Record<string, z.ZodTypeAny> = {};

  for (const [propName, fieldDef] of Object.entries(spec.props ?? {})) {
    const compiled = compileFieldSchema(fieldDef, true);
    const hasDefault = Object.prototype.hasOwnProperty.call(fieldDef, 'default');
    const isRequired = requiredSet.has(propName) && !hasDefault;
    if (isRequired) {
      shape[propName] = compiled;
    } else if (hasDefault && fieldDef.default === null) {
      shape[propName] = compiled.nullable().optional();
    } else {
      shape[propName] = compiled.optional();
    }
  }

  if (spec.children) {
    shape.children = CommonSchemas.ChildList.optional();
    shape.child = CommonSchemas.ComponentId.optional();
  }
  if (spec.events && Object.keys(spec.events).length > 0) {
    shape.action = CommonSchemas.Action.optional();
  }

  return z.object(shape).passthrough();
}

// Shared open Zod schema for the 1,100+ manifest-indexed `tools/ui` components.
// Declares standard A2UI dynamic/structural/action slots so GenericBinder resolves
// data-model `{ path }` bindings and child lists while `.passthrough()` accepts all
// component-specific props from `tools/ui/show/*`.
export const DynamicToolsUiPropsSchema = z
  .object({
    title: CommonSchemas.DynamicString.optional(),
    label: CommonSchemas.DynamicString.optional(),
    text: CommonSchemas.DynamicString.optional(),
    subtitle: CommonSchemas.DynamicString.optional(),
    description: CommonSchemas.DynamicString.optional(),
    caption: CommonSchemas.DynamicString.optional(),
    value: CommonSchemas.DynamicValue.optional(),
    status: CommonSchemas.DynamicString.optional(),
    tone: z.string().optional(),
    variant: z.string().optional(),
    size: z.union([z.string(), z.number()]).optional(),
    disabled: CommonSchemas.DynamicBoolean.optional(),
    checked: CommonSchemas.DynamicBoolean.optional(),
    done: CommonSchemas.DynamicBoolean.optional(),
    open: CommonSchemas.DynamicBoolean.optional(),
    child: CommonSchemas.ComponentId.optional(),
    children: CommonSchemas.ChildList.optional(),
    action: CommonSchemas.Action.optional(),
  })
  .passthrough();

// ─── Interactive Renderers for `declared-props.json` Primitives ──────────────

function buildDeclaredPrimitiveRenderers(): Record<string, ComponentRenderer<any>> {
  return {
    Container: ({ props, children }) => {
      const layout = String(props.layout ?? 'vertical');
      const gap = GAP_SCALE[String(props.gap ?? 'sm')] ?? '8px';
      const padding = GAP_SCALE[String(props.padding ?? 'none')] ?? '0px';
      const alignMap: Record<string, string> = {
        start: 'flex-start',
        center: 'center',
        end: 'flex-end',
        stretch: 'stretch',
      };
      const justifyMap: Record<string, string> = {
        start: 'flex-start',
        center: 'center',
        end: 'flex-end',
        between: 'space-between',
        stretch: 'stretch',
      };

      const style: React.CSSProperties = {
        display: layout === 'grid' ? 'grid' : 'flex',
        flexDirection: layout === 'horizontal' || layout === 'flow' ? 'row' : 'column',
        flexWrap: layout === 'flow' || props.wrap ? 'wrap' : undefined,
        gap,
        padding,
        alignItems: props.alignItems ? alignMap[String(props.alignItems)] : undefined,
        justifyContent: props.justifyContent ? justifyMap[String(props.justifyContent)] : undefined,
      };
      if (layout === 'grid') {
        const cols = props.gridCols;
        if (typeof cols === 'number') {
          style.gridTemplateColumns = `repeat(${cols}, minmax(0, 1fr))`;
        } else if (cols === 'auto-fill-xs') {
          style.gridTemplateColumns = 'repeat(auto-fill, minmax(120px, 1fr))';
        } else if (cols === 'auto-fill-sm') {
          style.gridTemplateColumns = 'repeat(auto-fill, minmax(180px, 1fr))';
        } else {
          style.gridTemplateColumns = 'repeat(2, minmax(0, 1fr))';
        }
      }

      return (
        <div
          className="sl-a2ui-col"
          data-a2ui-component="Container"
          data-ui-library="tools/ui"
          data-ui-family="container"
          data-layout={layout}
          style={style}
        >
          {renderChildren(props.children, props.child, children)}
        </div>
      );
    },

    Input: ({ props, dispatch }) => {
      const [val, setVal] = useState(textOf(props.value, ''));
      const current = props.value !== undefined ? textOf(props.value, '') : val;
      return (
        <label
          className="sl-a2ui-field"
          data-a2ui-component="Input"
          data-ui-library="tools/ui"
          data-ui-family="coss"
          data-no-drag="true"
        >
          {props.label ? <span className="sl-a2ui-muted">{textOf(props.label)}</span> : null}
          <input
            type={String(props.type ?? 'text')}
            className="sl-a2ui-input"
            value={current}
            placeholder={textOf(props.placeholder)}
            disabled={Boolean(props.disabled)}
            onChange={(e) => {
              const next = e.currentTarget.value;
              setVal(next);
              if (typeof props.setValue === 'function') props.setValue(next);
              dispatch?.({ event: { name: 'input:change', context: { value: next } } });
            }}
            onKeyDown={(e) => {
              if (e.key === 'Enter') {
                dispatch?.({ event: { name: 'input:submit', context: { value: e.currentTarget.value } } });
              }
            }}
          />
          {props.error ? (
            <span className="sl-a2ui-muted" style={{ color: 'var(--color-error)' }}>
              {textOf(props.error)}
            </span>
          ) : props.hint ? (
            <span className="sl-a2ui-muted">{textOf(props.hint)}</span>
          ) : null}
        </label>
      );
    },

    Textarea: ({ props, dispatch }) => {
      const [val, setVal] = useState(textOf(props.value, ''));
      const current = props.value !== undefined ? textOf(props.value, '') : val;
      return (
        <label
          className="sl-a2ui-field"
          data-a2ui-component="Textarea"
          data-ui-library="tools/ui"
          data-ui-family="coss"
          data-no-drag="true"
        >
          {props.label ? <span className="sl-a2ui-muted">{textOf(props.label)}</span> : null}
          <textarea
            className="sl-a2ui-input"
            rows={typeof props.rows === 'number' ? props.rows : 3}
            value={current}
            placeholder={textOf(props.placeholder)}
            disabled={Boolean(props.disabled)}
            onChange={(e) => {
              const next = e.currentTarget.value;
              setVal(next);
              if (typeof props.setValue === 'function') props.setValue(next);
              dispatch?.({ event: { name: 'textarea:change', context: { value: next } } });
            }}
          />
        </label>
      );
    },

    Switch: ({ props, dispatch }) => {
      const [localChecked, setLocalChecked] = useState(Boolean(props.checked));
      const checked = props.setChecked ? Boolean(props.checked) : localChecked;
      const small = props.size === 'sm';
      return (
        <div
          className="sl-a2ui-row"
          data-a2ui-component="Switch"
          data-ui-library="tools/ui"
          data-ui-family="switch"
          data-no-drag="true"
          style={{ alignItems: 'center', justifyContent: 'space-between', gap: '10px' }}
        >
          {props.label ? <span className="sl-a2ui-text">{textOf(props.label)}</span> : null}
          <button
            type="button"
            role="switch"
            aria-checked={checked}
            disabled={Boolean(props.disabled)}
            onClick={(e) => {
              e.stopPropagation();
              const next = !checked;
              setLocalChecked(next);
              if (typeof props.setChecked === 'function') props.setChecked(next);
              dispatch?.({ event: { name: 'switch:change', context: { checked: next } } });
            }}
            style={{
              width: small ? '32px' : '40px',
              height: small ? '18px' : '22px',
              borderRadius: 'var(--radius-pill)',
              border: '1px solid var(--border-strong)',
              background: checked ? 'var(--accent-primary)' : 'var(--surface-subtle)',
              padding: '2px',
              display: 'inline-flex',
              alignItems: 'center',
              justifyContent: checked ? 'flex-end' : 'flex-start',
              cursor: props.disabled ? 'not-allowed' : 'pointer',
            }}
          >
            <span
              style={{
                width: small ? '12px' : '16px',
                height: small ? '12px' : '16px',
                borderRadius: 'var(--radius-pill)',
                background: 'var(--text-primary)',
                display: 'block',
              }}
            />
          </button>
        </div>
      );
    },

    ChoiceTiles: ({ props, dispatch }) => {
      const tiles = Array.isArray(props.tiles) ? props.tiles : [];
      const [selected, setSelected] = useState<string | null>(
        typeof props.chosen === 'string' ? props.chosen : null,
      );
      const activeId = props.setChosen && typeof props.chosen === 'string' ? props.chosen : selected;
      const isRadio = props.kind === 'radio';

      return (
        <div
          className="sl-a2ui-col"
          role={isRadio ? 'radiogroup' : 'group'}
          aria-label={textOf(props.label, 'Choices')}
          data-a2ui-component="ChoiceTiles"
          data-ui-library="tools/ui"
          data-ui-family="choice-tiles"
          data-no-drag="true"
        >
          {props.label ? <div className="sl-a2ui-muted">{textOf(props.label)}</div> : null}
          <div style={{ display: 'grid', gridTemplateColumns: 'repeat(auto-fit, minmax(120px, 1fr))', gap: '8px' }}>
            {tiles.map((tile: Record<string, unknown>, idx: number) => {
              const id = String(tile.id ?? `tile-${idx}`);
              const isChosen = activeId === id;
              return (
                <button
                  key={id}
                  type="button"
                  role={isRadio ? 'radio' : undefined}
                  aria-checked={isRadio ? isChosen : undefined}
                  aria-pressed={!isRadio ? isChosen : undefined}
                  data-choice-tile-id={id}
                  disabled={Boolean(props.disabled)}
                  className="sl-a2ui-card"
                  style={{
                    textAlign: 'left',
                    cursor: props.disabled ? 'not-allowed' : 'pointer',
                    borderColor: isChosen ? 'var(--accent-primary)' : 'var(--border-subtle)',
                    background: isChosen ? 'var(--accent-soft)' : 'var(--surface-subtle)',
                  }}
                  onClick={(e) => {
                    e.stopPropagation();
                    setSelected(id);
                    if (typeof props.setChosen === 'function') props.setChosen(id);
                    dispatch?.({ event: { name: 'choice-tiles:pick', context: { id, label: tile.label ?? id } } });
                  }}
                >
                  <div className="sl-a2ui-card-title">{textOf(tile.label, id)}</div>
                  {tile.description ? <div className="sl-a2ui-muted">{textOf(tile.description)}</div> : null}
                </button>
              );
            })}
          </div>
        </div>
      );
    },

    CompletionRing: ({ props, dispatch }) => {
      const [localDone, setLocalDone] = useState(Boolean(props.done));
      const done = props.setDone ? Boolean(props.done) : localDone;
      const ariaLabel = textOf(props['aria-label'], done ? 'Completed' : 'Mark complete');
      return (
        <button
          type="button"
          role="checkbox"
          aria-checked={done}
          aria-label={ariaLabel}
          disabled={Boolean(props.disabled)}
          data-a2ui-component="CompletionRing"
          data-ui-library="tools/ui"
          data-ui-family="completion-ring"
          data-done={done ? 'true' : 'false'}
          data-no-drag="true"
          className="sl-mini-btn"
          style={{
            display: 'inline-flex',
            alignItems: 'center',
            gap: '8px',
            borderRadius: 'var(--radius-pill)',
            borderColor: done ? 'var(--color-success)' : 'var(--border-strong)',
          }}
          onClick={(e) => {
            e.stopPropagation();
            const next = !done;
            setLocalDone(next);
            if (typeof props.setDone === 'function') props.setDone(next);
            dispatch?.({ event: { name: 'completion-ring:toggle', context: { done: next } } });
          }}
        >
          <svg width="20" height="20" viewBox="0 0 24 24" aria-hidden="true">
            <circle
              cx="12"
              cy="12"
              r="9"
              fill={done ? 'var(--color-success)' : 'none'}
              stroke={done ? 'var(--color-success)' : 'var(--border-strong)'}
              strokeWidth="2"
            />
            {done ? (
              <path
                d="M8.5 12.2l2.3 2.3 4.8-5"
                fill="none"
                stroke="var(--bg-primary)"
                strokeWidth="2.2"
                strokeLinecap="round"
                strokeLinejoin="round"
              />
            ) : null}
          </svg>
          <span>{ariaLabel}</span>
        </button>
      );
    },

    ScoreRing: ({ props }) => {
      const value = Number(props.value ?? 0);
      const max = Math.max(1, Number(props.max ?? 100));
      const pct = Math.max(0, Math.min(1, Number.isFinite(value) ? value / max : 0));
      const size = Math.max(48, Math.min(240, Number(props.size ?? 88)));
      const radius = 36;
      const circumference = 2 * Math.PI * radius;
      const dashOffset = circumference * (1 - pct);
      const tone = String(props.tone ?? 'positive');
      const strokeColor = TONE_COLOR_TOKEN[tone] ?? 'var(--accent-primary)';
      const displayVal = props.displayValue !== undefined ? textOf(props.displayValue) : String(Math.round(value));

      return (
        <div
          className="sl-a2ui-card"
          data-a2ui-component="ScoreRing"
          data-ui-library="tools/ui"
          data-ui-family="score-ring"
          data-tone={tone}
          style={{ display: 'flex', alignItems: 'center', gap: '12px' }}
        >
          <svg width={size} height={size} viewBox="0 0 88 88" aria-label={textOf(props.label, 'Score')}>
            <circle cx="44" cy="44" r={radius} fill="none" stroke="var(--surface-active)" strokeWidth="7" />
            <circle
              cx="44"
              cy="44"
              r={radius}
              fill="none"
              stroke={strokeColor}
              strokeWidth="7"
              strokeLinecap="round"
              strokeDasharray={circumference}
              strokeDashoffset={dashOffset}
              transform="rotate(-90 44 44)"
            />
            <text
              x="44"
              y="48"
              textAnchor="middle"
              fill="var(--text-primary)"
              fontSize="18"
              fontWeight="600"
            >
              {displayVal}
              {props.unit ? textOf(props.unit) : ''}
            </text>
          </svg>
          <div className="sl-a2ui-col" style={{ gap: '4px' }}>
            {props.label ? <div className="sl-a2ui-card-title">{textOf(props.label)}</div> : null}
            {props.band ? <span className="sl-a2ui-badge">{textOf(props.band)}</span> : null}
            {props.caption ? <div className="sl-a2ui-muted">{textOf(props.caption)}</div> : null}
          </div>
        </div>
      );
    },
  };
}

// ─── Generic Manifest-Driven Composer for All `tools/ui` Components ──────────

function extractListItems(props: Record<string, unknown>): Array<Record<string, unknown>> {
  for (const key of ['items', 'roots', 'rows', 'steps', 'nodes', 'entries', 'options', 'ways', 'actions', 'artifacts', 'references', 'regions', 'segments']) {
    const val = props[key];
    if (Array.isArray(val) && val.length > 0) {
      return val.slice(0, 24).map((entry, idx) => {
        if (entry && typeof entry === 'object' && !Array.isArray(entry)) {
          return entry as Record<string, unknown>;
        }
        return { id: `item-${idx}`, label: String(entry) };
      });
    }
  }
  return [];
}

function summarizeScalarProps(props: Record<string, unknown>): Array<[string, string]> {
  const ignored = new Set([
    'title', 'label', 'text', 'subtitle', 'description', 'caption', 'children', 'child',
    'action', 'items', 'roots', 'rows', 'steps', 'nodes', 'entries', 'options', 'ways',
    'actions', 'artifacts', 'references', 'regions', 'segments', 'values', 'points', 'series',
    'tone', 'variant', 'size', 'disabled',
  ]);
  const out: Array<[string, string]> = [];
  for (const [k, v] of Object.entries(props)) {
    if (ignored.has(k) || k.startsWith('set') || typeof v === 'function' || v === undefined || v === null) continue;
    if (typeof v === 'string' || typeof v === 'number' || typeof v === 'boolean') {
      out.push([k, String(v)]);
    } else if (Array.isArray(v)) {
      out.push([k, `${v.length} items`]);
    }
    if (out.length >= 6) break;
  }
  return out;
}

export function createDynamicToolsUiRenderer(
  name: string,
  entry: GeneratedUiComponentEntry,
): ComponentRenderer<Record<string, unknown>> {
  const family = entry.f || 'ui';
  const archetype = entry.k || 'card';
  const defaultTitle = humanizeCamel(name);

  return function DynamicToolsUiComponent({ props, children, dispatch }) {
    const [activeIdx, setActiveIdx] = useState<number>(0);
    const [inputDraft, setInputDraft] = useState<string>(textOf(props.value ?? props.query ?? '', ''));

    const heading = textOf(props.title ?? props.label ?? props.name ?? defaultTitle);
    const bodyText = textOf(props.text ?? props.description ?? props.subtitle ?? props.caption ?? entry.a ?? '');
    const statusText = textOf(props.status ?? props.band ?? '');
    const listItems = extractListItems(props);
    const childNodes = renderChildren(props.children, props.child, children);

    const commonDataAttrs: Record<string, string | undefined> = {
      'data-a2ui-component': name,
      'data-ui-library': 'tools/ui',
      'data-ui-family': family,
      'data-ui-source': entry.s,
      'data-ui-archetype': archetype,
      ...(entry.c ? { 'data-ui-control': entry.c } : {}),
    };

    // 1. Metric / UsageMeter / Gauge / Progress family
    if (archetype === 'metric') {
      const segments = Array.isArray(props.segments)
        ? (props.segments as Array<Record<string, unknown>>)
        : [];
      const total = Math.max(
        1,
        Number(
          props.total ??
            props.max ??
            (segments.reduce((acc, s) => acc + Math.max(0, Number(s.value ?? s.amount ?? 0)), 0) || 100),
        ),
      );
      const numericVal = Number(props.value ?? (segments.length > 0 ? segments.reduce((acc, s) => acc + Math.max(0, Number(s.value ?? s.amount ?? 0)), 0) : 0));
      const pct = Math.max(0, Math.min(100, Math.round((numericVal / total) * 100)));

      return (
        <div className="sl-a2ui-card" {...commonDataAttrs} data-no-drag="true">
          <div className="sl-a2ui-row" style={{ justifyContent: 'space-between', alignItems: 'baseline' }}>
            <div className="sl-a2ui-card-title">{heading}</div>
            <span className="sl-a2ui-mono">{props.displayValue ? textOf(props.displayValue) : `${numericVal} / ${total}`}</span>
          </div>
          <div
            className="sl-a2ui-progress"
            role="progressbar"
            aria-valuenow={numericVal}
            aria-valuemax={total}
            style={{ display: 'flex', overflow: 'hidden' }}
          >
            {segments.length > 0 ? (
              segments.map((seg, idx) => {
                const segVal = Math.max(0, Number(seg.value ?? seg.amount ?? 0));
                const segPct = Math.max(2, Math.min(100, (segVal / total) * 100));
                return (
                  <div
                    key={String(seg.id ?? seg.label ?? idx)}
                    title={`${textOf(seg.label, `Segment ${idx + 1}`)}: ${segVal}`}
                    style={{
                      width: `${segPct}%`,
                      height: '100%',
                      background: SEGMENT_TOKENS[idx % SEGMENT_TOKENS.length],
                    }}
                  />
                );
              })
            ) : (
              <div className="sl-a2ui-progress-fill" style={{ width: `${pct}%` }} />
            )}
          </div>
          {segments.length > 0 ? (
            <div className="sl-a2ui-row" style={{ flexWrap: 'wrap', gap: '6px' }}>
              {segments.map((seg, idx) => (
                <span key={String(seg.id ?? seg.label ?? idx)} className="sl-a2ui-badge">
                  {textOf(seg.label, `Item ${idx + 1}`)}: {textOf(seg.value ?? seg.amount, '0')}
                </span>
              ))}
            </div>
          ) : bodyText ? (
            <div className="sl-a2ui-muted">{bodyText}</div>
          ) : null}
          {childNodes}
        </div>
      );
    }

    // 2. Action / Menu / Command / AddToIt family
    if (archetype === 'action') {
      return (
        <div className="sl-a2ui-card" {...commonDataAttrs} data-no-drag="true">
          <div className="sl-a2ui-row" style={{ justifyContent: 'space-between', alignItems: 'center' }}>
            <div className="sl-a2ui-card-title">{heading}</div>
            <span className="sl-a2ui-badge">{family}</span>
          </div>
          {listItems.length > 0 ? (
            <div className="sl-a2ui-row" style={{ flexWrap: 'wrap', gap: '6px' }}>
              {listItems.map((it, idx) => {
                const itemId = String(it.id ?? it.key ?? idx);
                const itemLabel = textOf(it.label ?? it.title ?? it.name ?? itemId);
                return (
                  <button
                    key={itemId}
                    type="button"
                    className="sl-a2ui-btn"
                    data-ui-action-id={itemId}
                    disabled={Boolean(it.disabled || props.disabled)}
                    onClick={(e) => {
                      e.stopPropagation();
                      setActiveIdx(idx);
                      if (typeof props.action === 'function') {
                        (props.action as () => void)();
                      }
                      dispatch?.({
                        event: {
                          name: `${family}:action`,
                          context: { component: name, id: itemId, label: itemLabel },
                        },
                      });
                    }}
                  >
                    {itemLabel}
                  </button>
                );
              })}
            </div>
          ) : (
            <button
              type="button"
              className="sl-a2ui-btn"
              disabled={Boolean(props.disabled)}
              onClick={(e) => {
                e.stopPropagation();
                if (typeof props.action === 'function') {
                  (props.action as () => void)();
                }
                dispatch?.({
                  event: {
                    name: `${family}:action`,
                    context: { component: name, label: heading },
                  },
                });
              }}
            >
              {heading}
            </button>
          )}
          {childNodes}
        </div>
      );
    }

    // 3. Input / Editor / Composer / AskBar family
    if (archetype === 'input') {
      return (
        <form
          className="sl-a2ui-card sl-a2ui-col"
          {...commonDataAttrs}
          data-no-drag="true"
          onSubmit={(e) => {
            e.preventDefault();
            e.stopPropagation();
            dispatch?.({
              event: {
                name: `${family}:submit`,
                context: { component: name, value: inputDraft },
              },
            });
          }}
        >
          <div className="sl-a2ui-card-title">{heading}</div>
          <div className="sl-a2ui-row" style={{ gap: '6px' }}>
            <input
              type="text"
              className="sl-a2ui-input sl-a2ui-flex-1"
              value={inputDraft}
              placeholder={textOf(props.placeholder, `Enter ${heading.toLowerCase()}...`)}
              disabled={Boolean(props.disabled)}
              onChange={(e) => {
                const next = e.currentTarget.value;
                setInputDraft(next);
                dispatch?.({
                  event: {
                    name: `${family}:change`,
                    context: { component: name, value: next },
                  },
                });
              }}
            />
            <button type="submit" className="sl-a2ui-btn" disabled={Boolean(props.disabled)}>
              {textOf(props.submitLabel ?? props.actionLabel, 'Apply')}
            </button>
          </div>
          {bodyText ? <div className="sl-a2ui-muted">{bodyText}</div> : null}
          {childNodes}
        </form>
      );
    }

    // 4. List / FileTree / Table / Cart / Plan family
    if (archetype === 'list') {
      return (
        <div className="sl-a2ui-card sl-a2ui-col" {...commonDataAttrs} data-no-drag="true">
          <div className="sl-a2ui-row" style={{ justifyContent: 'space-between', alignItems: 'center' }}>
            <div className="sl-a2ui-card-title">{heading}</div>
            <span className="sl-a2ui-badge">{listItems.length}</span>
          </div>
          {listItems.length > 0 ? (
            <div className="sl-a2ui-col" style={{ gap: '4px' }}>
              {listItems.map((it, idx) => {
                const itemId = String(it.id ?? it.path ?? it.key ?? idx);
                const itemLabel = textOf(it.label ?? it.title ?? it.name ?? it.path ?? itemId);
                const itemSub = textOf(it.subtitle ?? it.description ?? it.status ?? it.size ?? it.price ?? '');
                const selected = idx === activeIdx;
                return (
                  <button
                    key={itemId}
                    type="button"
                    className="sl-a2ui-kv-row"
                    data-ui-row-id={itemId}
                    style={{
                      width: '100%',
                      textAlign: 'left',
                      cursor: 'pointer',
                      border: '1px solid var(--border-subtle)',
                      borderRadius: 'var(--radius-chip)',
                      padding: '6px 8px',
                      background: selected ? 'var(--surface-active)' : 'var(--surface-subtle)',
                      color: 'var(--text-primary)',
                    }}
                    onClick={(e) => {
                      e.stopPropagation();
                      setActiveIdx(idx);
                      dispatch?.({
                        event: {
                          name: `${family}:select`,
                          context: { component: name, id: itemId, label: itemLabel },
                        },
                      });
                    }}
                  >
                    <span>{itemLabel}</span>
                    {itemSub ? <span className="sl-a2ui-muted">{itemSub}</span> : null}
                  </button>
                );
              })}
            </div>
          ) : bodyText ? (
            <div className="sl-a2ui-muted">{bodyText}</div>
          ) : null}
          {childNodes}
        </div>
      );
    }

    // 5. Chart / RegionMap / FlowNode / Sparkline family
    if (archetype === 'chart') {
      const rawPoints: Array<{ label: string; value: number }> = [];
      if (Array.isArray(props.values)) {
        (props.values as unknown[]).slice(0, 16).forEach((v, idx) => {
          if (typeof v === 'number') rawPoints.push({ label: String(idx + 1), value: v });
          else if (v && typeof v === 'object') {
            const rec = v as Record<string, unknown>;
            rawPoints.push({
              label: textOf(rec.label ?? rec.name ?? rec.id, String(idx + 1)),
              value: Number(rec.value ?? rec.count ?? 0),
            });
          }
        });
      } else if (props.values && typeof props.values === 'object') {
        for (const [k, v] of Object.entries(props.values as Record<string, unknown>).slice(0, 16)) {
          rawPoints.push({ label: k, value: Number(v ?? 0) });
        }
      } else if (Array.isArray(props.points)) {
        (props.points as Array<Record<string, unknown>>).slice(0, 16).forEach((p, idx) => {
          rawPoints.push({
            label: textOf(p.label ?? p.x, String(idx + 1)),
            value: Number(p.value ?? p.y ?? 0),
          });
        });
      }
      const maxVal = Math.max(1, ...rawPoints.map((p) => Math.abs(p.value)));

      return (
        <div className="sl-a2ui-card sl-a2ui-col" {...commonDataAttrs} data-no-drag="true">
          <div className="sl-a2ui-row" style={{ justifyContent: 'space-between', alignItems: 'center' }}>
            <div className="sl-a2ui-card-title">{heading}</div>
            <span className="sl-a2ui-badge">{family}</span>
          </div>
          {rawPoints.length > 0 ? (
            <svg className="sl-a2ui-chart-svg" viewBox="0 0 240 80" role="img" aria-label={heading}>
              {rawPoints.map((pt, idx) => {
                const barW = Math.max(8, Math.floor(220 / rawPoints.length) - 4);
                const h = Math.max(4, Math.round((Math.abs(pt.value) / maxVal) * 60));
                const x = 10 + idx * (barW + 4);
                return (
                  <rect
                    key={`${pt.label}:${idx}`}
                    className="sl-a2ui-chart-bar"
                    x={x}
                    y={72 - h}
                    width={barW}
                    height={h}
                    rx={3}
                    fill={SEGMENT_TOKENS[idx % SEGMENT_TOKENS.length]}
                  />
                );
              })}
            </svg>
          ) : bodyText ? (
            <div className="sl-a2ui-muted">{bodyText}</div>
          ) : null}
          {childNodes}
        </div>
      );
    }

    // 6. Media / AvatarGroup / ProviderMark / DisplayMark / Wordmark family
    if (archetype === 'media') {
      const imgHref = safeHref(props.src ?? props.url ?? props.thumbnailUrl ?? props.imageUrl);
      return (
        <div className="sl-a2ui-card sl-a2ui-col" {...commonDataAttrs} data-no-drag="true">
          <div className="sl-a2ui-row" style={{ justifyContent: 'space-between', alignItems: 'center' }}>
            <div className="sl-a2ui-card-title">{heading}</div>
            <span className="sl-a2ui-badge">{family}</span>
          </div>
          {imgHref ? <img className="sl-a2ui-img" src={imgHref} alt={heading} /> : null}
          {listItems.length > 0 ? (
            <div className="sl-a2ui-row" style={{ flexWrap: 'wrap', gap: '6px' }}>
              {listItems.map((it, idx) => {
                const label = textOf(it.name ?? it.label ?? it.id, `M${idx + 1}`);
                const initials = label
                  .split(/\s+/)
                  .map((w) => w[0] ?? '')
                  .join('')
                  .slice(0, 2)
                  .toUpperCase();
                return (
                  <span key={String(it.id ?? idx)} className="sl-a2ui-badge" title={label}>
                    {initials || label} · {label}
                  </span>
                );
              })}
            </div>
          ) : bodyText ? (
            <div className="sl-a2ui-muted">{bodyText}</div>
          ) : null}
          {childNodes}
        </div>
      );
    }

    // 7. Badge / Notice / Status / Coachmark family
    if (archetype === 'badge') {
      const tone = textOf(props.tone ?? props.severity ?? 'info');
      return (
        <div className={`sl-a2ui-alert is-tone-${tone}`} {...commonDataAttrs}>
          <div className="sl-a2ui-alert-title">{heading}</div>
          {bodyText ? <div>{bodyText}</div> : null}
          {childNodes}
        </div>
      );
    }

    // 8. Container / Frame / Overlay / ExpandableRegion family
    if (archetype === 'container') {
      return (
        <div className="sl-a2ui-card sl-a2ui-col" {...commonDataAttrs}>
          {props.title || props.label ? <div className="sl-a2ui-card-title">{heading}</div> : null}
          {childNodes}
          {!childNodes && bodyText ? <div className="sl-a2ui-muted">{bodyText}</div> : null}
        </div>
      );
    }

    // 9. Default Card / AgentCard / EditorialLinkCard / ArtifactEvidence / HoverPreview
    const linkHref = safeHref(props.href ?? props.url);
    const kvPairs = summarizeScalarProps(props);

    return (
      <div className="sl-a2ui-card sl-a2ui-col" {...commonDataAttrs} data-no-drag="true">
        <div className="sl-a2ui-row" style={{ justifyContent: 'space-between', alignItems: 'center' }}>
          <div className="sl-a2ui-card-title">{heading}</div>
          <span className="sl-a2ui-badge">{statusText || family}</span>
        </div>
        {bodyText ? <div className="sl-a2ui-text">{bodyText}</div> : null}
        {kvPairs.length > 0 ? (
          <div className="sl-a2ui-kv">
            {kvPairs.map(([k, v]) => (
              <div key={k} className="sl-a2ui-kv-row">
                <span className="sl-a2ui-muted">{k}</span>
                <span>{v}</span>
              </div>
            ))}
          </div>
        ) : null}
        {linkHref ? (
          <a className="sl-link-anchor" href={linkHref} target="_blank" rel="noopener noreferrer">
            {textOf(props.actionLabel, linkHref)}
          </a>
        ) : null}
        {childNodes}
      </div>
    );
  };
}

// ─── Build Definitions + Renderers Map for `createCatalog(...)` ──────────────

export interface DynamicUiCatalogBundle {
  definitions: CatalogDefinitions;
  renderers: Record<string, ComponentRenderer<any>>;
  aliasIndex: Map<string, string>;
  toolsUiRegisteredCount: number;
  declaredPropsRegisteredCount: number;
}

function normalizeLookupKey(raw: string): string {
  return raw.toLowerCase().replace(/[^a-z0-9]/g, '');
}

export function buildDynamicToolsUiRegistrations(
  existingBuiltinNames: ReadonlySet<string>,
): DynamicUiCatalogBundle {
  const definitions: CatalogDefinitions = {};
  const renderers: Record<string, ComponentRenderer<any>> = {};
  const aliasIndex = new Map<string, string>();
  const declaredRenderers = buildDeclaredPrimitiveRenderers();

  let toolsUiRegisteredCount = 0;
  let declaredPropsRegisteredCount = 0;

  // Register exact + normalized aliases for existing built-in components first
  for (const name of existingBuiltinNames) {
    aliasIndex.set(normalizeLookupKey(name), name);
  }

  for (const [name, entry] of Object.entries(GENERATED_UI_CATALOG.components)) {
    const norm = normalizeLookupKey(name);
    if (!aliasIndex.has(norm)) aliasIndex.set(norm, name);

    // Map family slug (e.g. `usage-meter` -> `UsageMeter`, `score-ring` -> `ScoreRing`)
    // when the family slug matches the component name.
    const famNorm = normalizeLookupKey(entry.f);
    if (famNorm === norm && !aliasIndex.has(entry.f)) {
      aliasIndex.set(entry.f, name);
    }

    if (existingBuiltinNames.has(name)) {
      continue;
    }

    const declaredSpec = GENERATED_UI_CATALOG.declared_props[name];
    if (declaredSpec) {
      definitions[name] = {
        description: declaredSpec.about || entry.a || `tools/ui ${name} (${entry.f})`,
        props: buildDeclaredPartZodSchema(declaredSpec),
      } as CatalogComponentDefinition<any>;
      renderers[name] = declaredRenderers[name] ?? createDynamicToolsUiRenderer(name, entry);
      declaredPropsRegisteredCount += 1;
    } else {
      definitions[name] = {
        description: entry.a || `tools/ui ${name} from ${entry.s}`,
        props: DynamicToolsUiPropsSchema,
      } as CatalogComponentDefinition<any>;
      renderers[name] = createDynamicToolsUiRenderer(name, entry);
    }
    toolsUiRegisteredCount += 1;
  }

  return {
    definitions,
    renderers,
    aliasIndex,
    toolsUiRegisteredCount,
    declaredPropsRegisteredCount,
  };
}

/**
 * Attach an open, ZERO-closed-enum fallback resolver onto a canonical `Catalog`'s
 * `components` Map so even unindexed or future component names synthesize and cache
 * a real `createReactComponent` implementation on demand instead of failing.
 */
export function enableOpenCatalogResolution(
  catalog: Catalog<ReactComponentImplementation>,
  aliasIndex: ReadonlyMap<string, string>,
): void {
  const baseMap = catalog.components;
  const origGet = baseMap.get.bind(baseMap);
  const origHas = baseMap.has.bind(baseMap);
  const dynamicCache = new Map<string, ReactComponentImplementation>();

  const synthesize = (name: string): ReactComponentImplementation => {
    const cached = dynamicCache.get(name);
    if (cached) return cached;
    const entry: GeneratedUiComponentEntry =
      GENERATED_UI_CATALOG.components[name] ?? {
        f: 'dynamic',
        s: 'dynamic',
        k: 'card',
      };
    const api: ComponentApi = {
      name,
      schema: DynamicToolsUiPropsSchema,
    };
    const Render = createDynamicToolsUiRenderer(name, entry);
    const impl = createReactComponent(api, ({ props, buildChild, context }) => (
      <Render
        props={props as Record<string, unknown>}
        children={buildChild}
        dispatch={(action: unknown) => context.dispatchAction(action as any)}
      />
    ));
    dynamicCache.set(name, impl);
    return impl;
  };

  (baseMap as unknown as { get: (key: string) => ReactComponentImplementation | undefined }).get = (
    key: string,
  ) => {
    const direct = origGet(key);
    if (direct) return direct;
    const aliased = aliasIndex.get(key) ?? aliasIndex.get(normalizeLookupKey(key));
    if (aliased) {
      const resolved = origGet(aliased);
      if (resolved) return resolved;
    }
    if (typeof key === 'string' && key.trim().length > 0) {
      return synthesize(key.trim());
    }
    return undefined;
  };

  (baseMap as unknown as { has: (key: string) => boolean }).has = (key: string) => {
    if (origHas(key)) return true;
    const aliased = aliasIndex.get(key) ?? aliasIndex.get(normalizeLookupKey(key));
    return Boolean(aliased && origHas(aliased));
  };
}
