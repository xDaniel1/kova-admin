# tower-tiles

Reads the public tile status from tiles.kovamaps.com (Cloudflare R2), which Tower's browser can't read
because R2 sends no CORS header. Returns the lane manifest summary and probes one tree and one building
tile (`?x=&y=`, zoom 14). Deploy from the Supabase dashboard (Edge Functions → tower-tiles), Verify JWT on,
after migration 0027. No secrets of its own.

Only Tower admins on a two-factor session may call it: the caller's token must answer `admin_tiles_ok()` true
(asked as the caller: `is_admin()` plus an aal2 token and live aal2 session through an owner-approved factor, with every verified
factor on the account approved, even while two-factor is optional
for the rest of Tower), or it is 401 (no or bad token) / 403 (not an admin, or a first-factor session). Each
admin gets at most 60 checks in any rolling hour (`public.tiles_check_allowed`, service role only), then 429.
