// tools/screens/show/screen-layer-host/sheet-page.ts
//
// The sheet alone, as the app lays it over a page in that page's own window.

import { setLoudness } from './sounds/index.ts';
import { Sheet, type SheetShown } from './sheet.ts';

interface Told {
  webkit?: { messageHandlers?: { xdiveSheet?: { postMessage(what: unknown): void } } };
  xdiveSheet?: { setLoudness(share: number): void; show(what: SheetShown): Promise<void>; run(): Promise<void>; cover(): void };
}

const here = window as unknown as Told;
const tell = (what: unknown) => here.webkit?.messageHandlers?.xdiveSheet?.postMessage(what);
const sheet = new Sheet({ open: (open) => tell({ open }) });
document.body.append(sheet.root);
here.xdiveSheet = { setLoudness, show: (what) => sheet.show(what), run: () => sheet.run(), cover: () => sheet.cover() };
