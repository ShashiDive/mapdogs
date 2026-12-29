// Mapdogs: works out the spot in a Google Maps link (location step, part 2).
// Runs on Vercel as a serverless function at /api/maps-link?url=...
//
// Rules:
// - Only these addresses are accepted or followed: maps.app.goo.gl,
//   maps.google.com, google.com/maps and www.google.com/maps. The host is
//   checked again on every redirect, with a time limit and a redirect limit.
// - Coordinates come from !3d<lat>!4d<lng> or q=<lat>,<lng> in the address.
// - Otherwise a Plus Code in q (such as HQCP+C4M) is decoded with Google's
//   Open Location Code library, using Pune (18.5204, 73.8567) as reference.
// - Coordinates are never worked out from ftid, and the Google Maps page
//   itself is never read: Google centres that page on whoever asks.

const { OpenLocationCode } = require('./_lib/openlocationcode.js');

const olc = new OpenLocationCode();
const PUNE = { lat: 18.5204, lng: 73.8567 };
const MAX_REDIRECTS = 5;
const TIMEOUT_MS = 5000;

function allowed(u) {
  if (!u || u.protocol !== 'https:') return false;
  if (u.username || u.password || (u.port && u.port !== '443')) return false;
  const host = u.hostname.toLowerCase();
  if (host === 'maps.app.goo.gl' || host === 'maps.google.com') return true;
  if (host === 'google.com' || host === 'www.google.com') {
    return u.pathname === '/maps' || u.pathname.startsWith('/maps/');
  }
  return false;
}

function toUrl(s, base) {
  try {
    const u = new URL(s, base);
    if (u.protocol === 'http:') u.protocol = 'https:';
    return u;
  } catch (_) {
    return null;
  }
}

function valid(lat, lng) {
  return Number.isFinite(lat) && Number.isFinite(lng) && Math.abs(lat) <= 90 && Math.abs(lng) <= 180 &&
    !(lat === 0 && lng === 0);
}

const PAIR = /^\s*(?:loc:)?\s*(-?\d{1,3}\.\d+)\s*,\s*(-?\d{1,3}\.\d+)/;

function decodeOnce(s) {
  try { return decodeURIComponent(s); } catch (_) { return s; }
}

// The q value exactly as written, so the "+" inside a Plus Code is kept
// (searchParams would turn it into a space).
function rawParam(u, key) {
  const m = new RegExp(`[?&]${key}=([^&#]*)`).exec(u.search);
  return m ? m[1] : null;
}

// A Plus Code at the start of q, e.g. "HQCP+C4M+Willows+East+Gate,..."
function plusCode(rawQ) {
  if (!rawQ) return null;
  const q = rawQ.replace(/%2B/gi, '+').replace(/%20/g, ' ');
  const m = /^([23456789CFGHJMPQRVWX]{2,8}\+[23456789CFGHJMPQRVWX]{0,7})(?=$|[+\s,]|%2C)/i.exec(q);
  if (!m) return null;
  const code = m[1].toUpperCase();
  if (!olc.isValid(code)) return null;
  const full = olc.isShort(code) ? olc.recoverNearest(code, PUNE.lat, PUNE.lng) : code;
  if (!olc.isFull(full)) return null;
  const area = olc.decode(full);
  return { lat: area.latitudeCenter, lng: area.longitudeCenter, how: 'plus_code' };
}

// Coordinates written into a Google Maps address, or null.
function coordsFromUrl(u) {
  if (!u) return null;

  // The place's own marker.
  const m = /!3d(-?\d+(?:\.\d+)?)!4d(-?\d+(?:\.\d+)?)/.exec(decodeOnce(u.href));
  if (m && valid(+m[1], +m[2])) return { lat: +m[1], lng: +m[2], how: 'marker' };

  // q=18.5,73.8 (and query=, used by some share links)
  for (const key of ['q', 'query']) {
    const p = PAIR.exec(u.searchParams.get(key) || '');
    if (p && valid(+p[1], +p[2])) return { lat: +p[1], lng: +p[2], how: key };
  }

  // /maps/search/18.5,73.8 : the same coordinates, written in the path.
  const path = /^\/maps\/search\/([^/]+)/.exec(u.pathname);
  const sp = path && PAIR.exec(decodeOnce(path[1]).replace(/\+/g, ' '));
  if (sp && valid(+sp[1], +sp[2])) return { lat: +sp[1], lng: +sp[2], how: 'search' };

  // A Plus Code in q.
  const plus = plusCode(rawParam(u, 'q'));
  if (plus && valid(plus.lat, plus.lng)) return plus;
  return null;
}

async function fetchOnce(u) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), TIMEOUT_MS);
  try {
    return await fetch(u.href, { redirect: 'manual', signal: ctrl.signal, headers: { Accept: 'text/html' } });
  } finally {
    clearTimeout(timer);
  }
}

// Follows redirects (allowed hosts only) until an address carries coordinates.
async function resolve(start, hops) {
  let u = start;
  for (let hop = 0; hop <= MAX_REDIRECTS; hop++) {
    const found = coordsFromUrl(u);
    if (found) {
      hops.push({ url: u.href.slice(0, 300), found: found.how });
      return found;
    }
    if (hop === MAX_REDIRECTS) break;
    const res = await fetchOnce(u);
    hops.push({ url: u.href.slice(0, 300), status: res.status });
    if (res.status < 300 || res.status >= 400) break;
    const next = toUrl(res.headers.get('location') || '', u);
    if (!next || !allowed(next)) {
      hops.push({ url: String(res.headers.get('location') || '').slice(0, 300), refused: true });
      return { error: 'not_google' };
    }
    u = next;
  }
  return { error: 'no_location' };
}

function send(res, status, body, cache) {
  res.statusCode = status;
  res.setHeader('Content-Type', 'application/json; charset=utf-8');
  res.setHeader('Cache-Control', cache ? 'public, s-maxage=86400, max-age=0' : 'no-store');
  res.setHeader('X-Content-Type-Options', 'nosniff');
  res.end(JSON.stringify(body));
}

async function handler(req, res) {
  if (req.method !== 'GET') return send(res, 405, { error: 'method' });
  const params = new URL(req.url || '/', 'https://x.invalid').searchParams;
  const raw = req.query && typeof req.query.url === 'string' ? req.query.url : params.get('url');
  const debug = (req.query && req.query.debug === '1') || params.get('debug') === '1';
  if (!raw || raw.length > 600) return send(res, 400, { error: 'not_google' });
  const u = toUrl(raw.trim());
  if (!u || !allowed(u)) return send(res, 400, { error: 'not_google' });

  // ?debug=1 also lists the addresses followed. Failures go to Vercel's logs.
  const hops = [];
  try {
    const out = await resolve(u, hops);
    if (out.error) {
      console.log('maps-link failed', out.error, JSON.stringify(hops));
      return send(res, out.error === 'not_google' ? 400 : 422, debug ? { ...out, hops } : out);
    }
    const body = { lat: Math.round(out.lat * 1e6) / 1e6, lng: Math.round(out.lng * 1e6) / 1e6, how: out.how };
    return send(res, 200, debug ? { ...body, hops } : body, !debug);
  } catch (e) {
    console.log('maps-link error', String(e), JSON.stringify(hops));
    return send(res, 502, debug ? { error: 'fetch_failed', detail: String(e).slice(0, 200), hops } : { error: 'fetch_failed' });
  }
}

module.exports = handler;
module.exports.coordsFromUrl = coordsFromUrl;
module.exports.allowed = allowed;
module.exports.toUrl = toUrl;
