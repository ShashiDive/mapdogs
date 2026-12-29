// Google Maps links pasted by contributors and reviewers (FR-57, FR-58).

// The same addresses the server accepts: maps.app.goo.gl, maps.google.com,
// google.com/maps and www.google.com/maps.
const MAPS = /^https?:\/\/(maps\.app\.goo\.gl\/|maps\.google\.com([/?#]|$)|(www\.)?google\.com\/maps([/?#]|$))/i;
const ANY_URL = /https?:\/\/[^\s<>"']+/i;

// The first web address in some pasted text ("Dropped pin https://…").
export function findLink(text) {
  const m = ANY_URL.exec(String(text || ''));
  return m ? m[0].replace(/[).,;]+$/, '') : '';
}

export function isMapsLink(url) {
  return MAPS.test(url || '');
}

// Asks our own server function where the link points (NFR-27).
// Resolves { lat, lng, precise } or throws an Error with .code
// 'not_google', 'no_location', 'far_away' (not near Pune) or 'network'.
export async function resolveLink(url) {
  let res;
  try {
    res = await fetch(`/api/maps-link?url=${encodeURIComponent(url)}`, { headers: { Accept: 'application/json' } });
  } catch (_) {
    const e = new Error('network');
    e.code = 'network';
    throw e;
  }
  let body = null;
  try { body = await res.json(); } catch (_) { /* not JSON */ }
  if (res.ok && body && Number.isFinite(body.lat) && Number.isFinite(body.lng)) return body;
  const e = new Error((body && body.error) || 'no_location');
  e.code = body && ['not_google', 'far_away'].includes(body.error) ? body.error
    : res.status >= 500 || !body ? 'network' : 'no_location';
  throw e;
}
