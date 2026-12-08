// Two-factor (TOTP) for Tower admins, on Supabase Auth's MFA API. Used by the sign-in gate in app.js and
// by System → Security. The database decides whether a code is required (admin_mfa_status, migration 0027).
'use strict';
import { unwrap } from './api.js';

/** The account's TOTP factors: { verified: [...], pending: [...] }. */
export async function factors(db) {
  const data = unwrap(await db.auth.mfa.listFactors());
  const totp = (data.all || data.totp || []).filter(f => f.factor_type === 'totp');
  return { verified: totp.filter(f => f.status === 'verified'), pending: totp.filter(f => f.status !== 'verified') };
}

/** The factor to challenge first: one the database counts as approved (admin_mfa_status.approved_factors),
 *  else the first verified one. A new phone still waiting for approval is never the default when another
 *  factor would open Tower. */
export function pickChallengeFactor(verified, approvedIds) {
  const ok = new Set(Array.isArray(approvedIds) ? approvedIds : []);
  return (verified.find(f => ok.has(f.id)) || verified[0])?.id || null;
}

/** Current and next assurance level, e.g. { currentLevel: 'aal1', nextLevel: 'aal2' } once a factor is verified. */
export async function assurance(db) { return unwrap(await db.auth.mfa.getAuthenticatorAssuranceLevel()); }

/** Starts enrolment: drops half-finished factors first, then returns { id, qr, secret }. The QR code is an
 *  SVG data URL made by Supabase; it is only ever assigned to an <img>'s src. */
export async function startEnrol(db) {
  const { pending } = await factors(db);
  for (const f of pending) { try { unwrap(await db.auth.mfa.unenroll({ factorId: f.id })); } catch { /* best effort */ } }
  const data = unwrap(await db.auth.mfa.enroll({ factorType: 'totp', friendlyName: 'Kova Tower ' + new Date().toISOString().slice(0, 10) }));
  const qr = typeof data.totp?.qr_code === 'string' && data.totp.qr_code.startsWith('data:image/svg+xml') ? data.totp.qr_code : null;
  return { id: data.id, qr, secret: data.totp?.secret || '' };
}

/** Verifies a 6-digit code for a factor. Success upgrades the session to aal2 (Supabase fires MFA_CHALLENGE_VERIFIED). */
export async function verifyCode(db, factorId, code) {
  const c = String(code || '').replace(/\s+/g, '');
  if (!/^\d{6}$/.test(c)) throw new Error('Enter the 6-digit code from your authenticator app.');
  return unwrap(await db.auth.mfa.challengeAndVerify({ factorId, code: c }));
}

/** Removes a factor (Supabase requires an aal2 session to remove a verified one). */
export async function remove(db, factorId) { return unwrap(await db.auth.mfa.unenroll({ factorId })); }

/** What the sign-in gate must do for this session:
 *  'none'      no code needed
 *  'challenge' the account has a verified factor and this session has not used it yet
 *  'enrol'     the database requires two-factor and the account has none yet
 *  'approval'  the database requires two-factor and an authenticator on the account is not yet approved by
 *              an owner (a new admin, a new phone, or one nobody recognises); Tower stays closed until then */
export function gateFor(status, aal) {
  if (aal && aal.currentLevel !== 'aal2' && aal.nextLevel === 'aal2') return 'challenge';
  if (status && status.required && status.aal !== 'aal2') return 'enrol';
  if (status && status.required && status.approved === false) return 'approval';
  return 'none';
}

/** Clears a two-factor enrolment panel: QR code, secret key, typed code and the pending submit handler. Run on
 *  sign-out, on any account change and once enrolment finishes, so the seed never outlives the session that
 *  made it. els: { qr, secret, code, form, box } (any may be missing). */
export function wipeEnrolment(els) {
  const { qr, secret, code, form, box } = els || {};
  if (qr) { if (typeof qr.removeAttribute === 'function') qr.removeAttribute('src'); else qr.src = ''; qr.hidden = true; }
  if (secret) secret.textContent = '';
  if (code) code.value = '';
  if (form) form.onsubmit = null;
  if (box) box.hidden = true;
}

/** After a token refresh for the same account, whether Tower must run the whole sign-in gate again:
 *  the role changed (cached labels and pages were made for the old one) or admin access is gone (an error
 *  from admin_whoami with SQLSTATE 42501). Network trouble keeps the current state. */
export function mustReaccept(currentRole, who, error) {
  if (error) return error.code === '42501' || error.status === 401 || error.status === 403;
  return !who || who.role !== currentRole;
}
