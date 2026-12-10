// Every call to Supabase lives here so pages stay about rendering. Permissions are enforced
// by RLS and the admin_* functions; this file only shapes requests.
'use strict';
import { escapeLike } from './util.js';

export const PAGE = 100;
export const RECORD_TYPES = ['user', 'feedback', 'report', 'venue', 'feed'];

let db = null;
export const client = () => db;
export function init(supabaseClient) { db = supabaseClient; }

export class NeedsUpgrade extends Error { constructor() { super('This page needs supabase/migrations/0003_notes_tags_audit.sql applied to the database.'); this.needsUpgrade = true; } }
const missingFunction = e => e && (e.code === 'PGRST202' || e.code === '42883' || e.code === '42P01' || /could not find the function|does not exist|schema cache/i.test(e.message || ''));
export const unwrap = result => { if (result.error) { if (missingFunction(result.error)) throw new NeedsUpgrade(); throw result.error; } return result.data; };
export const rpc = async (name, args) => unwrap(await db.rpc(name, args));

export const capabilities = { v3: false, usersPage: null };
export async function isAdmin() { return rpc('is_admin'); }

// ---- Security (migration 0027) ----------------------------------------------------------------
/** { listed, role, required, aal }, or null on a database without 0027. */
export async function mfaStatus() { try { return await rpc('admin_mfa_status'); } catch (e) { if (e.needsUpgrade) return null; throw e; } }
/** confirmed: factor ids of approvals made while two-factor was optional, which the owner confirmed by name. */
export const setRequireMfa = (enabled, confirmed = []) => rpc('admin_set_require_mfa', enabled && confirmed.length ? { enabled, confirmed_factors: confirmed } : { enabled });
export const requestIpSource = () => rpc('admin_request_ip_source');
export const setIpHeader = header => rpc('admin_set_ip_header', { header });
/** Every admin's verified authenticators with whether an owner approved them; [] on a database without them. */
export async function mfaFactors() { try { return await rpc('admin_mfa_factors'); } catch (e) { if (e.needsUpgrade) return []; throw e; } }
export const approveMfaFactor = factor => rpc('admin_approve_mfa_factor', { factor });
export const rejectMfaFactor = factor => rpc('admin_reject_mfa_factor', { factor });

// ---- Overview --------------------------------------------------------------------------------
export async function stats() {
  const s = await rpc('admin_stats');
  capabilities.v3 = Number(s?.schema_version) >= 3;
  return s;
}

// ---- Users -----------------------------------------------------------------------------------
export async function users(opts = {}) {
  if (capabilities.usersPage !== false) {
    try {
      const rows = await rpc('admin_users_page', { search: opts.search || null, filter: opts.filter || null, ascending: opts.sort === 'asc', page_size: PAGE, page_offset: opts.offset || 0 });
      capabilities.usersPage = true; return rows;
    } catch (e) { if (!e.needsUpgrade) throw e; capabilities.usersPage = false; }
  }
  return usersLegacy(opts);
}
async function usersLegacy({ search = '', sort = 'desc', filter = '', offset = 0 } = {}) {
  let q = db.rpc('admin_user_overview').order('last_sign_in_at', { ascending: sort === 'asc', nullsFirst: false }).order('user_id');
  if (search) q = capabilities.v3 ? q.or(`email.ilike.%${escapeLike(search)}%,display_name.ilike.%${escapeLike(search)}%`) : q.ilike('email', '%' + escapeLike(search) + '%');
  // is_admin and banned_until only exist in the v3 overview function.
  if (filter === 'admins' && capabilities.v3) q = q.eq('is_admin', true);
  if (filter === 'disabled' && capabilities.v3) q = q.gt('banned_until', new Date().toISOString());
  if (filter === 'sync') q = q.eq('has_sync', true);
  if (filter === 'reporters') q = q.gt('reports_count', 0);
  return unwrap(await q.range(offset, offset + PAGE - 1));
}
export const userDetail = id => rpc('admin_user_detail', { target: id });
export async function userSync(id) { return unwrap(await db.from('sync_snapshots').select('favorites,recents,updated_at').eq('user_id', id).maybeSingle()); }
export async function userReports(id) {
  try { return await rpc('admin_user_reports', { target: id, page_size: PAGE }); }
  catch (e) { if (!e.needsUpgrade) throw e; }
  return unwrap(await db.from('traffic_reports').select('*').eq('user_id', id).order('created_at', { ascending: false }).limit(PAGE));
}
export async function userFeedback(id) { return unwrap(await db.from('feedback').select(FEEDBACK_COLS).eq('user_id', id).order('created_at', { ascending: false }).limit(PAGE)); }
export const setBanned = (id, until) => rpc('admin_set_banned', { target: id, until_at: until });
export const deleteUser = id => rpc('admin_delete_user', { target: id });
export const grantAdmin = (id, role) => rpc('admin_grant', role ? { target: id, new_role: role } : { target: id });
export const revokeAdmin = id => rpc('admin_revoke', { target: id });
export const admins = () => rpc('admin_list');

let labelCache = new Map();
/** Forgets everything cached for the signed-in admin (labels carry e-mail addresses, masked or not by role).
 *  Called on every sign-in, sign-out and account switch; lookups still in flight then write into the old cache. */
export function clearCaches() { labelCache = new Map(); }
/** Email/display name for a set of user ids, cached for the session. */
export async function labels(ids) {
  const cache = labelCache;
  const want = [...new Set(ids.filter(Boolean))].filter(id => !cache.has(id));
  if (want.length) {
    try { (await rpc('admin_user_labels', { ids: want })).forEach(r => cache.set(r.user_id, r)); } catch (e) { if (!e.needsUpgrade) throw e; }
    want.forEach(id => { if (!cache.has(id)) cache.set(id, null); });
  }
  return id => cache.get(id) || null;
}
export const labelFor = id => labelCache.get(id) || null;

// ---- Feedback --------------------------------------------------------------------------------
// feedback.contact is personal data: since 0027 it is read through admin_feedback_contacts (masked for viewers),
// never with select=*. Before 0027 the same contacts come from the column directly.
const FEEDBACK_COLS = 'id,created_at,user_id,kind,message,diagnostics,screenshot_path,status,admin_note';
async function withContacts(rows) {
  const ids = rows.map(r => r.id);
  if (!ids.length) return rows;
  let found;
  try { found = await rpc('admin_feedback_contacts', { ids }); }
  catch (e) { if (!e.needsUpgrade) throw e; found = unwrap(await db.from('feedback').select('id,contact').in('id', ids)); }
  const byId = new Map((found || []).map(c => [c.id, c.contact]));
  return rows.map(r => ({ ...r, contact: byId.get(r.id) ?? null }));
}
export async function feedback({ kind = '', status = '', search = '', offset = 0 } = {}) {
  let q = db.from('feedback').select(FEEDBACK_COLS).order('created_at', { ascending: false }).order('id');
  if (kind) q = q.eq('kind', kind);
  if (status) q = q.eq('status', status);
  if (search) q = q.ilike('message', '%' + escapeLike(search) + '%');
  return withContacts(unwrap(await q.range(offset, offset + PAGE - 1)));
}
export async function feedbackOne(id) { const row = unwrap(await db.from('feedback').select(FEEDBACK_COLS).eq('id', id).maybeSingle()); return row ? (await withContacts([row]))[0] : null; }
export async function updateFeedback(id, patch) { return unwrap(await db.from('feedback').update(patch).eq('id', id).select(FEEDBACK_COLS).single()); }
export async function screenshotURL(path) { return unwrap(await db.storage.from('feedback-screenshots').createSignedUrl(path, 300)).signedUrl; }

// ---- Reports ---------------------------------------------------------------------------------
export async function reports({ days = 7, kind = '', offset = 0 } = {}) {
  let q = db.from('traffic_reports').select('*').gte('created_at', new Date(Date.now() - days * 86400000).toISOString()).order('created_at', { ascending: false }).order('id');
  if (kind) q = q.eq('kind', kind);
  return unwrap(await q.range(offset, offset + PAGE - 1));
}
export async function reportOne(id) { return unwrap(await db.from('traffic_reports').select('*').eq('id', id).maybeSingle()); }

// ---- Venues and feeds ------------------------------------------------------------------------
export async function venues() { return unwrap(await db.from('venues').select('*').order('short_name')); }
export async function venueOne(shortName) { return unwrap(await db.from('venues').select('*').eq('short_name', shortName).maybeSingle()); }
export async function insertVenue(v) { return unwrap(await db.from('venues').insert(v).select('*').single()); }
export async function updateVenue(shortName, patch) { return unwrap(await db.from('venues').update({ ...patch, updated_at: new Date().toISOString() }).eq('short_name', shortName).select('*').single()); }
export async function feeds() { return unwrap(await db.from('incident_feeds').select('*').order('state').order('url')); }
export async function feedOne(url) { return unwrap(await db.from('incident_feeds').select('*').eq('url', url).maybeSingle()); }
export async function insertFeed(f) { return unwrap(await db.from('incident_feeds').insert(f).select('*').single()); }
export async function updateFeed(url, patch) { return unwrap(await db.from('incident_feeds').update({ ...patch, updated_at: new Date().toISOString() }).eq('url', url).select('*').single()); }

// ---- Notes and tags --------------------------------------------------------------------------
export async function notes(type, id) { return unwrap(await db.from('admin_notes').select('*').eq('target_type', type).eq('target_id', id).order('created_at', { ascending: false })); }
export async function addNote(type, id, body, author) { return unwrap(await db.from('admin_notes').insert({ target_type: type, target_id: id, body, author }).select('*').single()); }
export async function editNote(noteId, body) { return unwrap(await db.from('admin_notes').update({ body }).eq('id', noteId).select('*').single()); }
export async function deleteNote(noteId) { return unwrap(await db.from('admin_notes').delete().eq('id', noteId).select('id')); }
export async function tags(type, id) { return unwrap(await db.from('admin_tags').select('*').eq('target_type', type).eq('target_id', id).order('tag')); }
export async function addTag(type, id, tag, author) { return unwrap(await db.from('admin_tags').insert({ target_type: type, target_id: id, tag, author }).select('*').single()); }
export async function removeTag(type, id, tag) { return unwrap(await db.from('admin_tags').delete().eq('target_type', type).eq('target_id', id).eq('tag', tag).select('tag')); }
export async function tagsFor(type, ids) {
  if (!ids.length) return {};
  const rows = unwrap(await db.from('admin_tags').select('target_id,tag').eq('target_type', type).in('target_id', ids));
  return rows.reduce((m, r) => ((m[r.target_id] ||= []).push(r.tag), m), {});
}
export async function recentNotes(limit = 8) { return unwrap(await db.from('admin_notes').select('*').order('created_at', { ascending: false }).limit(limit)); }
export async function auditFor(type, id) { return unwrap(await db.from('admin_audit_log').select('*').eq('target_type', type).eq('target_id', id).order('at', { ascending: false }).limit(PAGE)); }

// ---- Search and activity ---------------------------------------------------------------------
export const search = q => rpc('admin_search', { q });
export const activity = ({ before = null, kinds = null, size = 50 } = {}) => rpc('admin_activity', { before_at: before, page_size: size, kinds });

// ---- App controls (v4) ---------------------------------------------------------------------
export async function config() { return unwrap(await db.from('app_config').select('*').order('key')); }
export async function saveConfig(key, value) { return unwrap(await db.from('app_config').update({ value }).eq('key', key).select('*').single()); }

// ---- Moderation (v4) -----------------------------------------------------------------------
export async function deleteReport(id) { return unwrap(await db.from('traffic_reports').delete().eq('id', id)); }
export const deleteFeedback = row => bulkDeleteFeedback([row]);
export const signOutUser = id => rpc('admin_sign_out_user', { target: id });
export const purgeReports = days => rpc('admin_purge_reports', { older_than_days: days });
export const system = () => rpc('admin_system');

// ---- Roles, messages, digest (v5) ------------------------------------------------------------
export const whoami = () => rpc('admin_whoami');
export const setRole = (id, role) => rpc('admin_set_role', { target: id, new_role: role });
export const setDigest = enabled => rpc('admin_set_digest', { enabled });
export const digestRuns = () => rpc('admin_digest_runs');
export const digest = since => rpc('admin_digest', since ? { since } : {});
export const messages = () => rpc('admin_messages');
export async function sendMessage(m) { return unwrap(await db.from('app_messages').insert(m).select('id').single()); }
export async function updateMessage(id, patch) { return unwrap(await db.from('app_messages').update(patch).eq('id', id).select('id').single()); }
export async function deleteMessage(id) { return unwrap(await db.from('app_messages').delete().eq('id', id)); }
export async function bulkFeedback(ids, patch) { return unwrap(await db.from('feedback').update(patch).in('id', ids).select('id')); }
/** Deletes feedback, then the screenshots the database says belonged to it (since 0027 a screenshot can only be
 *  removed once no row points at it; any left behind are removed by the daily digest's cleanup).
 *  Returns { deleted, screenshotsLeft }. */
export async function bulkDeleteFeedback(rows) {
  const ids = rows.map(r => r.id);
  let shots;
  try { shots = await rpc('admin_delete_feedback', { ids }); }
  catch (e) {
    if (!e.needsUpgrade) throw e;
    // Before 0027: screenshots first, while the rows still say which they are.
    const old = rows.map(r => r.screenshot_path).filter(Boolean);
    if (old.length) { const r = await db.storage.from('feedback-screenshots').remove(old); if (r.error) throw r.error; }
    unwrap(await db.from('feedback').delete().in('id', ids));
    return { deleted: ids.length, screenshotsLeft: 0 };
  }
  let left = 0;
  if (shots?.length) { const r = await db.storage.from('feedback-screenshots').remove(shots); if (r.error) left = shots.length; }
  return { deleted: ids.length, screenshotsLeft: left };
}

// ---- Platform versions (v6) -----------------------------------------------------------------
export const versions = () => rpc('admin_versions');
export const platformUsers = () => rpc('admin_platform_users');
/** Distinct installs per weekday (0 = Sunday) and hour, in each device's local time (Eastern where unknown): [{ dow, hour, installs }] (migration 0028). */
export const usageHeatmap = (days = 28, platform = null) => rpc('admin_usage_heatmap', { days, platform: platform || null });
export const mapData = () => rpc('admin_map_data');
export const clientErrors = (days = 7, app = null, q = null) => rpc('admin_client_errors', { days, app, q });
export const clearErrorGroup = (app, message, ids) => rpc('admin_clear_error_group', { app, message, ids });
/** pending (hidden or held, oldest first, paged by offset) and flagged (still live). Older databases answer
 *  without arguments and with everything in flagged. */
export async function moderation(offset = 0) {
  try { return await rpc('admin_moderation', { pending_offset: offset, page_size: PAGE }); }
  catch (e) { if (!e.needsUpgrade) throw e; }
  return rpc('admin_moderation');
}
/** decision: 'remove' (confirm the flags, delete the report) or 'restore' (show it again, clear its flags). */
export const resolveFlaggedReport = (report, decision) => rpc('admin_resolve_flagged_report', { report, decision });
export const blockReporter = (target, reason) => rpc('admin_block_reporter', { target, reason });
export const unblockReporter = target => rpc('admin_unblock_reporter', { target });
export const speedAuthority = () => rpc('admin_speed_authority');
export const configReaders = () => rpc('admin_config_readers');
export const liveBuilds = () => rpc('admin_live_builds');
export const userByEmail = email => rpc('admin_user_by_email', { email });
export async function recentClients() { return unwrap(await db.from('app_clients').select('platform,app_version,build,channel,config_keys,last_seen').gte('last_seen', new Date(Date.now() - 30 * 864e5).toISOString()).order('last_seen', { ascending: false }).limit(5000)); }
export async function testBuilds() { return unwrap(await db.from('test_builds').select('*').order('created_at', { ascending: false })); }
export async function markTestBuild(platform, app_version, build, note) { return unwrap(await db.from('test_builds').insert({ platform, app_version, build, note })); }
export async function unmarkTestBuild(platform, app_version, build) { return unwrap(await db.from('test_builds').delete().eq('platform', platform).eq('app_version', app_version).eq('build', build)); }
export const coverage = (days = 30) => rpc('admin_coverage', { days });
export const speedLimitCounties = (refresh = false) => rpc('admin_speed_limit_counties', refresh ? { refresh: true } : {});
export const cameras = () => rpc('admin_cameras');
export const tileData = () => rpc('admin_tile_data');
// tiles.kovamaps.com sends no CORS header, so its status comes through the tower-tiles Edge Function.
export async function tileStatus(sample) {
  const q = sample && Number.isInteger(sample.x) && Number.isInteger(sample.y) ? `?x=${sample.x}&y=${sample.y}` : '';
  const { data, error } = await db.functions.invoke('tower-tiles' + q, { method: 'GET' });
  if (error) throw error;
  return data;
}
export async function setDataRegion(dataset, region, enabled) { return unwrap(await db.from('data_regions').update({ enabled }).eq('dataset', dataset).eq('region', region).select('*').single()); }
export async function userDevices(userId) { return unwrap(await db.from('app_clients').select('platform,app_version,build,os_version,first_seen,last_seen').eq('user_id', userId).order('last_seen', { ascending: false }).limit(20)); }
