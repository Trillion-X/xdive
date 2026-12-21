# tools/place-stickers-and-gifs-on-a-layer/

Generic, project-agnostic Trillion tool for placing transparent stickers, animated GIFs, and memes on any shared spatial layer, plus the open-DATA 3-part elastic Stretchy Pointing Arm spring physics contract.

- **Every actor is the same**: humans, AIs, and scripts place, move, resize, and remove stickers/GIFs/memes and use Stretchy Pointing Arm cursors through the exact same contract.
- **Open DATA**:
  - `read-data/media-contract.json` — supported extensions (`.png`, `.webp`, `.gif`, `.jpg`, `.jpeg`, `.svg`), MIME types, animated GIF & meme caption fields, size bounds, and canonical `placed_items` payload schema.
  - `read-data/media-providers.json` — provider endpoints and cache TTLs for live animated GIF search/trending (KLIPY/GIPHY/Tenor + zero-key Tenor/GIPHY public fallback) and viral meme templates (Imgflip + local cutouts).
  - `read-data/sticker-catalog.json` + `read-data/stickers/{y2k-chrome-3d,unhinged-meme-stickers}/*.png` — 48 crisp 512x512 pure `alpha=0` transparent PNG stickers across 2 packs (`Y2K Chrome & Glossy 3D` and `Unhinged Meme Cutouts`).
  - `read-data/stretchy-arm-physics.json` — 3-part elastic spring pointing arm parameters (Shoulder Cuff -> Stretchy Sleeve -> Pointing Hand + Elastic Boundary Return + poke bounce).
- **Reusable logic**:
  - `do-work/sticker-contract.mjs` — pure ES module implementing media validation, sticker/GIF/meme placement normalization, and the deterministic 3-part elastic spring pointing arm step function.
