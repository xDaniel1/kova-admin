# tower-push

Web Push for the Tower app. Deployed from the Supabase dashboard (Edge Functions → tower-push), JWT verification on.

Setup (done Nov 11 2026; repeat only to rotate keys):
1. Secrets (Edge Functions → Secrets): `VAPID_PUBLIC_KEY`, `VAPID_PRIVATE_KEY` (generate with `npx web-push generate-vapid-keys`), `TOWER_PUSH_SECRET` (random string).
2. Put the public key in Tower's `config.js` as `vapidPublicKey`.
3. In the SQL editor, after migration 0014:
   `insert into kova_private.settings (key, value) values ('push_url', 'https://<ref>.supabase.co/functions/v1/tower-push'), ('anon_key', '<anon key>') on conflict (key) do update set value = excluded.value;`
4. Since migration 0027 the shared secret is read from Vault (falling back to `kova_private.settings.push_secret`):
   `select vault.create_secret('<TOWER_PUSH_SECRET>', 'tower_push_secret');`
   then remove the old copy: `delete from kova_private.settings where key = 'push_secret';`
   To rotate: set the new `TOWER_PUSH_SECRET`, then `vault.update_secret(...)` with the same value.

What the function enforces (0027):
- The `x-tower-secret` header is compared in constant time.
- Database events get fixed text ("New feedback" / "New Kova account", "Open Tower to review.", optionally with a count) and a Tower path; nothing from the feedback or the account reaches the push service.
- Only devices on known push services are contacted (fcm.googleapis.com, *.push.apple.com, updates.push.services.mozilla.com, *.notify.windows.com); others are deleted. The database refuses other hosts too.
- The database sends at most one push per event type per minute and counts the rest into the next one.

Rotating the VAPID keys invalidates every subscription; admins re-enable notifications in Tower.
