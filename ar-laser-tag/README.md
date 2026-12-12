# AR Laser Tag

iPad-as-gun AR laser tag. One iPad per player, one shared AR world, no vests,
no markers, no avatars.

Built as a direct answer to the three failures in the commercial app you tried:

| Problem | What this does |
|---|---|
| Shots don't register damage reliably | The host is authoritative and validates every hit. Damage never rounds to zero: 34 inside 15 m, tapering to 17 at 80 m, hits accepted to 70 m. A close tag is 3 hits; long shots still hurt. |
| Can't hit at long range | Hit detection is a shared-world ray test against the opponent's iPad pose — no beacon pixels, no camera decode distance limit. 70 m hard cap; ARKit tracking is the real limit. |
| Shooting a non-player damages "the person" | Only connected roster entries on the opposing team are valid targets. A bystander has no iPad in the match → no pose → no hit. Friendly fire is rejected twice (client target filter + host team check). |
| Beacon confusion | The iPad app has no beacon. Identity comes from ARKit's shared world map: every iPad knows every other iPad's 3D position. |

## What's in the repo

| Path | What it is | Status |
|---|---|---|
| `ios/` | **The iPad app** — SwiftUI + ARKit + SceneKit + MultipeerConnectivity, XcodeGen spec, IPA workflow | Primary |
| `.github/workflows/ios-ipa.yml` | macOS CI → unsigned IPA artifact | Build path for Windows |
| `server.js`, `public/`, `test/` | Browser 2-phone test rig used to validate the match protocol | Legacy test rig |
| `start.bat` | Windows launcher for the browser rig | Legacy |

## Build the iPad app

Full instructions: **[`ios/README.md`](ios/README.md)**.

Short version:

- **Mac:** `brew install xcodegen`, `cd ios && xcodegen generate`, open the
  project, set your signing team, run on the iPad.
- **Windows:** push to GitHub → Actions → **ios-unsigned-ipa** → download the
  unsigned IPA → re-sign with Sideloadly/AltStore and your Apple ID → enable
  Developer Mode on the iPad.

The iPad app is iPad-only, iPadOS 16+, landscape, 2–6 iPads on the same Wi-Fi.
Lobby → host/find/join → start. HUD has AIM, FIRE and RELOAD, a kill feed, HP,
timer, respawn and end-of-round scoreboard.

## No beacon — how identity works

The browser rig used screen beacons because browsers cannot see the room. The
iPad app uses ARKit collaboration: each device shares its camera pose through
`ARCollaborationData`, exchanged over MultipeerConnectivity. The result is one
shared coordinate space. A shot is a ray from your camera; a hit is an angular
test against the other players' device positions, confirmed by the host.

There is nothing to display, nothing to point at, and nothing for a bystander to
accidentally match.

## Match rules (iPad)

- Host is authoritative for damage, respawns and the clock.
- Teams alternate by join order (host = Team A, next = Team B, …).
- 100 HP, 34 base damage, 18-round mag, 1.6 s reload, 4 s respawn, 5 min round.
- Full damage inside 15 m, linear taper to 17 at 80 m, 70 m hit ceiling.
- Friendly fire and self-hits are rejected; only opposing roster entries can be
  damaged.
- A client that loses the host returns to the lobby; there is no mid-match join.

## Repo layout

```
ios/                          iPad app source + XcodeGen spec + app README
.github/workflows/ios-ipa.yml unsigned IPA build (macos-14)
server.js                     legacy authoritative server + static host
public/                       legacy browser client (camera beacon decode)
test/smoke.js                 16-case protocol test, no camera needed
start.bat                     legacy Windows launcher
```

## Legacy browser test rig

Still useful for exercising the protocol with two phones and no Xcode. It is
**not** the iPad app and it still uses screen beacons internally — that is how a
browser identifies players without ARKit. The IPA does not use them.

```bat
npm install
node server.js
```

Open the printed LAN `https://` URL on each phone, accept the self-signed
certificate, create/join a room, start. Desktop smoke test:

```bat
node test/smoke.js
```

It verifies hit + falloff math, cooldown, invalid/self targets, kill + respawn,
team alternation, friendly-fire rejection. Last run: **16/16 passed**.

Legacy browser limits: beacon decoding needs the other player's screen visible
(roughly 3–8 m indoors), brightness matters, and hue shifts under colored light.
The iPad app replaces all of that with ARKit poses.

## Tuning

- iPad: `ios/ARLaserTag/Model/GameModel.swift` (damage, HP, ammo, timers),
  `ios/ARLaserTag/Game/ARController.swift` (hit cone, pose rate, tracers).
- Browser rig: `server.js` (`BASE_DMG`, `MAX_RANGE`, `DMG_FLOOR`,
  `SHOT_COOLDOWN_MS`, `RESPAWN_MS`, `MATCH_MS`, `MAX_PLAYERS`) and
  `public/client.js` (`RANGE_K`, `MIN_CELL_PIXELS`, `SAMPLE_INTERVAL_MS`,
  `ZOOM_STEPS`, `LOCK_MAX_AGE_MS`).

## Status

Web protocol: tested (16/16). iPad sources: statically reviewed, not compiled in
this workspace — the included GitHub Actions workflow or a Mac performs the build.

<!-- ci probe 2026-12-12T21:20:01.6543703+04:00 -->
