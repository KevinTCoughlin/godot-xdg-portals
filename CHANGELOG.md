# Changelog

All notable changes to this project are documented here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and
this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
Before 1.0 the public API may change in a minor release.

## [Unreleased]

### Fixed

- **`scripts/run_fuzz.sh` reports a job that fails early.** A job log with no
  progress line ended the script at once: the findings message was not printed
  and the remaining targets were not fuzzed.
- **A power-saver re-read no longer overwrites a newer change signal.** After
  a slow portal startup the first read times out and the client asks again.
  That reply was applied even when a `PropertiesChanged` had already reported
  a newer state, so the game kept the old mode. The re-read is dropped when a
  signal won the race, the same way the startup read already was.
- **A closed request no longer reports an answer that was already queued.**
  If the portal answered while the main thread was busy, a `close_request()`
  before the next frame returned `true`, and `request_completed` still fired
  for that handle afterwards. An inhibit the game had just closed was reported
  as granted. The queued answer is now dropped, as the API documents.

### Added

- Editor class reference for the GDExtension classes `XdgPortalNative` and
  `MacPowerMonitor`. `doc_classes/*.xml` is compiled into every native library
  through godot-cpp's doc data generator, so F1 / Search Help shows a
  description for each class, method and signal. `scripts/generate_docs.sh`
  regenerates the XML with Godot 4.8. Linux CI regenerates the dump and fails
  if `doc_classes/` is out of date or a description is empty.
- Opt-in Linux trial workflow **Godot 4.9 trial**. Start it from the Actions
  tab; it defaults to Godot 4.9-dev1. It runs the mock suite, the native smoke
  test, and a headless editor open/reload/quit check for GDExtension early-init
  (godotengine/godot#125122, godot-cpp#2084). Required CI stays on 4.4.1, 4.7.2
  and 4.8. A trial failure does not fail those checks. 4.9 is not a supported
  target.

## [0.5.1] — 2026-12-23

### Fixed

- **An inhibit sent across a portal restart is no longer left held.** When
  the portal name changed owner, every unanswered request was reported as
  `OTHER` and forgotten. A call can reach the new instance instead: one sent
  just before the client saw the change, or one the session bus held while
  it started the portal again. That instance granted it, the Response matched
  nothing, and the session stayed inhibited until the game exited, with no
  handle left to close. Such requests are still reported lost, but now stay
  routed: they are closed on the new owner, and a late grant is released.
  Found by a soak against a fake portal that restarts mid-session, and
  confirmed on GNOME: 0.5.0 left that inhibitor held until the game quit.
  Closes for requests the client gave up on no longer start a portal that is
  not running.
- **A `RegisterGame` that timed out is released.** The portal may register
  the pid after the 2 s timeout, for instance once `gamemoded` has started.
  `request_game_mode()` returned `false` and recorded nothing, so
  `release_game_mode()` made no call and GameMode stayed on until the game
  exited; asking again was refused as a duplicate. The native backend now
  reports an unanswered call as `GAME_MODE_UNANSWERED` (`-2`), and the facade
  unregisters such a pid on release or exit, or takes the hold over when a
  later request is refused as a duplicate and `QueryStatus` says it is
  registered.
- **`close_request()` on an inhibit the portal has not answered yet no longer
  leaves it held.** xdg-desktop-portal handles `Inhibit` in a thread and
  exports the Request object only then, so a Close sent in the frame
  `inhibit()` was called failed with "Object does not exist". The call
  returned `false`, and the grant that followed stayed held until the game
  exited, with `request_completed` reporting it as a success. Now the close
  counts: what the request grants later is released, it is not reported, and
  `close_request()` returns `true`. Reproduced against xdg-desktop-portal
  1.22.1 on a private bus.
- **Closing a handle twice is quiet.** A second `close_request()` on a handle
  this addon issued and already closed or released returns `false` without a
  blocking bus call or a `portal_error`.
- **A CreateMonitor answer with a malformed `session_handle` no longer
  activates the session monitor.** The value was passed through `str()`, so
  an int, a bool, a container or a path outside
  `/org/freedesktop/portal/desktop/session/` became the session: the monitor
  reported active, never received a state, and `stop_session_monitor()` failed
  on a handle the backend refuses to call. It is now the existing "answered
  without a session handle" failure, reported on `portal_error`.
- **An undocumented `Request::Response` code is reported as `OTHER`.** The
  code was passed through as is, so a portal answering 3 reached
  `request_completed` with a value `Response` has no name for, and one above
  `INT32_MAX` arrived negative.

### Added

- Native smoke mode `activation`: the bus starts a new fake portal for an
  `Inhibit` sent while the name is unowned. Every smoke pass now runs on a bus
  that can start nothing else, so a portal installed on the machine is never
  started. `slow-reply` also holds `RegisterGame` (`--slow-gamemode-reply`).
- `scripts/run_fuzz.sh` and `tests/fuzz/`: libFuzzer targets for the
  GVariant converter on untrusted serialized values, and for D-Bus messages
  off the wire through the signal handlers' parsing, with ASan and UBSan.
  The converter is compiled unchanged against stand-in godot-cpp types.
- The fake portal answers an Inhibit with the reason `export-late` before its
  Request object exists, like xdg-desktop-portal; the native smoke test
  closes it at once and checks nothing is left held.
- `tests/test_fuzz.gd`: seeded property loops over URI and scheme parsing,
  inhibit flag masks, notification text rules and completion forwarding, and
  random event sequences checked against the session monitor's invariants.
- The fake portal answers an OpenURI for `https://hostile.example/` the way a
  broken or hostile portal could: Responses with the wrong signature, on
  paths nobody asked for, and forged from a connection that does not own the
  portal name, then an undocumented code with a 100 000-element array, 24
  nested variants, non-ASCII text and non-UTF-8 bytes, then a duplicate. The
  native smoke test checks exactly one completion arrives, with intact results.

### Changed

- The Inhibit docs now say what happens when the session inhibitor cannot
  be released after a portal restart, as inside a Flatpak. On GNOME it stays
  after the game exits, and the user clears it by restarting
  `xdg-desktop-portal-gtk` or logging out. They also say how far the release
  is verified: GNOME from the backend source and the fake portal, not yet
  on a desktop, and KDE and wlroots not at all (#53). Row 15 of the desktop
  checklist now says how to check the inhibitor is gone. A draft upstream
  report for `xdg-desktop-portal-gtk` is in `docs/upstream/`.
- Row 15 of the desktop checklist was run again on GNOME with 0.4.0, 0.5.0
  and `main`. The release added in 0.5.0 works on a real desktop: the
  inhibitor `xdg-desktop-portal-gtk` would keep is gone when the handle
  completes with `OTHER` (#53). The docs no longer call it unverified, and
  `docs/desktop-test-results.md` has the table.

## [0.5.0] — 2026-12-11

### Changed

- **Godot 4.8-stable is the production engine**, in place of 4.7.2. The mock
  suite, the native smoke test and the sanitizer smoke run on 4.4.1, 4.7.2
  and 4.8. 4.7.2 stays a required CI version and 4.4.1 stays the
  compatibility floor (`compatibility_minimum` is unchanged at `4.4`, and
  godot-cpp stays at `godot-4.4.1-stable`). 4.8-stable has no engine GameMode
  integration: it was reverted upstream before the release
  (godotengine/godot#125588), so nothing in 4.8 registers the game with
  GameMode on its own and `request_game_mode()` behaves as before. The opt-in
  workflow "Godot 4.8 preview" (4.8-rc3) is retired; no newer preview build is
  published. `scripts/install_godot.sh` checks each download against that
  release's `SHA512-SUMS.txt`. A bare `4.8` is the tag `4.8-stable`.
- **`request_completed(OTHER)` after a portal restart now follows
  `capabilities_changed`, and that order is guaranteed.** When
  `xdg-desktop-portal` exits or is replaced, the facade updates its
  capabilities first: dropped while the name is unowned, re-read from the
  new instance once one takes it. Only then does each request the change
  ended complete with `Response.OTHER`. A handler that retries on `OTHER`
  therefore reaches the restarted portal, or fails locally while there is
  none, instead of calling into the instance that just went away. Before
  this release the `OTHER`s came first.
- **A request that shows no UI and never gets an answer now fails after
  10 seconds.** `xdg-desktop-portal` sends no Response to an `inhibit()`
  whose every bit the permission store denies, so `request_completed`
  never fired for it. `Inhibit` and the session monitor's `CreateMonitor`
  now have a deadline of `REQUEST_DEADLINE_MS` (10 s, in
  `src/portal_constants.h`): past it the request completes with
  `Response.OTHER` and a `portal_error`, the extension closes its portal
  Request object, and stops tracking it. For the session monitor this
  reads as a failure, like any other. `open_uri()` can show a chooser and
  waits on the user, so it has no deadline.
- **A request the extension gives up on is closed, not kept.** The
  2-second call timeout and the new deadline both send
  `org.freedesktop.portal.Request.Close` for the request and forget it
  once the portal confirms. If the Request object does not exist yet (the
  portal is still handling the call), it stays routed for one more
  deadline, so a grant that arrives late is still released, then is closed
  once more and forgotten. Abandoned requests no longer accumulate for the
  life of the process.

### Fixed

- **An Inhibit whose Response overtook its call reply completes once.** If
  the portal answered success and the call itself then failed or timed out,
  the request completed a second time with `RESPONSE_OTHER`, and the held
  inhibition was forgotten or closed behind the game's back.
- **A held Response claimed out of order no longer leaks its results.**
  Responses held for an in-flight call were kept in a `std::deque`; erasing
  one from the middle move-assigned the rest, and godot-cpp 4.4's
  `Dictionary` move-assignment leaks the value it overwrites.
- **An inhibition granted after its call timed out is released.** When the
  portal took longer than two seconds to answer `Inhibit` (one still starting
  at login, say), the request completed with `Response.OTHER` and was
  forgotten. The portal then granted it anyway, and the session stayed
  inhibited until the game exited, with no handle to close. A timed-out
  request now stays routed, and a late success is closed by the extension
  instead of being reported. The same applies to `OpenURI` and to the
  session monitor's `CreateMonitor`, whose late session is closed too. The
  native smoke test has a `slow-reply` mode for this, and a `never-answer`
  mode for requests the portal never answers.
- **A session monitor the running portal fails is reported.** When
  `CreateMonitor` ended with response 2 (`OTHER`) while the portal stayed
  up, for instance because its backend could not start a monitor, the
  facade took it for a request lost to a restart. Nothing was reported,
  the monitor never became active, `stop_session_monitor()` still claimed
  there was one to stop, and it was asked for again at the next portal
  restart. It now emits `portal_error` and stops wanting the monitor, like
  a cancelled request. To tell the two apart, the native backend now emits
  `portal_presence_changed` before it completes the requests a restart
  ended, rather than after, and the backend contract documents that order.
- **A portal restart no longer leaves a session inhibitor behind on the
  host.** `xdg-desktop-portal-gtk` releases an inhibition only from the
  backend Request's Close handler, and it does not watch the frontend's bus
  name, so the inhibitor stayed after `xdg-desktop-portal` restarted and
  after the game quit (#53). When the portal name is lost or replaced, the
  addon now closes `org.freedesktop.impl.portal.Request` at each inhibit
  path on every running `org.freedesktop.impl.portal.desktop.*` backend,
  which is the call that releases the cookie. The handle still completes
  with `Response.OTHER`. Calling `inhibit()` again takes one new inhibition
  in place of the one just released. Inside a Flatpak the backend name is
  not reachable; the `portal_error` then says the inhibitor could not be
  released.
- `docs/cross-platform.md` said a Windows, mobile or web export needs no
  configuration and logs no missing-library error. With Godot 4.7.2 the export
  warns and the game logs three startup errors before falling back to the null
  backend. The page and the README's install steps now say to add
  `addons/xdg_portals/*.gdextension` to those presets' exclude filter, which
  makes the export and the startup clean.

## [0.4.0] — 2026-11-29

### Added

- Session monitoring through `org.freedesktop.portal.Inhibit.CreateMonitor`
  (interface version 2+). `start_session_monitor()` and
  `stop_session_monitor()` control it. `screensaver_changed` reports screen
  lock, so a game can pause behind a locked screen. `session_state_changed`
  reports `RUNNING`, `QUERY_END` and `ENDING` (version 3+), with
  `is_screensaver_active()` and `get_session_state()` as getters. A query-end is
  acknowledged with `QueryEndResponse` once the signal's handlers have returned,
  so a handler can take a logout inhibition first. The monitor is started again
  when the portal restarts. The demo has a toggle for it, and the desktop
  checklist has two new rows.
- `DesktopServicesBackend` gains `create_inhibit_monitor()`,
  `inhibit_query_end_response()`, `close_session()` and the
  `inhibit_state_changed` and `session_closed` signals. Each has an honest
  default, so existing custom backends keep working and report no monitor.
  `DesktopServicesMockBackend` drives them with `emit_inhibit_state()` and
  `emit_session_closed()`.
- The fake portal used by the native smoke test implements `CreateMonitor`,
  `StateChanged`, `QueryEndResponse` and `Session.Close`. It sends `ENDING` only
  after the client acknowledges the query for the right session.

## [0.3.0] — 2026-11-29

### Added

- CI uploads a reproducible `godot-xdg-portals-<version>-g<sha>-asset-store.zip`
  as a workflow artifact. It is not a release. Release archives use the same
  packer, so timestamps and entry order no longer depend on the runner clock.
- The addon folder includes `icon.svg`, `LICENSE`, and a short `README.md`.
  `.gitattributes` marks everything outside `addons/` `export-ignore`, which is
  what an Asset Library download keeps. `bin/.gdignore` stops the editor from
  importing the native libraries.
- Releases carry signed SLSA build provenance for every archive (a
  `.sigstore.json` bundle; check with `gh attestation verify`).
- CodeQL scans the workflows and the C++ library on every pull request.
- `DesktopServicesBackend.portal_presence_changed(available)`. The native
  backend emits it when the portal bus name appears or disappears after
  startup. The facade drops cached capabilities when the name is lost and
  refreshes them when a new owner appears. Backends that never emit it
  behave as before.
- `DesktopServicesBackend.game_mode_daemon_presence_changed(available)`. The
  native backend emits it when `com.feralinteractive.GameMode` is lost or
  gains a new owner after startup. The mock backend can emit it with
  `emit_game_mode_daemon_presence()`.
- `DesktopServicesNotificationButton`, and optional `default_action` and
  `buttons` arguments on `add_notification()`. A button is a label plus an
  action token. There is no action target, because that would be an arbitrary
  D-Bus variant. At most `MAX_NOTIFICATION_BUTTONS` (8) buttons, with unique
  actions. An empty id, an empty or control-character label or action, a
  repeated button action, or too many buttons is rejected locally.

### Changed

- **Breaking (backend authors only):** `add_notification()` on the backend
  contract takes `default_action` and `buttons` after `priority`. Custom
  backends that override the old four-argument method must accept the two new
  arguments. Game code can keep calling `add_notification()` with the previous
  arguments; both new ones default to empty.
- Godot 4.7.2 is the production CI lane, with 4.4.1 still required as the
  compatibility floor. The 4.8 trial moved to the opt-in workflow
  "Godot 4.8 preview" (Actions, or the `ci:godot-preview` label) and now runs
  4.8-rc1 (`7c97c2977`), the first release candidate, instead of 4.8-beta4. A
  failure there does not fail the required checks.
- The security policy lists 0.2.x as the supported line. 0.1.x is unsupported.

### Fixed

- **A GameMode hold is taken again when gamemoded restarts.** The daemon
  drops every registration when it exits, but the facade kept treating the
  pid as held, so `request_game_mode()` returned `true` without registering
  and the game ran without GameMode until it exited. The native backend now
  watches the daemon's bus name, and the facade registers each hold with the
  new instance (once the portal is reachable). A hold released while the
  daemon was away is released locally and not registered again. A portal
  restart while the daemon is still away does not register early, which
  failed (dropping the hold with a misleading error) or started a daemon the
  user had stopped; the hold waits for the daemon to come back. Inside a
  Flatpak the daemon's name is not visible, so nothing changes there.
- **A power-saver read no longer overwrites a newer change signal.** The
  startup read was applied after it returned, so a `PropertiesChanged` that
  arrived while it was in flight could be replaced by the older value. The
  game then kept that mode until the next change. The read is dropped when a
  signal won the race.
- **Power-saver changes reported as invalidations are applied.** A
  `PropertiesChanged` that lists `power-saver-enabled` under invalidated
  properties, with no new value, was ignored. The cached state then stayed
  wrong, because the next signal that did carry a value could repeat it and
  emit nothing. The property is re-read, and `power_saver_changed` follows.
- **A portal that exits is no longer advertised.** `has_capability()` becomes
  false as soon as the bus name is lost, without a property read, and
  `capabilities_changed` fires. The next call returns immediately instead of
  blocking for the synchronous timeout and D-Bus-activating a portal the
  session is already restarting. `close_request()` and the GameMode release
  on shutdown are included. A GameMode hold is kept across the gap and is not
  registered a second time when the portal returns.
- **An unknown notification priority is rejected.** A value outside
  `NotificationPriority` used to be clamped, so `99` was posted as `urgent`
  and a negative value as `low`. The call now returns `false`, emits
  `portal_error`, and sends nothing.
- **Leaving the tree drops the backend.** GameMode holds are released, the
  backend is disconnected and shut down, and the facade forgets it. Entering
  the tree again selects a backend instead of keeping one whose session is
  already gone. A second leave is a no-op.
- **`request_game_mode()` is one hold per pid.** A second call for a pid this
  facade already registered returns `true` and does not call `RegisterGame`
  again. The portal rejects that duplicate with `-1` (gamemoded already knows
  the pid), so the second call used to report failure for a hold that
  existed. `release_game_mode()` calls `UnregisterGame` only for a pid this
  facade registered, and returns `false` otherwise. A release after a
  rejected request — including one rejected because the engine, or another
  client, already registered the process — no longer unregisters that other
  client's hold.
- **A granted inhibition is reported when the portal drops it.** If the
  portal service exits or is replaced after `inhibit()` succeeded, the same
  handle completes again with `Response.OTHER` and a `portal_error`. The
  handle is dead; it used to stay looking live with nothing emitted. Whether
  the session still holds the inhibition depends on the portal's backend: on
  GNOME it does, until `xdg-desktop-portal-gtk` restarts or the session ends
  (#53). Capabilities are re-read when the new instance appears, so
  `refresh_capabilities()` is no longer required to notice a restart.
  GameMode is left as gamemoded holds it: a restart does not drop that
  registration, and it is not registered a second time.

## [0.2.1] — 2026-11-04

### Added

- A combined `godot-xdg-portals-<version>-asset-store.zip` release archive for
  the Godot Asset Store: Linux `x86_64`/`arm64` and universal macOS libraries
  for every target in `xdg_portals.gdextension`, rooted at `addons/`, with
  `LICENSE`, `README.md`, `THIRD_PARTY_NOTICES.md` and `CHANGELOG.md` inside
  `addons/xdg_portals/`. The release workflow now builds the macOS
  `template_debug` library too, and fails if any listed library is missing.
- A 16:9 store thumbnail at `.github/store/thumbnail.png`.

- CI coverage for Godot 4.8-beta2 as a non-blocking preview. The mock suite
  and the native smoke test run against that build; a failure does not fail
  the workflow. 4.4.1 and 4.7.2 stay the required versions. The native library
  is still built with godot-cpp `godot-4.4.1-stable`, and
  `compatibility_minimum` stays `4.4`.

## [0.2.0] — 2026-10-04

### Added

- Linux arm64 release archives, built on native GitHub-hosted arm64 runners
  with release, debug and editor libraries and a SHA-256 checksum.
- Shared EditorConfig, Zed and VS Code project settings, plus optional Delta
  setup instructions for contributors.
- Static analysis and runtime checking, enforced in CI: clang-format,
  clang-tidy, stricter compiler warnings with an opt-in `XDG_PORTALS_WERROR`,
  gdformat and gdlint, shellcheck, and the native smoke test under
  AddressSanitizer + UBSan (`XDG_PORTALS_SANITIZE`). `scripts/check.sh`
  runs the same checks locally.

- **Experimental macOS backend**, covering power-saver state only. A
  `MacPowerMonitor` GDExtension class reads `-[NSProcessInfo
  isLowPowerModeEnabled]` and forwards
  `NSProcessInfoPowerStateDidChangeNotification`, surfaced through the existing
  `is_power_saver_enabled()` and `power_saver_changed`. The other four
  capabilities report unavailable, as they do on any null-backend platform.
  Libraries are universal (x86-64 + arm64) and are not yet prebuilt in the
  release archive. Verified only as far as CI can: it builds, is universal,
  exports its entry point and links Foundation. The behaviour itself is a manual
  checklist in `docs/native-testing.md` and has not been run on hardware.

- The native smoke test runs once per fake-portal mode — `default`,
  `immediate` (`Response` sent with no delay), `slow-start`, `restart` and
  `wedged-bus` — each on its own bus. `run_native_smoke.sh --mode NAME` runs
  one. CI runs them all, normally and under the sanitizers.

- `GameModeStatus.ACTIVE_FOR_OTHERS` (`3`): GameMode is active for another
  process, but this one is not registered. Existing values are unchanged.

- `DesktopServices.get_supported_inhibit_flags()` and the matching backend method,
  reporting which `InhibitFlags` bits the current backend can request. Against a
  portal this is every documented bit; a backend that cannot inhibit reports
  `0`. It declares what is requestable, not what a session honoured — the portal
  never reports which bits it acted on — and it does not gate `inhibit()`.

### Deprecated

- `GameModeStatus.REJECTED`. It is never returned: GameMode has no such state,
  and the value only ever came from misreading the portal's code `2`.

### Fixed

- **`query_game_mode()` reported GameMode backwards.** The native backend passed
  the portal's `QueryStatus` code straight through, but the portal numbers its
  states differently from `GameModeStatus`: its `1` means GameMode is active for
  some other process, and its `2` means this process is registered. So a game
  that was not registered read `REGISTERED` whenever another game held GameMode,
  and a game that had just registered read `REJECTED`. The backend now
  translates the codes. The fake portal's `QueryStatus` follows registration
  instead of always answering `1`, which had locked the mistake in.
- Interactive requests keep the returned handle as their public identifier
  when a portal returns a different object path. Completion reports the
  original handle, and `close_request()` uses the portal's actual path.
- The native power-saver smoke check waits for a real state transition, so its
  result does not depend on the fake portal timer's phase.
- **Native backend: a `Response` could be lost, leaving `request_completed`
  unsent.** When the portal answered on a path other than the predicted one,
  the client subscribed to the real path only after the call's reply, and a
  `Response` sent straight after the reply could arrive first. One
  subscription now receives every `Response` from the portal and routes it by
  path; the real path is recorded before the predicted one is dropped.
- **Native backend: a portal that exits or restarts no longer strands
  requests.** Requests it had not answered complete with `Response.OTHER` and
  a `portal_error`. Its cached interface versions are dropped, the
  power-saver state is marked unknown and re-read from the new instance, and
  signals follow the new instance.
- Native backend: `power_saver_changed` and `notification_action_invoked`
  arrive even if the portal was slow (over 2 s) or absent at startup. Their
  subscriptions used to be made only when the interface answered then.
- Native backend: connecting to the session bus gives up after
  `CONNECT_TIMEOUT_MS` (5 s). A bus that accepted the connection and never
  answered hung the game at startup; the constant existed but was unused.
- Native backend: startup reads the power-saver state and all five interface
  versions in parallel under one 2 s timeout, instead of up to eight
  sequential ones. Versions are cached per portal instance, so
  `is_scheme_supported()` no longer reads the OpenURI version on every call.
- Native backend: tearing down with a call in flight no longer leaks its
  payload. The worker delivers cancelled replies, and releases queued tasks
  that never ran, before it exits. A worker task that outlived its caller's
  timeout could write a subscription id to the caller's stack and leave that
  subscription behind; that path no longer exists.
- macOS: the Low Power Mode observer starts when the backend is created. It
  started on the first `is_power_saver_enabled()` call, so a game that only
  connected `power_saver_changed` was never told about a change. Not run on
  hardware; CI builds it.
- A GameMode registration made with `request_game_mode()` is released when
  `DesktopServices` leaves the tree or `set_backend()` replaces the backend.
  It used to stay registered until the process exited.
- D-Bus payloads convert faithfully: `ay` becomes a `PackedByteArray` rather
  than an `Array` of integers, and a dictionary whose keys are not strings
  (`a{us}`, say) keeps its keys instead of turning into an array of nulls.
- The native smoke test waits for the action on its own notification. It took
  the first `notification_action_invoked`, which could be the action the fake
  portal sends for the notification posted earlier in the run.

- The test runner now fails a suite that contributes no test methods. Godot's
  `load()` returns a script that failed to compile rather than `null`, so a
  syntax error in a suite previously read as a green run with that suite
  silently absent — which is how a broken `test_power_profile.gd` passed
  locally during this change.

### Changed

- **Breaking (backend authors only): the backend contract reports capabilities
  directly.** `get_interface_versions() -> Dictionary` (keyed by
  `org.freedesktop.portal.*` names) is replaced by two methods:
  `get_capabilities()`, keyed by `Capability`, which decides availability and
  which every backend can answer; and `get_interface_version(capability)`, the
  portal interface version, `-1` on any backend that is not a portal.

  Nothing changes for game code — `has_capability()` and
  `get_interface_version()` keep their signatures and meanings. What changes is
  that a non-portal backend no longer has to answer in a vocabulary describing
  D-Bus interfaces it does not have: the macOS backend now reports
  `POWER_PROFILE_MONITOR` and nothing else, instead of a table of portal names
  with one entry set. Custom backends implementing the old method must migrate.

  `INTERFACE_NAMES` remains, documented as descriptive rather than the
  mechanism; `get_interface_version(c) >= 0` is no longer an availability check.

- **Breaking: the autoload is now `DesktopServices`, not `XDGPortal`.** With a
  macOS backend in the tree, a name asserting XDG portals was no longer honest —
  the facade fronts whatever the platform can back. The backend contract and its
  implementations are renamed to match (`DesktopServicesBackend`,
  `DesktopServicesNullBackend`, `DesktopServicesMockBackend`,
  `DesktopServicesNativeBackend`, `DesktopServicesMacBackend`), and the facade
  script moves to `addons/xdg_portals/desktop_services.gd`.

  Migration is a rename: `XDGPortal.` → `DesktopServices.` at every call site.
  No method, signal, enum or return contract changed. Projects that enable the
  plugin get the new autoload registered automatically; projects that pinned the
  autoload in `project.godot` by hand must update that line.

  The addon folder, the `xdg_portals` plugin and the native library keep their
  names: on Linux the extension genuinely is the portal bridge. Permitted
  pre-1.0, per the versioning note above.

## 0.1.0 — 2026-09-06

Initial version. It was never tagged or published as a release archive; 0.2.0
is the first published release.

### Added

- `XDGPortal` autoload: a typed GDScript facade over selected XDG Desktop Portal
  interfaces, installed by the `xdg_portals` editor plugin.
- `org.freedesktop.portal.GameMode` support — `QueryStatus`, `RegisterGame` and
  `UnregisterGame`, exposed as `query_game_mode()`, `request_game_mode()` and
  `release_game_mode()`.
- `org.freedesktop.portal.Inhibit` support — `Inhibit()` with typed flags, and
  handle closing through `org.freedesktop.portal.Request.Close`.
- `org.freedesktop.portal.PowerProfileMonitor` support — the
  `power-saver-enabled` property and its change notifications, surfaced as
  `is_power_saver_enabled()` and the `power_saver_changed` signal.
- `org.freedesktop.portal.OpenURI` support — `OpenURI()`, plus `SchemeSupported`
  gated on interface version 5.
- `org.freedesktop.portal.Notification` support — `AddNotification`,
  `RemoveNotification`, and forwarding of `ActionInvoked`.
- `XdgPortalNative` GDExtension: C++17 over GLib/GIO with a private
  `GDBusConnection` on a private `GMainContext` driven by one worker thread. No
  process is ever spawned; `dbus-send`, `gdbus` and `busctl` are not used.
- Injectable backends: `XDGPortalNativeBackend`, `XDGPortalNullBackend` and
  `XDGPortalMockBackend`, behind the `XDGPortalBackend` contract.
- Capability and interface-version discovery, with `capabilities_changed`.
- Deterministic mock-backed test suite (70 tests) and a native smoke test that
  runs the extension against a scripted fake portal on a private session bus.
- Demo project exercising every call, CMake build pinned to godot-cpp
  `godot-4.4.1-stable`, GitHub Actions for native builds, tests, script syntax
  and REUSE linting, and a tagged-release workflow producing a Linux x86-64
  addon archive.
- `XDG_PORTALS_DEBUG=1` traces bus traffic on stderr.

### Security

- `file:` URIs are rejected case-insensitively and never reach the bus.
- URI schemes are validated against RFC 3986 syntax before any call is made.
- No API path lets game code build an arbitrary D-Bus message: `GVariant`
  conversion is one-way (bus → Godot), and notification payloads are assembled
  from a fixed set of fields.
- Flatpak needs only `--socket=session-bus` and
  `--talk-name=org.freedesktop.portal.Desktop`; no wildcard `--talk-name` and no
  system bus access.

[Unreleased]: https://github.com/KevinTCoughlin/godot-xdg-portals/compare/v0.5.1...HEAD
[0.5.1]: https://github.com/KevinTCoughlin/godot-xdg-portals/releases/tag/v0.5.1
[0.5.0]: https://github.com/KevinTCoughlin/godot-xdg-portals/releases/tag/v0.5.0
[0.4.0]: https://github.com/KevinTCoughlin/godot-xdg-portals/releases/tag/v0.4.0
[0.3.0]: https://github.com/KevinTCoughlin/godot-xdg-portals/releases/tag/v0.3.0
[0.2.1]: https://github.com/KevinTCoughlin/godot-xdg-portals/releases/tag/v0.2.1
[0.2.0]: https://github.com/KevinTCoughlin/godot-xdg-portals/releases/tag/v0.2.0
