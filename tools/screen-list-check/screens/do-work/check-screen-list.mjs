#!/usr/bin/env node
/**
 * Compare a project's screen list with its source, so a screen that skips the list is caught.
 *
 *   node check-screen-list.mjs <folder> [--json]    exit 0 clean, 1 with findings, 2 when it could not run
 *   node check-screen-list.mjs <folder> --draft     print a list with every found screen added; writes nothing
 */
import { existsSync, globSync, readFileSync, realpathSync, statSync } from 'node:fs';
import { basename, isAbsolute, join, relative, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { isA2UIv09 } from '../show/a2ui-messages.mjs';
import { insideListFolder, readJson, screenListName } from '../show/read-screen-list.mjs';

const schema = JSON.parse(readFileSync(new URL('../read-data/screen-list.schema.json', import.meta.url), 'utf8'));
const surfaceValidator = new URL('../../screen-look/do-work/spawn-surface-app.mjs', import.meta.url);
const quote = value => JSON.stringify(value);

const types = {
  object: value => typeof value === 'object' && value !== null && !Array.isArray(value),
  array: Array.isArray,
  string: value => typeof value === 'string',
};
const said = new Set(['$schema', '$id', '$defs', 'title', 'description', 'default', 'then']);

/** Judge a value by the part of JSON Schema this list's schema uses. A keyword it does not know is an error here. */
function schemaProblems(rule, value, at = '', problems = []) {
  if (rule.$ref) return schemaProblems(schema.$defs[rule.$ref.split('/').at(-1)], value, at, problems);
  const wrong = says => problems.push({ at, says });
  const meant = fallback => wrong(rule.description ?? fallback);
  for (const [keyword, wants] of Object.entries(rule)) {
    if (said.has(keyword)) continue;
    if (keyword === 'type') { if (!types[wants](value)) { meant(wants === 'string' ? 'must be text' : `must be an ${wants}`); break; } }
    else if (keyword === 'const') { if (value !== wants) meant(`must be ${quote(wants)}`); }
    else if (keyword === 'enum') { if (!wants.includes(value)) meant(`must be one of ${wants.join(', ')}`); }
    else if (keyword === 'pattern') { if (types.string(value) && !new RegExp(wants, 'u').test(value)) meant(`must match ${wants}`); }
    else if (keyword === 'minLength') { if (types.string(value) && value.length < wants) meant('must not be empty'); }
    else if (keyword === 'minItems') { if (types.array(value) && value.length < wants) meant('must not be empty'); }
    else if (keyword === 'items') {
      if (types.array(value)) value.forEach((item, index) => schemaProblems(wants, item, `${at}/${index}`, problems));
    } else if (keyword === 'required') {
      if (types.object(value)) for (const key of wants) if (!Object.hasOwn(value, key)) wrong(`needs ${quote(key)}`);
    } else if (keyword === 'properties') {
      if (types.object(value)) for (const key of Object.keys(wants)) {
        if (Object.hasOwn(value, key)) schemaProblems(wants[key], value[key], `${at}/${key}`, problems);
      }
    } else if (keyword === 'additionalProperties' && wants === false) {
      if (types.object(value)) for (const key of Object.keys(value)) {
        if (!Object.hasOwn(rule.properties, key)) wrong(`has a key this list does not use: ${quote(key)}`);
      }
    } else if (keyword === 'allOf') wants.forEach(part => schemaProblems(part, value, at, problems));
    else if (keyword === 'if') { if (!schemaProblems(wants, value, at).length) schemaProblems(rule.then, value, at, problems); }
    else throw new Error(`screen-list.schema.json uses ${quote(keyword)}, which this check cannot judge.`);
  }
  return problems;
}

const isFile = path => {
  try {
    return statSync(path).isFile();
  } catch {
    return false; // Not there, or a name the disk cannot hold.
  }
};

/** What holds words that are not code. Whichever begins first wins, so `//` in quoted text starts no comment. */
const inQuotes = [
  /(#+)"[^]*?"\2/, /"""[^]*?"""/, /"[^"\\\n]*(?:\\.[^"\\\n]*)*"/, /'[^'\\\n]*(?:\\.[^'\\\n]*)*'/, /`[^`\\]*(?:\\[^][^`\\]*)*`/,
  // A pattern such as /`/, told from a division by what stands before it.
  /(?<=(?:[(,=:[!&|?{};]|=>|\breturn)\s*)\/(?![*/])(?:[^\\/[\n]|\\.|\[(?:[^\]\\\n]|\\.)*\])+\//,
];
const inComments = [/\/\/[^\n]*/, /\/\*[^]*?\*\//];
const either = patterns => patterns.map(({ source }) => source).join('|');
const notCode = new RegExp(`(${either(inQuotes)})|${either(inComments)}`, 'g');
const quoted = '\0';

/** The source with each comment turned into spaces, and the same with the inside of quoted text covered too. */
function readSource(source) {
  const text = source.replace(notCode, (all, quote) => (quote ? all : all.replace(/[^\n]/g, ' ')));
  return { text, code: text.replace(notCode, all => all[0] + quoted.repeat(all.length - 2) + all.at(-1)) };
}

/** Whether the code declares this name. A mere use of the name is not enough. */
function declares(code, symbol) {
  const name = symbol.replaceAll('$', '\\$');
  return new RegExp(
    `(?<![\\p{L}\\p{N}_$])(?:struct|class|actor|enum|func|function|const|let|var|def|fn|type)\\s+${name}(?![\\p{L}\\p{N}_$])`, 'u').test(code);
}

/** Every name the look_in rules find, as "file\\0symbol" to { file, symbol, line }, with what is wrong with the rules. */
function lookInSource(folder, rules, read) {
  const found = new Map();
  const files = new Set();
  const problems = [];
  rules.forEach((rule, index) => {
    const wrong = says => problems.push({ index, says });
    let finds;
    try {
      finds = new RegExp(rule.finds, 'gmd');
    } catch (error) {
      return wrong(`has a pattern that cannot be read: ${error.message}.`);
    }
    if (new RegExp(`${rule.finds}|`).exec('').length < 2) return wrong('needs a group in "finds" that holds the screen\'s name.');
    const names = globSync(rule.files, { cwd: folder, exclude: rule.except ?? [] })
      .map(name => name.split(sep).join('/')).sort();
    if (isAbsolute(rule.files) || names.some(name => insideListFolder(name) === null)) {
      return wrong(`reads ${quote(rule.files)}, which leaves this folder.`);
    }
    const matched = names.filter(name => isFile(join(folder, name)));
    const linked = matched.find(name => insideListFolder(relative(folder, realpathSync.native(join(folder, name))).split(sep).join('/')) === null);
    if (linked) return wrong(`reads ${quote(linked)}, which a link leads outside this folder.`);
    if (!matched.length) return wrong(`matches no file with ${quote(rule.files)}, so it checks nothing.`);
    let hits = 0;
    for (const file of matched) {
      files.add(file);
      const { text, code } = readSource(read(file));
      let line = 1;
      let counted = 0;
      finds.lastIndex = 0;
      for (let match; (match = finds.exec(text));) {
        const inside = code[match.index] === quoted;
        // Go on from the next character, so a match that began in quoted text hides no screen after it.
        if (inside || !match[0]) finds.lastIndex = match.index + 1;
        const start = match.indices[1]?.[0];
        if (inside || start === undefined) continue;
        for (; counted < start; counted += 1) if (text[counted] === '\n') line += 1;
        hits += 1;
        const key = `${file}\0${match[1]}`;
        if (!found.has(key)) found.set(key, { file, symbol: match[1], line });
      }
    }
    if (!hits) wrong(`reads ${matched.length} file(s) with ${quote(rule.files)} but finds no screen name in them, so it checks nothing.`);
  });
  return { found, files, problems };
}

/** What stops a saved recipe from being drawn, or null. A recipe that claims trillion.surface.v1 gets that schema's own check. */
async function recipeProblem(text) {
  let messages;
  try {
    messages = JSON.parse(text);
  } catch (error) {
    return `is not JSON: ${error.message}`;
  }
  if (!isA2UIv09(messages)) return 'is not a list of A2UI v0.9 messages';
  const surface = messages.find(message => message.createSurface)?.createSurface;
  if (!surface?.surfaceId || !surface.catalogId) return 'never creates a surface with a surfaceId and a catalogId';
  if (!messages.some(message => message.updateComponents?.components?.some?.(part => part?.id === 'root'))) {
    return 'has no part with the id "root", so nothing would be drawn';
  }
  if (surface.theme?.trillion === undefined) return null;
  const { validateSurfaceDocument } = await import(surfaceValidator.href);
  const { ok, errors } = validateSurfaceDocument(messages);
  return ok ? null : `fails its schema: ${errors.join('; ')}`;
}

/** Loaded here, so a project without custom pages needs no package for this check. */
async function pageDigest(file) {
  const [{ blake3 }, { bytesToHex }] = await Promise.all([import('@noble/hashes/blake3.js'), import('@noble/hashes/utils.js')]);
  return `1f:${bytesToHex(blake3(readFileSync(file)))}`;
}

function openFolder(folder) {
  const root = realpathSync.native(resolve(folder));
  if (!statSync(root).isDirectory()) throw new Error(`${folder} is not a folder.`);
  const texts = new Map();
  const read = file => {
    if (!texts.has(file)) texts.set(file, readFileSync(join(root, file), 'utf8'));
    return texts.get(file);
  };
  return { root, listFile: join(root, screenListName), read };
}

export async function checkScreenList(folder) {
  const { root, listFile, read } = openFolder(folder);
  if (!existsSync(listFile)) throw new Error(`${listFile} does not exist. Print a first one with --draft.`);
  const listText = read(screenListName);
  const lines = new Map();
  let list;
  let faults;
  try {
    ({ json: list, faults } = readJson(listText, lines));
  } catch (error) {
    throw new Error(`${listFile} could not be read: ${error.message}`);
  }

  const findings = [];
  const add = (kind, file, line, says) => findings.push({ kind, file, line, says });
  const inList = (kind, at, says, line = lines.get(at)) => {
    const where = at.slice(1).replace(/\/(\d+)/g, '[$1]').replaceAll('/', '.');
    add(kind, screenListName, line, `${where || 'The list'} ${says}`);
  };
  for (const { at, line, says } of faults) inList('list', at, `${says}.`, line);
  const problems = schemaProblems(schema, list);
  for (const { at, says } of problems) inList('list', at, `${says}.`);
  // A row with a wrong shape is already named above. Everything well formed around it is still checked.
  const broken = new Set([...faults, ...problems].map(({ at }) => at.split('/').slice(0, 3).join('/')));
  const wellFormed = name => (Array.isArray(list?.[name]) ? list[name] : [])
    .map((row, index) => ({ row, at: `/${name}/${index}` })).filter(({ at }) => !broken.has(at));
  const rules = wellFormed('look_in');
  const screens = wellFormed('screens');
  const parts = wellFormed('parts');

  /** The file a row names, as text or bytes, when it is really there and really in this folder. */
  const rowFile = (at, path) => {
    const inside = insideListFolder(path);
    if (inside === null) return void inList('file', at, `points outside this folder: ${quote(path)}.`);
    const file = join(root, inside);
    if (!isFile(file)) return void inList('file', at, `names a file that is not there: ${quote(path)}.`);
    const real = relative(root, realpathSync.native(file)).split(sep).join('/');
    if (insideListFolder(real) === null) return void inList('file', at, `points outside this folder: ${quote(path)}.`);
    if (real !== inside && real.toLowerCase() === inside.toLowerCase()) {
      return void inList('file', at, `spells the file ${quote(path)}, but its name is ${quote(real)}.`);
    }
    return inside;
  };

  const source = lookInSource(root, rules.map(({ row }) => row), read);
  for (const { index, says } of source.problems) inList('look_in', rules[index].at, says);

  const known = new Map();
  const listed = new Set();
  const wholeFiles = new Set();
  // A row with another mistake still lists its screen, so one mistake is one finding.
  for (const row of Array.isArray(list?.screens) ? list.screens : []) {
    const from = row?.made_from;
    if (from?.symbol) listed.add(`${insideListFolder(from.file)}\0${from.symbol}`);
    else if (from) wholeFiles.add(insideListFolder(from.recipe ?? from.page));
  }
  for (const { row, at } of screens) {
    const first = known.get(row.address);
    if (first) inList('address', `${at}/address`, `repeats ${quote(row.address)}, which line ${lines.get(`${first}/address`)} already has.`);
    else known.set(row.address, at);

    const from = row.made_from;
    const field = { 1: 'file', 2: 'recipe', 3: 'page' }[row.level];
    const file = rowFile(`${at}/made_from/${field}`, from[field]);
    if (!file) continue;
    if (row.level === 1) {
      if (!source.found.has(`${file}\0${from.symbol}`) && !declares(readSource(read(file)).code, from.symbol)) {
        inList('symbol', `${at}/made_from/symbol`, `names ${from.symbol}, but ${file} does not declare it.`);
      }
    } else if (row.level === 2) {
      const problem = await recipeProblem(read(file));
      if (problem) inList('recipe', `${at}/made_from/recipe`, `names ${file}, which ${problem}.`);
    } else if (await pageDigest(join(root, file)) !== from.blake3) {
      inList('page', `${at}/made_from/blake3`, `does not match ${file}: the page changed after it was approved.`);
    }
  }

  const addresses = new Set((Array.isArray(list?.screens) ? list.screens : []).map(row => row?.address));
  const unlisted = [...source.found].filter(([key, { file }]) => !wholeFiles.has(file) && !listed.has(key)).map(([, view]) => view);
  const bySymbol = Map.groupBy(unlisted, view => view.symbol);
  const excused = new Set();
  for (const { row, at } of parts) {
    if (!addresses.has(row.part_of)) inList('part', `${at}/part_of`, `names ${quote(row.part_of)}, which is no screen in this list.`);
    const file = row.file === undefined ? undefined : rowFile(`${at}/file`, row.file);
    if (row.file !== undefined && !file) continue;
    const views = (bySymbol.get(row.symbol) ?? []).filter(view => !file || view.file === file);
    if (!views.length) inList('part', `${at}/symbol`, `names ${row.symbol}, which no look_in rule finds${file ? ` in ${file}` : ''} outside the screens.`);
    else if (views.length > 1) {
      inList('part', `${at}/symbol`, `could be any of ${views.map(view => view.file).join(', ')}. Add "file" to say which.`);
    }
    // An unclear part excuses nothing by itself, and its finding already names every file it could mean.
    for (const view of views) excused.add(view);
  }
  for (const view of unlisted) {
    if (!excused.has(view)) {
      add('unlisted', view.file, view.line, `${view.symbol} is not in ${screenListName}. Add it to "screens", or to "parts" if it is a piece of one.`);
    }
  }
  return { findings, screens: screens.length, parts: parts.length, files: source.files.size };
}

const dashed = text => text.normalize('NFKD').replace(/([\p{Ll}\p{N}])(\p{Lu})/gu, '$1-$2').toLowerCase()
  .replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '');

/** The project's list, or a new one, with a row for each name the rules find that it does not have yet. */
export async function draftScreenList(folder) {
  const { root, listFile, read } = openFolder(folder);
  const project = dashed(basename(root)) || 'project';
  let list = { schema: schema.properties.schema.const, project, look_in: [], parts: [], screens: [] };
  if (existsSync(listFile)) {
    const { json, faults } = readJson(read(screenListName));
    list = json;
    const [problem] = [...faults, ...schemaProblems(schema, list)];
    if (problem) throw new Error(`${listFile} is not a sound list yet. Run the check first: ${problem.at || 'the list'} ${problem.says}.`);
  } else {
    // A starting rule that finds nothing here would fail the check, so the draft leaves it out.
    list.look_in = schema.properties.look_in.default
      .filter(rule => lookInSource(root, [rule], read).found.size);
  }
  const have = new Set((list.parts ?? []).map(part => part.symbol));
  const taken = new Set();
  for (const { address, made_from: from } of list.screens) {
    taken.add(address);
    have.add(insideListFolder(from.recipe ?? from.page ?? '') ?? `${insideListFolder(from.file ?? '')}\0${from.symbol}`);
  }
  const screens = [...list.screens];
  for (const { file, symbol } of lookInSource(root, list.look_in, read).found.values()) {
    if (have.has(symbol) || have.has(file) || have.has(`${file}\0${symbol}`)) continue;
    const recipe = file.endsWith('.json') && isA2UIv09(JSON.parse(read(file)));
    if (recipe) have.add(file);
    const name = dashed(symbol) || 'screen';
    const place = file.split('/').slice(0, -1).map(dashed).filter(Boolean);
    let address = `screen:${list.project}/${name}`;
    if (taken.has(address) && place.length) address = `screen:${list.project}/${[...place, name].join('/')}`;
    for (let count = 2, first = address; taken.has(address); count += 1) address = `${first}-${count}`;
    taken.add(address);
    screens.push({
      address,
      title: name.replaceAll('-', ' ').replace(/^./, letter => letter.toUpperCase()),
      level: recipe ? 2 : 1,
      made_from: recipe ? { recipe: file } : { file, symbol },
      opens_on: [],
    });
  }
  if (!screens.length) throw new Error(`No screen was found in ${root}. Write a "look_in" rule for how its source names screens.`);
  return { ...list, screens };
}

async function main(words) {
  const unknown = words.filter(word => word.startsWith('-') && !['--json', '--draft'].includes(word));
  const folders = words.filter(word => !word.startsWith('-'));
  if (unknown.length || folders.length !== 1) throw new Error('Use: node check-screen-list.mjs <folder> [--json] [--draft]');
  if (words.includes('--draft')) {
    console.log(JSON.stringify(await draftScreenList(folders[0]), null, 2));
    return 0;
  }
  const result = await checkScreenList(folders[0]);
  const { findings, screens, parts, files } = result;
  if (words.includes('--json')) console.log(JSON.stringify({ ok: !findings.length, ...result }, null, 2));
  else {
    for (const { file, line, says } of findings) console.log(`${file}:${line}  ${says}`);
    console.log(`${findings.length ? `${findings.length} to fix` : 'Clean'}: ${screens} screens, ${parts} parts, ${files} files read.`);
  }
  return findings.length ? 1 : 0;
}

if (process.argv[1] && existsSync(process.argv[1]) && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  main(process.argv.slice(2)).then(code => { process.exitCode = code; }, error => {
    console.error(`The check could not run. ${error.message}`);
    process.exitCode = 2;
  });
}
