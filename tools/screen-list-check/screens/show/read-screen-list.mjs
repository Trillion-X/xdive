/**
 * Reads a project's screen list. The rules are in ../README.md under "One answer for one list", and
 * TrillionScreens/ScreenList.swift follows the same ones in the same order.
 */

/** The file each project keeps at its root to state its screens (read-data/screen-list.schema.json). */
export const screenListName = 'screens-in-this-project.json';
export const screenListSchema = 'trillion.screen-list.v1';

const deepest = 100;
const addressShape = /^screen:[a-z0-9][a-z0-9-]*(\/[a-z0-9][a-z0-9-]*)+$/;
/** What `made_from` holds at each level. The first name is the path to the file. */
const madeFrom = new Map([[1, ['file', 'symbol']], [2, ['recipe']], [3, ['page', 'made_by', 'blake3']]]);
const isText = value => typeof value === 'string';
const isObject = value => typeof value === 'object' && value !== null && !Array.isArray(value);

/** A path inside the list's folder with `.` and `..` worked out, or null when it leads anywhere else. */
export function insideListFolder(path) {
  if (typeof path !== 'string' || /[\\\0]/.test(path) || /^(?:\/|[a-z][a-z0-9+.-]*:)/i.test(path)) return null;
  const parts = [];
  for (const part of path.split('/')) {
    if (part === '..') {
      if (!parts.length) return null;
      parts.pop();
    } else if (part && part !== '.') parts.push(part);
  }
  return parts.length ? parts.join('/') : null;
}

/** The web address of a path written in a list. `listFile` is the list's own web address, full or relative. */
export function resolveFromList(listFile, path) {
  const inside = insideListFolder(path);
  if (inside === null) throw new Error(`${JSON.stringify(path)} points outside the folder that holds the screen list.`);
  const folder = String(listFile).replace(/[?#].*$/s, '').replace(/[^/]*$/, '');
  return folder + inside.split('/').map(encodeURIComponent).join('/');
}

/**
 * JSON.parse, with the two faults it hides: a key written twice in one object, and half a character (a lone
 * surrogate). Each fault has the pointer of the value that holds it. `lines`, when given, gets each value's line.
 */
export function readJson(text, lines) {
  const body = text.replace(/^\uFEFF/, '');
  const json = JSON.parse(body);
  const faults = [];
  let at = 0;
  let line = 1;
  const skip = () => {
    for (; /[\s,:]/.test(body[at] ?? ''); at += 1) if (body[at] === '\n') line += 1;
  };
  const token = pattern => {
    pattern.lastIndex = at;
    const [found] = pattern.exec(body);
    at += found.length;
    return found;
  };
  const string = pointer => {
    const raw = token(/"[^"\\]*(?:\\.[^"\\]*)*"/y);
    const said = raw.includes('\\') ? JSON.parse(raw) : raw.slice(1, -1);
    if (!said.isWellFormed()) faults.push({ at: pointer, line, says: 'has text with half a character in it' });
    return said;
  };
  const value = (pointer, depth) => {
    skip();
    lines?.set(pointer, line);
    if (body[at] === '"') return void string(pointer);
    const close = { '{': '}', '[': ']' }[body[at]];
    if (!close) return void token(/[^\s,\]}]+/y);
    if (depth === deepest) throw new Error(`it nests more than ${deepest} deep`);
    at += 1;
    const seen = new Set();
    for (let index = 0; skip(), body[at] !== close; index += 1) {
      const key = close === ']' ? index : string(pointer);
      if (seen.has(key)) faults.push({ at: pointer, line, says: `writes ${JSON.stringify(key)} twice` });
      seen.add(key);
      value(`${pointer}/${String(key).replaceAll('/', '~1')}`, depth + 1);
    }
    at += 1;
  };
  value('', 0);
  return { json, faults };
}

/** What stops a row from being opened anywhere, or undefined. It judges only what an opener needs. */
function rowProblem(row) {
  if (!isObject(row)) return 'is not an object';
  if (!isText(row.address) || !addressShape.test(row.address)) return 'needs an address such as "screen:my-app/home"';
  const names = madeFrom.get(row.level);
  if (!names) return 'needs level 1, 2 or 3';
  if (!Array.isArray(row.opens_on) || !row.opens_on.every(isText)) return 'needs a list of places in "opens_on"';
  const wrong = isText(row.title) ? names.find(name => !isText(row.made_from?.[name])) : 'title';
  if (wrong) return `needs text in "${wrong}"`;
  if (insideListFolder(row.made_from[names[0]]) === null) return `names a "${names[0]}" outside the list's folder`;
}

/**
 * The sound rows of a list by address, and what is wrong with each of the others. Throws when the whole list is
 * refused. An address whose row was refused maps to null.
 */
export function readScreenList(text) {
  if (!isText(text)) throw new TypeError('Give the text of the screen list, not the parsed list: parsing hides a key written twice.');
  let read;
  try {
    read = readJson(text);
  } catch (error) {
    throw new Error(`The screen list could not be read: ${error.message}`);
  }
  const { json, faults } = read;
  const whole = faults.find(({ at }) => at === '');
  if (whole) throw new Error(`The screen list ${whole.says}.`);
  if (json?.schema !== screenListSchema) throw new Error(`The screen list must say its "schema" is "${screenListSchema}".`);
  if (!Array.isArray(json.screens)) throw new Error('The screen list needs a list of rows in "screens".');

  const faulty = new Map();
  for (const { at, says } of faults) {
    const index = /^\/screens\/(\d+)(?:\/|$)/.exec(at)?.[1];
    if (index !== undefined && !faulty.has(Number(index))) faulty.set(Number(index), says);
  }
  const rows = new Map();
  const refused = [];
  json.screens.forEach((row, index) => {
    const address = isText(row?.address) && addressShape.test(row.address) ? row.address : undefined;
    const repeats = rows.has(address);
    const says = repeats ? 'repeats an address' : faulty.get(index) ?? rowProblem(row);
    if (address !== undefined && !repeats) rows.set(address, says ? null : row);
    if (says) refused.push({ index, address, says });
  });
  return { rows, refused };
}

/** The place a row's file has in its list's folder, as the row writes it. */
export const pathOf = row => row.made_from[madeFrom.get(row.level)[0]];
