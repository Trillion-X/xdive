// tools/build-a-screen-from-patches/read-data/recipe-versions.mjs
//
// Append-only child recipe version trees for interactive screens/widgets.
//
// Non-negotiable invariants:
// 1. Strict atomic RFC 6902 patching: a broken or invalid patch throws before
//    producing any new version and NEVER mutates the existing tree or recipes.
// 2. Append-only history: revertToVersion never truncates or deletes versions;
//    it appends a new head version whose recipe equals the exact target snapshot.
// 3. Explicit branching: two actors patching the same parent version produce
//    TWO distinct child versions under that parent — never silently merged.
// 4. Zero external dependencies so Node tests and browser bundles share one owner.

const VALID_OPS = new Set(['add', 'remove', 'replace', 'move', 'copy', 'test']);
const FORBIDDEN_KEYS = new Set(['__proto__', 'constructor', 'prototype']);

const isObject = (value) => value !== null && typeof value === 'object' && !Array.isArray(value);
const own = (obj, key) => Object.prototype.hasOwnProperty.call(obj, key);

function encodePointer(parts) {
  return parts.map((part) => `/${String(part).replace(/~/g, '~0').replace(/\//g, '~1')}`).join('');
}

function decodePointer(path) {
  if (typeof path !== 'string') throw new Error('RFC 6902 path must be a string.');
  if (path === '') return [];
  if (!path.startsWith('/')) throw new Error(`Invalid RFC 6902 pointer ${JSON.stringify(path)}: must be "" or start with "/".`);
  const parts = path.slice(1).split('/').map((part) => part.replace(/~1/g, '/').replace(/~0/g, '~'));
  for (const part of parts) {
    if (FORBIDDEN_KEYS.has(part)) {
      throw new Error(`Forbidden RFC 6902 key segment: ${JSON.stringify(part)}.`);
    }
  }
  return parts;
}

function deepEqual(a, b) {
  if (Object.is(a, b)) return true;
  if (typeof a !== typeof b || a === null || b === null) return false;
  if (Array.isArray(a)) {
    if (!Array.isArray(b) || a.length !== b.length) return false;
    return a.every((item, idx) => deepEqual(item, b[idx]));
  }
  if (isObject(a) && isObject(b)) {
    const keysA = Object.keys(a);
    const keysB = Object.keys(b);
    if (keysA.length !== keysB.length) return false;
    return keysA.every((key) => own(b, key) && deepEqual(a[key], b[key]));
  }
  return false;
}

function resolveParent(root, parts, fullPath) {
  let cursor = root;
  for (let i = 0; i < parts.length - 1; i += 1) {
    const seg = parts[i];
    if (Array.isArray(cursor)) {
      if (!/^(0|[1-9]\d*)$/.test(seg)) throw new Error(`Invalid array index ${JSON.stringify(seg)} in ${fullPath}.`);
      const idx = Number(seg);
      if (idx < 0 || idx >= cursor.length) throw new Error(`Array index out of bounds at ${fullPath}.`);
      cursor = cursor[idx];
    } else if (isObject(cursor)) {
      if (!own(cursor, seg)) throw new Error(`Missing parent path segment ${JSON.stringify(seg)} for ${fullPath}.`);
      cursor = cursor[seg];
    } else {
      throw new Error(`Cannot traverse non-container at ${fullPath}.`);
    }
  }
  return { parent: cursor, key: parts[parts.length - 1] };
}

function getAtPointer(root, path) {
  const parts = decodePointer(path);
  if (parts.length === 0) return root;
  const { parent, key } = resolveParent(root, parts, path);
  if (Array.isArray(parent)) {
    if (!/^(0|[1-9]\d*)$/.test(key)) throw new Error(`Invalid array index ${JSON.stringify(key)} in ${path}.`);
    const idx = Number(key);
    if (idx < 0 || idx >= parent.length) throw new Error(`Array index out of bounds at ${path}.`);
    return parent[idx];
  }
  if (isObject(parent)) {
    if (!own(parent, key)) throw new Error(`Target path does not exist: ${path}.`);
    return parent[key];
  }
  throw new Error(`Cannot read ${path} from non-container.`);
}

function applyOneOp(doc, rawOp, index) {
  if (!isObject(rawOp)) throw new Error(`Patch op[${index}] must be an object.`);
  const { op, path } = rawOp;
  if (typeof op !== 'string' || !VALID_OPS.has(op)) {
    throw new Error(`Patch op[${index}] has unsupported op ${JSON.stringify(op)}.`);
  }
  const parts = decodePointer(path);

  if (op === 'test') {
    if (!own(rawOp, 'value')) throw new Error(`Patch op[${index}] "test" requires value.`);
    const actual = getAtPointer(doc, path);
    if (!deepEqual(actual, rawOp.value)) {
      throw new Error(`Patch op[${index}] "test" failed at ${path}.`);
    }
    return doc;
  }

  if (op === 'copy') {
    if (typeof rawOp.from !== 'string') throw new Error(`Patch op[${index}] "copy" requires string from.`);
    const copied = structuredClone(getAtPointer(doc, rawOp.from));
    return applyOneOp(doc, { op: 'add', path, value: copied }, index);
  }

  if (op === 'move') {
    if (typeof rawOp.from !== 'string') throw new Error(`Patch op[${index}] "move" requires string from.`);
    const fromParts = decodePointer(rawOp.from);
    if (
      parts.length > fromParts.length
      && fromParts.every((seg, i) => parts[i] === seg)
    ) {
      throw new Error(`Patch op[${index}] cannot move ${rawOp.from} into its own child ${path}.`);
    }
    const moved = structuredClone(getAtPointer(doc, rawOp.from));
    if (rawOp.from === path) return doc;
    const afterRemove = applyOneOp(doc, { op: 'remove', path: rawOp.from }, index);
    return applyOneOp(afterRemove, { op: 'add', path, value: moved }, index);
  }

  if (op === 'add' || op === 'replace') {
    if (!own(rawOp, 'value')) throw new Error(`Patch op[${index}] "${op}" requires value.`);
    const val = structuredClone(rawOp.value);
    if (parts.length === 0) return val;
    const { parent, key } = resolveParent(doc, parts, path);
    if (Array.isArray(parent)) {
      if (op === 'add' && key === '-') {
        parent.push(val);
        return doc;
      }
      if (!/^(0|[1-9]\d*)$/.test(key)) throw new Error(`Invalid array index ${JSON.stringify(key)} in ${path}.`);
      const idx = Number(key);
      if (op === 'add') {
        if (idx < 0 || idx > parent.length) throw new Error(`Array add index out of bounds at ${path}.`);
        parent.splice(idx, 0, val);
      } else {
        if (idx < 0 || idx >= parent.length) throw new Error(`Array replace index out of bounds at ${path}.`);
        parent[idx] = val;
      }
      return doc;
    }
    if (isObject(parent)) {
      if (op === 'replace' && !own(parent, key)) {
        throw new Error(`Cannot replace missing key ${JSON.stringify(key)} at ${path}.`);
      }
      parent[key] = val;
      return doc;
    }
    throw new Error(`Cannot ${op} at ${path}: parent is not an object or array.`);
  }

  if (op === 'remove') {
    if (parts.length === 0) throw new Error('Cannot remove root document.');
    const { parent, key } = resolveParent(doc, parts, path);
    if (Array.isArray(parent)) {
      if (!/^(0|[1-9]\d*)$/.test(key)) throw new Error(`Invalid array index ${JSON.stringify(key)} in ${path}.`);
      const idx = Number(key);
      if (idx < 0 || idx >= parent.length) throw new Error(`Array remove index out of bounds at ${path}.`);
      parent.splice(idx, 1);
      return doc;
    }
    if (isObject(parent)) {
      if (!own(parent, key)) throw new Error(`Cannot remove missing key ${JSON.stringify(key)} at ${path}.`);
      delete parent[key];
      return doc;
    }
    throw new Error(`Cannot remove ${path}: parent is not an object or array.`);
  }

  return doc;
}

export const FORBIDDEN_RECIPE_SEGMENTS = Object.freeze([
  'screenlook',
  'screen_look',
  'stylesheet',
  'css',
  'checks',
  'grade_rules',
  'graderules',
  'tokens',
  'styleoverrides',
  'style_overrides',
  'inlinecss',
  'inline_css',
  'customcss',
  'custom_css',
]);

const FORBIDDEN_SEGMENT_SET = new Set(FORBIDDEN_RECIPE_SEGMENTS);
const FORBIDDEN_SL_TOKEN_RE = /--sl-[a-z0-9_-]+/i;
const FORBIDDEN_STYLE_TAG_RE = /<\s*\/?\s*style\b/i;
const FORBIDDEN_HEX_COLOR_RE = /#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{4}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})\b/;

function assertPointerAllowsRecipeOnly(pointer, opIndex, fieldName) {
  if (typeof pointer !== 'string' || !pointer.startsWith('/')) return;
  const parts = pointer
    .slice(1)
    .split('/')
    .map((raw) => raw.replace(/~1/g, '/').replace(/~0/g, '~'));
  for (const part of parts) {
    const norm = part.trim().toLowerCase();
    if (FORBIDDEN_SEGMENT_SET.has(norm)) {
      throw new Error(
        `Op[${opIndex}] ${fieldName} ${JSON.stringify(pointer)} refuses Screen Look / checks mutation segment ${JSON.stringify(part)}.`,
      );
    }
  }
}

function assertValueAllowsRecipeOnly(value, opIndex, pathHint) {
  if (typeof value === 'string') {
    if (FORBIDDEN_SL_TOKEN_RE.test(value)) {
      throw new Error(
        `Op[${opIndex}] at ${JSON.stringify(pathHint)} refuses Screen Look token override (--sl-*) in recipe value.`,
      );
    }
    if (FORBIDDEN_STYLE_TAG_RE.test(value)) {
      throw new Error(
        `Op[${opIndex}] at ${JSON.stringify(pathHint)} refuses inline <style> injection in recipe value.`,
      );
    }
    if (FORBIDDEN_HEX_COLOR_RE.test(value)) {
      throw new Error(
        `Op[${opIndex}] at ${JSON.stringify(pathHint)} refuses raw hex color override in recipe value.`,
      );
    }
    return;
  }
  if (Array.isArray(value)) {
    for (let i = 0; i < value.length; i += 1) {
      assertValueAllowsRecipeOnly(value[i], opIndex, `${pathHint}/${i}`);
    }
    return;
  }
  if (isObject(value)) {
    for (const [k, v] of Object.entries(value)) {
      const norm = k.trim().toLowerCase();
      if (FORBIDDEN_SEGMENT_SET.has(norm)) {
        throw new Error(
          `Op[${opIndex}] at ${JSON.stringify(pathHint)} refuses forbidden Screen Look / checks key ${JSON.stringify(k)}.`,
        );
      }
      assertValueAllowsRecipeOnly(v, opIndex, `${pathHint}/${k}`);
    }
  }
}

/**
 * Fail-closed Recipe-Only Immutability Guard (`ledger-improve-002`):
 * Refuses any RFC 6902 patch touching Screen Look tokens, stylesheets/CSS,
 * raw hex color overrides, or checks/grade_rules.
 */
export function assertRecipeOnlyOps(ops) {
  if (!Array.isArray(ops)) throw new Error('RFC 6902 patch must be an array of operations.');
  for (let i = 0; i < ops.length; i += 1) {
    const op = ops[i];
    if (!isObject(op)) continue;
    assertPointerAllowsRecipeOnly(op.path, i, 'path');
    if (typeof op.from === 'string') {
      assertPointerAllowsRecipeOnly(op.from, i, 'from');
    }
    if (own(op, 'value')) {
      assertValueAllowsRecipeOnly(op.value, i, op.path || '/');
    }
  }
}

/**
 * Strictly apply an RFC 6902 patch array to a deep clone of `document`.
 * Throws atomically if ANY operation is invalid — `document` is never mutated.
 */
export function applyStrictRfc6902(document, ops) {
  if (!Array.isArray(ops)) throw new Error('RFC 6902 patch must be an array of operations.');
  assertRecipeOnlyOps(ops);
  let working = structuredClone(document);
  for (let i = 0; i < ops.length; i += 1) {
    working = applyOneOp(working, ops[i], i);
  }
  return working;
}

/** Produce RFC 6902 ops turning `before` into `after`. */
export function diffRecipes(before, after, path = []) {
  if (deepEqual(before, after)) return [];
  if (isObject(before) && isObject(after)) {
    const ops = [];
    for (const key of Object.keys(before)) {
      if (!own(after, key)) ops.push({ op: 'remove', path: encodePointer([...path, key]) });
    }
    for (const key of Object.keys(after)) {
      if (!own(before, key)) ops.push({ op: 'add', path: encodePointer([...path, key]), value: structuredClone(after[key]) });
      else ops.push(...diffRecipes(before[key], after[key], [...path, key]));
    }
    return ops;
  }
  if (Array.isArray(before) && Array.isArray(after)) {
    const ops = [];
    const common = Math.min(before.length, after.length);
    for (let i = 0; i < common; i += 1) ops.push(...diffRecipes(before[i], after[i], [...path, i]));
    for (let i = before.length - 1; i >= common; i -= 1) ops.push({ op: 'remove', path: encodePointer([...path, i]) });
    for (let i = common; i < after.length; i += 1) ops.push({ op: 'add', path: encodePointer([...path, i]), value: structuredClone(after[i]) });
    return ops;
  }
  return [{ op: 'replace', path: encodePointer(path), value: structuredClone(after) }];
}

function makeVersionId(tree, explicitId) {
  if (typeof explicitId === 'string' && explicitId.trim()) {
    if (tree && own(tree.versions, explicitId.trim())) {
      throw new Error(`Version id ${JSON.stringify(explicitId)} already exists.`);
    }
    return explicitId.trim();
  }
  const nextSeq = tree ? Object.keys(tree.versions).length + 1 : 1;
  let candidate = `v${nextSeq}`;
  while (tree && own(tree.versions, candidate)) {
    candidate = `${candidate}_${Math.random().toString(36).slice(2, 6)}`;
  }
  return candidate;
}

/** Initialize a new append-only recipe version tree from `initialRecipe`. */
export function createVersionTree(
  initialRecipe,
  { actor = 'actor:system', note = 'initial', versionId, createdAt } = {},
) {
  const id = makeVersionId(null, versionId);
  const rootVersion = {
    id,
    parentId: null,
    actor: String(actor || 'actor:system'),
    createdAt: createdAt ?? new Date().toISOString(),
    note: String(note ?? ''),
    kind: 'root',
    ops: [],
    depth: 0,
    recipe: structuredClone(initialRecipe),
  };
  return {
    rootId: id,
    headId: id,
    heads: [id],
    versions: { [id]: rootVersion },
    childrenByParent: { [id]: [] },
  };
}

/**
 * Append a new child recipe version by applying `rfc6902Ops` to `parentVersionId`.
 *
 * - Throws atomically if `parentVersionId` does not exist or any op is invalid;
 *   `tree` is completely untouched on failure.
 * - Concurrent edits to the same `parentVersionId` produce distinct sibling child
 *   versions (branching, never silently merged).
 */
export function applyChildPatch(
  tree,
  parentVersionId,
  actor,
  rfc6902Ops,
  { note = '', versionId, createdAt } = {},
) {
  if (!tree || !isObject(tree.versions) || !own(tree.versions, parentVersionId)) {
    throw new Error(`Unknown parent version: ${JSON.stringify(parentVersionId)}.`);
  }
  if (typeof actor !== 'string' || !actor.trim()) {
    throw new Error('actor must be a non-empty string.');
  }
  const parent = tree.versions[parentVersionId];
  // Atomic validation + application against a deep clone: throws before any tree update.
  const nextRecipe = applyStrictRfc6902(parent.recipe, rfc6902Ops);
  const id = makeVersionId(tree, versionId);
  const version = {
    id,
    parentId: parentVersionId,
    actor: actor.trim(),
    createdAt: createdAt ?? new Date().toISOString(),
    note: String(note ?? ''),
    kind: 'patch',
    ops: structuredClone(rfc6902Ops),
    depth: parent.depth + 1,
    recipe: nextRecipe,
  };

  const nextChildrenByParent = {
    ...tree.childrenByParent,
    [parentVersionId]: [...(tree.childrenByParent[parentVersionId] ?? []), id],
    [id]: [],
  };
  const nextHeads = tree.heads.filter((h) => h !== parentVersionId);
  nextHeads.push(id);

  const nextTree = {
    rootId: tree.rootId,
    headId: id,
    heads: nextHeads,
    versions: {
      ...tree.versions,
      [id]: version,
    },
    childrenByParent: nextChildrenByParent,
  };

  return { tree: nextTree, version };
}

/**
 * Append a new head version whose recipe restores the exact snapshot of `targetVersionId`.
 * Never deletes or rewrites history; records the exact RFC 6902 diff from current head.
 */
export function revertToVersion(
  tree,
  targetVersionId,
  actor,
  { note, versionId, createdAt } = {},
) {
  if (!tree || !isObject(tree.versions) || !own(tree.versions, targetVersionId)) {
    throw new Error(`Unknown target version to revert to: ${JSON.stringify(targetVersionId)}.`);
  }
  if (typeof actor !== 'string' || !actor.trim()) {
    throw new Error('actor must be a non-empty string.');
  }
  const currentHead = tree.versions[tree.headId];
  const target = tree.versions[targetVersionId];
  const ops = diffRecipes(currentHead.recipe, target.recipe);
  const restoredRecipe = structuredClone(target.recipe);
  const id = makeVersionId(tree, versionId);
  const version = {
    id,
    parentId: currentHead.id,
    revertedToId: targetVersionId,
    actor: actor.trim(),
    createdAt: createdAt ?? new Date().toISOString(),
    note: note !== undefined ? String(note) : `Revert to ${targetVersionId}`,
    kind: 'revert',
    ops,
    depth: currentHead.depth + 1,
    recipe: restoredRecipe,
  };

  const nextChildrenByParent = {
    ...tree.childrenByParent,
    [currentHead.id]: [...(tree.childrenByParent[currentHead.id] ?? []), id],
    [id]: [],
  };
  const nextHeads = tree.heads.filter((h) => h !== currentHead.id);
  nextHeads.push(id);

  const nextTree = {
    rootId: tree.rootId,
    headId: id,
    heads: nextHeads,
    versions: {
      ...tree.versions,
      [id]: version,
    },
    childrenByParent: nextChildrenByParent,
  };

  return { tree: nextTree, version };
}

export function getVersion(tree, versionId) {
  if (!tree || !own(tree.versions, versionId)) return null;
  return tree.versions[versionId];
}

export function getHead(tree) {
  return getVersion(tree, tree?.headId);
}

/** Linear ancestry chain from root to `fromId` (defaults to current `tree.headId`). */
export function listHistory(tree, fromId = tree?.headId) {
  const chain = [];
  let cursor = getVersion(tree, fromId);
  const seen = new Set();
  while (cursor && !seen.has(cursor.id)) {
    seen.add(cursor.id);
    chain.push(cursor);
    cursor = cursor.parentId ? getVersion(tree, cursor.parentId) : null;
  }
  return chain.reverse();
}

/** Direct child versions branching from `parentVersionId`. */
export function listBranches(tree, parentVersionId) {
  const ids = tree?.childrenByParent?.[parentVersionId] ?? [];
  return ids.map((id) => tree.versions[id]).filter(Boolean);
}

/** Every version recorded in the append-only tree. */
export function listAllVersions(tree) {
  return Object.values(tree?.versions ?? {});
}
