// Pure helpers for the sign-in callbacks. No DOM, so tests can import them under Node.
'use strict';

const AUTH_PARAMS = ['code', 'error', 'error_code', 'error_description', 'access_token', 'refresh_token', 'expires_in', 'expires_at',
  'token_type', 'provider_token', 'provider_refresh_token', 'type', 'token', 'token_hash'];

/** What a page load after a sign-in redirect carries: the PKCE code, or an error, plus the URL with those
 *  parameters removed (Tower's own #/route is kept). Errors arrive in the query (PKCE) or the hash (older links). */
export function readCallback(href) {
  const u = new URL(href);
  const hash = u.hash.replace(/^#/, '');
  const hashParams = /(^|&)(error|access_token)=/.test(hash) ? new URLSearchParams(hash) : null;
  const get = k => u.searchParams.get(k) ?? hashParams?.get(k) ?? null;
  const error = get('error') ? { code: get('error_code') || get('error'), message: get('error_description') || get('error') } : null;
  const code = u.searchParams.get('code');
  const clean = new URL(u.href);
  AUTH_PARAMS.forEach(k => clean.searchParams.delete(k));
  if (hashParams) clean.hash = '';
  const touched = clean.href !== u.href;
  return { code, error, touched, cleaned: clean.pathname + clean.search + clean.hash };
}

/** Friendly text for an auth error code from a redirect. */
export function callbackMessage(error) {
  if (!error) return null;
  if (/otp_expired|expired/i.test(error.code + ' ' + error.message)) return 'That sign-in link has expired or was already used. Request a new email.';
  if (/access_denied/i.test(error.code)) return 'Sign-in was cancelled or refused.';
  return 'Sign-in failed: ' + String(error.message).slice(0, 200);
}

/** What the user pasted into the "link or code" box. Returns one of:
 *  { kind: 'token_hash', tokenHash, type }  an email link (Supabase verify URL, or one built from {{ .TokenHash }})
 *  { kind: 'code', code }                    Tower's own callback URL with ?code= (same browser only)
 *  { kind: 'otp', token }                    a 6–8 digit code from the email
 *  null                                      anything else */
export function parsePastedSignIn(input) {
  const text = String(input || '').trim();
  if (/^\d{6,8}$/.test(text)) return { kind: 'otp', token: text };
  let u;
  try { u = new URL(text); } catch { return null; }
  if (u.protocol !== 'https:' && u.protocol !== 'http:') return null;
  const tokenHash = u.searchParams.get('token_hash') || u.searchParams.get('token');
  if (tokenHash) {
    const type = u.searchParams.get('type') || 'magiclink';
    return /^(magiclink|email|signup|invite|recovery|email_change)$/.test(type) ? { kind: 'token_hash', tokenHash, type } : null;
  }
  const code = u.searchParams.get('code');
  if (code) return { kind: 'code', code };
  return null;
}
