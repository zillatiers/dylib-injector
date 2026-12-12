# AR Laser Tag — iPad app

Native iPadOS app: the iPad is the blaster, the room is the map. SwiftUI lobby,
ARKit world tracking, SceneKit rifle + gloved hand, MultipeerConnectivity match
traffic, host-authoritative damage, no player avatars, no visible beacons.

- iPadOS 16.0+, iPad only (`TARGETED_DEVICE_FAMILY = 2`), landscape.
- 2–6 iPads on the same Wi-Fi.
- XcodeGen spec (`project.yml`) generates the Xcode project; the GitHub Actions
  workflow produces an **unsigned IPA** you can re-sign from Windows.

---

## Why there is no beacon

The browser prototype used screen beacons because a browser has no idea where
the other phones are. The iPad has ARKit: each device contributes its camera
pose to a **shared AR world map** (`ARWorldTrackingConfiguration.isCollaborationEnabled`
plus `ARCollaborationData` exchanged over MultipeerConnectivity). Every iPad
knows the 3D position of every other iPad in the same room.

A shot is a ray from your camera. A hit is an angular test against the other
players' device positions, validated by the host. A bystander has no iPad in the
roster → no pose → nothing to hit. There is no marker to point at, no color code
to understand, nothing to set up.

---

## Build path A — Mac + Xcode (fastest to test)

```bash
brew install xcodegen
cd ios
xcodegen generate
open ARLaserTag.xcodeproj
```

In Xcode:

1. Select the `ARLaserTag` target → **Signing & Capabilities** → pick your Apple
   developer team. Change the bundle ID if `com.arlasertag.app` is taken.
2. Connect the iPad, enable **Developer Mode** on it (Settings → Privacy &
   Security → Developer Mode → On → restart).
3. Select the iPad as the run destination, press Run.
4. On first launch allow **Camera** and **Local Network** access.

Command-line build (optional):

```bash
cd ios
xcodebuild -project ARLaserTag.xcodeproj -scheme ARLaserTag \
  -configuration Release -sdk iphoneos -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO build
```

---

## Build path B — Windows: GitHub Actions → unsigned IPA → Sideloadly

The repo includes `.github/workflows/ios-ipa.yml`.

1. Push this folder to a GitHub repository (`main` or `master`).
2. GitHub → **Actions** → **ios-unsigned-ipa** → **Run workflow**.
3. Wait for `macos-14` to build. Download the **ARLaserTag-unsigned-ipa**
   artifact and unzip it → `ARLaserTag-unsigned.ipa`.
4. Install [Sideloadly](https://sideloadly.io) and the Apple Devices / iTunes
   drivers on Windows.
5. Connect the iPad, drag the IPA into Sideloadly, enter your Apple ID, Start.
   Sideloadly re-signs the unsigned app with your free certificate.
6. On the iPad: Settings → General → VPN & Device Management → trust the
   developer profile. Developer Mode must already be on (path A, step 2).

Free Apple ID notes: the certificate expires after **7 days** (re-sideload to
refresh), max 3 sideloaded apps, and the app is revoked if the Apple ID is used
for too many devices. A paid developer account gives 1 year.

AltStore works the same way and can auto-refresh over Wi-Fi.

---

## Controls

| Control | Action |
|---|---|
| **AIM** (left of FIRE) | Toggle aim-down-sights. Tightens the hit cone, slows fire to 0.16 s/shot, pulls the rifle to the center of view. |
| **FIRE** (big red) | One shot per tap. Hitscan; tracer + muzzle flash + recoil. |
| **RELOAD** (next to the ammo counter) | 1.6 s reload, refills the 18-round mag. Firing on empty shows `MAG EMPTY — RELOAD`. |
| **Pause** (top-left) | Resume or leave the match. |
| Crosshair | Screen center. `AIM` shrinks the ring and adds a top tick. |
| Hitmarker | Red X flashes when the host confirms your hit. |
| Damage flash | Red screen edge + HP bar when you are hit. |

The rifle and gloved hand are attached to the AR camera, like holding a blaster:
they move with your view, sway when idle, kick when fired, and dip during reload.

---

## Match rules

- Host taps **Host a game**; other iPads tap **Find games** and join.
- Teams alternate by join order: host = Team A, next = Team B, next = Team A…
- Host taps **Start match**. 5-minute round, 100 HP, 18-round mag, 4 s respawn.
- Damage is applied **only by the host**. Clients send `hitRequest`; the host
  validates team, alive state, cooldown and distance, then applies and broadcasts
  `hitResult` / `kill` / `respawn`.
- Friendly fire is rejected on the client (not a valid target) and again on the
  host (team check), so a teammate cannot be damaged.
- Bystanders cannot be damaged: only roster entries with an opposing team are
  ever valid targets.
- On the host leaving or the link dropping, clients return to the lobby.

Damage model (`GameModel.resolveHit`):

```
full damage 34 inside 15 m
linear taper to 17 at 80 m
hits accepted up to 70 m
3 hits tag inside 15 m (~4 hits to ~49 m, 5 at the 70 m cap)
```

The old web prototype used a 50% damage floor that only applied after a hard
range cut; this curve keeps close-range tags at 3 hits and makes long shots
actually hurt.

---

## How a shot is resolved

1. `ARController.fire()` consumes a round, plays audio, recoils, flashes.
2. `hitTest()` takes the current `ARFrame.camera.transform`, builds the forward
   ray, and compares it to every enemy pose in `GameModel.poses`.
3. Angular radius: 0.95 m hip / 1.25 m aim, capped at ~6.9° so close-range shots
   are not a magnet.
4. `ARSession.raycast` with `.estimatedPlane` blocks a shot when a detected
   surface is closer than the target.
5. The shooter calls `GameModel.localHit`. Host resolves immediately; a client
   sends `hitRequest` to the host.
6. Host validates and broadcasts the result. The shooter gets a hitmarker; the
   victim gets HP loss, damage flash, and death/respawn state.

Poses are broadcast at 10 Hz over unreliable UDP-style Multipeer sends; the
host relays every message, so a star topology behaves like a mesh. AR
collaboration data is sent reliably and also relayed.

---

## Project layout

```
ios/
  project.yml                     XcodeGen spec (app target + shared scheme)
  Info.plist                      camera / local network / Bonjour keys
  ARLaserTag/
    App.swift                     app entry, root phase switch
    Model/
      Messages.swift              Codable wire envelope, matrix conversion
      Connectivity.swift          Multipeer host/browse/join + relay
      GameModel.swift             match state, host hit authority, timers
    Lobby/LobbyView.swift         name, host/find/join, squad, start
    Game/GameView.swift           HUD, AIM/FIRE/RELOAD, overlays, menu
    Game/ARController.swift       AR session, rig, hit test, tracers, poses
    Game/WeaponRig.swift          procedural rifle + gloved hand + muzzle
    Game/BlasterAudio.swift       AVAudioEngine synth (no audio assets)
    Util/Theme.swift              colors, panel style
.github/workflows/ios-ipa.yml     macos-14 unsigned IPA artifact
```

`Info.plist` lives at `ios/Info.plist`, outside the source folder, so XcodeGen
never puts it into Copy Bundle Resources (that causes a duplicate-output build
error on Xcode 15).

---

## Custom gun model

The default rifle and hand are built from SceneKit primitives. To use real art:

1. Drop `gun.scn` into `ios/ARLaserTag/` (XcodeGen picks it up as a resource).
2. The loader clones the first child node of the scene.
3. The muzzle marker is placed at `(0, 0.01, -0.55)` in the holder's space —
   adjust that offset in `WeaponRig.build()` if your model's barrel differs.

The gloved hand disappears with the procedural model; supply a hand in the same
`.scn` and parent it under the gun node.

---

## Tuning

| What | File | Constant |
|---|---|---|
| Mag size / HP / respawn / match length | `GameModel.swift` | `magSize`, `maxHP`, `respawnSeconds`, `matchSeconds` |
| Damage curve | `GameModel.swift` | `baseDamage` 34, `fullDamageRange` 15, `maxRange` 80 |
| Hit ceiling | `GameModel.swift` / `ARController.swift` | `maxHitDistance` 70 |
| Host fire validation | `GameModel.swift` | `fireCooldown` 0.09 (under the client's 0.11/0.16 trigger) |
| Hit cone | `ARController.swift` | 0.95 m hip / 1.25 m aim, 0.12 rad cone cap |
| Pose rate | `ARController.swift` | `>= 0.1` s → 10 Hz |
| Reload time | `GameModel.swift` | 1.6 s in `startReload()` |

Rebuild (`xcodegen generate` again only if files were added/removed) after edits.

---

## Troubleshooting

| Symptom | Check |
|---|---|
| No games in the list | Host must be on the lobby with **Host a game** active. Both iPads on the same Wi-Fi/subnet. Local Network permission granted. Router AP isolation off. Toggle Wi-Fi on both. |
| Connected, but the host list is empty | Client must tap **Find games** first. If the host left, the client drops back to the lobby by design. |
| AR view is black | Camera permission denied → Settings → AR Laser Tag → Camera. |
| World map drifts or shots miss at range | Move the iPad around the room after joining so both devices map shared features. Restart the match if tracking was lost (the app fully resets tracking on launch). ARKit pose accuracy degrades over long distances; 20–40 m is realistic indoors, 70 m is the hard cap. |
| Hits don't confirm | Check that the target is on the **other team** and alive. Cross-team only. The host must still be in the match. |
| No sound | The audio session uses `.ambient`, which respects the Ring/Silent switch. Turn sound on. |
| App won't open after a while | Free Apple ID certificate expired → re-sideload. |

---

## Limits

- iPad only, iPadOS 16+. ARKit world tracking requires an A9 or newer — every
  iPad that runs iPadOS 16 qualifies.
- 2–6 iPads. More peers means more relay traffic and more world-map data.
- Shared-world accuracy depends on both devices seeing overlapping features;
  blank walls and glass hurt.
- Occlusion uses ARKit estimated planes, so a thin wall that ARKit never
  detected will not block a shot.
- No mid-match join: join in the lobby, then the host starts.
- No reconnect after a drop; the client returns to the lobby.
- The project has not been compiled in this workspace (Windows). macOS/Xcode or
  the included GitHub Actions workflow performs the first real build.
