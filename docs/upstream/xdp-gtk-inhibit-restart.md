# Upstream report draft: Inhibit leaks when xdg-desktop-portal restarts

Status: **draft, not filed.** Filing it is the maintainer's step. It belongs in
[flatpak/xdg-desktop-portal-gtk](https://github.com/flatpak/xdg-desktop-portal-gtk/issues),
the backend that holds the session inhibitor. A patch for that repo is drafted
and was tested on GNOME 51.1 (see the end of this page).
Tracked here in [#53](https://github.com/KevinTCoughlin/godot-xdg-portals/issues/53).

Before filing, search the tracker again. On 2026-12-07 no existing report
covered this. The closest open issues, #465, #528 and #555, also touch
`src/inhibit.c`, but they describe other failures.

---

## Title

Inhibitor leaks when xdg-desktop-portal exits while an Inhibit request is open

## Body

When `xdg-desktop-portal` exits or is replaced while an application holds an
inhibition, xdg-desktop-portal-gtk keeps the session inhibitor. It stays after
the application exits and is only released when xdg-desktop-portal-gtk itself
exits or the session ends. The application has no way to release it through
the portal. Its `org.freedesktop.portal.Request` went with the old frontend,
and calling `Inhibit` again only adds a second inhibitor.

### Versions

Fedora 46 (Rawhide), GNOME Shell 51.1 on Wayland, xdg-desktop-portal 1.22.1,
xdg-desktop-portal-gtk 1.15.3 (main at 5409af7 has the same code),
xdg-desktop-portal-gnome 51.0. `gtk.portal` provides
`org.freedesktop.impl.portal.Inhibit` in this setup;
xdg-desktop-portal-gnome does not implement it
([data/meson.build](https://gitlab.gnome.org/GNOME/xdg-desktop-portal-gnome/-/blob/51.0/data/meson.build#L7-25)).

### Steps

1. A client calls `org.freedesktop.portal.Inhibit.Inhibit` with flags
   `IDLE | SUSPEND` (8 | 4) and gets `Response` 0.
2. `systemctl --user restart xdg-desktop-portal`
3. The client exits.
4. `systemctl --user restart xdg-desktop-portal-gtk`

`org.gnome.SessionManager.GetInhibitors` and `IsInhibited(8)` after each step:

```
before inhibit:                          []              IsInhibited(8)=false
after inhibit:                           [Inhibitor46]   IsInhibited(8)=true
after xdg-desktop-portal restart:        [Inhibitor46]   IsInhibited(8)=true
after client exit:                       [Inhibitor46]   IsInhibited(8)=true
after xdg-desktop-portal-gtk restart:    []              IsInhibited(8)=false
```

Restarting xdg-desktop-portal-gnome does not clear it.

Expected: the inhibitor is released when the frontend that asked for it leaves
the bus, as it is when the client leaves the bus.

### Cause

The backend releases the cookie only from the Request's `Close` handler, and
nothing else calls that handler when the frontend goes away:

- `handle_inhibit_gnome` creates a `Request` for the frontend's unique name,
  exports it at the frontend's handle, and connects `handle-close`. It does
  not watch the sender
  ([src/inhibit.c L97-L134](https://github.com/flatpak/xdg-desktop-portal-gtk/blob/1.15.3/src/inhibit.c#L97-L134)).
- `handle_close_gnome` is the only caller of
  `org.gnome.SessionManager.Uninhibit`
  ([src/inhibit.c L51-L74](https://github.com/flatpak/xdg-desktop-portal-gtk/blob/1.15.3/src/inhibit.c#L51-L74)).
- The `org.freedesktop.ScreenSaver` path, used when there is no
  `org.gnome.SessionManager`, has the same shape: `handle_inhibit_fdo` and
  `handle_close_fdo`
  ([src/inhibit.c L275-L376](https://github.com/flatpak/xdg-desktop-portal-gtk/blob/1.15.3/src/inhibit.c#L275-L376)).
- `request_new` stores the sender, but `src/request.c` never uses it: there is
  no name watch and no sender check on `Close`
  ([src/request.c L31-L91](https://github.com/flatpak/xdg-desktop-portal-gtk/blob/1.15.3/src/request.c#L31-L91)).

On the frontend side, xdg-desktop-portal does close the backend request when
the *client* leaves the bus
([src/xdp-request.c L201-L221](https://github.com/flatpak/xdg-desktop-portal/blob/1.22.1/src/xdp-request.c#L201-L221)),
and when the client calls `Close`
([L72-L100](https://github.com/flatpak/xdg-desktop-portal/blob/1.22.1/src/xdp-request.c#L72-L100)).
The backend request lives at the same object path as the client's request,
on the backend's own name
([src/inhibit.c L238-L249](https://github.com/flatpak/xdg-desktop-portal/blob/1.22.1/src/inhibit.c#L238-L249)).
When the frontend itself exits, nothing closes those backend requests.
`systemctl --user restart` sends SIGTERM, which the frontend does not handle
([src/xdg-desktop-portal.service.in](https://github.com/flatpak/xdg-desktop-portal/blob/1.22.1/src/xdg-desktop-portal.service.in)).
The clean exit paths, on SIGHUP or when the name is lost, only quit the main
loop ([src/xdp-main.c L100-L120](https://github.com/flatpak/xdg-desktop-portal/blob/1.22.1/src/xdp-main.c#L100-L120)).
A frontend that crashes cannot close anything at all. That is why the fix
belongs in the backend: it is the only process still running that knows the
cookie.

The impl `Request` interface only says the object stays alive "for the
duration of the user interaction"
([org.freedesktop.impl.portal.Request.xml](https://github.com/flatpak/xdg-desktop-portal/blob/1.22.1/data/org.freedesktop.impl.portal.Request.xml#L24-L37)).
For Inhibit the interaction is the inhibition itself, and the frontend that
owns it is gone.

### Proposed fix

When an inhibit request is created, watch the frontend's unique name
(`g_bus_watch_name_on_connection` on `request->sender`). When it vanishes,
release the inhibitor exactly as `Close` does, including the case where the
session manager has not returned a cookie yet. Stop watching on `Close`. The
same change applies to the `_fdo` path.

xdg-desktop-portal-kde already has a fail-safe of this kind for sessions: it
watches `org.freedesktop.portal.Desktop` and closes all sessions when it
vanishes
([src/desktopportal.cpp](https://invent.kde.org/plasma/xdg-desktop-portal-kde/-/blob/e46cb5c22b1bbb4c9b853a12c6c742df36ab9f03/src/desktopportal.cpp#L67-70)).
It does not cover Requests, so its Inhibit has the same gap; that would be a
separate report there.

### A note on Close from other peers

The backend's `Close` handler does not check who is calling. An unsandboxed
client can therefore release its own orphaned inhibitor by calling
`org.freedesktop.impl.portal.Request.Close` on
`org.freedesktop.impl.portal.desktop.gtk` at its old request path. One client
library does this as a workaround. If you add a sender check to `Close`,
please land the name watch with it, or that workaround stops working while
the leak remains.

---

## For the filer

- The patch drafted for this is "inhibit: Release the inhibitor when the
  frontend leaves the bus" (84 lines added and 10 removed in `src/inhibit.c`,
  against main 5409af7). It was tested on GNOME 51.1 with `--replace`.
  Unpatched, the inhibitor stayed after the frontend restart and after the
  client exited. Patched, it was gone after the restart. A normal close still
  released it once. The `_fdo` path was tested on a private bus against a fake
  ScreenSaver service.
- Neither xdg-desktop-portal-gtk nor xdg-desktop-portal states an
  AI-contribution policy. Decide whether to keep the commit's
  `Co-Authored-By` and `Claude-Session` trailers.
- The report was reproduced again on 2026-12-17 (GNOME Shell 51.2, same
  portal and backend versions): the inhibitor stayed after the frontend
  stopped and after the client exited, the backend `Close` described above
  released it, and the same call to `org.freedesktop.impl.portal.desktop.gnome`
  found no object. Results in `docs/desktop-test-results.md`.
- After filing, link the upstream issue or PR from #53, and from the
  workaround text in `docs/api.md`.
