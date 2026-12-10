// Tile data status for Tower's Map data page. tiles.kovamaps.com (Cloudflare R2) sends no CORS header,
// so the browser can't read it; this reads the public lane manifest and probes one tree and building
// tile server-side. Everything it returns is public, but only Tower's admins on a two-factor (aal2) session may
// call it (admin_tiles_ok(), asked as the caller: is_admin() plus an aal2 token and session through an owner-approved
// factor, every verified factor approved, even while the owner switch leaves two-factor optional for the rest of Tower), at most 60 times in any rolling hour each
// (tiles_check_allowed, in the database), so an app user's or a first-factor token cannot use it. Deploy with Verify JWT
// ON, after migration 0027. SUPABASE_URL, SUPABASE_ANON_KEY and SUPABASE_SERVICE_ROLE_KEY are provided by Supabase.
import { createClient } from "npm:@supabase/supabase-js@2.49.1";

const HOST = "https://tiles.kovamaps.com";
const cors = { "Access-Control-Allow-Origin": "https://tower.kovamaps.com", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "GET, OPTIONS", "Vary": "Origin" };
const json = (status: number, body: unknown) => new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json", ...cors } });
// Lane manifest rows: keys are tile rows (y), values are inclusive runs of x ([from, to]). Checked against
// the live manifest: populated runs sum to tile_count (10,073 on 2026-11-24).
const runs = (o: unknown) => o && typeof o === "object" ? Object.values(o as Record<string, unknown>).reduce((n: number, r) => n + (Array.isArray(r) ? r.reduce((k: number, p) => k + (Array.isArray(p) && p.length === 2 && Number.isFinite(Number(p[0])) && Number.isFinite(Number(p[1])) ? Math.max(0, Number(p[1]) - Number(p[0]) + 1) : 0), 0) : 0), 0) : null;
// R2 can be slow; never hold the card past a few seconds.
const timed = (url: string, init: RequestInit = {}) => fetch(url, { ...init, signal: AbortSignal.timeout(5000) });
const int = (v: string | null) => (v && /^\d{1,6}$/.test(v) ? Number(v) : null);

async function probe(path: string) {
  try {
    const r = await timed(`${HOST}/${path}`, { method: "HEAD" });
    return { status: r.status, last_modified: r.headers.get("last-modified"), bytes: Number(r.headers.get("content-length")) || null };
  } catch (e) { return { status: 0, error: String(e).slice(0, 200) }; }
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: cors });
  if (req.method !== "GET") return json(405, { error: "GET only" });
  const env = (k: string) => Deno.env.get(k) ?? "";
  const token = (req.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "");
  const service = createClient(env("SUPABASE_URL"), env("SUPABASE_SERVICE_ROLE_KEY"), { auth: { persistSession: false } });
  const { data: who } = await service.auth.getUser(token);
  if (!who?.user) return json(401, { error: "sign in" });
  const caller = createClient(env("SUPABASE_URL"), env("SUPABASE_ANON_KEY"), {
    auth: { persistSession: false }, global: { headers: { Authorization: `Bearer ${token}` } },
  });
  const { data: allowedCaller, error: adminError } = await caller.rpc("admin_tiles_ok");
  if (adminError || allowedCaller !== true) return json(403, { error: "admins with two-factor only" });
  const { data: allowed, error: limitError } = await service.rpc("tiles_check_allowed", { who: who.user.id });
  if (limitError) return json(500, { error: "rate limit unavailable" });
  if (allowed !== true) return json(429, { error: "too many tile checks, try again later" });
  const url = new URL(req.url);
  const x = int(url.searchParams.get("x")), y = int(url.searchParams.get("y"));
  let lanes: unknown = null;
  try {
    const r = await timed(`${HOST}/lanes/v1/manifest.json`);
    if (r.ok) {
      const m = await r.json();
      lanes = { generation: m.generation, built: m.built, fresh_until: m.fresh_until, tile_count: m.tile_count,
                covered: runs(m.covered), populated: runs(m.populated),
                sources: Array.isArray(m.sources) ? m.sources.map((s: Record<string, unknown>) => (s && (s.name ?? s.region ?? s.id)) ?? null).slice(0, 20) : null };
    } else lanes = { status: r.status };
  } catch (e) { lanes = { status: 0, error: String(e).slice(0, 200) }; }
  const sample = x != null && y != null ? await Promise.all([probe(`trees/v1/14/${x}/${y}.json`), probe(`buildings/v1/14/${x}/${y}.json`)]).then(([trees, buildings]) => ({ trees, buildings })) : null;
  return json(200, { host: HOST, lanes, sample, checked_at: new Date().toISOString() });
});
