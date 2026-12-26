// tools/screens/show/screen-layer-host/a2ui-renderer.ts
//
// Canonical Three-Level Screen Host Renderer (ZERO splintering):
//   - Level 1: Built tool-owned ES module via canonical `../load-screen.mjs` (`loadScreen` + `sharedStyles`).
//   - Level 2: Declarative A2UI v0.9 via canonical `../a2ui.ts` (`mountA2UIScreen` + `createCatalog` + CopilotKit React `A2uiSurface` + `@a2ui/web_core/v0_9`),
//              with seamless normalization for legacy `parts-spec` recipes + `build-a-screen-from-patches` inline "Improve this" & append-only Revert.
//   - Level 3: Reviewed custom HTML/JS/CSS served at `/pages/level3/<tool>/<path>` with per-load SHA-256 verification,
//              rendered inside `<iframe sandbox="allow-scripts">` (NO `allow-same-origin` — distinct opaque browser origin).

import { isA2UIv09 } from '../a2ui-messages.mjs';
import { mountA2UIScreen } from '../a2ui.ts';
import { loadScreen } from '../load-screen.mjs';
import {
  applyChildPatch,
  createVersionTree,
  getHead,
  listAllVersions,
  listHistory,
  revertToVersion,
} from '../../../build-a-screen-from-patches/read-data/recipe-versions.mjs';
import {
  XDIVE_A2UI_CATALOG_ID,
  resolveCatalogComponentName,
  xdiveA2UICatalog,
  waitingForAnswer,
} from './a2ui-catalog.tsx';
import type { PlacedItemRecord, RecipeVersionNode, RecipeVersionTree } from './types.ts';

interface SpecElement {
  type: string;
  props?: Record<string, unknown>;
  children?: string[];
  on?: Record<string, unknown>;
}

export type ScreenLevel = 1 | 2 | 3;

/** Detect canonical screen level (1, 2, or 3) from a placed item's DATA. */
export function detectScreenLevel(item: PlacedItemRecord): ScreenLevel {
  const data = item.data ?? {};
  const explicit = Number(data.level);
  if (explicit === 1 || explicit === 2 || explicit === 3) {
    return explicit;
  }
  if (typeof data.level3_url === 'string' || typeof data.custom_path === 'string') {
    return 3;
  }
  if (typeof data.tool === 'string' && typeof data.address === 'string') {
    return 1;
  }
  return 2;
}

function translateLegacyPropValue(val: unknown): unknown {
  if (val && typeof val === 'object' && !Array.isArray(val)) {
    const rec = val as Record<string, unknown>;
    if (typeof rec.$state === 'string') return { path: rec.$state };
    if (typeof rec.$bindState === 'string') return { path: rec.$bindState };
    if (typeof rec.literalString === 'string') return rec.literalString;
    if (typeof rec.literalNumber === 'number') return rec.literalNumber;
    if (typeof rec.literalBoolean === 'boolean') return rec.literalBoolean;
    if (typeof rec.$template === 'string') return rec.$template;
  }
  return val;
}

function normalizeComponentProps(
  rawProps: Record<string, unknown>,
  onHandlers?: Record<string, unknown>,
): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(rawProps)) {
    if (value === undefined) continue;
    if (key === 'source_refs' && !('sourceRefs' in rawProps)) {
      out.sourceRefs = value;
      continue;
    }
    if (key === 'decision_id' && !('decisionId' in rawProps)) {
      out.decisionId = String(value);
      continue;
    }
    if (key === 'made_by' && !('madeBy' in rawProps)) {
      out.madeBy = String(value);
      continue;
    }
    if (key === 'worker_id' && !('workerId' in rawProps)) {
      out.workerId = String(value);
      continue;
    }
    if (key === 'rule_pattern' && !('rulePattern' in rawProps)) {
      out.rulePattern = String(value);
      continue;
    }
    if (key === 'chosen_id' && !('chosenId' in rawProps)) {
      out.chosenId = String(value);
      continue;
    }
    if (key === 'action' && typeof value === 'string') {
      out.action = { event: { name: value } };
      continue;
    }
    out[key] = translateLegacyPropValue(value);
  }
  if (onHandlers && typeof onHandlers.press === 'object' && onHandlers.press !== null && !out.action) {
    const press = onHandlers.press as { action?: string; context?: Record<string, unknown> };
    if (typeof press.action === 'string') {
      out.action = {
        event: {
          name: press.action,
          ...(press.context ? { context: press.context } : {}),
        },
      };
    }
  }
  return out;
}

/**
 * Convert ANY Level-2 recipe (native A2UI v0.9 message array, legacy `parts-spec`,
 * or plain decision/card object) into a guaranteed valid A2UI v0.9 message array
 * targeting `xdiveA2UICatalog` with root component `id: "root"` so EVERY Level-2
 * screen mounts through the single canonical `mountA2UIScreen` / `A2uiSurface` renderer.
 */
export function recipeToA2uiMessages(recipe: unknown, item?: PlacedItemRecord): Array<Record<string, unknown>> {
  const surfaceId = `surface:${item?.id || 'screen'}`;

  // Case 1: Already a native A2UI v0.9 message array
  if (isA2UIv09(recipe)) {
    const cloned = structuredClone(recipe) as Array<Record<string, unknown>>;
    let hasSurface = false;
    let activeSurfaceId = surfaceId;
    const allCompIds = new Set<string>();
    let firstUpdateIdx = -1;

    for (let i = 0; i < cloned.length; i += 1) {
      const msg = cloned[i]!;
      if (msg.createSurface && typeof msg.createSurface === 'object') {
        hasSurface = true;
        const cs = msg.createSurface as Record<string, unknown>;
        activeSurfaceId = typeof cs.surfaceId === 'string' && cs.surfaceId ? cs.surfaceId : surfaceId;
        cs.surfaceId = activeSurfaceId;
        cs.catalogId = XDIVE_A2UI_CATALOG_ID;
      }
      if (msg.updateComponents && typeof msg.updateComponents === 'object') {
        if (firstUpdateIdx === -1) firstUpdateIdx = i;
        const uc = msg.updateComponents as Record<string, unknown>;
        if (typeof uc.surfaceId !== 'string' || !uc.surfaceId) uc.surfaceId = activeSurfaceId;
        if (Array.isArray(uc.components)) {
          uc.components = (uc.components as Array<Record<string, unknown>>).map((comp) => {
            const id = String(comp.id ?? '');
            if (id) allCompIds.add(id);
            const rawType = String(comp.component ?? comp.type ?? 'Card');
            const component = resolveCatalogComponentName(rawType);
            const { id: _id, component: _c, type: _t, ...rest } = comp;
            return {
              id,
              component,
              ...normalizeComponentProps(rest),
            };
          });
        }
      }
      if (msg.updateDataModel && typeof msg.updateDataModel === 'object') {
        const dm = msg.updateDataModel as Record<string, unknown>;
        if (typeof dm.surfaceId !== 'string' || !dm.surfaceId) dm.surfaceId = activeSurfaceId;
      }
    }

    if (!hasSurface) {
      cloned.unshift({
        version: 'v0.9',
        createSurface: { surfaceId: activeSurfaceId, catalogId: XDIVE_A2UI_CATALOG_ID },
      });
      if (firstUpdateIdx >= 0) firstUpdateIdx += 1;
    }

    // Ensure A2uiSurface's fixed ROOT_COMPONENT_ID ("root") exists
    if (!allCompIds.has('root') && firstUpdateIdx >= 0) {
      const uc = cloned[firstUpdateIdx]!.updateComponents as { components?: Array<Record<string, unknown>> };
      if (Array.isArray(uc.components) && uc.components.length > 0) {
        const firstId = String(uc.components[0]!.id ?? '');
        if (firstId) {
          uc.components.unshift({ id: 'root', component: 'Column', children: [firstId] });
        }
      }
    }

    return cloned;
  }

  // Case 2: Legacy `parts-spec` object ({ root, elements, state })
  if (recipe && typeof recipe === 'object' && !Array.isArray(recipe)) {
    const rec = recipe as Record<string, unknown>;
    if (rec.elements && typeof rec.elements === 'object' && !Array.isArray(rec.elements)) {
      const elements = rec.elements as Record<string, SpecElement>;
      const rootKey = typeof rec.root === 'string' && elements[rec.root]
        ? rec.root
        : Object.keys(elements)[0] ?? null;

      const components: Array<Record<string, unknown>> = [];
      for (const [elId, el] of Object.entries(elements)) {
        if (!el || typeof el !== 'object') continue;
        const rawType = String(el.type || 'Card');
        const component = resolveCatalogComponentName(rawType);
        const props = normalizeComponentProps(el.props ?? {}, el.on);
        const mappedId = elId === rootKey ? 'root' : elId;
        const mappedChildren = Array.isArray(el.children)
          ? el.children.map((cid) => (cid === rootKey ? 'root' : String(cid)))
          : undefined;
        components.push({
          id: mappedId,
          component,
          ...props,
          ...(mappedChildren ? { children: mappedChildren } : {}),
        });
      }

      if (components.length === 0) {
        components.push({
          id: 'root',
          component: 'Card',
          title: item?.title || 'Screen',
        });
      }

      const messages: Array<Record<string, unknown>> = [
        { version: 'v0.9', createSurface: { surfaceId, catalogId: XDIVE_A2UI_CATALOG_ID } },
        { version: 'v0.9', updateComponents: { surfaceId, components } },
      ];
      if (rec.state && typeof rec.state === 'object' && Object.keys(rec.state as Record<string, unknown>).length > 0) {
        messages.push({
          version: 'v0.9',
          updateDataModel: { surfaceId, path: '/', value: structuredClone(rec.state) },
        });
      }
      return messages;
    }

    // Case 3: Plain decision or summary object
    if (typeof rec.decision_id === 'string' || Array.isArray(rec.choices)) {
      return [
        { version: 'v0.9', createSurface: { surfaceId, catalogId: XDIVE_A2UI_CATALOG_ID } },
        {
          version: 'v0.9',
          updateComponents: {
            surfaceId,
            components: [
              {
                id: 'root',
                component: 'DecisionCard',
                decisionId: String(rec.decision_id ?? item?.id ?? 'decision'),
                title: String(rec.title ?? item?.title ?? 'Decision Required'),
                summary: String(rec.summary ?? rec.text ?? ''),
                madeBy: String(rec.made_by ?? item?.made_by ?? ''),
                ...(rec.worker_id ? { workerId: String(rec.worker_id) } : {}),
                ...(rec.rule_pattern ? { rulePattern: String(rec.rule_pattern) } : {}),
                status: String(rec.status ?? 'pending'),
                ...(rec.chosen_id ? { chosenId: String(rec.chosen_id) } : {}),
                ...(Array.isArray(rec.source_refs) ? { sourceRefs: rec.source_refs } : {}),
                // An answer can be just its words.
                ...(Array.isArray(rec.choices) ? { choices: rec.choices.map((one) => (typeof one === 'string' ? { id: one, label: one } : one)) } : {}),
              },
            ],
          },
        },
      ];
    }

    // Case 4: Plain `{ title, text/count/nodes }` object (e.g. unit test recipes)
    const title = typeof rec.title === 'string' ? rec.title : (item?.title || 'Screen');
    const summaryText = typeof rec.text === 'string'
      ? rec.text
      : typeof rec.summary === 'string'
        ? rec.summary
        : typeof rec.count === 'number'
          ? `Count: ${rec.count}`
          : 'Interactive screen ready.';
    return [
      { version: 'v0.9', createSurface: { surfaceId, catalogId: XDIVE_A2UI_CATALOG_ID } },
      {
        version: 'v0.9',
        updateComponents: {
          surfaceId,
          components: [
            { id: 'root', component: 'Card', title, children: ['body'] },
            { id: 'body', component: 'Text', text: summaryText },
          ],
        },
      },
    ];
  }

  return [
    { version: 'v0.9', createSurface: { surfaceId, catalogId: XDIVE_A2UI_CATALOG_ID } },
    {
      version: 'v0.9',
      updateComponents: {
        surfaceId,
        components: [
          {
            id: 'root',
            component: 'Text',
            text: typeof recipe === 'string' ? recipe : JSON.stringify(recipe ?? {}, null, 2),
          },
        ],
      },
    },
  ];
}

/** Ensure a placed screen item has an initialized append-only RecipeVersionTree. */
export function ensureItemVersionTree(item: PlacedItemRecord): RecipeVersionTree {
  if (item.version_tree && item.version_tree.versions && item.version_tree.headId) {
    return item.version_tree;
  }
  const question = Array.isArray(item.data.choices) ? item.data : null;
  const initial = item.data.messages ?? item.data.recipe ?? item.data.spec ?? question ?? [
    { version: 'v0.9', createSurface: { surfaceId: `surface:${item.id}`, catalogId: XDIVE_A2UI_CATALOG_ID } },
    {
      version: 'v0.9',
      updateComponents: {
        surfaceId: `surface:${item.id}`,
        components: [
          { id: 'root', component: 'Card', title: item.title || 'Screen', children: ['body'] },
          { id: 'body', component: 'Text', text: 'Interactive screen ready.' },
        ],
      },
    },
  ];
  item.version_tree = createVersionTree(initial, {
    actor: item.made_by || 'actor:system',
    note: 'initial',
  }) as RecipeVersionTree;
  return item.version_tree;
}

/**
 * Derive a concrete RFC 6902 patch from an inline "Improve this" prompt when no remote
 * agent intercepts it (or if the user types raw JSON RFC 6902 ops directly).
 * Supports BOTH native A2UI v0.9 message arrays AND legacy `parts-spec` objects.
 */
export function buildLocalImprovePatch(recipe: unknown, prompt: string): unknown[] | null {
  const trimmed = prompt.trim();
  if (!trimmed) return null;
  if (trimmed.startsWith('[')) {
    try {
      const parsed = JSON.parse(trimmed);
      if (Array.isArray(parsed)) return parsed;
    } catch {
      return null;
    }
  }

  // Native A2UI v0.9 message array
  if (isA2UIv09(recipe)) {
    const msgs = recipe as Array<Record<string, unknown>>;
    const updateIdx = msgs.findIndex((m) => m.updateComponents && typeof m.updateComponents === 'object');
    if (updateIdx >= 0) {
      const uc = msgs[updateIdx]!.updateComponents as { components?: Array<Record<string, unknown>> };
      const comps = Array.isArray(uc.components) ? uc.components : [];
      const rootIdx = comps.findIndex((c) => c.id === 'root');
      const targetIdx = rootIdx >= 0 ? rootIdx : 0;
      if (comps[targetIdx]) {
        const renameMatch = /^(?:rename|title)\s*[:=]\s*(.+)$/i.exec(trimmed);
        if (renameMatch) {
          return [
            {
              op: 'add',
              path: `/${updateIdx}/updateComponents/components/${targetIdx}/title`,
              value: renameMatch[1]!.trim(),
            },
          ];
        }
        const noteId = `note_${Date.now().toString(36)}`;
        const existingChildren = Array.isArray(comps[targetIdx]!.children)
          ? [...(comps[targetIdx]!.children as string[])]
          : [];
        return [
          {
            op: 'add',
            path: `/${updateIdx}/updateComponents/components/-`,
            value: { id: noteId, component: 'Badge', text: trimmed },
          },
          {
            op: 'add',
            path: `/${updateIdx}/updateComponents/components/${targetIdx}/children`,
            value: [...existingChildren, noteId],
          },
        ];
      }
    }
  }

  // Legacy parts-spec object
  if (recipe && typeof recipe === 'object' && !Array.isArray(recipe)) {
    const rec = recipe as Record<string, unknown>;
    const elements = rec.elements as Record<string, SpecElement> | undefined;
    const rootId = typeof rec.root === 'string' ? rec.root : null;
    if (elements && rootId && elements[rootId]) {
      const renameMatch = /^(?:rename|title)\s*[:=]\s*(.+)$/i.exec(trimmed);
      if (renameMatch) {
        return [{ op: 'add', path: `/elements/${rootId}/props/title`, value: renameMatch[1]!.trim() }];
      }
      const noteId = `note_${Date.now().toString(36)}`;
      const existingChildren = Array.isArray(elements[rootId]!.children) ? [...elements[rootId]!.children!] : [];
      return [
        {
          op: 'add',
          path: `/elements/${noteId}`,
          value: { type: 'Badge', props: { text: trimmed } },
        },
        {
          op: 'add',
          path: `/elements/${rootId}/children`,
          value: [...existingChildren, noteId],
        },
      ];
    }
  }
  return null;
}

export interface RenderA2uiWidgetOptions {
  decision?: { madeBy: string; status?: string; chosenId?: string };
  item: PlacedItemRecord;
  actor: string;
  onPatch: (itemId: string, ops: unknown[], actor: string, note: string) => RecipeVersionNode;
  onRevert: (itemId: string, targetVersionId: string, actor: string) => RecipeVersionNode;
  onImproveRequested: (itemId: string, prompt: string, headVersionId: string) => void;
  onAction: (itemId: string, action: string, detail: Record<string, unknown>) => void;
}

function renderLevel1Screen(container: HTMLElement, opts: RenderA2uiWidgetOptions): () => void {
  const { item, onAction } = opts;
  const data = item.data ?? {};
  const rawTool = String(data.tool ?? '').trim();
  const tool = rawTool.startsWith('tool:') ? rawTool : `tool:${rawTool}`;
  const address = String(data.address ?? '').trim();
  const answer = data.answer ?? {};
  const rawShared = Array.isArray(data.sharedStyles)
    ? data.sharedStyles
    : Array.isArray(data.shared_styles)
      ? data.shared_styles
      : [];
  const sharedStyles = rawShared
    .filter((s): s is { tool: string; address: string } => Boolean(s && typeof s === 'object' && 'tool' in s && 'address' in s))
    .map((s) => ({
      tool: s.tool.startsWith('tool:') ? s.tool : `tool:${s.tool}`,
      address: String(s.address),
    }));

  container.innerHTML = '';
  container.className = 'sl-screen-level-wrap sl-level1-wrap';
  container.dataset.screenLevel = '1';

  const mountEl = document.createElement('div');
  mountEl.className = 'sl-level1-mount';
  mountEl.dataset.noDrag = 'true';
  mountEl.dataset.screenTool = tool;
  mountEl.dataset.screenAddress = address;
  container.appendChild(mountEl);

  let disposed = false;
  let unmountModule: (() => void) | null = null;

  void loadScreen({
    element: mountEl,
    tool,
    address,
    answer,
    sharedStyles,
    action: (request: Record<string, unknown> | string) => {
      const actionName = typeof request === 'string'
        ? request
        : String(request?.action ?? request?.name ?? 'level1:action');
      const detail = typeof request === 'object' && request !== null
        ? { level: 1, tool, ...request }
        : { level: 1, tool, request };
      onAction(item.id, actionName, detail);
    },
  })
    .then((cleanup) => {
      if (disposed) {
        if (typeof cleanup === 'function') cleanup();
      } else if (typeof cleanup === 'function') {
        unmountModule = cleanup as () => void;
      }
    })
    .catch((err) => {
      if (disposed) return;
      mountEl.innerHTML = '';
      const errBox = document.createElement('div');
      errBox.className = 'sl-a2ui-alert is-tone-error';
      errBox.textContent = `Level 1 screen failed to load (${address}): ${err instanceof Error ? err.message : String(err)}`;
      mountEl.appendChild(errBox);
    });

  return () => {
    disposed = true;
    try {
      unmountModule?.();
    } catch {
      // ignore module cleanup errors
    }
  };
}

function renderLevel3Screen(container: HTMLElement, opts: RenderA2uiWidgetOptions): () => void {
  const { item } = opts;
  const data = item.data ?? {};
  const rawTool = String(data.tool ?? '').replace(/^tool:/, '').trim();
  const customPath = String(data.custom_path ?? data.path ?? '').replace(/^\/+/, '').trim();
  const explicitUrl = typeof data.level3_url === 'string' ? data.level3_url.trim() : '';
  const src = explicitUrl.startsWith('/pages/level3/')
    ? explicitUrl
    : rawTool && customPath
      ? `/pages/level3/${encodeURIComponent(rawTool)}/${customPath}`
      : '';

  container.innerHTML = '';
  container.className = 'sl-screen-level-wrap sl-level3-wrap';
  container.dataset.screenLevel = '3';

  const bar = document.createElement('div');
  bar.className = 'sl-level3-bar';
  const pill = document.createElement('span');
  pill.className = 'sl-a2ui-badge';
  pill.textContent = `L3 · isolated origin · ${String(data.made_by ?? item.made_by ?? 'reviewed')}`;
  bar.appendChild(pill);
  container.appendChild(bar);

  if (!src) {
    const err = document.createElement('div');
    err.className = 'sl-a2ui-alert is-tone-error';
    err.textContent = 'Level 3 custom screen requires tool + custom_path or /pages/level3/... address.';
    container.appendChild(err);
    return () => {};
  }

  // Strictly NO `allow-same-origin` so the Level 3 document gets a distinct opaque origin
  // and cannot read host cookies, localStorage, sessionStorage, or parent DOM.
  const iframe = document.createElement('iframe');
  iframe.className = 'sl-level3-frame';
  iframe.setAttribute('sandbox', 'allow-scripts');
  iframe.setAttribute('referrerpolicy', 'no-referrer');
  iframe.title = String(item.title || 'Reviewed Level 3 Screen');
  iframe.src = src;
  iframe.dataset.noDrag = 'true';
  iframe.dataset.screenLevel = '3';
  container.appendChild(iframe);

  return () => {
    iframe.src = 'about:blank';
  };
}

export function renderA2uiWidget(container: HTMLElement, opts: RenderA2uiWidgetOptions): () => void {
  const level = detectScreenLevel(opts.item);
  if (level === 1) {
    return renderLevel1Screen(container, opts);
  }
  if (level === 3) {
    return renderLevel3Screen(container, opts);
  }

  const { item, actor, onPatch, onRevert, onImproveRequested, onAction } = opts;
  const tree = ensureItemVersionTree(item);
  const head = getHead(tree) as RecipeVersionNode | null;
  const messages = recipeToA2uiMessages(head?.recipe, item);
  // The service keeps the answer separately from the recipe that asked the question.
  if (item.kind === 'decision') {
    for (const message of messages) {
      const update = message.updateComponents as { components?: Record<string, unknown>[] } | undefined;
      for (const part of update?.components ?? []) {
        if (part.component !== 'DecisionCard') continue;
        Object.assign(part, opts.decision);
        if (waitingForAnswer(part.status, part.chosenId) && Array.isArray(part.choices) && part.choices.some((one) => one?.id && !one.disabled)) {
          container.dataset.waiting = 'true';
        }
      }
    }
  }

  container.innerHTML = '';
  container.className = 'sl-a2ui-wrap';
  container.dataset.screenLevel = '2';

  const bodyEl = document.createElement('div');
  bodyEl.className = 'sl-a2ui-body';
  bodyEl.dataset.testid = 'a2ui-surface-host';
  container.appendChild(bodyEl);

  let unmountSurface: (() => void) | null = null;
  try {
    unmountSurface = mountA2UIScreen(bodyEl, messages, {
      catalog: xdiveA2UICatalog,
      onAction: (action) => {
        const name = String(action?.name ?? 'action');
        const detail: Record<string, unknown> = {
          level: 2,
          surfaceId: action?.surfaceId,
          sourceComponentId: action?.sourceComponentId,
          timestamp: action?.timestamp,
          ...(action?.context && typeof action.context === 'object' ? action.context : {}),
        };
        onAction(item.id, name, detail);
      },
    });
  } catch (err) {
    const errBox = document.createElement('div');
    errBox.className = 'sl-a2ui-alert is-tone-error';
    delete container.dataset.waiting;
    errBox.textContent = `A2UI render error: ${err instanceof Error ? err.message : String(err)}`;
    bodyEl.appendChild(errBox);
  }

  // Inline "Refine" footer + append-only version history (omitted on voice-line captions)
  if (item.kind === 'voice-line') {
    return () => {
      try {
        reactRoot?.unmount();
      } catch {
        // ignore unmount errors
      }
    };
  }

  const footer = document.createElement('div');
  footer.className = 'sl-improve-bar';
  footer.dataset.noDrag = 'true';

  const form = document.createElement('form');
  form.className = 'sl-improve-form';
  const input = document.createElement('input');
  input.type = 'text';
  input.className = 'sl-improve-input';
  input.placeholder = 'Ask to refine…';
  input.setAttribute('aria-label', 'Improve this widget');

  const sendBtn = document.createElement('button');
  sendBtn.type = 'submit';
  sendBtn.className = 'sl-improve-btn';
  sendBtn.textContent = 'Improve';

  const allVersions = listAllVersions(tree) as RecipeVersionNode[];
  const historyBtn = document.createElement('button');
  historyBtn.type = 'button';
  historyBtn.className = 'sl-history-btn';
  historyBtn.title = 'Version history & Revert';
  historyBtn.textContent = `${tree.headId} (${allVersions.length})`;

  const statusLine = document.createElement('div');
  statusLine.className = 'sl-improve-status';

  const historyPanel = document.createElement('div');
  historyPanel.className = 'sl-history-panel';
  historyPanel.hidden = true;

  const renderHistoryList = () => {
    historyPanel.innerHTML = '';
    const hdr = document.createElement('div');
    hdr.className = 'sl-history-header';
    hdr.textContent = `Versions (${listAllVersions(item.version_tree ?? tree).length})`;
    historyPanel.appendChild(hdr);
    const chain = listHistory(item.version_tree ?? tree) as RecipeVersionNode[];
    const all = listAllVersions(item.version_tree ?? tree) as RecipeVersionNode[];
    const currentHeadId = (item.version_tree ?? tree).headId;
    const ordered = [...all].reverse();
    for (const v of ordered) {
      const row = document.createElement('div');
      row.className = `sl-history-row${v.id === currentHeadId ? ' is-head' : ''}`;
      const meta = document.createElement('div');
      meta.className = 'sl-history-meta';
      const inChain = chain.some((c) => c.id === v.id);
      meta.textContent = `${v.id} · ${v.kind} · ${v.actor}${v.note ? ` — ${v.note}` : ''}${!inChain ? ' (branch)' : ''}`;
      row.appendChild(meta);
      if (v.id !== currentHeadId) {
        const revBtn = document.createElement('button');
        revBtn.type = 'button';
        revBtn.className = 'sl-revert-btn';
        revBtn.textContent = 'Revert';
        revBtn.addEventListener('click', (e) => {
          e.stopPropagation();
          onRevert(item.id, v.id, actor);
        });
        row.appendChild(revBtn);
      }
      historyPanel.appendChild(row);
    }
  };

  historyBtn.addEventListener('click', (e) => {
    e.stopPropagation();
    historyPanel.hidden = !historyPanel.hidden;
    if (!historyPanel.hidden) renderHistoryList();
  });

  form.addEventListener('submit', (e) => {
    e.preventDefault();
    e.stopPropagation();
    const prompt = input.value.trim();
    if (!prompt) return;
    const currentHead = getHead(item.version_tree ?? tree) as RecipeVersionNode;
    onImproveRequested(item.id, prompt, currentHead.id);
    const localOps = buildLocalImprovePatch(currentHead.recipe, prompt);
    if (localOps) {
      try {
        onPatch(item.id, localOps, actor, prompt);
        input.value = '';
        statusLine.textContent = '';
      } catch (err) {
        statusLine.textContent = err instanceof Error ? err.message : String(err);
      }
    } else {
      input.value = '';
      statusLine.textContent = 'Sent to agent…';
    }
  });

  form.append(input, sendBtn, historyBtn);
  footer.append(form, statusLine, historyPanel);
  container.appendChild(footer);

  return () => {
    try {
      unmountSurface?.();
    } catch {
      // ignore unmount errors
    }
  };
}

export { applyChildPatch, revertToVersion, XDIVE_A2UI_CATALOG_ID, xdiveA2UICatalog };
