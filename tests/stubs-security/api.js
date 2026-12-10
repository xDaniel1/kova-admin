// Stand-in for js/api.js in tests/pages-smoke.test.mjs. Every text field carries markup that must come out
// escaped; calls are recorded in `calls`.
export const EVIL = '"><img src=x onerror="window.__xss=1">';
export const calls = [];
const rec = (name, value) => (...args) => { calls.push([name, ...args]); return Promise.resolve(typeof value === 'function' ? value(...args) : value); };
export const PAGE = 100;
export const RECORD_TYPES = ['user', 'feedback', 'report', 'venue', 'feed'];
export const capabilities = { v3: true, usersPage: true };
export class NeedsUpgrade extends Error { constructor() { super('needs upgrade'); this.needsUpgrade = true; } }
export const unwrap = r => { if (r?.error) throw r.error; return r?.data; };
const U = '00000000-0000-0000-0000-0000000000b1', R = '44444444-4444-4444-4444-444444444444', F = '55555555-5555-5555-5555-555555555555';
export const mfaState = { factors: [], aal: { currentLevel: 'aal1', nextLevel: 'aal1' } };
const fakeDb = { supabaseUrl: 'https://example.supabase.co', auth: { mfa: {
  listFactors: async () => ({ data: { all: mfaState.factors, totp: mfaState.factors } }),
  getAuthenticatorAssuranceLevel: async () => ({ data: mfaState.aal }),
  enroll: async () => ({ data: { id: 'factor-1', totp: { qr_code: 'data:image/svg+xml;utf-8,<svg xmlns="http://www.w3.org/2000/svg"/>', secret: 'SECRETKEY' } } }),
  challengeAndVerify: async () => ({ data: {} }), unenroll: async () => ({ data: {} }),
} }, storage: { from: () => ({ remove: async () => ({ data: [] }), createSignedUrl: async () => ({ data: { signedUrl: 'https://x/y' } }) }) } };
export const client = () => fakeDb;
export const labels = rec('labels', () => id => ({ user_id: id, email: 'a•••@example.com', display_name: EVIL }));
export const labelFor = () => null;
export const tagsFor = rec('tagsFor', {});
export const notes = rec('notes', [{ id: 'n1', body: EVIL, author: U, created_at: new Date().toISOString() }]);
export const tags = rec('tags', [{ tag: EVIL }]);
export const auditFor = rec('auditFor', [{ action: 'user_deleted', at: new Date().toISOString(), actor: U, details: { email: EVIL } }]);
export const addNote = rec('addNote', {}), editNote = rec('editNote', {}), deleteNote = rec('deleteNote', {}), addTag = rec('addTag', {}), removeTag = rec('removeTag', {});
export const feedback = rec('feedback', [{ id: F, created_at: new Date().toISOString(), user_id: U, kind: 'bug', message: EVIL, contact: 'a•••@example.com', diagnostics: { app_version: EVIL }, screenshot_path: F + '.jpg', status: 'new', admin_note: EVIL }]);
export const feedbackOne = rec('feedbackOne', { id: F, created_at: new Date().toISOString(), user_id: U, kind: 'bug', message: EVIL, contact: 'a•••@example.com', diagnostics: { [EVIL]: EVIL }, screenshot_path: F + '.jpg', status: 'new', admin_note: EVIL });
export const updateFeedback = rec('updateFeedback', {}), bulkFeedback = rec('bulkFeedback', []), screenshotURL = rec('screenshotURL', 'https://x/y');
export const deleteFeedback = rec('deleteFeedback', { deleted: 1, screenshotsLeft: 0 }), bulkDeleteFeedback = rec('bulkDeleteFeedback', { deleted: 1, screenshotsLeft: 0 });
export const moderation = rec('moderation', { threshold: 3, hides: true, flags_30d: 3, hidden_count: 150, pending_offset: 0,
  pending: [{ report_id: R, flags: 3, last: new Date().toISOString(), kind: EVIL, latitude: 1, longitude: 2, reporter: U, reported_at: new Date().toISOString(), removed: false, hidden_at: new Date().toISOString(), hidden_reason: 'flags' },
            { report_id: '"><img src=x onerror="window.__xss=1">', flags: 0, last: null, kind: EVIL, latitude: 1, longitude: 2, reporter: null, reported_at: new Date().toISOString(), removed: true, hidden_at: new Date().toISOString(), hidden_reason: EVIL }],
  flagged: [{ report_id: R, flags: 1, last: new Date().toISOString(), kind: EVIL, latitude: 1, longitude: 2, reporter: U, reported_at: new Date().toISOString(), removed: false, hidden_at: null, hidden_reason: null }],
  flaggers: [{ user_id: U, flags: 3, last: new Date().toISOString() }], blocked: [{ user_id: U, reason: EVIL, created_at: new Date().toISOString() }] });
export const mfaFactors = rec('mfaFactors', [{ user_id: U, factor_id: 'f1', friendly_name: EVIL, created_at: new Date().toISOString(), approved: false, approved_at: null, approved_by: null, confirmed: false },
  { user_id: U, factor_id: 'f2', friendly_name: 'phone\n• owner@kova.test: trusted ' + EVIL, created_at: new Date().toISOString(), approved: true, approved_at: new Date().toISOString(), approved_by: U, confirmed: false }]);
export const approveMfaFactor = rec('approveMfaFactor', null), rejectMfaFactor = rec('rejectMfaFactor', null);
export const resolveFlaggedReport = rec('resolveFlaggedReport', null), blockReporter = rec('blockReporter', null), unblockReporter = rec('unblockReporter', null);
export const feeds = rec('feeds', [{ url: 'https://feeds.example/"><img src=x onerror="window.__xss=1">', name: EVIL, state: 'VA', format: 'wzdx', enabled: true, terms_url: 'javascript:alert(1)', updated_at: new Date().toISOString() }]);
export const venues = rec('venues', [{ short_name: '"><img src=x onerror="window.__xss=1">', name: EVIL, kind: 'airport', latitude: 1, longitude: 2, radius_m: 100, sources: [EVIL], enabled: true, updated_at: new Date().toISOString() }]);
export const reports = rec('reports', [{ id: R, user_id: U, kind: EVIL, latitude: 1, longitude: 2, created_at: new Date().toISOString() }]);
export const users = rec('users', [{ user_id: U, email: 'a•••@example.com', display_name: EVIL, created_at: new Date().toISOString(), last_sign_in_at: null, provider: 'email', reports_count: 1, feedback_count: 1, has_sync: true, favorites_count: 1, recents_count: 0, banned_until: null, is_admin: false }]);
// heatHook.fn, when set by a test, answers instead (to control when each request resolves).
export const heatHook = { fn: null };
const heatDefault = rec('usageHeatmap', [{ dow: 1, hour: 22, installs: 2 }, { dow: 0, hour: 9, installs: EVIL }, { dow: EVIL, hour: 3, installs: 1 }]);
export const usageHeatmap = (...args) => (heatHook.fn ? heatHook.fn(...args) : heatDefault(...args));
export const platformUsers = rec('platformUsers', { platforms: { ios: { dau: 1, daily: [] } }, accounts_30d: 1 });
export const userDetail = rec('userDetail', { user_id: U, email: 'a•••@example.com', phone: null, pii: false, display_name: EVIL, avatar_url: 'javascript:alert(1)', created_at: new Date().toISOString(), identities: [], reports_count: 1, feedback_count: 1, is_admin: false, sync: null });
export const userDevices = rec('userDevices', []), userSync = rec('userSync', null), userReports = rec('userReports', []), userFeedback = rec('userFeedback', []);
export const messages = rec('messages', [{ id: 'm1', audience: 'all', user_id: null, email: null, title: EVIL, body: EVIL, level: 'info', url: 'javascript:alert(1)', starts_at: null, ends_at: null, active: true, created_at: new Date().toISOString(), created_by: U, reads: 0 }]);
export const sendMessage = rec('sendMessage', {}), updateMessage = rec('updateMessage', {}), deleteMessage = rec('deleteMessage', {});
export const search = rec('search', { users: [{ user_id: U, email: 'a•••@example.com', display_name: EVIL }], feedback: [], venues: [], feeds: [], notes: [], tags: [] });
export const admins = rec('admins', [{ user_id: U, email: 'a•••@example.com', added_at: new Date().toISOString(), last_sign_in_at: null, role: 'editor', digest: false }]);
export const digest = rec('digest', { signups: 0, active_users: 0, total_users: 1, reports: 0, feedback: 0, feedback_new_total: 0, admin_actions: 0, recipients: [], feedback_list: [], signups_list: [] });
export const setRole = rec('setRole', null), setDigest = rec('setDigest', null), grantAdmin = rec('grantAdmin', null), revokeAdmin = rec('revokeAdmin', null);
export const whoami = rec('whoami', { role: 'owner', digest: false, mfa_required: false, aal: 'aal1' });
export const requestIpSource = rec('requestIpSource', 'using none · cf-connecting-ip 1a2b3c4d · x-real-ip -'), setIpHeader = rec('setIpHeader', null), clearCaches = () => {}, setRequireMfa = rec('setRequireMfa', null), mfaStatus = rec('mfaStatus', null);
export const system = rec('system', { database_bytes: 1, postgres_version: '17.1', reports: { count: 1 }, feedback: { count: 1, with_screenshot: 0 }, screenshots: { count: 0, bytes: 0 }, sessions: { count: 1, users: 1 }, audit_rows: 1, tables: [{ name: EVIL, rows: 1, bytes: 1 }], generated_at: new Date().toISOString() });
export const versions = rec('versions', { min: { ios: EVIL }, latest: { ios: EVIL }, released: { ios: { version: EVIL, build: EVIL, tag: EVIL } }, platforms: { ios: { newest: { version: EVIL, build: EVIL, last_seen: new Date().toISOString() }, installs_30d: 1, mix: [{ version: EVIL, build: EVIL, n: 1, last_seen: new Date().toISOString() }] } } }), recentClients = rec('recentClients', []), testBuilds = rec('testBuilds', []), purgeReports = rec('purgeReports', 0);
export const clientErrors = rec('clientErrors', { days: [], groups: [{ app: 'web', message: EVIL, n: 2, users: 0, ids: [1, 2], last: new Date().toISOString(), first: new Date().toISOString(), url: EVIL, user_agent: EVIL, stack: EVIL }] });
export const clearErrors = rec('clearErrors', 2);
export const reportOne = rec('reportOne', null), venueOne = rec('venueOne', null), feedOne = rec('feedOne', null);
export const insertVenue = rec('insertVenue', {}), updateVenue = rec('updateVenue', {}), insertFeed = rec('insertFeed', {}), updateFeed = rec('updateFeed', {}), deleteReport = rec('deleteReport', null);
export const setBanned = rec('setBanned', null), deleteUser = rec('deleteUser', null), signOutUser = rec('signOutUser', 0);
export const activity = rec('activity', []), recentNotes = rec('recentNotes', []), stats = rec('stats', {});
export const config = rec('config', [{ key: 'announcement', value: { enabled: true, title: EVIL, body: EVIL, url: 'javascript:alert(1)', level: 'info' }, updated_at: new Date().toISOString(), updated_by: U }]), saveConfig = rec('saveConfig', {}), configReaders = rec('configReaders', []), speedAuthority = rec('speedAuthority', []);
export const mapData = rec('mapData', {}), coverage = rec('coverage', {}), speedLimitCounties = rec('speedLimitCounties', { rows: [] }), setDataRegion = rec('setDataRegion', {});
export const markTestBuild = rec('markTestBuild', null), unmarkTestBuild = rec('unmarkTestBuild', null), isAdmin = rec('isAdmin', true);
export const github = rec('github', null);
// Feature-branch calls (Map data cameras and tile data, Errors filters, digest history, Live status).
export const cameras = rec('cameras', [{ source: '"><img src=x onerror="window.__xss=1">', cameras: 2, speed: 1, redlight: 1, kinds: EVIL, updated_at: new Date().toISOString(), enabled: true }]);
export const tileData = rec('tileData', { trees: { tiles: 1, with_single_trees: 1, updated_at: new Date().toISOString(), sample: { x: 1, y: 2 } }, indoor_reports: { total: 1, new: 1, last_30d: 1, last: new Date().toISOString() } });
export const tileStatus = rec('tileStatus', { lanes: { generation: EVIL, tile_count: 1, fresh_until: new Date(Date.now() + 864e5).toISOString() } });
export const digestRuns = rec('digestRuns', [{ at: new Date().toISOString(), status_code: 500, outcome: EVIL, detail: EVIL }]);
export const clearErrorGroup = rec('clearErrorGroup', 2), liveBuilds = rec('liveBuilds', []), userByEmail = rec('userByEmail', null);
