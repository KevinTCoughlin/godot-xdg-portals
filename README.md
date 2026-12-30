# godot-xdg-portals

[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/KevinTCoughlin/godot-xdg-portals/badge)](https://scorecard.dev/viewer/?uri=github.com/KevinTCoughlin/godot-xdg-portals)

Typed, sandbox-safe access to selected [XDG Desktop Portal](https://flatpak.github.io/xdg-desktop-portal/)
APIs from Godot 4.4+, as a GDExtension plus a small GDScript facade.

It works on native Linux and inside Flatpak, hides D-Bus entirely from game
code, and degrades safely everywhere else. macOS reports power-saver state. On
Windows, mobile, web and headless Linux without a session bus, the addon loads
a null backend and every call reports "unavailable" instead of crashing.

- Website: <https://kevintcoughlin.com/godot-xdg-portals/>
- Repository: <https://github.com/KevinTCoughlin/godot-xdg-portals>
- License: MIT (see [`LICENSE`](LICENSE) and [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md))

## Portal coverage

| Portal interface | What the addon uses | Godot API |
| --- | --- | --- |
| `org.freedesktop.portal.GameMode` | `QueryStatus`, `RegisterGame`, `UnregisterGame` | `query_game_mode()`, `request_game_mode()`, `release_game_mode()` |
| `org.freedesktop.portal.Inhibit` | `Inhibit`, plus `org.freedesktop.portal.Request.Close`; `CreateMonitor`, `StateChanged` and `QueryEndResponse` on version 2+, plus `org.freedesktop.portal.Session` | `inhibit()`, `close_request()`; `start_session_monitor()`, `screensaver_changed`, `session_state_changed` |
| `org.freedesktop.portal.PowerProfileMonitor` | `power-saver-enabled` property and its change notifications | `is_power_saver_enabled()`, `power_saver_changed` |
| `org.freedesktop.portal.OpenURI` | `OpenURI`, and `SchemeSupported` on interface version 5+ | `open_uri()`, `is_scheme_supported()` |
| `org.freedesktop.portal.Notification` | `AddNotification` (title, body, priority, optional default action and buttons), `RemoveNotification`, `ActionInvoked` | `add_notification()`, `remove_notification()`, `notification_action_invoked` |

Everything goes through `org.freedesktop.portal.Desktop` at
`/org/freedesktop/portal/desktop` using GLib/GIO directly. The addon never
shells out to `dbus-send`, `gdbus`, `busctl` or desktop-specific helpers, and it
exposes no way to make an arbitrary D-Bus call.

## Requirements

- Godot 4.4 or newer. 4.8-stable is the production pin and 4.4.1 is the compatibility floor. 4.4.1, 4.7.2 and 4.8 are required in CI.
- Linux with a running `xdg-desktop-portal` service, for the native backend
- GLib/GIO 2.66+ at runtime (already present on any modern desktop and in the
  Flatpak runtimes)

## Installation

### From a release archive

1. Download `godot-xdg-portals-<version>-linux-<arch>.zip` from the
   [releases page](https://github.com/KevinTCoughlin/godot-xdg-portals/releases)
   and verify it against the published `.sha256` file. The release workflow
   builds both `x86_64` and `arm64` archives, plus a single
   `godot-xdg-portals-<version>-asset-store.zip` that carries the Linux
   `x86_64`/`arm64` and universal macOS libraries together (the same archive
   published on the Godot Asset Store). From 0.3.0 every archive also has
   signed build provenance:
   `gh attestation verify <zip> --repo KevinTCoughlin/godot-xdg-portals`.
2. Extract its `addons/xdg_portals` directory into your project's `addons/`.
3. Enable **XDG Portals** in *Project → Project Settings → Plugins*. The plugin
   installs the `DesktopServices` autoload for you.
4. For Windows, mobile and web export presets, add
   `addons/xdg_portals/*.gdextension` to the exclude filter. Without it, the
   game still runs on the null backend but logs three startup errors (see
   [`docs/cross-platform.md`](docs/cross-platform.md#exporting-one-filter-for-windows-mobile-and-web)).

The archive contains the addon (GDScript facade, backends, `.gdextension`
descriptor), the prebuilt Linux libraries for all three targets —
`template_release`, `template_debug` and `editor` for the selected architecture, the last so the native
backend is active when you run your project from the Godot editor — plus
`README.md`, `LICENSE`, `CHANGELOG.md` and `THIRD_PARTY_NOTICES.md`.

### From the Godot Asset Library

An Asset Library download is a git archive of `addons/` only. It does not
contain prebuilt libraries. Use a release archive when you want those. Each
pull request also uploads that release layout as a CI artifact named
`godot-xdg-portals-asset-store`. The artifact is not a release.

### From source

```bash
git clone https://github.com/KevinTCoughlin/godot-xdg-portals.git
cd godot-xdg-portals
sudo apt-get install build-essential cmake pkg-config libglib2.0-dev  # Debian/Ubuntu
./scripts/build.sh --target template_release
```

Then copy `addons/xdg_portals` into your project. Build the `editor` target as
well if you want the native backend active while running from the Godot editor:

```bash
./scripts/build.sh --target editor
```

`scripts/build.sh` fetches godot-cpp pinned to `godot-4.4.1-stable`. Point it at
an existing checkout with `--godot-cpp /path/to/godot-cpp` to skip the download.
The build compiles `doc_classes/*.xml` into every native library, so the
`XdgPortalNative` and `MacPowerMonitor` class reference is in the editor's
built-in help (F1 / Search Help). After an API change, regenerate the XML with
Godot 4.8:

```bash
./scripts/generate_docs.sh
```

which runs `godot --headless --editor --path . --doctool . --gdextension-docs`
and keeps the class XML this platform does not register. Fill in any new
descriptions. `scripts/check_docs.sh` fails if that dump no longer matches
`doc_classes/` or if a description is empty.

## Usage

The plugin installs a single autoload, `DesktopServices`. Ask what is available before
using it — a portal that is not exported is reported honestly rather than
emulated.

```gdscript
func _ready() -> void:
    if not DesktopServices.is_available():
        print("No portals here: %s" % DesktopServices.get_unavailable_reason())
        return

    DesktopServices.request_completed.connect(_on_request_completed)
    DesktopServices.power_saver_changed.connect(_on_power_saver_changed)

    if DesktopServices.has_capability(DesktopServices.Capability.GAME_MODE):
        DesktopServices.request_game_mode()


var _inhibit_handle := ""

func begin_cutscene() -> void:
    var flags := DesktopServices.InhibitFlags.IDLE | DesktopServices.InhibitFlags.SUSPEND
    _inhibit_handle = DesktopServices.inhibit(flags, "Playing a cutscene")

func end_cutscene() -> void:
    if not _inhibit_handle.is_empty():
        DesktopServices.close_request(_inhibit_handle)
        _inhibit_handle = ""


func open_manual() -> void:
    # Returns a request handle; the outcome arrives on `request_completed`.
    DesktopServices.open_uri("https://example.com/manual")

func _on_request_completed(handle: String, response: int, results: Dictionary) -> void:
    if response == DesktopServices.Response.SUCCESS:
        print("%s succeeded: %s" % [handle, results])


func _on_power_saver_changed(enabled: bool) -> void:
    Engine.max_fps = 30 if enabled else 0
```

Pause behind a locked screen, and save before a logout (0.4.0 and later; it
needs Inhibit version 2, or 3 for the session state):

```gdscript
var _save_handle := ""

func _ready() -> void:
    DesktopServices.screensaver_changed.connect(_on_screensaver_changed)
    DesktopServices.session_state_changed.connect(_on_session_state_changed)
    DesktopServices.start_session_monitor()

func _on_screensaver_changed(locked: bool) -> void:
    get_tree().paused = locked

func _on_session_state_changed(state: DesktopServices.SessionState) -> void:
    # The facade acknowledges the query once this returns, so inhibit first.
    if state == DesktopServices.SessionState.QUERY_END and has_unsaved_progress():
        _save_handle = DesktopServices.inhibit(DesktopServices.InhibitFlags.LOGOUT, "Saving")
        save_game.call_deferred()
```

Unknown state is always represented honestly:

```gdscript
var saving: Variant = DesktopServices.is_power_saver_enabled()
if saving == null:
    pass  # The portal could not tell us; do not guess.
elif saving:
    reduce_quality()
```

See [`docs/api.md`](docs/api.md) for the complete reference and
[`demo/demo.tscn`](demo/demo.tscn) for a runnable example of every call.

## Flatpak

Portal calls are the *supported* way to reach the host from a sandbox, so no
broad D-Bus permission is needed. Grant only the portal endpoint:

```yaml
finish-args:
  - --socket=session-bus            # required to reach the portal service
  - --talk-name=org.freedesktop.portal.Desktop
```

Do **not** add `--talk-name=org.freedesktop.*` or `--socket=system-bus`: this
addon needs neither, and both hand the sandbox far more than portal access.
GameMode requests are forwarded by the portal to the host `gamemoded`; the
sandbox never talks to `com.feralinteractive.GameMode` itself.

Notification actions arrive through the same portal connection, so no extra
permission is required for them either.

## Testing

```bash
./scripts/run_tests.sh          # uses `godot` from PATH, or $GODOT
```

Testing comes in three tiers:

- **Mock-backed suite** (`./scripts/run_tests.sh`). It injects a
  `DesktopServicesMockBackend`, so it needs no session bus, no display and no
  portal service, and behaves identically on a laptop and in CI.
- **Native smoke test** (`./scripts/run_native_smoke.sh`). It runs the real
  GIO code against a scripted fake portal on a private session bus, in ten
  modes: portal and gamemoded restarts, a stalled start, a wedged bus,
  responses that overtake their replies, and requests answered late or never. CI runs it on x86-64 and arm64, and again under
  AddressSanitizer and UBSan.
- **Desktop checklist**, which can't run in CI. It needs a graphical session
  with a real `xdg-desktop-portal`, and some calls show a dialog a person has
  to answer. It is written up in
  [`docs/native-testing.md`](docs/native-testing.md), with results in
  [`docs/desktop-test-results.md`](docs/desktop-test-results.md).

## Documentation

- In the Godot editor, F1 / Search Help shows the GDExtension classes
  `XdgPortalNative` (Linux) and `MacPowerMonitor` (macOS), with descriptions
  for every method and signal. Game code still uses the `DesktopServices`
  autoload; those GDScript classes carry their own `##` docs.
- [`docs/api.md`](docs/api.md) — every method, signal and enum
- [`docs/architecture.md`](docs/architecture.md) — the three layers and the threading model
- [`docs/compatibility.md`](docs/compatibility.md) — platforms, portal versions, desktop support
- [`docs/cross-platform.md`](docs/cross-platform.md) — shipping a game that also runs on Windows and macOS
- [`docs/native-testing.md`](docs/native-testing.md) — the manual desktop checklist
- [`docs/roadmap.md`](docs/roadmap.md) — what is planned and what is deliberately out of scope

## Contributing

See [`CONTRIBUTING.md`](CONTRIBUTING.md). Contributions are accepted under the
[Developer Certificate of Origin](DCO.txt): sign off your commits with
`git commit -s`.
