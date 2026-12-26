// Gives the player a picture's bytes by its name: one we drew ("gold-coin") or any emoji ("🌮").
//
//   const pictures = await openPictures({ rows, read });   // rows: the rows of read-data/pieces/pictures.json
//   const blob = await pictures.blob('🌮', 300);           // read(path from the tool's folder) → ArrayBuffer
//
// null means we have no picture of our own for it, and the computer's own emoji should be drawn instead.

/** An emoji as its code points, the way the files are named. The invisible "show as picture" mark is left out. */
export function key(emoji) {
  const points = /^[0-9a-f]{2,6}(-[0-9a-f]{2,6})*$/i.test(emoji) && emoji.length > 1
    ? emoji.toLowerCase().split('-').map((hex) => parseInt(hex, 16))
    : [...emoji].map((c) => c.codePointAt(0));
  return points.filter((point) => point !== 0xfe0f).map((point) => point.toString(16).padStart(4, '0')).join('-');
}

const FOLDER = 'pieces/pictures/emoji/';
const KEPT = 8;

export async function openPictures({ rows = {}, read }) {
  let index, color, frame;
  const blocks = new Map();
  const text = (bytes) => new TextDecoder().decode(bytes);
  const emojiIndex = () => (index ??= read(`${FOLDER}index.json`).then((bytes) => {
    const all = JSON.parse(text(bytes));
    return { ...all, three: new Set(all.three) };
  }));

  async function block(number) {
    let found = blocks.get(number);
    if (!found) {
      const { blocks: places } = await emojiIndex();
      const bytes = await (color ??= read(`${FOLDER}color.bin`));
      const [from, length] = places[number];
      const open = new Response(bytes.slice(from, from + length)).body.pipeThrough(new DecompressionStream('gzip'));
      found = new Response(open).text();
      if (blocks.size >= KEPT) blocks.delete(blocks.keys().next().value);
    }
    blocks.delete(number);
    blocks.set(number, found);
    return found;
  }

  const svg = (bytes) => new Blob([bytes], { type: 'image/svg+xml' });
  const TYPES = { png: 'image/png', jpg: 'image/jpeg', gif: 'image/gif', webp: 'image/webp' };

  return {
    /** The picture, at least sharp at `points` wide. A name is never looked for on the network. */
    async blob(name, points = 256) {
      // By its name, or for an emoji that one of our drawings stands in for.
      const row = Object.hasOwn(rows, name) ? rows[name] : Object.values(rows).find((one) => one.emoji?.split(' ').some((emoji) => key(emoji) === key(name)));
      if (row?.file) {
        const bytes = await read(row.file);
        const type = TYPES[row.file.split('.').pop()];
        if (type) return new Blob([bytes], { type });
        if (points <= 512) return svg(bytes);
        // A drawing says it is 512 across. One that is to be shown bigger has to say so, or it is drawn soft.
        return svg(new TextDecoder().decode(bytes).replace(/width="(\d+)" height="(\d+)"/, (_, wide, tall) => {
          const times = points / Math.max(wide, tall);
          return `width="${Math.round(wide * times)}" height="${Math.round(tall * times)}"`;
        }));
      }
      const code = key(name);
      const all = await emojiIndex();
      // The 3D picture is 256 dots: much bigger than that it goes soft, and the drawing takes over.
      if (all.three.has(code) && points <= 384) return new Blob([await read(`${FOLDER}3d/${code}.webp`)], { type: 'image/webp' });
      if (!Object.hasOwn(all.at, code)) return null;
      const [number, from, length, wide = 32, tall = 32] = all.at[code];
      const body = (await block(number)).slice(from, from + length);
      const high = Math.max(64, Math.ceil(points));
      return svg(text(await (frame ??= read(`${FOLDER}frame.svg`)))
        .replace(/width.*?viewBox="[^"]*"/, `width="${Math.round(high * wide / tall)}" height="${high}" viewBox="0 0 ${wide} ${tall}"`)
        .replace('<!--picture-->', () => body));
    },
  };
}
