#!/usr/bin/env node
// tools/share-live-screens-and-surfaces/do-work/reachability_ladder.mjs
//
// Open-DATA Global Reachability Ladder, Fail-Closed Origin Reach-Scope Classifier,
// and Decide-Once Probe Cache (Gates H1, H3, H9, H10).
//
// Invariants:
// - ZERO closed transport enums: every route is read from read-data/share-transports.json
//   (or an injected DATA config) and ranked purely by ascending numeric `priority`.
// - Fail-closed `classifyOriginReachScope(url)`:
//     * 127.0.0.0/8, ::1, localhost, *.localhost, 0.0.0.0, :: -> `loopback` (H1 hard refusal!)
//     * RFC1918, link-local, ULA, CGNAT, *.local -> `lan`
//     * Public host over plaintext `http://` -> refused fail-closed (`insecure_public_http`)
//     * Public host over `https://` -> `global`
// - Decide-Once cache: probes once on startup / invalidation / TTL expiry, never per read.

import { readFileSync } from 'node:fs';
import { realpathSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import net from 'node:net';

export const DEFAULT_SHARE_TRANSPORTS = JSON.parse(
  readFileSync(new URL('../read-data/share-transports.json', import.meta.url), 'utf8'),
);

function parseIpv4Octets(host) {
  const parts = host.split('.');
  if (parts.length !== 4) return null;
  const nums = [];
  for (const p of parts) {
    if (!/^\d{1,3}$/.test(p)) return null;
    const n = Number(p);
    if (!Number.isInteger(n) || n < 0 || n > 255) return null;
    nums.push(n);
  }
  return nums;
}

function classifyIpv4(octets) {
  const [a, b] = octets;
  // 127.0.0.0/8 (loopback) and 0.0.0.0/8 ("this host" / unspecified) -> loopback hard refusal
  if (a === 127 || a === 0) return 'loopback';
  // RFC1918: 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16
  if (a === 10) return 'lan';
  if (a === 172 && b >= 16 && b <= 31) return 'lan';
  if (a === 192 && b === 168) return 'lan';
  // Link-local: 169.254.0.0/16
  if (a === 169 && b === 254) return 'lan';
  // Shared address space / CGNAT (RFC 6598): 100.64.0.0/10
  if (a === 100 && b >= 64 && b <= 127) return 'lan';
  return 'public';
}

function expandIpv6(rawHost) {
  const h = rawHost.toLowerCase().replace(/^\[|\]$/g, '').split('%')[0];
  // Handle IPv4-mapped IPv6 like ::ffff:127.0.0.1 or ::ffff:7f00:1
  const v4MappedDotted = h.match(/^(?:::ffff:|0:0:0:0:0:ffff:)(\d+\.\d+\.\d+\.\d+)$/);
  if (v4MappedDotted) {
    const octets = parseIpv4Octets(v4MappedDotted[1]);
    if (octets) return { mappedV4: octets };
  }
  const v4MappedHex = h.match(/^(?:::ffff:|0:0:0:0:0:ffff:)([0-9a-f]{1,4}):([0-9a-f]{1,4})$/);
  if (v4MappedHex) {
    const hi = parseInt(v4MappedHex[1], 16);
    const lo = parseInt(v4MappedHex[2], 16);
    return { mappedV4: [(hi >> 8) & 0xff, hi & 0xff, (lo >> 8) & 0xff, lo & 0xff] };
  }
  if (!net.isIPv6(h)) return null;
  const sides = h.split('::');
  if (sides.length > 2) return null;
  const left = sides[0] ? sides[0].split(':') : [];
  const right = sides.length === 2 && sides[1] ? sides[1].split(':') : [];
  const missing = 8 - (left.length + right.length);
  if (missing < 0) return null;
  const groups = [...left, ...Array(missing).fill('0'), ...right].map((g) => parseInt(g || '0', 16));
  if (groups.length !== 8 || groups.some((n) => !Number.isInteger(n) || n < 0 || n > 0xffff)) return null;
  return { groups };
}

function classifyIpv6(rawHost) {
  const parsed = expandIpv6(rawHost);
  if (!parsed) return null;
  if (parsed.mappedV4) return classifyIpv4(parsed.mappedV4);
  const g = parsed.groups;
  const allZero = g.every((x) => x === 0);
  const isLoopback = g.slice(0, 7).every((x) => x === 0) && g[7] === 1;
  if (allZero || isLoopback) return 'loopback';
  // Unique Local Address fc00::/7 (fc00..fdff)
  if ((g[0] & 0xfe00) === 0xfc00) return 'lan';
  // Link-Local fe80::/10
  if ((g[0] & 0xffc0) === 0xfe80) return 'lan';
  return 'public';
}

/**
 * Fail-closed origin reachability classifier.
 * Always inspects the parsed URL host and scheme — even for user-supplied custom URLs.
 *
 * Returns:
 * {
 *   reach_scope: 'global' | 'lan' | 'loopback' | 'insecure_public_http' | 'invalid',
 *   allowed_for_remote: boolean,
 *   allow_default_copy_link: boolean,
 *   normalized_origin: string | null,
 *   hostname: string | null,
 *   protocol: string | null,
 *   reason: string
 * }
 */
export function classifyOriginReachScope(inputUrl) {
  if (typeof inputUrl !== 'string' || !inputUrl.trim()) {
    return {
      reach_scope: 'invalid',
      allowed_for_remote: false,
      allow_default_copy_link: false,
      normalized_origin: null,
      hostname: null,
      protocol: null,
      reason: 'EMPTY_ORIGIN_URL',
    };
  }

  let parsed;
  try {
    parsed = new URL(inputUrl.trim());
  } catch {
    return {
      reach_scope: 'invalid',
      allowed_for_remote: false,
      allow_default_copy_link: false,
      normalized_origin: null,
      hostname: null,
      protocol: null,
      reason: 'MALFORMED_ORIGIN_URL',
    };
  }

  const protocol = parsed.protocol.toLowerCase();
  if (protocol !== 'http:' && protocol !== 'https:') {
    return {
      reach_scope: 'invalid',
      allowed_for_remote: false,
      allow_default_copy_link: false,
      normalized_origin: null,
      hostname: parsed.hostname || null,
      protocol,
      reason: 'UNSUPPORTED_PROTOCOL',
    };
  }

  const rawHost = parsed.hostname.toLowerCase().replace(/\.+$/g, '');
  const unbracketed = rawHost.replace(/^\[|\]$/g, '');
  const normalizedOrigin = parsed.origin.replace(/\/+$/g, '');

  // Explicit loopback hostnames (H1 hard refusal)
  if (
    unbracketed === 'localhost' ||
    unbracketed.endsWith('.localhost') ||
    unbracketed === '0.0.0.0' ||
    unbracketed === '::' ||
    unbracketed === '::1'
  ) {
    return {
      reach_scope: 'loopback',
      allowed_for_remote: false,
      allow_default_copy_link: false,
      normalized_origin: normalizedOrigin,
      hostname: unbracketed,
      protocol,
      reason: 'LOOPBACK_REFUSED_FOR_REMOTE',
    };
  }

  // IPv4 literal (WHATWG URL normalizes decimal/hex/octal IPv4 into dotted quad)
  const v4 = parseIpv4Octets(unbracketed);
  if (v4) {
    const cls = classifyIpv4(v4);
    if (cls === 'loopback') {
      return {
        reach_scope: 'loopback',
        allowed_for_remote: false,
        allow_default_copy_link: false,
        normalized_origin: normalizedOrigin,
        hostname: unbracketed,
        protocol,
        reason: 'LOOPBACK_REFUSED_FOR_REMOTE',
      };
    }
    if (cls === 'lan') {
      return {
        reach_scope: 'lan',
        allowed_for_remote: false,
        allow_default_copy_link: true,
        normalized_origin: normalizedOrigin,
        hostname: unbracketed,
        protocol,
        reason: 'LAN_ONLY_ORIGIN',
      };
    }
    if (protocol !== 'https:') {
      return {
        reach_scope: 'insecure_public_http',
        allowed_for_remote: false,
        allow_default_copy_link: false,
        normalized_origin: normalizedOrigin,
        hostname: unbracketed,
        protocol,
        reason: 'PUBLIC_HTTP_TLS_REQUIRED',
      };
    }
    return {
      reach_scope: 'global',
      allowed_for_remote: true,
      allow_default_copy_link: true,
      normalized_origin: normalizedOrigin,
      hostname: unbracketed,
      protocol,
      reason: 'PUBLIC_HTTPS_ORIGIN',
    };
  }

  // IPv6 literal
  if (unbracketed.includes(':')) {
    const cls = classifyIpv6(unbracketed);
    if (cls === 'loopback') {
      return {
        reach_scope: 'loopback',
        allowed_for_remote: false,
        allow_default_copy_link: false,
        normalized_origin: normalizedOrigin,
        hostname: unbracketed,
        protocol,
        reason: 'LOOPBACK_REFUSED_FOR_REMOTE',
      };
    }
    if (cls === 'lan') {
      return {
        reach_scope: 'lan',
        allowed_for_remote: false,
        allow_default_copy_link: true,
        normalized_origin: normalizedOrigin,
        hostname: unbracketed,
        protocol,
        reason: 'LAN_ONLY_ORIGIN',
      };
    }
    if (cls === 'public') {
      if (protocol !== 'https:') {
        return {
          reach_scope: 'insecure_public_http',
          allowed_for_remote: false,
          allow_default_copy_link: false,
          normalized_origin: normalizedOrigin,
          hostname: unbracketed,
          protocol,
          reason: 'PUBLIC_HTTP_TLS_REQUIRED',
        };
      }
      return {
        reach_scope: 'global',
        allowed_for_remote: true,
        allow_default_copy_link: true,
        normalized_origin: normalizedOrigin,
        hostname: unbracketed,
        protocol,
        reason: 'PUBLIC_HTTPS_ORIGIN',
      };
    }
    return {
      reach_scope: 'invalid',
      allowed_for_remote: false,
      allow_default_copy_link: false,
      normalized_origin: null,
      hostname: unbracketed,
      protocol,
      reason: 'INVALID_IPV6_HOST',
    };
  }

  // Local / mDNS / single-label hostnames -> LAN only
  if (
    unbracketed.endsWith('.local') ||
    unbracketed.endsWith('.lan') ||
    unbracketed.endsWith('.internal') ||
    unbracketed.endsWith('.home.arpa') ||
    !unbracketed.includes('.')
  ) {
    return {
      reach_scope: 'lan',
      allowed_for_remote: false,
      allow_default_copy_link: true,
      normalized_origin: normalizedOrigin,
      hostname: unbracketed,
      protocol,
      reason: 'LAN_LOCAL_HOSTNAME',
    };
  }

  // Public DNS hostname: MUST use https:// (Secure Context required for WebCrypto + RTCRtpScriptTransform)
  if (protocol !== 'https:') {
    return {
      reach_scope: 'insecure_public_http',
      allowed_for_remote: false,
      allow_default_copy_link: false,
      normalized_origin: normalizedOrigin,
      hostname: unbracketed,
      protocol,
      reason: 'PUBLIC_HTTP_TLS_REQUIRED',
    };
  }

  return {
    reach_scope: 'global',
    allowed_for_remote: true,
    allow_default_copy_link: true,
    normalized_origin: normalizedOrigin,
    hostname: unbracketed,
    protocol,
    reason: 'PUBLIC_HTTPS_ORIGIN',
  };
}

/**
 * Default HTTP `/healthz` probe. Refuses redirects (e.g. 302 -> /sign-in trap!).
 */
export async function defaultHealthProbe(origin, { healthPath = '/healthz', timeoutMs = 1800, fetchImpl = fetch } = {}) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  const start = Date.now();
  try {
    const target = `${String(origin).replace(/\/+$/g, '')}${healthPath}`;
    const res = await fetchImpl(target, {
      method: 'GET',
      redirect: 'manual',
      headers: { accept: 'application/json' },
      signal: controller.signal,
    });
    const latency_ms = Date.now() - start;
    if (res.status !== 200) {
      return { ok: false, status: res.status, latency_ms, reason: `HTTP_${res.status}` };
    }
    let body = null;
    try {
      body = await res.json();
    } catch {
      return { ok: false, status: res.status, latency_ms, reason: 'INVALID_HEALTHZ_JSON' };
    }
    if (!body || body.ok !== true) {
      return { ok: false, status: res.status, latency_ms, reason: 'HEALTHZ_NOT_OK' };
    }
    return { ok: true, status: 200, latency_ms, body };
  } catch (err) {
    return {
      ok: false,
      status: 0,
      latency_ms: Date.now() - start,
      reason: err?.name === 'AbortError' ? 'PROBE_TIMEOUT' : (err?.code || err?.message || 'PROBE_ERROR'),
    };
  } finally {
    clearTimeout(timer);
  }
}

/**
 * Decide-Once Global Reachability Ladder.
 * Loads open DATA routes (`share-transports.json`), classifies origins fail-closed,
 * races global routes in parallel once, caches the verdict until TTL expiry or explicit
 * invalidation (`network_change`, `wake_from_sleep`, `route_failure`, `manual_retry`).
 */
export class ReachabilityLadder {
  constructor({
    config = DEFAULT_SHARE_TRANSPORTS,
    env = process.env,
    probeFn = defaultHealthProbe,
    nowFn = () => Date.now(),
  } = {}) {
    this.config = config;
    this.env = env;
    this.probeFn = probeFn;
    this.nowFn = nowFn;
    this._cache = null;
    this._cacheKey = null;
    this.totalProbesExecuted = 0;
  }

  invalidate(reason = 'manual_retry') {
    this._cache = null;
    this._cacheKey = null;
    this._lastInvalidation = { reason, at: this.nowFn() };
  }

  getRoutes({ includeDisabled = false, includePromotionOnly = false } = {}) {
    const routes = Array.isArray(this.config?.routes) ? this.config.routes : [];
    return routes
      .filter((r) => r && typeof r.id === 'string')
      .filter((r) => includeDisabled || r.enabled !== false)
      .filter((r) => includePromotionOnly || r.auto_select_only_on_promotion !== true)
      .slice()
      .sort((a, b) => Number(a.priority ?? 999) - Number(b.priority ?? 999));
  }

  _resolveRouteOrigin(route, { customOrigin = null, lanOrigin = null, loopbackOrigin = null } = {}) {
    if (route.user_editable_origin && customOrigin) return customOrigin;
    if (route.reach_scope === 'lan' && lanOrigin) return lanOrigin;
    if (route.reach_scope === 'loopback' && loopbackOrigin) return loopbackOrigin;
    if (Array.isArray(route.origin_envs) && this.env) {
      for (const key of route.origin_envs) {
        if (typeof this.env[key] === 'string' && this.env[key].trim()) {
          return this.env[key].trim();
        }
      }
    }
    if (route.origin_env && this.env && typeof this.env[route.origin_env] === 'string' && this.env[route.origin_env].trim()) {
      return this.env[route.origin_env].trim();
    }
    return route.origin || null;
  }

  _scopeMeta(scopeId) {
    const scopes = this.config?.reach_scopes || {};
    return scopes[scopeId] || scopes.loopback || {
      id: scopeId,
      label: scopeId,
      plain_status: 'This Mac only — connect internet relay to share remotely',
      allow_default_copy_link: false,
      primary_action: 'Retry internet connection',
    };
  }

  async resolve({
    force = false,
    customOrigin = null,
    preferredRouteId = null,
    lanOrigin = null,
    loopbackOrigin = null,
    nowMs = null,
  } = {}) {
    const now = typeof nowMs === 'number' ? nowMs : this.nowFn();
    const policy = this.config?.probe_policy || {};
    const ttlMs = Number(policy.decide_once_cache_ttl_ms ?? 300000);
    const timeoutMs = Number(policy.probe_timeout_ms ?? 1800);
    const healthPath = String(policy.health_path || '/healthz');

    const cacheKey = JSON.stringify({
      customOrigin: customOrigin || null,
      preferredRouteId: preferredRouteId || null,
      lanOrigin: lanOrigin || null,
      loopbackOrigin: loopbackOrigin || null,
    });

    if (
      !force &&
      this._cache &&
      this._cacheKey === cacheKey &&
      now < this._cache.expires_at
    ) {
      return {
        ...this._cache,
        from_cache: true,
      };
    }

    const candidates = this.getRoutes({ includeDisabled: false, includePromotionOnly: false });
    const ordered = preferredRouteId
      ? [
          ...candidates.filter((r) => r.id === preferredRouteId),
          ...candidates.filter((r) => r.id !== preferredRouteId),
        ]
      : candidates;

    const evaluated = ordered.map((route) => {
      const rawOrigin = this._resolveRouteOrigin(route, { customOrigin, lanOrigin, loopbackOrigin });
      const classification = rawOrigin
        ? classifyOriginReachScope(rawOrigin)
        : {
            reach_scope: route.reach_scope === 'loopback' ? 'loopback' : 'unconfigured',
            allowed_for_remote: false,
            allow_default_copy_link: false,
            normalized_origin: null,
            hostname: null,
            protocol: null,
            reason: 'NO_ORIGIN_CONFIGURED',
          };
      // Fail-closed override: effective reach_scope can NEVER be promoted above the classified origin
      const effectiveScope = classification.reach_scope;
      return {
        route,
        rawOrigin,
        classification,
        effectiveScope,
      };
    });

    const probeResults = new Map();
    const runProbe = async (item) => {
      this.totalProbesExecuted += 1;
      const res = await this.probeFn(item.classification.normalized_origin, {
        healthPath,
        timeoutMs,
        route: item.route,
      });
      probeResults.set(item.route.id, res);
      return { item, res };
    };

    // 1. Race all configured global HTTPS candidates in parallel (Decide-Once)
    const globalCandidates = evaluated.filter(
      (item) => item.effectiveScope === 'global' && item.classification.normalized_origin,
    );

    let winner = null;
    if (globalCandidates.length > 0) {
      const globalOutcomes = policy.parallel_global_race !== false
        ? await Promise.all(globalCandidates.map((item) => runProbe(item)))
        : await (async () => {
            const arr = [];
            for (const item of globalCandidates) {
              const out = await runProbe(item);
              arr.push(out);
              if (out.res.ok) break;
            }
            return arr;
          })();
      // Respect ordered priority (preferredRouteId first, then ascending priority)
      for (const out of globalOutcomes) {
        if (out.res.ok) {
          winner = { ...out.item, probe: out.res };
          break;
        }
      }
    }

    // 2. If no global route answered, check LAN routes (never claiming global reachability)
    if (!winner) {
      const lanCandidates = evaluated.filter(
        (item) => item.effectiveScope === 'lan' && item.classification.normalized_origin,
      );
      for (const item of lanCandidates) {
        const out = await runProbe(item);
        if (out.res.ok) {
          winner = { ...out.item, probe: out.res };
          break;
        }
      }
    }

    // 3. Final fallback: Loopback hard refusal (Gate H1)
    if (!winner) {
      const loopbackItem =
        evaluated.find((item) => item.effectiveScope === 'loopback') ||
        evaluated.find((item) => item.route.id === 'loopback_this_mac_only') ||
        {
          route: {
            id: 'loopback_this_mac_only',
            priority: 99,
            reach_scope: 'loopback',
            kind: 'loopback_only',
            label: 'This Mac only',
            ice_profile: 'lan_host_only_ice',
          },
          classification: {
            reach_scope: 'loopback',
            allowed_for_remote: false,
            allow_default_copy_link: false,
            normalized_origin: loopbackOrigin || null,
            reason: 'LOOPBACK_REFUSED_FOR_REMOTE',
          },
          effectiveScope: 'loopback',
        };
      winner = {
        ...loopbackItem,
        effectiveScope: 'loopback',
        probe: { ok: false, reason: 'NO_REMOTE_ROUTE_REACHABLE' },
      };
    }

    const scopeMeta = this._scopeMeta(winner.effectiveScope);
    const allowDefaultCopy =
      winner.effectiveScope === 'loopback'
        ? false
        : winner.route.allow_default_copy_link === false
          ? false
          : Boolean(scopeMeta.allow_default_copy_link && winner.classification.allow_default_copy_link);

    const iceProfile = this.config?.ice_server_profiles?.[winner.route.ice_profile] || null;

    const availableRoutes = evaluated.map((item) => ({
      id: item.route.id,
      label: item.route.label || item.route.id,
      description: item.route.description || '',
      kind: item.route.kind || 'custom',
      priority: Number(item.route.priority ?? 999),
      configured_reach_scope: item.route.reach_scope || 'global',
      effective_reach_scope: item.effectiveScope,
      origin: item.classification.normalized_origin,
      user_editable_origin: Boolean(item.route.user_editable_origin),
      default_visible: Boolean(item.route.default_visible),
      probe: probeResults.get(item.route.id) || null,
    }));

    const verdict = {
      schema: this.config?.schema || 'trillion.share-transports.v1',
      route_id: winner.route.id,
      route_label: winner.route.label || winner.route.id,
      route_kind: winner.route.kind || 'custom',
      origin: winner.classification.normalized_origin,
      reach_scope: winner.effectiveScope,
      allowed_for_remote: winner.effectiveScope === 'global',
      allow_default_copy_link: allowDefaultCopy,
      plain_status: scopeMeta.plain_status,
      primary_action: scopeMeta.primary_action,
      secondary_action: scopeMeta.secondary_action || scopeMeta.secondary_opt_in_action || null,
      ice_profile_id: winner.route.ice_profile || null,
      ice_profile: iceProfile,
      decided_at: now,
      expires_at: now + ttlMs,
      from_cache: false,
      probe: winner.probe,
      available_routes: availableRoutes,
    };

    this._cache = verdict;
    this._cacheKey = cacheKey;
    return verdict;
  }
}

export async function runCLI(argv = process.argv.slice(2)) {
  const arg = (flag, fallback = null) => {
    const idx = argv.indexOf(flag);
    return idx >= 0 && idx + 1 < argv.length ? argv[idx + 1] : fallback;
  };
  const customOrigin = arg('--custom-origin', null);
  const preferredRouteId = arg('--route-id', null);
  const lanOrigin = arg('--lan-origin', null);
  const loopbackOrigin = arg('--loopback-origin', null);
  const classifyOnly = arg('--classify', null);

  if (classifyOnly) {
    process.stdout.write(`${JSON.stringify(classifyOriginReachScope(classifyOnly), null, 2)}\n`);
    return;
  }

  const ladder = new ReachabilityLadder();
  const verdict = await ladder.resolve({
    force: true,
    customOrigin,
    preferredRouteId,
    lanOrigin,
    loopbackOrigin,
  });
  process.stdout.write(`${JSON.stringify(verdict, null, 2)}\n`);
}

if (process.argv[1] && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  await runCLI();
}
