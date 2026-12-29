// Mapdogs: works out the spot in a Google Maps link (FR-58, NFR-27).
// Runs on Vercel as a serverless function at /api/maps-link?url=...
// Short links (maps.app.goo.gl) are followed to the full Google Maps
// address. Only Google Maps addresses are ever fetched, so this can't be
// used to reach other websites.

const MAX_HOPS = 6;
const TIMEOUT_MS = 5000;
const MAX_HTML = 600000;

// Hosts we accept and follow.
function isGoogleHost(host) {
  return /^(maps\.app\.goo\.gl|goo\.gl|consent\.google\.com|((www|maps)\.)?google\.(com|co\.in|[a-z]{2,3}(\.[a-z]{2})?))$/i.test(host);
}

function allowed(u) {
  if (!u || (u.protocol !== 'https:' && u.protocol !== 'http:')) return false;
  if (u.username || u.password || (u.port && u.port !== '443' && u.port !== '80')) return false;
  const host = u.hostname.toLowerCase();
  if (!isGoogleHost(host)) return false;
  if (host === 'goo.gl') return u.pathname.startsWith('/maps');
  if (host === 'maps.app.goo.gl' || host === 'consent.google.com') return true;
  if (host.startsWith('maps.')) return true;
  return u.pathname === '/maps' || u.pathname.startsWith('/maps/');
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

const NUM = '(-?\\d{1,3}(?:\\.\\d+)?)';
const DEC = '(-?\\d{1,3}\\.\\d+)';
const PAIR = new RegExp(`^\\s*(?:loc:)?\\s*${DEC}\\s*,\\s*${DEC}`);

function valid(lat, lng) {
  return Number.isFinite(lat) && Number.isFinite(lng) && Math.abs(lat) <= 90 && Math.abs(lng) <= 180 &&
    !(lat === 0 && lng === 0);
}

function pair(s) {
  const m = PAIR.exec(s || '');
  if (!m) return null;
  const lat = parseFloat(m[1]);
  const lng = parseFloat(m[2]);
  return valid(lat, lng) ? { lat, lng } : null;
}

// 18°33'45.6"N 73°47'12.3"E
function dms(s) {
  const m = /(\d{1,2})°\s*(\d{1,2})['′]\s*(\d{1,2}(?:\.\d+)?)["″]?\s*([NS])[\s,+]*(\d{1,3})°\s*(\d{1,2})['′]\s*(\d{1,2}(?:\.\d+)?)["″]?\s*([EW])/i.exec(s || '');
  if (!m) return null;
  let lat = +m[1] + m[2] / 60 + m[3] / 3600;
  let lng = +m[5] + m[6] / 60 + m[7] / 3600;
  if (/s/i.test(m[4])) lat = -lat;
  if (/w/i.test(m[8])) lng = -lng;
  return valid(lat, lng) ? { lat, lng } : null;
}

function decode(s) {
  let out = String(s || '');
  for (let i = 0; i < 2; i++) {
    try { out = decodeURIComponent(out.replace(/\+/g, ' ')); } catch (_) { break; }
  }
  return out;
}

// Coordinates written into a Google Maps address, best first.
function coordsFromUrl(u) {
  if (!u) return null;
  if (u.hostname === 'consent.google.com') {
    const next = toUrl(u.searchParams.get('continue') || '');
    return next && allowed(next) ? coordsFromUrl(next) : null;
  }
  const full = decode(u.href);

  // The place's own marker.
  let m = /!3d(-?\d+(?:\.\d+)?)!4d(-?\d+(?:\.\d+)?)/.exec(full);
  if (m && valid(+m[1], +m[2])) return { lat: +m[1], lng: +m[2], precise: true };

  // ?q=18.5,73.8  ?query=  ?ll=  ?destination=
  for (const key of ['q', 'query', 'll', 'destination', 'daddr', 'center', 'sll']) {
    const v = u.searchParams.get(key);
    const p = pair(v) || dms(v);
    if (p) return { ...p, precise: key !== 'center' && key !== 'sll' };
  }

  // /maps/search/18.5,73.8  /maps/place/18°33'..."N...  /maps/dir//18.5,73.8
  const path = decode(u.pathname);
  m = /\/maps\/(?:search|place|dir)\/+([^/@]+)/.exec(path);
  if (m) {
    const p = pair(m[1]) || dms(m[1]);
    if (p) return { ...p, precise: true };
  }

  // The map's centre: close, but not exact.
  m = /@(-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?)/.exec(full);
  if (m && valid(+m[1], +m[2])) return { lat: +m[1], lng: +m[2], precise: false };
  return null;
}

// Last resort: the coordinates inside the Google Maps page itself.
// Place links shared from iPhones carry the place's name, not its
// coordinates (?q=Name&ftid=...), so the coordinates come from the page.
function coordsFromHtml(html) {
  const patterns = [
    ['marker', /!3d(-?\d+\.\d+)!4d(-?\d+\.\d+)/, true],
    ['markers', /markers=(-?\d+\.\d+)(?:%2C|,)(-?\d+\.\d+)/, true],
    ['center', /center=(-?\d+\.\d+)(?:%2C|%2c|,)(-?\d+\.\d+)/, false],
    ['ll', /[?&;]ll=(-?\d+\.\d+)(?:%2C|,)(-?\d+\.\d+)/, false],
    ['at', /\/@(-?\d+\.\d+),(-?\d+\.\d+),\d+(?:\.\d+)?z/, false],
    ['nullnull', /\[null,null,(-?\d+\.\d+),(-?\d+\.\d+)\]/, true],
  ];
  for (const [name, re, precise] of patterns) {
    const m = re.exec(html);
    if (m && valid(+m[1], +m[2])) return { lat: +m[1], lng: +m[2], precise, how: name };
  }
  // window.APP_INITIALIZATION_STATE=[[[zoom,lng,lat] : the map's centre, longitude first.
  const m = /APP_INITIALIZATION_STATE=\[\[\[(-?\d+(?:\.\d+)?),(-?\d+\.\d+),(-?\d+\.\d+)\]/.exec(html);
  if (m && valid(+m[3], +m[2])) return { lat: +m[3], lng: +m[2], precise: false, how: 'appstate' };
  return null;
}

async function fetchOnce(u) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), TIMEOUT_MS);
  try {
    return await fetch(u.href, {
      redirect: 'manual',
      signal: ctrl.signal,
      headers: {
        'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36',
        'Accept-Language': 'en-IN,en;q=0.8',
        Accept: 'text/html,application/xhtml+xml',
      },
    });
  } finally {
    clearTimeout(timer);
  }
}

async function readSome(res) {
  if (!res.body || !res.body.getReader) return (await res.text()).slice(0, MAX_HTML);
  const reader = res.body.getReader();
  const chunks = [];
  let size = 0;
  while (size < MAX_HTML) {
    const { done, value } = await reader.read();
    if (done) break;
    chunks.push(Buffer.from(value));
    size += value.length;
  }
  try { await reader.cancel(); } catch (_) { /* ignore */ }
  return Buffer.concat(chunks).toString('utf8');
}

// Follows the link (Google hosts only) until it finds coordinates.
async function resolve(start, hops) {
  let u = start;
  for (let hop = 0; hop <= MAX_HOPS; hop++) {
    const found = coordsFromUrl(u);
    if (found) { hops.push({ url: u.href.slice(0, 300), found: 'in the address' }); return found; }
    if (hop === MAX_HOPS) break;
    const res = await fetchOnce(u);
    const type = res.headers.get('content-type') || '';
    hops.push({ url: u.href.slice(0, 300), status: res.status, type: type.slice(0, 40) });
    if (res.status >= 300 && res.status < 400) {
      const next = toUrl(res.headers.get('location') || '', u);
      if (!next || !allowed(next)) {
        hops.push({ url: String(res.headers.get('location') || '').slice(0, 300), refused: true });
        return { error: 'not_google' };
      }
      u = next;
      continue;
    }
    if (res.status === 200 && /text\/html/i.test(type)) {
      const html = await readSome(res);
      const found = coordsFromHtml(html);
      hops[hops.length - 1].html_chars = html.length;
      hops[hops.length - 1].found = found ? found.how : 'nothing';
      return found || { error: 'no_location' };
    }
    return { error: 'no_location' };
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
  let raw = req.query && typeof req.query.url === 'string' ? req.query.url : null;
  if (raw === null) {
    try { raw = new URL(req.url, 'https://x.invalid').searchParams.get('url'); } catch (_) { raw = null; }
  }
  if (!raw || raw.length > 600) return send(res, 400, { error: 'not_google' });
  const u = toUrl(raw.trim());
  if (!u || !allowed(u)) return send(res, 400, { error: 'not_google' });
  // ?debug=1 also shows the steps taken (Google addresses only), to help
  // fix links that can't be read. Failures are written to Vercel's logs.
  const debug = (req.query && req.query.debug === '1') || /[?&]debug=1\b/.test(req.url || '');
  const hops = [];
  try {
    const out = await resolve(u, hops);
    if (out.error) {
      console.log('maps-link failed', out.error, JSON.stringify(hops));
      return send(res, out.error === 'not_google' ? 400 : 422, debug ? { ...out, hops } : out);
    }
    const lat = Math.round(out.lat * 1e6) / 1e6;
    const lng = Math.round(out.lng * 1e6) / 1e6;
    return send(res, 200, debug ? { lat, lng, precise: !!out.precise, hops } : { lat, lng, precise: !!out.precise }, !debug);
  } catch (e) {
    console.log('maps-link error', String(e), JSON.stringify(hops));
    return send(res, 502, debug ? { error: 'fetch_failed', detail: String(e).slice(0, 200), hops } : { error: 'fetch_failed' });
  }
}

module.exports = handler;
module.exports.coordsFromUrl = coordsFromUrl;
module.exports.coordsFromHtml = coordsFromHtml;
module.exports.allowed = allowed;
module.exports.toUrl = toUrl;
