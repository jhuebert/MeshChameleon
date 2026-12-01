# Changelog

All notable changes to MeshChameleon are documented in this file. The format is
based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this
project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.1.1] - 2026-12-01

later

## [1.1.0] - 2026-11-26

MeshChameleon 1.1.0 brings desktop builds to Linux, macOS and Windows alongside Android, adds BLE on macOS and Linux, and simplifies the control panel.

## Highlights

- **Desktop builds for every major platform.** Linux, macOS and Windows bundles are attached to every release. BLE device links work on Linux and macOS; Windows supports network (TCP) links and the simulated companion because `flutter_blue_plus` has no Windows backend. Desktop builds are unsigned, so confirm the first launch with your OS.
- **A first scan that actually works on macOS.** The app now waits for the Bluetooth adapter to be ready before calling `startScan`, so one click is enough. Denied permission, Bluetooth off, and a slow start each get a specific message, and the Android-only MTU request is skipped on desktop instead of logging a misleading warning.
- **Simpler identity, home and settings screens.** The identity menu lists **Clear local data** first, then disable/enable, then **Delete identity** last; reconnect guidance is gone. Home no longer shows a copy button or the "On this phone" section — the **MeshCore app** section shows the port the proxy is using. Settings no longer has a **Use phone GPS** toggle; the GPS interval and permission controls remain, and whether coordinates are shared is controlled by your client's telemetry permissions and advert policy.
- **macOS storage and permission fixes.** Identity keys use the legacy login keychain, so unsigned builds no longer fail with `errSecMissingEntitlement` and report the identity database as unavailable. Location permission now has the required plist description and sandbox entitlement, and an occupied port 5000 (usually macOS AirPlay Receiver) gets an actionable message instead of a raw socket error.
- **Consistent asset names.** Every platform now uses `MeshChameleon-<version>-<platform>.<ext>`: Android APKs and the AAB carry `-android`, and desktop bundles use `-linux`, `-windows` and `-macos`.

## Downloads

- **Android**: `MeshChameleon-1.1.0-android-universal.apk` (or an ABI-specific split), plus `MeshChameleon-1.1.0-android.aab` for Play.
- **Linux / Windows / macOS**: `MeshChameleon-1.1.0-linux.tar.gz`, `-windows.zip`, `-macos.zip`.
- `SHA256SUMS.txt` and `build-metadata.txt` are included for verification.

## Known limits

iOS remains deferred. BLE, multi-identity radio behavior and Android background survival are not hardware-validated. Telemetry is client-requested: a new phone GPS fix appears on the client's next telemetry request or in a freshly requested `SELF_INFO`, not as an unsolicited push.

### Added

- macOS and Windows desktop runners, with MeshChameleon branding and desktop
  launcher icons. CI builds all three desktop targets, and releases attach
  Linux, Windows, and macOS bundles as assets.
- BLE device links on macOS and Linux. Windows remains network-only because
  `flutter_blue_plus` has no Windows implementation.

### Fixed

- macOS identity keys now use the legacy login keychain, so unsigned builds do
  not fail with `errSecMissingEntitlement` (-34018) and report the identity
  database as unavailable.
- An occupied proxy port now explains the macOS AirPlay Receiver conflict and
  points to the port setting instead of showing a raw socket error.
- BLE handshakes no longer call `requestMtu` off Android, where the plugin
  rejects it and logged a misleading `android-only` warning on macOS/Linux.
- The first BLE scan now waits for the Bluetooth adapter to settle, so macOS
  does not need a second click while CoreBluetooth is still starting. Denied
  permission, a disabled adapter, and a slow start now get specific messages.
- macOS declares `NSLocationUsageDescription` and the location entitlement, so
  requesting location permission no longer fails with "permission definitions
  not found in plist".
- The release workflow squash-merges its version-bump PR (merge commits are
  disabled), reuses an existing PR when retried, and waits for the PR's own CI
  run so the required `check` status is attached to the merge.

### Changed

- Identity menus list **Clear local data** first, then disable/enable, then
  **Delete identity** last. Reconnect guidance was removed from the identity UI;
  the client controls its own reconnection.
- Home no longer offers a copy-endpoint button or an "On this phone" section;
  the **MeshCore app** section now shows the port in use.
- Settings no longer offers a "Use phone GPS" toggle. The GPS interval and
  permission controls remain; whether coordinates are shared is controlled by
  the client's telemetry permissions and advert policy.
- Release and test-build assets use one naming scheme:
  `MeshChameleon-<version>-<platform>.<ext>`. Android files carry `-android`
  (`-android-universal.apk`, `-android.aab`, and the split APKs), and desktop
  bundles drop `-x64` from their names.

## [1.0.0] - 2026-11-22

MeshChameleon 1.0.0 is the first stable release. It brings a redesigned
companion control panel, phone battery and optional GPS telemetry, resilient
BLE/TCP connection recovery that survives process death, closer stock-firmware
parity, and fixes for BLE connect/notify, raw-transmit timeouts, legacy identity
migration, concurrent catalog changes, backup recovery, and atomic session
writes. The simulated companion is now available in release builds, and
backup/restore has moved to the Home screen. Android visual, TalkBack, BLE, and
background-survival validation remains pending.

### Added

- Reorganized Home around the active identity, device link, proxy and client;
  added a quick identity switcher, copyable client endpoint, and radio activity.
- Added Settings and About, clarified per-identity GPS versus shared phone
  sampling, and improved connection, port, and recovery feedback.
- Added a static light/dark theme, deterministic UI goldens, and refreshed
  navigation documentation. Android visual, TalkBack, BLE, and background
  survival validation remains pending.
- Virtual telemetry now includes the phone battery percentage and optional
  phone GPS (latitude/longitude/altitude) on the self channel. Phone GPS also
  feeds adverts and `SELF_INFO`, with `gps`/`gps_interval` custom settings, a
  single demand-driven app location timer, location permission UI, and the
  Android background-location/foreground-service plumbing.
- A dropped BLE or TCP companion now parks instead of ending the session: the
  proxy stops so the client sees the disconnect, but MeshChameleon keeps waiting
  (BLE `autoConnect` or a capped TCP retry schedule) and restores the live
  identities and proxy when the radio returns.
- Cancel now works during an initial connect, a reconnect grace period, and a
  parked wait, and the waiting state keeps the last device label visible.
- A parked recovery survives process death through session schema v2
  (`recoveryPending`/`recoveryServeProxy`) and re-arms on the next launch even
  when **Resume on launch** is off.

### Fixed

- Matched stock companion behavior for `APP_START` reserved bytes,
  per-command minimum lengths/error codes, `GET_CHANNEL`, 16-byte channel
  secrets, signed-message sender prefixes, reserved group-data type 0 receive,
  and the 16-message offline queue with channel-message eviction (oversized
  legacy queues are trimmed to the newest 16 on load).
- Contain failures from scheduled ACKs/replies when the radio link drops, and
  report device-link send failures with protocol error codes instead of
  counting them as internal errors.
- BLE Disconnect/Cancel calls `disconnect(queue: false)`, stale GATT handles are
  cleared before an active connect, and notify setup is retried before failing.
- Restored access to existing 0.2.0 identity keys by allowing the v10
  secure-storage backend to import the old Jetpack Security entries on first
  access.
- Serialized identity-catalog mutations so concurrent create/rename/activate
  operations cannot drop a newer identity.
- Kept unreferenced identity state directories for recovery instead of deleting
  them when the catalog was loaded from a stale backup.
- Quarantined an unreadable primary catalog and recovered interrupted backup
  restores, including old key snapshots, on the next launch.
- Serialized connect, disconnect, reconnect, and proxy start/stop transitions;
  cancelling during startup no longer leaves a ghost connected session.
- Dropped the device link after a query timeout so a late reply cannot satisfy
  the next command.
- Kept the device link alive after a raw-transmit timeout, quarantined the late
  reply, and gave raw transmits a 30 s acknowledgement window so a slow physical
  transmission no longer surfaces as a failed send and a duplicate client retry.
- Validated saved-session ports and kept a successful connection when the
  session or connection-history write fails.
- Isolated unreadable secure-storage slots to one unavailable identity.

### Changed

- The simulated companion is available in release builds.
- **Backup & restore** now opens from the home screen instead of Information.
- Identity menus use short action labels for unavailable choices.
- Identity keys use the `flutter_secure_storage` v10 cipher backend
  (AES-256-GCM with RSA-OAEP key wrapping); existing v9 keys migrate on first
  access.
- The foreground-service, package-info, and secure-storage plugins now support
  Flutter's built-in Kotlin.
- Saved-session and connection-history files are written atomically.

## [0.2.0] - 2026-11-01

First signed pre-Play build.

- In-app encrypted backup and restore.
- Battery optimization now opens Android settings.
- Release APKs use the future Play app signing key.

### Added

- Backup & restore: save or restore every identity, contact, channel, message,
  saved connection, and setting in one passphrase-encrypted file.

## [0.1.0] - 2026-10-28

### Added

- Initial development baseline: a virtual MeshCore companion served over TCP,
  multiple identities on one shared radio, BLE and TCP device links, a
  foreground service for background operation, a hardware-free simulator, and
  diagnostics with build metadata.
