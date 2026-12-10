# supabase-js 2.49.1 (UMD build)

Self-hosted so Tower's Content-Security-Policy can be `script-src 'self'` with no CDN.

- Source: npm `@supabase/supabase-js@2.49.1`, file `dist/umd/supabase.js` (MIT, see LICENSE).
- npm integrity of the package: `sha512-lKaptKQB5/juEF5+jzmBeZlz69MdHZuxf+0f50NwhL+IE//m4ZnOeWlsKRjjsM0fVayZiQKqLvYdBn0RLkhGiQ==`
- SHA-256 of `supabase.js`: `fcbf015d9a51eb5f481bcbf4248fdf9d61401d6317d08a9fb09af7d71896a395`
- SRI (in `index.html`): `sha384-tuevtT+97g9yLeuT/m52ejUJbc0hzsN6MPLiQEccySreiGjrcgk2tMBJR7/l6HGM` (`openssl dgst -sha384 -binary supabase.js | openssl base64 -A`). `tests/security.test.mjs` checks it.
- Same bytes jsDelivr served for `@supabase/supabase-js@2.49.1/dist/umd/supabase.min.js` (that copy only adds a comment header).

To upgrade: `npm pack @supabase/supabase-js@<version>`, copy `package/dist/umd/supabase.js` and `LICENSE` into a new
`vendor/supabase-js-<version>/`, record the integrity and hash here, update the script tag and its `integrity` in `index.html`, the
`SHELL` list in `sw.js`, and bump `CACHE` there.
