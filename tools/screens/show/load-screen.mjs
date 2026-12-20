const styleLoads = new WeakMap();
const moduleExtension = /\.m?js$/;
const styleExtension = /\.css$/;

function ownedFile(tool, address, origin, extension) {
  const url = new URL(address, origin);
  if (!/^tool:[a-z0-9][a-z0-9-]*$/.test(tool)
      || url.origin !== origin || url.username || url.password || url.hash
      || /%2f|%5c/i.test(url.pathname)
      || !decodeURIComponent(url.pathname).startsWith(`/pages/${tool}/`)
      || !extension.test(url.pathname)) {
    throw new Error('The screen or shared part must point to a file in its own tool.');
  }
  return url.href;
}

/** The host links its declared styles once per document, even when several screens open together. */
export async function linkSharedStyles(document, parts, origin = document.location.origin) {
  const addresses = parts.map(({ tool, address }) => ownedFile(tool, address, origin, styleExtension));
  const alreadyApplied = new Set(Array.from(document.styleSheets)
    .filter(sheet => !sheet.disabled && ['', 'all'].includes(sheet.media?.mediaText ?? ''))
    .map(sheet => sheet.href));
  let loads = styleLoads.get(document);
  if (!loads) {
    loads = new Map();
    styleLoads.set(document, loads);
  }
  await Promise.all(addresses.map(href => {
    if (loads.has(href)) return loads.get(href);
    if (alreadyApplied.has(href)) return;
    const link = document.createElement('link');
    link.rel = 'stylesheet';
    link.href = href;
    const ready = new Promise((resolve, reject) => {
      link.addEventListener('load', resolve, { once: true });
      link.addEventListener('error', () => {
        loads.delete(href);
        link.remove();
        reject(new Error(`The shared stylesheet could not load at ${href}.`));
      }, { once: true });
    });
    loads.set(href, ready);
    document.head.append(link);
    return ready;
  }));
}

/** Load a project-owned module into the current document. ES modules share dependencies by URL. */
export async function loadScreen({ element, tool, address, answer, action, sharedStyles = [], origin = globalThis.location.origin }) {
  const module = ownedFile(tool, address, origin, moduleExtension);
  if (sharedStyles.length) await linkSharedStyles(element.ownerDocument, sharedStyles, origin);
  const { mount } = await import(module);
  if (typeof mount !== 'function') throw new Error('The screen does not export mount.');
  return mount(element, { answer, action });
}
