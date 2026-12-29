# Architecture

The addon is three layers. Game code only ever sees the first.

```
┌──────────────────────────────────────────────────────────────┐
│ 1. Facade — addons/xdg_portals/desktop_services.gd                 │
│    Autoload `DesktopServices`. Typed API, enums, argument          │
│    validation, capability gating, signal re-emission.        │
└───────────────────────────┬──────────────────────────────────┘
                            │ DesktopServicesBackend contract
        ┌───────────────────┼───────────────────┐
        ▼                   ▼                   ▼
┌───────────────┐   ┌───────────────┐   ┌───────────────┐
│ NativeBackend │   │  NullBackend  │   │  MockBackend  │
│ (adapter)     │   │ (no portal)   │   │ (tests)       │
│               │   │               │   │               │
└───────┬───────┘   └───────────────┘   └───────────────┘
        │ 2. GDExtension boundary
        ▼
┌──────────────────────────────────────────────────────────────┐
│ 3. XdgPortalNative — src/*.cpp, C++17 + GIO                  │
│    Private GDBusConnection, private GMainContext, one worker │
│    thread. Talks to org.freedesktop.portal.Desktop.          │
└──────────────────────────────────────────────────────────────┘
```

`DesktopServicesMacBackend` is not in the picture. On macOS it takes the null
slot and serves power-saver state through `MacPowerMonitor`; the other four
capabilities stay unavailable. The selection rules below are what the code does.

## Layer 1 — the GDScript facade

`DesktopServices` is the stable surface. It is deliberately small and does four things
no backend should have to repeat:

- **Validation.** Inhibit flag masks, URI schemes, notification ids and
  priorities are checked before anything reaches the bus. A rejected call never
  produces bus traffic.
- **Capability gating.** Every method checks `has_capability()` first, so a
  missing interface produces an honest "unavailable" answer instead of a D-Bus
  error the caller has to interpret.
- **Type translation.** Godot enums in, portal wire values out
  (`NotificationPriority.HIGH` → `"high"`), and `-1` sentinels back into `null`.
- **Signal fan-out.** Backend signals are re-emitted from the autoload so game
  code connects in one place and keeps working across a backend swap.

It picks its backend on first use rather than only in `_ready()`, so an autoload
that reaches `DesktopServices` from its own `_ready()` still gets a working facade.
Leaving the tree releases any GameMode hold this facade registered, closes the
session monitor, disconnects the backend, and shuts it down. The reference is dropped, so a later re-entry
(the same node coming back after a plugin reload or a reparent) selects a
backend again instead of calling through one whose native resources are gone.

## Layer 2 — backends

`DesktopServicesBackend` is the contract: plain methods, eight signals (including
`portal_presence_changed`, `game_mode_daemon_presence_changed`,
`inhibit_state_changed` and `session_closed`), and an honest default for every one of them
(`-1`, `false`, `""`). Four implementations ship:

| Backend | When | Behaviour |
| --- | --- | --- |
| `DesktopServicesNativeBackend` | Linux, extension loaded, session bus reachable | Forwards to `XdgPortalNative`. |
| `DesktopServicesMacBackend` | macOS, `MacPowerMonitor` loaded | Power-saver state only. The other four capabilities stay unavailable. |
| `DesktopServicesNullBackend` | Everywhere else | Every call is a no-op reporting "unavailable". |
| `DesktopServicesMockBackend` | Injected by tests | Records calls, answers from `next_*` fields, emits signals on demand. |

Selection happens in `DesktopServices._create_default_backend()`:

1. Web build → null backend.
2. macOS → `DesktopServicesMacBackend` when `MacPowerMonitor` is registered,
   otherwise null, naming the missing extension.
3. Not Linux → null backend, with the platform named in the reason.
4. `XdgPortalNative` not registered in `ClassDB` (no native library for this
   build target) → null backend.
5. Native class present but the session bus is unreachable (headless container,
   no `DBUS_SESSION_BUS_ADDRESS`) → null backend, carrying GLib's own message.
6. Otherwise → native backend.

Because step 4 is a `ClassDB` lookup rather than a load, the addon imports and
runs on Windows, iOS, Android and web with no native library present at all.
macOS does ship one: the power monitor, not the portal bridge.

## Layer 3 — the native extension

`XdgPortalNative` is a `RefCounted` GDExtension class over GLib/GIO. It never
shells out; there is no `dbus-send`, `gdbus` or `busctl` anywhere in the build.

### Connection

The extension opens its **own private** `GDBusConnection` via
`g_dbus_address_get_for_bus_sync()` (the address only) and an asynchronous
`g_dbus_connection_new_for_address()`, bounded by `CONNECT_TIMEOUT_MS`, rather
than the shared `g_bus_get_sync()` singleton. A synchronous connect has no
timeout: a bus that accepts the socket and then never answers the handshake
would hang the game at startup. The private connection cannot disturb any
other GLib user inside the process. `exit_on_close` is disabled: a bus that
goes away must not take the game down.

### Threading

The connection is created while a private `GMainContext` is thread-default, and
one worker thread runs a `GMainLoop` on that context. Connecting is asynchronous
and bounded by `CONNECT_TIMEOUT_MS`: a session bus that accepts the socket and
then never answers makes the backend unavailable after five seconds instead of
hanging the game. That is where every
incoming D-Bus message is dispatched. Results reach Godot through
`call_deferred("emit_signal", …)`, so script code only ever sees signals on the
main thread.

Two rules follow from this, and both are load-bearing:

1. **Anything that captures the thread-default context must run on the worker.**
   `g_dbus_connection_call()` dispatches its reply through the context that was
   thread-default when it was called, and
   `g_dbus_connection_signal_subscribe()` resolves a well-known sender name to
   its unique name through that same context. Issued from Godot's main thread
   they attach to GLib's global default context, which nothing in a Godot
   process iterates — replies never arrive, and subscribed signals silently
   never match their sender. `run_on_worker()` marshals these calls onto the
   worker and waits, bounded.
2. **Nobody else may push that context.** The running loop *owns* it, so
   `g_main_context_push_thread_default()` from another thread fails (GLib logs
   `assertion 'acquired_context' failed`) and leaves the wrong context in place —
   which looks exactly like rule 1 being violated. This is why `run_on_worker()`
   marshals instead of pushing.

Both rules were learned the hard way; `tests/native/native_smoke.gd` is the
regression test that keeps them honest.

### Synchronous versus interactive calls

Only **non-interactive** calls are synchronous, and each has a bounded 2-second
timeout (`SYNC_CALL_TIMEOUT_MS`): GameMode's three methods, `SchemeSupported`,
the two Notification methods, `QueryEndResponse`, `Request.Close` and
`Session.Close`. None of them show UI, so none
of them can block on a human. `g_dbus_connection_call_sync()` drives its own
temporary context, so these do not depend on the worker loop at all.

Property reads (interface versions and the power-saver state) are issued
together, asynchronously on the worker, and waited for under a single
`SYNC_CALL_TIMEOUT_MS`, so a slow portal costs startup one timeout rather than
one per read. Versions are cached per portal instance. The power-saver value
from that read, and from any later re-read, is applied only when no change
signal arrived while it was in flight: the signal is newer, and applying the
reply afterwards would stick the game on the old mode until the next change.

**Request** calls — `Inhibit`, `CreateMonitor` and `OpenURI` — are never
synchronous. They follow the portal request pattern:

1. Generate a `handle_token` and derive the request object path from the
   connection's own unique bus name
   (`/org/freedesktop/portal/desktop/request/<escaped unique name>/<token>`),
   and record it as the request's path.
2. Issue the call asynchronously and return the handle immediately.
3. When the reply arrives, if the portal chose a different path than predicted,
   record the real path, then drop the predicted one.
4. On `Response`, look the path up and emit `request_completed` for the
   caller's handle.

One subscription, made when the worker starts, receives every
`org.freedesktop.portal.Request::Response` from the portal, whatever its path.
Subscribing per path, before each call, is what the specification suggests, but
it cannot work for a portal that answers on a path other than the predicted
one: the client learns that path from the reply, and a match rule added then
can be overtaken by a `Response` sent straight after the reply. A `Response`
that arrives before the reply naming its path is held, briefly and boundedly,
until the reply claims it.

A request always completes. If the call itself fails, or the portal's name
loses its owner or changes owner before the `Response`, the request is
completed locally with `Response.OTHER`, so a caller awaiting a handle is never
stranded.

Requests are classed by whether the portal can show UI for them:

| Request | Class | Why |
| --- | --- | --- |
| `Inhibit.Inhibit` | non-interactive | The backend takes the inhibitor without asking anyone. |
| `Inhibit.CreateMonitor` | non-interactive | Creates a session object; no dialog exists for it. |
| `OpenURI.OpenURI` | interactive | The portal shows its app chooser when `ask` is set, when there is no default handler, and when it decides to confirm a new one. |

A non-interactive request has `REQUEST_DEADLINE_MS` (10 s, counted from the
call) to get its `Response`. Upstream sends none for an `Inhibit` whose every
bit the permission store denies, and its Request object lingers until closed.
An interactive request waits on a human and has no deadline. The other calls
(GameMode, Notification, property reads, the Close methods) are not requests
and are bounded by `SYNC_CALL_TIMEOUT_MS` as above.

The extension **gives up** on a request when its call's reply takes longer
than `SYNC_CALL_TIMEOUT_MS`, or a non-interactive request misses its
deadline. It then completes it with `Response.OTHER`, sends
`Request.Close` on its path, and stops tracking it once the portal confirms
the close. That keeps the set of tracked requests bounded by what is
actually in flight, without an arbitrary cap. A deadline sweep on the worker
(every `REQUEST_SWEEP_INTERVAL_MS`, only while anything is waiting on it)
enforces both clocks.

`Request.Close` is only valid while the Request object exists: from the
point the portal exports it, before its method reply, until a `Response`
ends it (an `Inhibit` that succeeded lives on until it is closed). A close
can therefore fail in two states:

- **Not yet exported.** A reply that timed out may be a call the portal is
  still handling, possibly in a thread of its own. The
  request stays routed for one more `REQUEST_DEADLINE_MS`. If its `Response`
  reports success in that time, the extension closes the request (and any
  session it names) instead of reporting it. When the time is up it sends
  one last `Close`, in case the object appeared without an answer, and
  forgets it.
- **Already ended.** A `Response` ended it first. The portal's messages
  arrive in order, so that `Response` was delivered before the close's
  error, and was handled then.

A `Response` that arrives for a request already forgotten routes nowhere and
is dropped, like another client's. A caller told `OTHER` holds nothing.

### Portal lifecycle

The worker subscribes to `PropertiesChanged`, `ActionInvoked`,
`Inhibit::StateChanged` and `Session::Closed` unconditionally, and watches the
portal's bus name. The subscriptions name the
portal's well-known name as their sender, so GLib follows whichever process owns
it: a portal that was slow or absent at startup, or that restarts, is still
heard. When the name's owner goes away or changes, `portal_presence_changed`
is emitted first, then pending requests are failed as above, and an Inhibit that had already succeeded is completed again with
`Response.OTHER`. Every one of those is queued with `call_deferred` behind the
presence change, and the facade updates its capabilities and emits
`capabilities_changed` inside its handler for it, so game code always sees
`capabilities_changed` before those `OTHER`s. That order is part of the
public API: a handler that retries on `OTHER` reaches the new instance. The handle is dead: the request object went with that
instance, and `Request.Close` has nothing to reach. The session inhibitor is
a different object. The backend exports `org.freedesktop.impl.portal.Request`
at the same path, and its Close handler is what calls `Uninhibit`.
`xdg-desktop-portal-gtk` does not watch the frontend's bus name, so that
object stays exported after the frontend exits and the session inhibitor
stays with it
([#53](https://github.com/KevinTCoughlin/godot-xdg-portals/issues/53)).
Before the `OTHER`s are queued, the worker lists names under
`org.freedesktop.impl.portal.desktop` and closes each tracked inhibit path on
each of them. A Close that lands releases the cookie; `UnknownObject` means
that backend was not holding it. The signals are queued only after those
calls return, so a handler that calls `inhibit()` again is not stacking a
second inhibitor on the one just released. This works because the backend's
Close handler does not check the caller: `xdg-desktop-portal-gtk` stores the
frontend's name on the Request and never compares it. A backend that starts
checking would refuse the call (`BLOCKED`), and the inhibition would be
reported as unreleased. Inside a Flatpak those names are
filtered out. The Close cannot be sent, and the `portal_error` for the
inhibition says it could not be released. On GNOME the inhibitor then stays
until `xdg-desktop-portal-gtk` restarts or the session ends. The backend is
where this should be fixed; see
[upstream/xdp-gtk-inhibit-restart.md](upstream/xdp-gtk-inhibit-restart.md). The cached interface versions are dropped,
and the power-saver state is marked unknown and re-read from the new owner.
A `PropertiesChanged` that invalidates `power-saver-enabled` without carrying
the new value is re-read the same way: the specification allows either
encoding, and ignoring the invalidation leaves the cached state stale.
The facade refreshes capabilities when a portal instance appears, including
one that shows up only after startup. When the name is lost it drops the
cached capabilities without probing, so later calls fail locally instead of
blocking on the unowned name. GameMode registrations are not redone:
`gamemoded` tracks the game process, not the portal process, and a second
`RegisterGame` for a pid it already knows is rejected.

`gamemoded` restarting is a different matter: the registrations die with it.
The worker also watches `com.feralinteractive.GameMode`, without auto-start,
and emits `game_mode_daemon_presence_changed` when the name is lost or a new
owner takes it after startup. The facade then marks its holds as lost and
registers them again, through the portal, once a daemon owns the name and the
portal name is owned. A hold released in between is dropped locally and not
registered again. A Flatpak sandbox cannot see the daemon's name, so the
watch never fires there.

### Type conversion

`src/gvariant_conv.cpp` converts `GVariant` to Godot `Variant` in one direction
only. There is deliberately no general Godot→`GVariant` converter: notification
payloads are assembled from a fixed set of fields (title, body, priority, an
optional default action, and buttons that are each a label plus an action). A
button has no target. No API path lets game code construct an arbitrary D-Bus
message. That is what keeps "no unsafe arbitrary D-Bus invocation" a structural
property rather than a policy.

### Shutdown

`teardown()` cancels the shared `GCancellable` and quits the loop. The worker
then unsubscribes everything, closes the connection, and drains its context, so
every cancelled call's reply is delivered and frees its payload, and every
queued task that never ran releases what it captured. Only then is the worker
joined and anything released. Because callbacks only run on the worker and the
worker is joined before any member is released, no callback can observe a
half-destroyed object.

## Debugging

Set `XDG_PORTALS_DEBUG=1` to trace subscriptions, async replies and incoming
responses on stderr. Portal services log to the session journal, so without this
a mismatch between what was sent and what came back is guesswork.
