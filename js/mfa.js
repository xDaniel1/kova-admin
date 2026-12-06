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
 *  'enrol'     the database requires two-factor and the account has none yet */
export function gateFor(status, aal) {
  if (aal && aal.currentLevel !== 'aal2' && aal.nextLevel === 'aal2') return 'challenge';
  if (status && status.required && status.aal !== 'aal2') return 'enrol';
  return 'none';
}
