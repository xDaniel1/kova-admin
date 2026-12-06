// tower-push: sends Web Push to admins' subscribed Tower devices.
// Called two ways:
//  1. By the database (pg_net) on new feedback / sign-ups, with header x-tower-secret = TOWER_PUSH_SECRET
//     (the database reads it from Vault, secret name tower_push_secret). Text is fixed here, never taken
//     from the caller beyond a count; only devices on known push services are contacted.
//  2. By a signed-in admin from Tower with { event: "test" }: sends only to that admin's own devices.
// Secrets (Edge Functions → Secrets): VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY, TOWER_PUSH_SECRET.
// SUPABASE_URL, SUPABASE_ANON_KEY and SUPABASE_SERVICE_ROLE_KEY are provided by Supabase.
import webpush from 'npm:web-push@3.6.7';
import { createClient } from 'npm:@supabase/supabase-js@2.49.1';

const cors = {
  'Access-Control-Allow-Origin': 'https://tower.kovamaps.com',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (status: number, body: unknown) => new Response(JSON.stringify(body), { status, headers: { ...cors, 'Content-Type': 'application/json' } });

// <helpers> (kept in this file so it can be pasted into the dashboard; tested by scripts/test-edge-helpers.mjs)
// Constant-time secret comparison: both sides are hashed first, so neither length nor content leaks through timing.
async function secretMatches(given: string | null, expected: string): Promise<boolean> {
  if (!given || !expected) return false;
  const enc = new TextEncoder();
  const [a, b] = await Promise.all([crypto.subtle.digest('SHA-256', enc.encode(given)), crypto.subtle.digest('SHA-256', enc.encode(expected))]);
  const x = new Uint8Array(a), y = new Uint8Array(b);
  let diff = 0;
  for (let i = 0; i < x.length; i++) diff |= x[i] ^ y[i];
  return diff === 0;
}
// Push services Tower devices may use. The database enforces the same list (push_subscriptions_endpoint_host).
function pushEndpointAllowed(endpoint: string): boolean {
  let u: URL;
  try { u = new URL(endpoint); } catch { return false; }
  if (u.protocol !== 'https:' || u.username || u.password || (u.port !== '' && u.port !== '443')) return false;
  const h = u.hostname.toLowerCase();
  return h === 'fcm.googleapis.com' || h === 'updates.push.services.mozilla.com'
    || /^([a-z0-9-]+\.)+push\.apple\.com$/.test(h) || /^([a-z0-9-]+\.)+notify\.windows\.com$/.test(h);
}
// Database events carry no content: fixed titles, a fixed body (optionally with a count) and a Tower path.
function eventMessage(event: string, body: unknown, url: unknown): { title: string; body: string; url: string } {
  const title = event === 'feedback' ? 'New feedback' : 'New Kova account';
  const text = typeof body === 'string' && /^(\d{1,6} new since the last notification\. )?Open Tower to review\.$/.test(body) ? body : 'Open Tower to review.';
  const path = typeof url === 'string' && /^\/#\/[A-Za-z0-9\/?=&_.-]{0,200}$/.test(url) ? url : '/';
  return { title, body: text, url: path };
}
// </helpers>

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  if (req.method !== 'POST') return json(405, { error: 'POST only' });

  const env = (k: string) => Deno.env.get(k) ?? '';
  if (!env('VAPID_PUBLIC_KEY') || !env('VAPID_PRIVATE_KEY')) return json(500, { error: 'VAPID keys not set' });
  webpush.setVapidDetails('https://tower.kovamaps.com', env('VAPID_PUBLIC_KEY'), env('VAPID_PRIVATE_KEY'));
  const admin = createClient(env('SUPABASE_URL'), env('SUPABASE_SERVICE_ROLE_KEY'), { auth: { persistSession: false } });

  let payload: { event?: string; title?: string; body?: string; url?: string };
  try { payload = await req.json(); } catch { return json(400, { error: 'JSON body required' }); }

  const trusted = await secretMatches(req.headers.get('x-tower-secret'), env('TOWER_PUSH_SECRET'));
  // Only devices whose owner is still an admin (inner join on the push_subscriptions_admin_fk relation).
  let query = admin.from('push_subscriptions').select('id,endpoint,p256dh,auth,user_id,admin_users!inner(user_id)');
  if (trusted) {
    if (!['feedback', 'signups'].includes(payload.event ?? '')) return json(400, { error: 'unknown event' });
    payload = { event: payload.event, ...eventMessage(payload.event!, payload.body, payload.url) };
    query = query.contains('topics', [payload.event]);
  } else {
    // A signed-in admin testing their own devices.
    const token = (req.headers.get('authorization') ?? '').replace(/^Bearer\s+/i, '');
    const { data: who } = await admin.auth.getUser(token);
    if (!who?.user) return json(401, { error: 'sign in' });
    // Asked as the caller, so the database's two-factor rule applies (is_admin() is false for an aal1
    // session while two-factor is required).
    const caller = createClient(env('SUPABASE_URL'), env('SUPABASE_ANON_KEY'), {
      auth: { persistSession: false }, global: { headers: { Authorization: `Bearer ${token}` } },
    });
    const { data: isAdmin, error: adminError } = await caller.rpc('is_admin');
    if (adminError || isAdmin !== true) return json(403, { error: 'admins only' });
    payload = { event: 'test', title: 'Tower notifications are on', body: 'You will get new feedback and sign-ups here.', url: '/#/system' };
    query = query.eq('user_id', who.user.id);
  }

  const { data: subs, error } = await query;
  if (error) return json(500, { error: error.message });
  const message = JSON.stringify({ title: payload.title ?? 'Kova Tower', body: payload.body ?? '', url: payload.url ?? '/', tag: payload.event });
  let sent = 0, removed = 0;
  await Promise.all((subs ?? []).map(async (s) => {
    if (!pushEndpointAllowed(s.endpoint)) { removed++; await admin.from('push_subscriptions').delete().eq('id', s.id); return; }
    // Re-checked right before sending: access revoked since the list was read deletes the device (FK cascade).
    const { data: still } = await admin.from('push_subscriptions').select('id').eq('id', s.id).maybeSingle();
    if (!still) return;
    try {
      await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, message, { TTL: 3600, urgency: 'normal' });
      sent++;
      await admin.from('push_subscriptions').update({ last_ok_at: new Date().toISOString() }).eq('id', s.id);
    } catch (e) {
      const code = (e as { statusCode?: number }).statusCode;
      if (code === 404 || code === 410) { removed++; await admin.from('push_subscriptions').delete().eq('id', s.id); }
    }
  }));
  return json(200, { sent, removed, devices: subs?.length ?? 0 });
});
