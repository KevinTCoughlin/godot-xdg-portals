# Desktop test results

Record each real-desktop run here before a release. Use the numbered checks in
[`native-testing.md`](native-testing.md#tier-3--the-desktop-checklist-cannot-run-in-ci)
and include the distribution, desktop and portal versions, Godot version,
Flatpak runtime when applicable, and the result of each check. `Not run` is
distinct from a failed check.

## 2026-11-28 — Fedora 46 Rawhide GNOME (x86-64), `main` at `ad42893`

| Environment | Evidence | Result |
| --- | --- | --- |
| Fedora Linux 46 (Rawhide) Workstation, GNOME Shell 51.1, Wayland, x86-64 laptop | `XDG_CURRENT_DESKTOP=GNOME`; xdg-desktop-portal 1.22.1, xdg-desktop-portal-gnome 51.0, xdg-desktop-portal-gtk 1.15.3; gamemode 1.8.2; dbus-broker 37 | Real desktop session |
| Godot | 4.7.2.stable (Fedora package), editor library built from `main` at `ad42893` | — |
| Method | Headless script driving the project's `DesktopServices` autoload against the real session portal, not the demo's buttons. A browser tab was opened and a notification was posted and withdrawn; nobody was at the screen to look at or click either. | — |

| # | Result | Evidence |
| --- | --- | --- |
| 1 | **Passed (GNOME only)** | `native` backend; all five capabilities; versions GameMode 4, Inhibit 3, PowerProfileMonitor 1, OpenURI 5, Notification 1. KDE and wlroots not run. |
| 2 | **Passed** | `NOT_REGISTERED` → request `true` → `REGISTERED` → release `true` → `NOT_REGISTERED`. |
| 3 | **Passed** | With `gamemoded` stopped and its unit masked for the run: request `false`, query `UNKNOWN`, answered in about 1.3 s. |
| 4 | **Partly passed** | Inhibit idle + suspend completed with `success`; a new `org.gnome.SessionManager` inhibitor with flags 12 appeared and `IsInhibited(8)` turned `true`. Waiting out the blank timeout was not done. |
| 5 | **Partly passed** | `close_request()` returned `true`, the inhibitor disappeared and `IsInhibited(8)` turned `false`. Blanking was not watched. |
| 6 | **Passed** | Read `false`; switching the profile to power-saver emitted `power_saver_changed(true)` and the read returned `true`; switching back emitted `power_saver_changed(false)` and the read returned `false`. |
| 7 | **Partly passed** | `open_uri("https://godotengine.org")` completed with `success`. Nobody confirmed the browser tab. |
| 8 | Not run | Needs a human to dismiss the chooser. |
| 9 | **Passed** | `file:///etc/passwd` rejected locally: no handle, `portal_error` "The file: scheme is not allowed.", and no portal traffic on the bus. |
| 10 | **Partly passed** | `https` → `true`, nonsense scheme → `false` on OpenURI v5. No pre-1.16 portal available for the `null` case. |
| 11 | **Partly passed** | `add_notification()` returned `true` and `AddNotification` reached the portal. Nobody clicked it, so `notification_action_invoked` was not seen. |
| 12 | **Partly passed** | `remove_notification()` returned `true` and `RemoveNotification` reached the portal. Nobody watched it disappear. |
| 13 | Not run | No Flatpak build. |
| 14 | **Passed** | Process quit while holding an idle inhibition; its inhibitor was gone afterwards and `IsInhibited(8)` was `false`. |
| 15 | **Passed for the addon; the session inhibitor stays (#53)** | `systemctl --user restart xdg-desktop-portal` with an inhibition granted and GameMode requested. No crash. Capabilities dropped and were back about 36 ms later. The inhibition completed again with `other`, with a `portal_error`. GameMode still `registered`. Power-saver changes were still reported, and a new inhibit and close worked on the new instance. The old `org.gnome.SessionManager` inhibitor stayed after the restart and after the game exited, until `xdg-desktop-portal-gtk` was restarted. A request pending across the restart was not tried. |
| 16 | **Passed** | `gamemoded` restarted three times with a hold taken (`systemctl --user restart` twice; `kill -KILL`, a 5 s gap, then `systemctl --user start`). Each time the facade called `RegisterGame` again for the same pid, `gamemoded -s<pid>` said registered, and the governor (`performance`), `kernel.split_lock_mitigate` (0) and the screensaver inhibitor were in place. During the gap the facade made no bus call and did not start the daemon. With the hold released first, a restart registered nothing. Flatpak not run. |

Two things seen in row 16 that are `gamemoded`'s, not the addon's. The governor
and split-lock changes need the user to be in the `gamemode` group; without it
polkit refuses them on the first registration too. And after a `SIGKILL`, the
new daemon takes the already-changed governor and split-lock values as the
originals, so releasing does not put them back; after a clean restart it does.

Row 15 was run on `ad42893`, before 0.5.0 (#72) made the addon close the
backend Request when the portal restarts. The leaked inhibitor recorded above
is the bug that change works around. The row needs a fresh run to confirm
that `GetInhibitors` is empty after the restart.

## 2026-11-28 — the same machine, inside a Flatpak (row 13)

| Environment | Evidence | Result |
| --- | --- | --- |
| The Fedora 46 GNOME session above | Same portal, backend and `gamemoded` versions | Real desktop session |
| Flatpak | A local app built with `flatpak build-init` / `build-finish` on `org.freedesktop.Platform//25.08`, with **no** permissions in its metadata (no `--socket`, no `--talk-name`; the portal is reachable by default). That is stricter than the row asks. | — |
| Godot | 4.7.2.stable (the Flathub build's engine binary); editor library built in `org.freedesktop.Sdk//25.08` from `main` at `ad42893` | — |
| Method | The same headless script as above, started with `flatpak run`. | — |

| # | Result | Evidence |
| --- | --- | --- |
| 1 | **Passed** | `native` backend; the same five capabilities and versions as outside the sandbox. |
| 2 | **Failed in the portal, reported honestly** | Every GameMode call returned an error from `xdg-desktop-portal` 1.22.1: "Could not get pidns: PIDFD_GET_PID_NAMESPACE ioctl failed: Inappropriate ioctl for device" (kernel 7.4.0-rc4). Query → `UNKNOWN`, request → `false`, each with a `portal_error`. A plain `gdbus` call to `org.freedesktop.portal.GameMode.QueryStatus` from the same sandbox fails the same way, and the call works from the host, so this is not the addon. It is not the kernel either: it is [flatpak/xdg-desktop-portal#2169](https://github.com/flatpak/xdg-desktop-portal/issues/2169), present in 1.21 to 1.22.1 and fixed on `main` by #2176, which no release carries yet. |
| 3 | **Passed** | With `gamemoded` stopped and masked: request `false`. Not distinguishable from row 2 here. |
| 4 | **Partly passed** | Completed with `success`; an `org.gnome.SessionManager` inhibitor appeared and `IsInhibited(8)` turned `true`. Blank timeout not waited out. |
| 5 | **Partly passed** | `close_request()` returned `true`; the inhibitor disappeared. |
| 6 | **Passed** | `false` → `power_saver_changed(true)` and `true` → `power_saver_changed(false)` and `false`, following the host's profile. |
| 7 | **Partly passed** | `open_uri("https://godotengine.org")` completed with `success`. Nobody confirmed the browser tab. |
| 8 | Not run | Needs a human. |
| 9 | **Passed** | `file:///etc/passwd` rejected locally, no portal traffic. |
| 10 | **Partly passed** | `https` → `true`, nonsense scheme → `false`. |
| 11, 12 | **Partly passed** | `add_notification()` and `remove_notification()` returned `true` and reached the portal. Nobody clicked or watched. |
| 14 | **Passed** | Quit while holding an inhibition; the inhibitor was gone afterwards. |
| 16 | Not testable; the limitation is confirmed | No hold could be taken (row 2). With `gamemoded` running, `NameHasOwner("com.feralinteractive.GameMode")` is `true` on the host and `false` in this sandbox, so the daemon watch cannot fire there. With `--socket=session-bus` added, as row 13 is worded, the sandbox does see the name. |

Rows 4 and 5 could not be finished on this machine on this day, in or out of the
sandbox: with no inhibitor held at all, the session sat idle for more than nine
minutes (idle delay 300 s, presence `idle`) and the display stayed on and
unlocked, so there was no blanking to prevent.

## 2026-10-04 — Fedora 44 GNOME (x86-64), release 0.2.0

| Environment | Evidence | Result |
| --- | --- | --- |
| Fedora Linux 44 Workstation, GNOME, x86-64 | `XDG_CURRENT_DESKTOP=GNOME`; xdg-desktop-portal 1.22.1, xdg-desktop-portal-gnome 50.0; `gamemoded` running | Real desktop session |
| Godot | 4.7.2.stable (Fedora package), editor library built from `main` at `def5a43` | — |
| Method | Headless scripts driving the facade against the real session portal; no dialog was shown, no URI opened, no notification posted | — |

| # | Result | Evidence |
| --- | --- | --- |
| 1 | **Passed (GNOME only)** | `native` backend; all five capabilities; versions GameMode 4, Inhibit 3, PowerProfileMonitor 1, OpenURI 5, Notification 1. KDE and wlroots not run. |
| 2 | **Passed** | `ACTIVE_FOR_OTHERS` (another client held GameMode) → request `true` → `REGISTERED` → release `true` → `ACTIVE_FOR_OTHERS`. |
| 3 | Not run | `gamemoded` was not stopped. |
| 4 | **Partly passed** | Inhibit idle + suspend completed with `success`, and a new `org.gnome.SessionManager` inhibitor appeared. Waiting out the blank timeout was not done. |
| 5 | **Partly passed** | `close_request()` returned `true` and the inhibitor disappeared from `GetInhibitors`. |
| 6 | Partly passed | Read returned `false` (not `null`). Toggling power-saver mode was not done. |
| 7, 8 | Not run | Opens a browser or chooser on the desktop; needs a human. |
| 9 | **Passed** | `file:///etc/passwd` rejected locally: no handle, `portal_error` "The file: scheme is not allowed." |
| 10 | **Partly passed** | `https` → `true`, nonsense scheme → `false` on OpenURI v5. No pre-1.16 portal available for the `null` case. |
| 11, 12 | Not run | Posts a desktop notification; needs a human. |
| 13 | Not run | No Flatpak build. |
| 14 | **Passed** | Process quit while holding an idle inhibition; its `org.gnome.SessionManager` inhibitor was gone afterwards. |
| 15 | Not run on the real desktop | Restarting the user's portal service was avoided; the fake-portal `restart` smoke mode covers the behaviour in CI. |

## 2026-09-27 — Ubuntu 24.04 ARM64 under WSL

| Environment | Evidence | Result |
| --- | --- | --- |
| Ubuntu 24.04.5 ARM64, WSL | `uname -m` = `aarch64`; Godot 4.7.2 installed for native smoke testing | Available for headless build and fake-portal tests |
| Headless checks | All three ARM64 libraries built; native fake-portal smoke passed under both Godot 4.4.1 and 4.7.2, including remapped request completion and Close; Godot facade suite passed 80/80 under both versions | Passed (tiers 1 and 2 only) |
| GNOME / KDE / wlroots | `XDG_CURRENT_DESKTOP` is empty; no `gnome-shell`, `plasmashell`, `sway` or `xdg-desktop-portal` process | Checks 1–12 and 14–15: **not run** |
| Flatpak | `flatpak` is not installed and there is no real portal session | Check 13: **not run** |

WSLg exposes display variables, but it does not supply the desktop session and
portal backends required by the checklist. A private D-Bus session with the fake
portal exercises tier 2 only. No real-desktop result is inferred from that run.

## 2026-12-17 — row 15 again on GNOME: 0.4.0, 0.5.0 and `main` at `7122639`

Row 15 only, to find out which side holds the inhibitor in #53 and whether
the release added in 0.5.0 works on a real desktop.

| Environment | Evidence | Result |
| --- | --- | --- |
| Fedora Linux 46 (Rawhide) Workstation, GNOME Shell 51.2, Wayland, x86-64 laptop | `XDG_CURRENT_DESKTOP=GNOME`; xdg-desktop-portal 1.22.1, xdg-desktop-portal-gnome 51.0, xdg-desktop-portal-gtk 1.15.3; dbus-broker | Real desktop session, idle, nobody at the screen |
| Godot | 4.8-stable (official), headless | — |
| Addon | The released 0.4.0 and 0.5.0 `linux-x86_64` zips (checksums verified), and an editor library built from `main` at `7122639` | — |
| Method | A headless script on the `DesktopServices` autoload against the real session portal. Inhibitors read with `org.gnome.SessionManager.GetInhibitors` and each one's `GetReason`, so the two below can be told apart. | — |

Each pass takes one inhibition (idle + suspend, reason "held") and waits for
`success`. It then runs `systemctl --user stop xdg-desktop-portal` and, in the
same frame, calls `inhibit()` again (idle, reason "across"). The bus starts
the portal again to deliver that call. Both handles complete with `other` in
every version. What differs is what the session still holds:

| Step | 0.4.0 | 0.5.0 | `main` |
| --- | --- | --- | --- |
| "held" granted | held | held | held |
| 4 s after the portal went away | held, across | across | none |
| 16 s after (past the 10 s request deadline) | held, across | across | none |
| After the game quit | **held** | none | none |

- **"held" is #53.** `xdg-desktop-portal-gtk` keeps the session inhibitor when
  the frontend that asked for it exits, and with 0.4.0 it outlived the game.
  It was then released by hand with
  `gdbus call --session --dest org.freedesktop.impl.portal.desktop.gtk --object-path <the old handle> --method org.freedesktop.impl.portal.Request.Close`.
  The same call to `org.freedesktop.impl.portal.desktop.gnome` answered
  "Object does not exist", so the GTK backend is the holder. 0.5.0 makes that
  call itself and the inhibitor was gone when `other` arrived. The backend
  still has the bug; the addon works around it outside a sandbox.
- **"across" is the leak fixed after 0.5.0** (found against the fake portal).
  The call reached the new portal instance, which granted it after the addon
  had reported it `other` and forgotten it. No handle could close it, and it
  stayed until the game quit. On `main` it is released.

A last pass on `main` followed the row as written:
`systemctl --user restart xdg-desktop-portal` with "held" granted. The handle
completed with `other` about 40 ms later and the inhibitor list was already
empty. Capabilities were back about 50 ms after that. A new `inhibit()` then
held exactly one inhibitor, and `close_request()` on it left none, also after
the game quit. `xdg-desktop-portal-gtk` kept the same pid throughout. GameMode,
power-saver changes and a request pending in a chooser were not part of this
run. Inside a Flatpak the backend name is hidden, so the 0.4.0 column is what
to expect there; that was not run again.

## Release matrix to complete

| Environment | Checks | Status | Tester / date / evidence |
| --- | --- | --- | --- |
| GNOME Linux | 1–12, 14–16 | Partial: 1, 2, 3, 6, 9, 14, 16 passed; 15 passed for the addon, and the session inhibitor is released since 0.5.0 (rerun 2026-12-17); 4, 5, 7, 10, 11, 12 partly; 8 not run | Claude Code (headless) / 2026-11-28 and 2026-12-17 / above |
| KDE Plasma Linux | 1–12, 14–16 | Not run | — |
| wlroots compositor Linux | 1–12, 14–16 | Not run | — |
| Flatpak on a real desktop | 13 | Partial (GNOME only): 1, 3, 6, 9, 14 passed; 4, 5, 7, 10, 11, 12 partly; 2 failed in the portal (flatpak/xdg-desktop-portal#2169, not the addon); 8 not run | Claude Code (headless) / 2026-11-28 / above |
