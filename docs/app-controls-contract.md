# Kova app controls: data contract

How the iOS, Android and web apps read the switches and messages that Kova Tower controls, and how they report their version back. All three apps must behave the same way.

## Connection

- Base URL: `https://fbumdslhguoytlhlrkyr.supabase.co/rest/v1`
- Every request sends the public anon key as `apikey: <key>` and `Authorization: Bearer <token>`. Use the signed-in user's access token when there is one, otherwise the anon key.
- The anon key is public (it is in `config.js` of this repo). Never ship a service-role key.

## When to fetch

- At launch, and each time the app returns to the foreground (web: tab becomes visible), at most once every 30 seconds.
- Fetch config and messages independently; one failing must not block the other.
- Cache the last successfully parsed config on the device and use it at the next launch before the network answers.

## 1. Config: `GET /app_config?select=key,value`

Returns an array of `{ "key": string, "value": object }`. Decode each key on its own. Ignore unknown keys.

| key | value |
|---|---|
| `maintenance` | `{ "enabled": bool, "message": string }` |
| `min_version` | `{ "ios": "1.0", "android": "1.0", "web": "0.1", "message": string }` |
| `latest_version` | `{ "ios": "1.0.0", "android": "1.0.0", "web": "0.1.0", "message": string, "store_urls": { "ios": url, "android": url, "web": url } }` |
| `released_versions` | `{ "ios": { "version": "1.0.0", "build": "4" }, "android": { "version": "1.0.0", "build": "1" }, "web": { "version": "1.0.0", "build": null }, "site": {…} }`. Informational record of what shipped; apps may ignore it. |
| `features` | `{ "indoor_maps": bool, "traffic_reports": bool, "feedback": bool, "incident_feeds": bool, "sync": bool, "speed_limits": bool, "traffic_coloring": bool, "transit": bool, "voice_guidance": bool, "carplay": bool, "carplay_safe": bool, "carplay_b17": bool, "android_auto": bool, "place_labels": bool, "flat_turns": bool, "rural_detail": bool, "map_trees": bool, "route_road_matching": bool, "toll_traffic_cameras": bool }` |
| `google` | `{ "enabled": bool, "daily_budget": int, "daily_photo_budget": int }`: Google Maps Platform spend guard, per device per day (iOS, `GoogleCallGate`). `enabled: false` means no Google calls. Missing or invalid budgets fall back to the app defaults. |
| `platform_overrides` | `{ "ios" \| "android" \| "web": { "features": { <feature key>: false, … }, "maintenance": { "enabled": bool, "message": string }, "announcement": { same shape as announcement } } }` (added in migration 0012; optional to adopt) |
| `announcement` | `{ "enabled": bool, "title": string, "body": string, "level": "info" \| "warning" \| "critical", "url": url \| null, "starts_at": ISO-8601 \| null, "ends_at": ISO-8601 \| null }` |

### Version rules

- Compare the app's marketing version (iOS `CFBundleShortVersionString`, Android `versionName`, web the deployed package version) as dotted integers: `1.10 > 1.9`, `1.2 == 1.2.0`, missing parts count as 0.
- **Minimum:** if the running version is below `min_version[platform]`, show a full-screen, non-dismissible "Update required" screen with `message` and a button to `latest_version.store_urls[platform]` (web: reload the page). Nothing else in the app is usable.
- **Latest:** if the running version is below `latest_version[platform]` but not below the minimum, show a dismissible "Update available" nudge with `message` and the store link. Remember the dismissal per latest version, so it shows again only when `latest_version` changes.
- An empty, missing or unparseable version (anything other than digits and dots) **never** blocks or nudges.

### Maintenance

- When `maintenance.enabled` is true, show a full-screen screen with `maintenance.message` and a "Try again" button that refetches config.
- While in maintenance, every network feature below is treated as off.
- The update-required screen wins over maintenance when both apply.

### Feature switches

| key | when false |
|---|---|
| `indoor_maps` | Do not fetch new indoor plans. Plans already on screen may stay. |
| `traffic_reports` | Do not post or fetch community reports. A report the user files may stay local. |
| `feedback` | Refuse new feedback with "Feedback is paused right now" and do not flush the offline queue. |
| `incident_feeds` | Do not fetch state DOT work-zone feeds; clear any shown. |
| `sync` | Do not pull or push favorites and recents. |
| `speed_limits` | Hide the speed-limit sign and do not fetch `speed_limit_segments` or OpenStreetMap limits. |
| `traffic_coloring` | Draw routes and roads without live traffic colours. |
| `transit` | Do not fetch `transit_stops` / `transit_lines`; hide the transit layer and transit stops. |
| `voice_guidance` | No spoken directions; on-screen guidance continues. |
| `carplay` | iOS builds 7–14: the CarPlay scene shows "Kova is unavailable in the car right now" instead of the map. Checked when the car connects. |
| `carplay_safe` | Same, for iOS builds 15–16. |
| `carplay_b17` | Same, for iOS build 17 and later. A new key per fixed build lets Tower keep crashing builds off the car. |
| `map_trees` | 3D trees planted from satellite tree cover (`tree_cover_tiles`). iOS build 19+, web 1.0.7+. Off: no trees drawn, no tiles fetched. |
| `route_road_matching` | Driving routes matched to Mapbox roads (Map Matching). iOS build 53+. Off: Apple's route line is drawn as is. |
| `toll_traffic_cameras` | The toll-point layer and NYC DOT traffic cameras on the driving map. Default on; only an explicit false turns it off. Not paused by maintenance (it calls OpenStreetMap and NYC DOT, not Kova servers). Android reads it (branch `android/cameras-tolls`, next release) and lists `features.toll_traffic_cameras` in `config_keys`; iOS reads the same key from build 83 (`integration/build-83`). Added by Tower migration 0025. |
| `android_auto` | Android's counterpart of iOS `carplay_b17` (Android build 3+). Default on. When false, a new Android Auto session shows "Kova is unavailable in the car right now"; a car trip already running is never interrupted. Not paused by maintenance. Tower's toggle: App controls → Feature switches → Android Auto, and per platform under Platform overrides → Android. |
| `place_labels` | Web 1.0.3+: do not name shops, restaurants and attractions on the map (venues and streets). |
| `flat_turns` | Once an app reads it (none does yet): keep the driving map's tilt through turns instead of dropping to 2D. |
| `rural_detail` | Web: draw minor roads, small towns and unpaved surfaces with the standard style. |

Switches after the first five were added by Tower migrations 0012, 0017, 0019, 0021 and 0025. Every switch is added as on in the live config, so an app that starts honouring them changes nothing until someone switches one off. A missing key means **enabled**. Check the switch where the feature starts its network work, not only in the UI.

### Platform overrides (`platform_overrides`)

Optional, for apps that adopt it; apps that ignore the key keep working with the global values. Read only your own platform's entry:

- **Features:** a feature runs only if `features[key]` is not `false` **and** `platform_overrides[platform].features[key]` is not `false`. Only `false` is stored there; a missing key means "follow the global switch".
- **Maintenance:** in maintenance if `maintenance.enabled` **or** `platform_overrides[platform].maintenance.enabled` is true. Show the platform message when that one is on, else the global one.
- **Announcement:** if the platform announcement is live (same rules as below), show it **instead of** the global one on that platform; otherwise show the global one.
- Same fail-safe rules: a missing or malformed entry is ignored.

### Announcement

- Show a banner while `enabled` is true, `title` or `body` is non-empty, and `starts_at <= now < ends_at` (a null bound is open).
- Use `level` for color and icon. Show `url` as a "Learn more" link; accept only `http` and `https`.
- The banner is dismissible. Key the dismissal on title, body and `starts_at`, so editing the text shows it again.
- Hide it behind the update-required and maintenance screens.

## 2. Messages: `GET /app_messages?select=id,title,body,level,url,created_at&limit=20`

Row-level security already returns only live messages: those sent to everyone, plus those sent to the signed-in user. Withdrawn, scheduled and expired messages never come back.

- Fields: `id` (UUID), `title`, `body`, `level` (`info` | `warning` | `critical`), `url` (`http(s)` or null), `created_at` (ISO-8601).
- Show unread messages one at a time, oldest first, as a card the user dismisses with "Got it". Not over the update-required or maintenance screens.
- Remember shown ids on the device (keep the last 500), so signed-out users see each message once.
- When signed in, record the read so Tower can count it:
  `POST /app_message_reads` with body `{ "message_id": "<id>", "user_id": "<auth user id>" }` and `Prefer: return=minimal`. A `409` or error code `23505` means it was already recorded; treat it as success.

## 3. Version report: `POST /rpc/report_client`

Tells Tower which version is installed. Builds without 0028 support call it once per launch, after the first config fetch, fire-and-forget; builds that use the hourly check-in (3b) call it only as 3b's fallback.

```json
{ "install_id": "<uuid>", "platform": "ios" | "android" | "web", "app_version": "1.0.0", "build": "4", "os_version": "iOS 27.1" }
```

- `install_id`: a random UUID generated on first launch and kept on the device (web: `localStorage`). It is not derived from the device or the user, but when the user is signed in the server stores the account id next to it.
- `build` and `os_version` are optional. Strings are cut to 32, 32 and 64 characters.
- The server attaches the signed-in user if there is one. Any other `platform` value is rejected.

Two optional fields (migration 0016; omitting them keeps the old behaviour, so builds that send five fields are unchanged):

```json
{ …, "channel": "production" | "beta" | "test" | "dev",
     "config_keys": ["maintenance", "min_version", "latest_version", "announcement", "platform_overrides",
                     "features.indoor_maps", "features.speed_limits", "features.traffic_coloring", "…"] }
```

- `channel`: what kind of build this is. **Only `production` and `beta` count** as installs in Tower. Send `test` from every CI, end-to-end or cross-browser run, and `dev` from local builds. Missing means `production`. Web: set it at build time (e.g. `VITE_CHANNEL=test` for pull-request and cross-browser workflows, `production` only for the deploy-on-main build).
- `config_keys`: the keys and feature switches **this build honours** (lowercase, `features.<key>` for switches, at most 64). Tower shows "last seen reading this" on each control from it, so an admin knows a switch actually reaches users before flipping it. Send the same list every launch.
- Build numbers must be unique per platform. On web, take `build` from the deploy workflow's run number only; other workflows must send `channel: "test"`. Tower also lets an editor mark a specific platform/version/build as a test build (System → Install sources).

## 3b. Hourly check-in: `POST /rpc/report_client_hour` (migration 0028)

Replaces the once-per-launch `report_client` call, so Tower's usage chart counts the hours an app is used.

```json
{ …the report_client body above…, "utc_offset_minutes": -300 }
```

- `utc_offset_minutes`: the device's current offset from UTC in minutes **east** (New York in winter is `-300`, India `330`, Nepal `345`). It must be from -720 to 840; anything else (or null) is stored as unknown and that hour shows in Eastern time. Never send the time zone name or a location.
- **When:** at launch and every time the app comes back to the foreground (web: the tab becomes visible), **at most once per UTC hour per install**. Not tied to the config fetch's throttle.
- **Remember the UTC hour only after a 2xx.** A failure is retried on the next foreground; never retry in a loop. Concurrent triggers (launch and foreground together) send one request.
- **Fallback:** a `404` whose JSON `code` is `PGRST202` means the function does not exist yet (0028 not applied): send the same body without `utc_offset_minutes` to `report_client`, and keep using `report_client` until the process ends. Any other error is fire-and-forget.
- **Opt-out:** where the app has a "Share install count" switch (iOS, Android), it gates every check-in. While it is off, send nothing and do not create an install id (nor send one anywhere else).
- The server runs `report_client` first (same checks, rate limit and account binding) and stores the offset only when that recorded the check-in, on the current UTC hour's row.

## Fail-safe behaviour (required)

- Any failure means **the app works normally**: no network, an HTTP error, a timeout, invalid JSON, a missing key, a wrongly typed value or an unknown enum.
- On failure, keep the last cached config. With no cache, use the defaults: maintenance off, no minimum, no latest, every feature on, no announcement.
- Never block the app on the config request. Render immediately with the cache or the defaults, and apply new values when they arrive.
- Only a successfully parsed `true` for `maintenance.enabled`, a valid minimum version above the running one, or an explicit `false` switch may take anything away.

## 4. Map data the apps read (no app change needed for Tower's switches)

| Table | Read by | Tower control |
|---|---|---|
| `venues` (`enabled=eq.true`) | iOS, web | Venues page: per-venue on/off, add and edit. |
| `incident_feeds` (`enabled=eq.true`) | iOS, web | Incident feeds page: per-feed on/off. |
| `speed_limit_segments` | iOS (Florida, FDOT) | Map data page: per-region on/off. A region switched off is hidden by a restrictive RLS policy, so the app simply gets no rows and falls back to OpenStreetMap. |
| `transit_stops`, `transit_lines` | iOS | Map data page: per-region on/off, same mechanism. |

These tables are public read-only data: `anon`/`authenticated` have SELECT only (write grants revoked in migration 0012). Imports run as the database owner. New regions appear in Tower automatically after an import; to be switchable they need a row in `data_regions`, which migration 0012 seeds and Tower's Map data page lists (re-run its seed after importing a new region, or ask the Tower thread).

## 5. Coverage report: `POST /rpc/report_coverage` (optional, added in migration 0013)

Tells Tower how well our map data covers real drives. Send once at the end of a trip (or every ~30 minutes of driving), fire-and-forget, anon key is enough:

```json
{ "install_id": "<same uuid as report_client>", "platform": "ios", "app_version": "1.0.0",
  "cells": [ { "lat": 28.43, "lon": -81.31, "region": "FL", "miles": 3.2,
               "limit_db": 2.9, "limit_osm": 0.2, "limit_none": 0.1, "rural": 1.0, "sparse": 0.4 } ] }
```

- One entry per ~11 km cell driven (round lat/lon to one decimal, or let the server do it); at most 100 per call. No exact positions, no account.
- `miles`: distance driven in the cell. `limit_db`: miles where the speed limit shown came from `speed_limit_segments`; `limit_osm`: from OpenStreetMap; `limit_none`: no limit shown. `rural`: miles on rural roads (your own classification, e.g. outside urban areas or OSM `highway` classes unclassified/track/tertiary outside towns). `sparse`: miles where map detail was thin (no lanes, no name, or no limit tag). Each part is capped at `miles`; values are added up per install, day and cell.
- Respect the `speed_limits` feature switch and the user's privacy settings: skip the report if location sharing for analytics is off.

## Adoption status (Nov 22 2026)

| | Global keys | Extended switches | `platform_overrides` | `report_client` | `channel` / `config_keys` | `report_coverage` |
|---|---|---|---|---|---|---|
| iOS 1.0.0 b5 | ✅ | ❌ | ❌ | ✅ | ❌ | ❌ |
| iOS 1.0.0 b6–b11 | ✅ | ✅ speed_limits, traffic_coloring, transit, voice_guidance; carplay from b7 | ✅ | ✅ | ❌ (please add) | ❌ |
| iOS 1.0.0 b12–b17 | ✅ | ✅ as b11; car screen reads `carplay` (b7–14), `carplay_safe` (b15–16), `carplay_b17` (b17+) | ✅ | ✅ | ✅ | ❌ |
| iOS 1.0.0 b18–b75 (latest `ios-v1.0.0-b75`) | ✅ | ✅ as b17; `map_trees` from b19, `route_road_matching` from b53 | ✅ | ✅ | ✅ | ❌ |
| iOS builds 3, 4 | read nothing | | | | | |
| Web 1.0.3–1.0.8 | ✅ | ✅ as 1.0.2; `place_labels`, `rural_detail` from 1.0.3, `map_trees` from 1.0.7 | ✅ | ✅ | ✅ | ❌ |
| Web 1.0.2 (deploy build 41) | ✅ | ✅ speed_limits, traffic_coloring, transit, voice_guidance | ✅ | ✅ (skips automated browsers) | ❌ (please add; CI runs are marked as test in Tower by hand until then) | ❌ |
| Android 1.0.0 (1–2) | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ |
| Android 1.0.0 build 3+ (next release; branch `android/kova-android`) | ✅ | ✅ indoor_maps, traffic_reports, sync, transit, speed_limits, traffic_coloring, voice_guidance, `android_auto` (no `feedback` or `incident_feeds`: Android has neither) | ✅ | ✅ (channel, config_keys) | ✅ | ❌ |

Android differs from the iOS rules:
- **Requests, not drawing.** Turning off `transit` or `indoor_maps`, or a maintenance window, stops network requests only. The bundled New York subway map, bundled floor plans and anything already downloaded keep drawing.
- **Maintenance needs a fresh answer.** Android pauses or gates anything for maintenance only after it has read Tower's own `maintenance` row in the current launch; a cached value alone never does. It never shows the maintenance or update screen during active navigation.
- **What maintenance pauses.** Sync, reports, indoor maps and transit requests pause; speed limits, traffic colouring, voice guidance and Android Auto keep running.
- **Check-in.** `report_client` gets `install_id`, `platform: "android"`, `app_version` (versionName, e.g. "1.0.0"), `build` (versionCode, e.g. "2"), `os_version` ("Android 15"), plus `channel` ("production" or "dev") and `config_keys` (migration 0016). On a 404 it retries with the five original fields. `config_keys` lists only the eight switches above, never `feedback` or `incident_feeds`.
- **Messages.** `app_messages` are fetched with `order=created_at.asc,id.asc` and paged by `offset`.

`flat_turns` is not read by any build yet; it is on. `android_auto` is read by Android build 3+. `place_labels` and `rural_detail` are read by web 1.0.3+ only. Tower marks a switch "No app reads this yet" only when no build is documented to read it; a documented switch with no recent reports shows "No recent readers confirmed".

Tower controls every key above, including those no app reads yet; each control shows which builds were last seen reading it once apps send `config_keys`.

## Reference implementation

iOS: `Waypoint/Models/RemoteConfig.swift` and `Waypoint/Services/RemoteConfigService.swift` in the waypoint-ios repo (branch `feat/remote-app-controls`, PR #33), with tests in `WaypointTests/RemoteConfigTests.swift`.

## Data switches the apps don't read

Some Tower switches act in the database, so they need no app support:

- `data_regions` speed-limit regions and sources hide rows through RLS.
- Enforcement camera sources (`camera_sources`, migration 0026) are filtered inside `cameras_in_box(p_south, p_west, p_north, p_east)`. The function's signature and its `{id, kind, lat, lon, bearing, mph, name}` JSON shape never change.
