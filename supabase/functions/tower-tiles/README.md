# tower-tiles

Reads the public tile status from tiles.kovamaps.com (Cloudflare R2), which Tower's browser can't read
because R2 sends no CORS header. Returns the lane manifest summary and probes one tree and one building
tile (`?x=&y=`, zoom 14). Deploy from the Supabase dashboard (Edge Functions → tower-tiles), Verify JWT on,
after migration 0027. No secrets of its own.

Only Tower admins may call it: the caller's token must answer `is_admin()` true (asked as the caller, so the
two-factor rule applies), or it is 401 (no or bad token) / 403 (not an admin). Each admin gets at most 60
checks an hour (`public.tiles_check_allowed`, service role only), then 429.
