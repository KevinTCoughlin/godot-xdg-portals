# Native testing

There are three tiers of testing here, and they are kept separate on purpose:
what CI proves, what CI proves *about the native code*, and what only a human on
a real desktop can prove.

## Tier 1 — the mock-backed suite (runs in CI)

```bash
./scripts/run_tests.sh
```

The facade tests run through `DesktopServicesMockBackend`. No bus, no
display, no portal service, no timers — the same result on a laptop and on a
bare runner. This covers the facade: validation, capability gating, enum
mapping, signal forwarding, and the honesty rules (`null` / `-1` / `""` / `false`
for anything unknown or unavailable).

It proves nothing about the native code, by design.

## Tier 2 — the native smoke test (runs in CI)

```bash
./scripts/build.sh --target editor
./scripts/run_native_smoke.sh
```

This builds the fixture in `tests/native/fake_portal.c` — a scripted stand-in for
`org.freedesktop.portal.Desktop` written against GIO — starts it on a private
session bus via `dbus-run-session`, and runs `tests/native/native_smoke.gd`
against the **real** `XdgPortalNative` extension.

The test runs once per fake-portal mode, each on its own bus (`--mode NAME`
runs only that one). The bus can start nothing but the fake portal, and only
in the `activation` pass, so a portal installed on the machine is never
started when a pass leaves the name unowned:

| Mode | The fake portal… | What must hold |
| --- | --- | --- |
| `default` | behaves. | Everything below. |
| `immediate` | sends `Response` the instant the method returns, and has GameMode active for another process. | Everything below; no `Response` is lost to a late subscription. |
| `slow-start` | stalls 2.5 s on its first property read, past the client's timeout. The follow-up power-saver `Get` emits disabled and replies enabled. | `power_saver_changed` still arrives, capabilities are discovered, and the cached state stays disabled. The reply must not overwrite the signal. |
| `restart` | exits after answering `OpenURI` without sending its `Response`, and is started again. | The pending request completes with `OTHER`, and an inhibition granted before the exit completes again with `OTHER`, both after `capabilities_changed`. Capabilities are refreshed against the new instance; signals and requests work there. |
| `activation` | exits after answering `OpenURI`, and is started again by the bus when the client sends `Inhibit` to the unowned name. | The client reports that `Inhibit` lost (`OTHER`) when the new owner appears, and closes it there: the new instance received the call and granted it, and nothing is left held. |
| `gamemode-restart` | also owns `com.feralinteractive.GameMode`, and after the first `RegisterGame` gives the name up, forgets every pid, and takes it again. | The facade sees the daemon go and come back, and registers its hold with the new instance: `query_game_mode()` says `registered`, and the release reaches it. |
| `stale-read` | emits power-saver enabled, then answers every `Get` with disabled. | The cached state stays enabled. The reply must not overwrite the signal. |
| `slow-reply` | holds its `Inhibit` and `RegisterGame` replies past the client's 2 s timeout, exporting the Request object only then, and grants both. | The request completes once, with `OTHER`. The client's first `Close` fails, and it closes the request once the late grant arrives: no inhibition is left held. `request_game_mode()` returns `false`, and `release_game_mode()` still unregisters the late registration. |
| `never-answer` | answers `Inhibit`, `CreateMonitor` and `OpenURI` with a handle and never sends a `Response`. One `Inhibit` is exported and granted only after the deadline; another gets a `Response` after its `Close` was accepted. | Each `Inhibit` and the monitor complete once, with `OTHER`, at `REQUEST_DEADLINE_MS`, and their Request objects are closed. `OpenURI` is not timed out. The late grant is released and the stray `Response` ignored: no inhibition is left held. |
| `orphan-inhibit` | also owns a backend name and keeps a granted inhibition when the frontend name is dropped and taken again. A second backend name has no objects. | The inhibition completes with `OTHER` after `capabilities_changed`, the backend holds nothing afterwards, and a new `inhibit()` holds exactly one. | 
| `wedged-bus` | is joined by a socket that accepts connections and never answers, which the extension is pointed at. | Connecting gives up within `CONNECT_TIMEOUT_MS` and says why. |

It exercises the parts of the native layer that need no human:

- connecting to a session bus and reading interface versions;
- GameMode's three synchronous calls, against a fixture whose `QueryStatus`
  follows registration (0, then 2, then 0 again; 1 when another game holds it);
- `SchemeSupported`, and local rejection of `file:` in both cases;
- `AddNotification` / `RemoveNotification`;
- request-handle prediction and remapping — the fixture rebuilds the path from
  the caller's unique name and `handle_token`, then deliberately returns a
  different path for Inhibit; completion retains the caller's handle and Close
  reaches the actual portal path;
- `Request.Response` delivery for both `Inhibit` and `OpenURI`, including that a
  non-zero response code is forwarded as `CANCELLED` rather than assumed
  successful;
- session monitoring: `CreateMonitor` with a predicted session path, the
  first `StateChanged` arriving before the Response that names its session
  (in the `immediate` pass), a query-end the facade acknowledges on its own
  (the fixture sends `ENDING` only after a `QueryEndResponse` naming that
  session), and `Session.Close`;
- `Notification.ActionInvoked` delivery and payload conversion, including byte
  arrays and integer-keyed dictionaries;
- tearing an instance down while its call is still in flight;
- `PropertiesChanged` on `power-saver-enabled`, both when the signal carries
  the new value and when it only invalidates the property (the client
  re-reads), and that the cached state follows either.

This tier is the regression test for the threading bug described in
[`architecture.md`](architecture.md#threading): before it existed, every
asynchronous path failed silently — the calls went out, the portal answered, and
nothing ever came back — because the GLib calls that capture a thread-default
context were made on Godot's main thread. Nothing in tier 1 could have caught
that.

What it does **not** prove: that a real portal implementation behaves the way the
fixture does.

### Under AddressSanitizer and UBSan (runs in CI)

```bash
./scripts/build.sh --target editor --sanitize
./scripts/run_native_smoke.sh --sanitize
./scripts/build.sh --target editor        # put the normal library back afterwards
```

The same smoke test, against a library built with
`-fsanitize=address,undefined` (CMake option `XDG_PORTALS_SANITIZE`). It catches
use-after-free, overflows and undefined behaviour on every path above, and —
with leak checking on — any `GVariant`, `GError` or other GLib allocation the
extension forgets to release.

Godot itself is not instrumented, so the script preloads the ASan runtime into
the Godot process only. Two things make that work, both in the test-only shim
`tests/native/sanitizer_preload.c`, which is preloaded ahead of the runtime:

- Godot opens extensions with `RTLD_DEEPBIND`, which the ASan runtime refuses
  ([google/sanitizers#611](https://github.com/google/sanitizers/issues/611)).
  The shim strips the flag before ASan's own `dlopen()` sees it.
- Godot unloads extensions before LeakSanitizer runs at exit, which would leave
  the extension's frames in a leak report as `<unknown module>`. The shim makes
  `dlclose()` a no-op so reports name a line in `src/`.

Because ASan sees every allocation in the process, leaks in code this project
does not own are suppressed in `tests/native/lsan.supp`, each with its reason.
GLib is deliberately never suppressed wholesale.

With GCC the runtime is found through `ldd`. With Clang, build with
`CC=clang CXX=clang++` and the script asks the compiler for its runtime's path;
set `XDG_PORTALS_ASAN_RUNTIME` if neither finds it.

## Tier 3 — the desktop checklist (cannot run in CI)

These checks need a graphical Linux session with a running
`xdg-desktop-portal` and a backend implementation, and several of them show a
dialog a human has to answer. **They have not been run as part of this
repository's automation, and CI does not claim otherwise.** Run them before
tagging a release, record the results in
[`desktop-test-results.md`](desktop-test-results.md), and summarize them in the
release notes.

Run the demo project (`demo/demo.tscn`) and work through the list. Its log pane
shows exactly what the portal answered.

| # | Check | Expected |
| --- | --- | --- |
| 1 | Launch the demo on GNOME, KDE and a wlroots compositor. | The status line names the `native` backend and lists the interfaces each desktop exports. |
| 2 | With `gamemoded` installed: *Query GameMode* → *Request GameMode* → *Query GameMode*. | `not registered` (or `active for another process` if another game holds it), then `ok`, then `registered`. |
| 3 | Without `gamemoded`: *Request GameMode*. | Reports failure — not a silent success. |
| 4 | *Inhibit idle + suspend*, then leave the machine idle past its blank timeout. | The screen does not blank. `request_completed` reports `success`. |
| 5 | *Close inhibition*, then idle again. | The screen blanks normally. |
| 6 | *Read power saver* on a laptop, then toggle power-saver mode in the desktop settings. | The reported value matches, and `power_saver_changed` fires on the toggle. |
| 7 | *Open URI* with `https://godotengine.org`. | The default browser opens it; `request_completed` reports `success`. |
| 8 | *Open URI* with **Ask** ticked. | The "open with" chooser appears. Dismissing it reports `cancelled`, not `success`. |
| 9 | *Open URI* with `file:///etc/passwd`. | Rejected locally with a `portal_error`; no dialog, no bus traffic. |
| 10 | *Scheme supported?* for `https`, then for a nonsense scheme, on a portal older than 1.16. | `true`, `false`, and `unknown` on the old portal — never a guess. |
| 11 | *Post notification*, then click the notification or its **Open manual** button. | The notification shows that button. `notification_action_invoked` fires with action `open` for either click. |
| 12 | *Withdraw notification* while it is still on screen. | It disappears. |
| 13 | Repeat 1–12 inside a Flatpak built with only `--socket=session-bus` and `--talk-name=org.freedesktop.portal.Desktop`. | Identical behaviour; no additional permission needed. |
| 14 | Quit the demo while an inhibition is active. | The inhibition is released with the process; no stuck idle-inhibitor remains. |
| 15 | `systemctl --user restart xdg-desktop-portal` while the demo runs, with an inhibition already granted and GameMode requested. | No crash. While the name is unowned, capabilities drop on their own (no multi-second stall). They refresh when the new instance appears. A request pending across the restart completes with `other`, and the granted inhibition completes again with `other`. On the host the session inhibitor is released with that (the addon closes the backend Request; see #53). On GNOME, `gdbus call --session --dest org.gnome.SessionManager --object-path /org/gnome/SessionManager --method org.gnome.SessionManager.GetInhibitors` no longer lists the demo's inhibitor once the `other` arrives, and it is still absent after the demo quits. Inside a Flatpak the backend name is not reachable, so the inhibitor remains, the `portal_error` says it could not be released, and it stays after the demo quits until `systemctl --user restart xdg-desktop-portal-gtk` or a logout. Power-saver changes are still reported. GameMode stays registered: it is held by `gamemoded`, and querying still says `registered`. |
| 16 | *Request GameMode*, then `systemctl --user restart gamemoded` while the demo runs (outside a Flatpak). | Querying GameMode says `registered` again shortly after the restart: the facade registers its hold with the new daemon. After *Release GameMode* first, the restart registers nothing. Inside a Flatpak the daemon's name is not visible and the hold is not re-taken. |
| 17 | *Start session monitor*, then lock the screen and unlock it. | `session_monitor_changed: true`, then `screensaver_changed` `true` on lock and `false` on unlock. `session_state_changed: RUNNING` on a version 3 portal. |
| 18 | With the monitor active, start a logout and cancel it from the desktop's confirmation dialog. | `session_state_changed: QUERY_END` and back to `RUNNING`. The logout is not held up waiting for the demo: the facade acknowledged the query. |

If a check fails, `XDG_PORTALS_DEBUG=1` traces subscriptions, async replies and
incoming responses on stderr.

## Tier 4 — the macOS checklist (cannot run in CI)

The macOS backend implements one capability, so its checklist is short — but it
cannot be shortened to nothing. GitHub's macOS runners have no battery, so Low
Power Mode never flips there: CI proves the library builds universal, exports
its entry point and links only Foundation, and nothing beyond that. Everything
below needs a real Mac, and a laptop for rows 3 and 4.

| # | Check | Expected |
| --- | --- | --- |
| 1 | Launch the demo on macOS. | The status line names the `macos` backend and lists PowerProfileMonitor only. |
| 2 | *Query GameMode*, *Inhibit*, *Open URI*, *Post notification*. | Every one reports unavailable. None crashes, none reports a success. |
| 3 | *Read power saver* with Low Power Mode off, then on. | `false`, then `true` — never `null`, which on this backend would mean the read failed. |
| 4 | Toggle Low Power Mode in System Settings while the demo runs. | `power_saver_changed` fires with the new state, on the main thread. |
| 5 | Toggle Low Power Mode repeatedly, then quit the demo. | No crash on exit; the observer is removed before the object is released. |
| 6 | Run on an Apple Silicon Mac and an Intel Mac (or under Rosetta). | Identical behaviour; the universal library loads on both. |

Row 5 is the one worth taking seriously: the notification block captures the
monitor and is delivered on a queue the object owns, so a botched teardown shows
up as a crash on quit rather than as a wrong value.

## What is deliberately not automated

- Anything that shows UI a human must answer (checks 4, 5, 8, 11, 12).
- Desktop-specific behaviour differences (check 1) — CI has no GNOME, KDE or
  wlroots session.
- Flatpak sandbox behaviour (check 13) — this needs a built Flatpak and a real
  portal, not a container with a fake bus.
- Hardware-dependent behaviour (check 6) — power-profiles-daemon needs a battery
  to report anything meaningful.

Automating these would mean asserting against a fixture that answers however we
told it to, which is what tier 2 already does honestly. Pretending it is the
same as a desktop run would be worse than not running it.
