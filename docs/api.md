# API reference

Everything a game needs is on the `DesktopServices` autoload, installed by the
`xdg_portals` plugin (`res://addons/xdg_portals/desktop_services.gd`).

The API has one rule that governs every return value: **an unavailable operation
is never reported as a success.** Reads that cannot be answered return `null` or
`GameModeStatus.UNKNOWN`; operations that did not happen return `false` or an
empty handle.

## Discovery

| Member | Returns | Notes |
| --- | --- | --- |
| `is_available()` | `bool` | Whether portal calls can be attempted at all. |
| `get_unavailable_reason()` | `String` | Empty when available; otherwise why not. |
| `get_backend_name()` | `String` | `"native"`, `"macos"`, `"null"` or `"mock"`. |
| `get_backend()` | `DesktopServicesBackend` | The active backend. |
| `set_backend(backend)` | `void` | Injects a backend; see [Testing](#testing). |
| `refresh_capabilities()` | `void` | Re-reads capabilities from the backend, emits `capabilities_changed`. |
| `get_capabilities()` | `Dictionary` | `Capability` → `bool`. |
| `has_capability(capability)` | `bool` | Whether that capability is usable. |
| `get_interface_version(capability)` | `int` | Portal interface version, or `-1` when there is none. |

`has_capability()` is the question to ask. It comes from the backend, so it is
answerable whatever the backend is built on — the macOS backend serves
`POWER_PROFILE_MONITOR` and nothing else, without any portal interface existing.

`get_interface_version()` is a **portal-specific extra**, not the mechanism. Any
backend that is not a portal answers `-1` for everything while still serving its
capabilities, so `get_interface_version(c) >= 0` is *not* an availability check.
Use it for diagnostics, and for gating on a portal member that needs a minimum
version — `SchemeSupported` is the only such case here.

Capability discovery runs at backend selection, and again when a new portal
instance takes the bus name — the facade calls `refresh_capabilities()` itself
then, including when the portal was absent at startup and appears later.
`refresh_capabilities()` remains for a backend that does not report presence,
and for tests. The native backend reads every interface version in parallel
and caches them for as long as the same portal instance runs, so a refresh
after a restart reads them again and one without a restart costs no bus
traffic. A disappearance is not probed. The name is unowned, and a call then
would block for the synchronous timeout and D-Bus-activate a service the
session is already restarting. The facade drops every cached capability
instead, emits `capabilities_changed`, and `has_capability()` is false until a
new owner appears. Either way, `capabilities_changed` comes before the
`request_completed(OTHER)` for any request the change ended; see
[Event order after a portal restart](#event-order-after-a-portal-restart). `close_request()` fails the same way: the handle was
already reported dead when the name was lost. That report does not mean the
session dropped its inhibitor.

## GameMode

```gdscript
func query_game_mode(pid: int = 0) -> GameModeStatus
func request_game_mode(pid: int = 0) -> bool
func release_game_mode(pid: int = 0) -> bool
```

`pid` defaults to `0`, meaning the current process (`OS.get_process_id()`).

`query_game_mode()` answers with:

| `GameModeStatus` | Meaning | Portal `QueryStatus` code |
| --- | --- | --- |
| `NOT_REGISTERED` | GameMode is inactive. | `0` |
| `ACTIVE_FOR_OTHERS` | GameMode is active for another process; this one is not registered. | `1` |
| `REGISTERED` | GameMode is active and this process is registered. | `2` |
| `UNKNOWN` | The query failed, or the portal answered with a code this addon does not recognise. | `-1`, or anything else |

The enum's values are the addon's own, not the portal's codes: compare against
the names. `REJECTED` (`2`) is deprecated and never returned — GameMode has no
such state; earlier versions misread the portal's `2` as it.

`request_game_mode()` is idempotent for a pid this facade already registered:
a second call returns `true` and does not call `RegisterGame` again. The
portal rejects a duplicate with `-1` — gamemoded already knows that pid — so
calling through would report failure for a hold that exists. A rejection when
this facade holds nothing returns `false` and records no hold. That includes
GameMode being missing, and another client (the engine's own GameMode
integration, on versions that register the process at startup) already having
registered the pid. `query_game_mode()` tells those apart.

`release_game_mode()` releases only a registration made with
`request_game_mode()`. It returns `false` and does not call `UnregisterGame`
when this facade holds nothing for that pid, so it cannot drop a registration
another client made. Both return `true` only when the hold is actually taken
or dropped; a registration still held when the `DesktopServices` node leaves
the tree, or when `set_backend()` replaces the backend, is released then.
That release is skipped when the portal name is already unowned, because
`UnregisterGame` would block on it; `gamemoded` drops the pid when the process
exits. While the name is unowned, `request_game_mode()` and
`release_game_mode()` return `false` without a bus call. The hold is kept:
GameMode itself is held by `gamemoded` for the game process, so a portal
restart does not drop it and the facade does not register again.

A `gamemoded` restart does drop it. When the backend can see the daemon's bus
name (the native backend outside a Flatpak), the facade registers every hold
again once the new instance appears, waiting for the portal if its name is
unowned too. Until then, `release_game_mode()` for that pid returns `true`
without a bus call, and the hold is not taken again; `request_game_mode()`
registers it immediately. A new daemon that rejects the registration is
reported on `portal_error` with context `GameMode.RegisterGame`, and the hold
is dropped.

These three calls are synchronous with a 2-second timeout — they are
non-interactive and show no UI. A `RegisterGame` that gets no answer in that
time returns `false`, but the portal may still register the pid: it can be
waiting on `gamemoded` to start. That pid is remembered as unanswered.
`release_game_mode()` then calls `UnregisterGame` for it, and a later
`request_game_mode()` that the portal refuses as a duplicate takes the hold
over when `QueryStatus` says the pid is registered. Leaving the tree releases
it too. Before, such a registration stayed until the game exited: the facade
held nothing, so the release made no call.

## Inhibit

```gdscript
func inhibit(flags: int, reason: String, parent_window: String = "") -> String
func get_supported_inhibit_flags() -> int
func close_request(handle: String) -> bool
```

`flags` is a mask of `InhibitFlags`. A mask of `0`, a negative value, or any bit
outside `INHIBIT_FLAGS_MASK` is rejected locally: the call returns `""`, emits
`portal_error`, and nothing reaches the bus.

`get_supported_inhibit_flags()` returns the mask the current backend can *ask*
for, or `0` when inhibition is unavailable. Against a portal that is every
documented bit; it is lower only on a backend that cannot express one.

```gdscript
var wanted := DesktopServices.InhibitFlags.IDLE | DesktopServices.InhibitFlags.SUSPEND
if wanted & DesktopServices.get_supported_inhibit_flags() == wanted:
    handle = DesktopServices.inhibit(wanted, "Cutscene")
```

It does not gate `inhibit()`, and it is not a report of what the session did.
The portal answers `Inhibit` with a request handle and never enumerates the bits
it acted on, so a desktop that ignores one it advertises is indistinguishable
from one that honours it — wlroots compositors commonly ignore logout and
user-switch (see [`compatibility.md`](compatibility.md#desktop-support)). Treat
the result as "what can be requested here", never as "what will happen".

`inhibit()` returns immediately with a request handle — the portal's eventual
answer arrives on `request_completed`. While the portal that granted the
inhibition is still running, it stays in effect until the handle is closed
with `close_request()` (which calls `org.freedesktop.portal.Request.Close`)
or the application exits.

`close_request()` may be called before the answer arrives, even in the same
frame as `inhibit()`. xdg-desktop-portal may not have exported the Request
object yet, and the Close then fails at the portal; the addon still treats the
request as closed. It returns `true`, the request is never reported on
`request_completed`, and whatever the portal grants it later is closed
straight away. Closing a handle that is already closed returns `false`
without a bus call.

If that portal service exits or is replaced, the same handle completes again
with `Response.OTHER` (and a `portal_error`). The handle is dead.
`close_request()` is not needed and would fail: the request object went with
the old portal, so `Request.Close` has nothing to reach. Before reporting
that, the addon closes the backend Request at the same path
(`org.freedesktop.impl.portal.Request.Close` on each running
`org.freedesktop.impl.portal.desktop.*` name). That Close is what drops the
session inhibitor. `xdg-desktop-portal-gtk` only releases its
`org.gnome.SessionManager` cookie from that handler, and it does not notice
the frontend exiting, so without this the screen stays inhibited after the
game quits
([#53](https://github.com/KevinTCoughlin/godot-xdg-portals/issues/53)).
Call `inhibit()` again when the game still wants the session inhibited. That
takes a new inhibition in place of the one just released.

Inside a Flatpak the backend bus name is not visible, so that Close cannot
be sent. The `portal_error` then says the session inhibitor could not be
released, and a further `inhibit()` adds another one beside it. On GNOME
that inhibitor stays after the game exits. The user can clear it by running
`systemctl --user restart xdg-desktop-portal-gtk`, or by logging out. No
client-side call can reach it from inside the sandbox.

How far this is verified:

- **GNOME (`xdg-desktop-portal-gtk` 1.15.3).** The leak was seen on hardware
  (#53). The release is checked against the fake portal in CI, and the
  backend source shows that its Close handler takes the call from any peer
  and calls `Uninhibit`. The release was then run on a desktop on 2026-12-17
  (GNOME Shell 51.2, row 15 of [native-testing.md](native-testing.md)):
  with 0.4.0 the inhibitor stayed after the portal restart and after the game
  quit; with 0.5.0 it was gone by the time `OTHER` arrived. The table is in
  [desktop-test-results.md](desktop-test-results.md).
- **KDE (`xdg-desktop-portal-kde`).** From its source, it has the same gap:
  it releases the inhibition only when the Request is closed. The same
  backend Close should release it. Not run on a desktop.
- **wlroots.** `xdg-desktop-portal-wlr` does not implement Inhibit. Whichever
  backend `portals.conf` picks for it, often `xdg-desktop-portal-gtk` through
  `org.freedesktop.ScreenSaver`, decides what happens. Not run on a desktop.

The fix belongs in the backend, which should release an inhibitor when the
frontend that asked for it leaves the bus. A report for
`xdg-desktop-portal-gtk` is drafted in
[upstream/xdp-gtk-inhibit-restart.md](upstream/xdp-gtk-inhibit-restart.md).

The returned handle remains the identifier in `request_completed` and
`close_request()` even if the portal returns a different internal object path.

`Inhibit` shows no UI, so its answer is due promptly. A portal that never
answers (`xdg-desktop-portal` sends nothing when the permission store denies
every requested bit) would otherwise leave the handle pending forever. After
`REQUEST_DEADLINE_MS` (10 seconds, counted from the call) the request
completes with `Response.OTHER` and a `portal_error`, and the addon closes the
portal's Request object itself. The handle is dead: there is nothing for
`close_request()` to close. If the portal grants it anyway, later, the addon
releases that grant: `OTHER` never leaves an inhibition behind.

`parent_window` is the portal window identifier of the window the request
belongs to (`"x11:<hex xid>"` or `"wayland:<handle>"`). An empty string means
"no parent", which is correct for a fullscreen game.

## Session monitoring

```gdscript
func start_session_monitor(parent_window: String = "") -> bool
func stop_session_monitor() -> bool
func is_session_monitor_active() -> bool
func is_screensaver_active() -> Variant   # true, false, or null
func get_session_state() -> SessionState
```

Built on `org.freedesktop.portal.Inhibit.CreateMonitor` (interface version 2+)
and its `StateChanged` signal. It is opt-in, because the portal creates a
session object for it.

`start_session_monitor()` returns `false` when inhibition is unavailable, the
portal is older than `SESSION_MONITOR_MIN_VERSION` (`2`), or the request could
not be started. Otherwise the monitor becomes active asynchronously, and
`session_monitor_changed(true)` announces it. The request behind it is not
reported on `request_completed`. Calling it again while the monitor is active
or starting returns `true` and starts nothing.

While active, the monitor reports two things:

- `screensaver_changed(active)` when the screensaver turns on or off. This is
  how a game stops running behind a locked screen.
- `session_state_changed(state)` when the session moves between `RUNNING`,
  `QUERY_END` and `ENDING`. Portals older than `SESSION_STATE_MIN_VERSION`
  (`3`) report the screensaver only, so the state then stays `UNKNOWN`.

The getters return `null` and `SessionState.UNKNOWN` until the portal has said,
and again once the monitor stops. A key the portal leaves out of a
`StateChanged` keeps its last value. It is never read as `false`.

`QUERY_END` means the session is asking whether it may end. The facade
acknowledges the query with `QueryEndResponse` once every handler of
`session_state_changed` has returned. A handler that needs to delay the logout
asks for a logout inhibition first, then saves afterwards. The portal expects
the acknowledgement within a second:

```gdscript
var _save_inhibit := ""

func _on_session_state_changed(state: DesktopServices.SessionState) -> void:
    if state == DesktopServices.SessionState.QUERY_END and has_unsaved_progress():
        _save_inhibit = DesktopServices.inhibit(DesktopServices.InhibitFlags.LOGOUT, "Saving")
        save_game.call_deferred()   # close_request(_save_inhibit) when done
```

The monitor follows the portal:

- **The portal service goes away:** the session dies with it, and
  `session_monitor_changed(false)` fires.
- **A new instance appears:** the monitor is asked of it, and becomes active
  again when that instance answers.
- **The portal closes the session itself** (`Session::Closed`), or the running
  portal refuses or fails the request (any response but success, or success
  without a session), or does not answer within `REQUEST_DEADLINE_MS`
  (10 s; `CreateMonitor` shows no UI): this emits `portal_error`, and the
  monitor is not asked for again. `start_session_monitor()` can be called
  again to retry.

`stop_session_monitor()` closes the session with
`org.freedesktop.portal.Session.Close`. It returns `false` when there was
nothing to stop, or when the portal refused to close it. Either way nothing
more is reported.

## PowerProfileMonitor

```gdscript
func is_power_saver_enabled() -> Variant   # true, false, or null
signal power_saver_changed(enabled: bool)
```

Returns `null` when the state is unknown — the interface is missing, or the
property could not be read. The value is cached from the portal's property
change notifications, so reading it every frame costs nothing.

## OpenURI

```gdscript
func open_uri(uri: String, ask: bool = false, parent_window: String = "") -> String
func is_scheme_supported(scheme: String) -> Variant   # true, false, or null
```

`open_uri()` validates the URI before it goes anywhere:

- the scheme must match RFC 3986 (`ALPHA *( ALPHA / DIGIT / "+" / "-" / "." )`);
- `file:` is rejected **case-insensitively** (`file:`, `FILE:`, `FiLe:` alike).

A rejected URI returns `""` and emits `portal_error`. Otherwise the call returns
a request handle and the result arrives on `request_completed`.

Set `ask` to `true` to force the portal's "open with" chooser instead of the
user's default handler.

`open_uri()` has no deadline, with or without `ask`: the portal may show its
chooser or ask for permission even when `ask` is `false`, and the request
waits on the user for as long as the user takes.

`is_scheme_supported()` returns `null` when the running portal cannot answer:
`SchemeSupported` only exists from `org.freedesktop.portal.OpenURI` version 5,
and older portals are reported as unknown rather than guessed. It returns `false`
for `file:` regardless of what the portal says, because this addon will not open
one.

## Notification

```gdscript
func add_notification(
    id: String,
    title: String,
    body: String = "",
    priority: NotificationPriority = NotificationPriority.NORMAL,
    default_action: String = "",
    buttons: Array = []
) -> bool
func remove_notification(id: String) -> bool
signal notification_action_invoked(id: String, action: String, parameters: Array)
```

Reusing an `id` replaces the notification posted under it. An empty `id` is
rejected locally. Priorities map to the portal's string names: `"low"`,
`"normal"`, `"high"`, `"urgent"`. Any other value is rejected locally too —
it used to be clamped, so a bad call posted `"urgent"` or `"low"`.

`default_action` is the action name reported when the user activates the
notification itself. An empty string means there is no default action.
`buttons` is a list of `DesktopServicesNotificationButton` (`label`, `action`),
at most `MAX_NOTIFICATION_BUTTONS` (8). The parameter is an untyped `Array` so
a call can pass a literal `[button]`; an element of any other type is rejected.
Button actions must be unique. A label
or action must be non-empty, at most 128 characters, and must not contain an
ASCII control character; the same rule applies to a non-empty default action.
There is no target on a button or on the default action. A target would be an
arbitrary D-Bus variant, and this addon does not build those.

```gdscript
var open := DesktopServicesNotificationButton.new("Open", "open")
DesktopServices.add_notification("save", "Saved", "", DesktopServices.NotificationPriority.NORMAL, "open", [open])
```

A rejected notification returns `false`, emits `portal_error`, and sends
nothing. `notification_action_invoked` forwards the portal's `ActionInvoked`
signal. `action` is the default action or a button action from the call that
posted it. `parameters` holds the D-Bus payload converted to Godot values:
byte arrays (`ay`) become `PackedByteArray`, and dictionaries keep their keys
whatever their type (`a{us}` becomes a `Dictionary` keyed by `int`). This
addon never sends a target, so `parameters` is empty unless the portal
attaches one of its own.

## Signals

| Signal | Arguments | Emitted when |
| --- | --- | --- |
| `capabilities_changed` | — | A backend is selected or injected, `refresh_capabilities()` runs, the portal name is lost (capabilities drop), or a new instance takes the name. |
| `power_saver_changed` | `enabled: bool` | The desktop's power-saver state changes. |
| `request_completed` | `handle: String, response: int, results: Dictionary` | A request started by `inhibit()` or `open_uri()` finishes, or ends. |
| `notification_action_invoked` | `id: String, action: String, parameters: Array` | The user activates a notification action. |
| `session_monitor_changed` | `active: bool` | The session monitor becomes active, or stops: on request, when the portal closes it, or when the portal goes away. |
| `screensaver_changed` | `active: bool` | The screensaver turns on or off, while the session monitor is active. |
| `session_state_changed` | `state: SessionState` | The session changes state, while the session monitor is active. A `QUERY_END` is acknowledged after the handlers return. |
| `portal_error` | `context: String, message: String` | A call fails or is rejected. `context` names the D-Bus member, e.g. `"OpenURI.OpenURI"`. |

If a request's call fails outright, or the portal service exits or is
replaced before answering, the addon still emits `request_completed` for its
handle with `Response.OTHER` (and a `portal_error` saying why), so a caller
waiting on a handle is never stranded. A call whose reply takes longer than
2 seconds is reported the same way, and so is an `inhibit()` with no answer
after `REQUEST_DEADLINE_MS` (10 seconds). The addon then closes the portal's
Request object and stops tracking it; if the portal grants the request
later, the addon releases it: `OTHER` never leaves an inhibition behind. An
`open_uri()` waits on the user and has no deadline. An inhibit that had
already succeeded emits `request_completed` a second time, with
`Response.OTHER`, when the portal exits or is replaced. The first emission
granted the inhibition. The second says the handle is dead. On the host the
addon has already closed the backend Request, so the session inhibitor is
released with it. Inside a Flatpak that Close cannot be sent, and the
`portal_error` says the inhibitor may still be held (see
[Inhibit](#inhibit) for how the user clears it).

`response` is always a `Response` value. A portal that answers with a code
the specification does not define is reported as `Response.OTHER`.

### Event order after a portal restart

When the portal service exits or is replaced, the facade emits, in this
order, and each only after the previous one's handlers have returned:

1. `capabilities_changed`. Capabilities are already updated: dropped while
   the name is unowned, re-read from the new instance once one owns it. A
   replacement without a gap goes straight to the re-read.
2. `request_completed(handle, Response.OTHER, {})` for each request the
   change ended, each with a `portal_error`, and for each inhibition that was
   held.

This order is guaranteed. A handler that retries on `OTHER` therefore
reaches the restarted portal, or, while no portal owns the name, fails
locally (`inhibit()` returns `""`) instead of calling into the instance that
went away. Retry from `capabilities_changed` when `has_capability()` turns
true again.

```gdscript
func _on_request_completed(handle: String, response: int, _results: Dictionary) -> void:
    if handle == _inhibit and response == DesktopServices.Response.OTHER:
        _inhibit = DesktopServices.inhibit(DesktopServices.InhibitFlags.IDLE, "Cutscene")
        # "" while no portal is running: retry on capabilities_changed.
```

## Enums

```gdscript
enum InhibitFlags { LOGOUT = 1, USER_SWITCH = 2, SUSPEND = 4, IDLE = 8 }
enum GameModeStatus {
    UNKNOWN = -1, NOT_REGISTERED = 0, REGISTERED = 1,
    REJECTED = 2,           # deprecated, never returned
    ACTIVE_FOR_OTHERS = 3,
}
enum Response { SUCCESS = 0, CANCELLED = 1, OTHER = 2 }
enum NotificationPriority { LOW = 0, NORMAL = 1, HIGH = 2, URGENT = 3 }
enum Capability { GAME_MODE, INHIBIT, POWER_PROFILE_MONITOR, OPEN_URI, NOTIFICATION }
enum SessionState { UNKNOWN = 0, RUNNING = 1, QUERY_END = 2, ENDING = 3 }
```

Constants: `INHIBIT_FLAGS_MASK` (`15`), `INTERFACE_NAMES` (`Capability` → portal
interface name — descriptive only; see above), `SCHEME_SUPPORTED_MIN_VERSION`
(`5`), `SESSION_MONITOR_MIN_VERSION` (`2`), `SESSION_STATE_MIN_VERSION` (`3`).

`Response` values match the portal's own response codes, so `SUCCESS` is `0` and
anything non-zero means the request did not do what was asked.

## Testing

Inject a mock backend to drive portal behaviour deterministically:

```gdscript
var mock := DesktopServicesMockBackend.new()
mock.next_game_mode_status = DesktopServices.GameModeStatus.REGISTERED
mock.next_power_saver_state = 1
DesktopServices.set_backend(mock)

DesktopServices.request_game_mode()
assert(mock.calls_to("game_mode_register").size() == 1)

# Complete an interactive request without any portal or timer involved.
var handle := DesktopServices.inhibit(DesktopServices.InhibitFlags.IDLE, "Cutscene")
mock.complete_request(handle, DesktopServices.Response.SUCCESS)
```

`DesktopServicesMockBackend` records every call in `calls` (and `calls_to(method)`),
answers from its `next_*` fields, and can emit any backend signal on demand via
`complete_request()`, `emit_power_saver()`, `emit_action()`, `emit_error()`,
`emit_portal_presence()`, `emit_game_mode_daemon_presence()`,
`emit_inhibit_state()` and `emit_session_closed()`.

`DesktopServicesNullBackend` is the other injectable backend: it is what the facade
selects wherever portals cannot exist, and it is useful for asserting that a
game behaves on a portal-less machine.
