// tools/screens/show/screen-layer-host/bridge.ts
//
// Bidirectional live sync bridge for the Screen-Layer Host:
// - Connects over WebSocket (/ws) + REST (/api/state, /api/marks, /api/styles,
//   /api/tools, /api/items, /api/layers, /api/screens/patch, /api/screens/revert)
//   when hosted over HTTP(S).
// - Notifies WKWebView Swift host via window.webkit.messageHandlers.xdiveLayer when present.
// - Never fails or throws noisy errors in offline / file:// / standalone test mode.

import type { BridgeEvent, Saving } from './types.ts';

export interface LiveTransportCallbacks {
  onServerSnapshot: (snapshot: Record<string, unknown>) => void;
  onServerMessage: (message: Record<string, unknown>) => void;
  /** The line to the service broke, or is back. */
  onLine: (isThere: boolean) => void;
}

export class LiveBridgeTransport {
  private ws: WebSocket | null = null;
  private reconnectTimer: number | null = null;
  private closed = false;
  /** What the service doesn't have yet, oldest first. */
  readonly saving: Saving[] = [];
  private isSaving = false;
  private readonly apiBase: string | null;
  private readonly wsUrl: string | null;
  private readonly callbacks: LiveTransportCallbacks;

  constructor(callbacks: LiveTransportCallbacks) {
    this.callbacks = callbacks;
    const params = new URLSearchParams(typeof window !== 'undefined' ? window.location.search : '');
    const offline = params.get('offline') === '1' || params.get('standalone') === '1';
    const isHttp = typeof window !== 'undefined' && (window.location.protocol === 'http:' || window.location.protocol === 'https:');
    const explicitApi = params.get('api');
    const explicitWs = params.get('ws');

    const sharedToken =
      typeof window !== 'undefined'
        ? (window as unknown as { __XDIVE_SHARED_TOKEN__?: string }).__XDIVE_SHARED_TOKEN__ ?? null
        : null;

    if (offline || (!isHttp && !explicitApi && !explicitWs)) {
      this.apiBase = null;
      this.wsUrl = null;
    } else {
      this.apiBase = explicitApi ?? '';
      if (sharedToken) {
        // Strictly single-layer scoped view: never attach to the full-workspace WS stream.
        this.wsUrl = null;
      } else if (explicitWs) {
        this.wsUrl = explicitWs;
      } else if (isHttp) {
        const proto = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
        this.wsUrl = `${proto}//${window.location.host}/ws`;
      } else {
        this.wsUrl = null;
      }
    }
  }

  start(): void {
    if (this.apiBase !== null) {
      void this.fetchInitialState();
    }
    if (this.wsUrl) {
      this.connectWs();
    }
  }

  stop(): void {
    this.closed = true;
    if (this.reconnectTimer !== null) {
      window.clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
    try {
      this.ws?.close();
    } catch {
      // ignore
    }
    this.ws = null;
  }

  private async fetchInitialState(): Promise<void> {
    if (this.apiBase === null) return;
    try {
      const sharedToken =
        typeof window !== 'undefined'
          ? (window as unknown as { __XDIVE_SHARED_TOKEN__?: string }).__XDIVE_SHARED_TOKEN__ ?? null
          : null;
      const endpoint = sharedToken
        ? `${this.apiBase}/api/shared/${encodeURIComponent(sharedToken)}`
        : `${this.apiBase}/api/state`;
      const res = await fetch(endpoint, { headers: { accept: 'application/json' } });
      if (!res.ok) return;
      const data = (await res.json()) as Record<string, unknown>;
      if (data && typeof data === 'object') {
        this.callbacks.onServerSnapshot(data);
      }
    } catch {
      // Offline or service not started yet; local state stays active.
    }
  }

  private connectWs(): void {
    if (this.closed || !this.wsUrl || typeof WebSocket === 'undefined') return;
    try {
      const ws = new WebSocket(this.wsUrl);
      this.ws = ws;
      ws.addEventListener('open', () => this.callbacks.onLine(true));
      ws.addEventListener('message', (ev) => {
        try {
          const parsed = JSON.parse(String(ev.data)) as Record<string, unknown>;
          if (parsed && typeof parsed === 'object') {
            this.callbacks.onServerMessage(parsed);
          }
        } catch {
          // Ignore malformed frames
        }
      });
      ws.addEventListener('close', () => {
        if (this.ws === ws) this.ws = null;
        if (!this.closed) {
          this.callbacks.onLine(false);
          this.reconnectTimer = window.setTimeout(() => this.connectWs(), 2000);
        }
      });
      ws.addEventListener('error', () => {
        // Silent auto-reconnect handled on close
      });
    } catch {
      // WebSocket unavailable in environment
    }
  }

  sendNative(event: BridgeEvent): void {
    try {
      const wk = (window as unknown as {
        webkit?: { messageHandlers?: { xdiveLayer?: { postMessage?: (msg: unknown) => void } } };
      }).webkit;
      wk?.messageHandlers?.xdiveLayer?.postMessage?.(event);
    } catch {
      // Not running inside WKWebView
    }
  }

  postRest(path: string, body: Record<string, unknown>, method: Saving['method'] = 'POST'): void {
    this.save([{ path, body, method }]);
  }

  /** Saves it, however long that takes: one after another, and again while the service is away. A page without a service keeps it. */
  save(more: Saving[]): void {
    this.saving.push(...more);
    if (this.apiBase !== null && !this.isSaving) void this.saveAll();
  }

  private async saveAll(): Promise<void> {
    this.isSaving = true;
    for (let wait = 250; this.saving.length > 0 && !this.closed;) {
      try {
        const { status } = await this.send(this.saving[0]!);
        // A permanent refusal must not hold up the lines behind it.
        if (status >= 500 || status === 408 || status === 429) throw new Error(String(status));
        this.saving.shift();
        wait = 250;
      } catch {
        await new Promise((next) => { window.setTimeout(next, wait); });
        wait = Math.min(wait * 2, 8000);
      }
    }
    this.isSaving = false;
  }

  /** For what is over in a moment, like a sound: too late is worse than never. */
  postNow(path: string, body: Record<string, unknown>): void {
    if (this.apiBase !== null) void this.send({ path, body, method: 'POST' }).catch(() => {});
  }

  private send({ path, body, method }: Saving): Promise<Response> {
    return fetch(`${this.apiBase}${path}`, { method, headers: { 'content-type': 'application/json' }, body: JSON.stringify(body) });
  }

  sendWs(message: Record<string, unknown>): void {
    if (this.ws && this.ws.readyState === WebSocket.OPEN) {
      try {
        this.ws.send(JSON.stringify(message));
      } catch {
        // ignore
      }
    }
  }
}
