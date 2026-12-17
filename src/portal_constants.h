// SPDX-FileCopyrightText: 2026 Kevin Coughlin
//
// SPDX-License-Identifier: MIT

#ifndef XDG_PORTALS_PORTAL_CONSTANTS_H
#define XDG_PORTALS_PORTAL_CONSTANTS_H

namespace xdg_portals {

// The well-known bus name and object path every desktop portal interface is
// exported on. See https://flatpak.github.io/xdg-desktop-portal/docs/
inline constexpr const char *PORTAL_BUS_NAME = "org.freedesktop.portal.Desktop";
inline constexpr const char *PORTAL_OBJECT_PATH = "/org/freedesktop/portal/desktop";

// The GameMode daemon's own name. Only watched, never called: the portal
// forwards registrations to it. A sandbox that cannot see the name never
// reports it, which is the same as a daemon that never restarts.
inline constexpr const char *GAME_MODE_DAEMON_BUS_NAME = "com.feralinteractive.GameMode";

// Portal backends export their Request objects on a name under this prefix
// (org.freedesktop.impl.portal.desktop.gtk and the rest). Close on that
// object is what releases a session inhibitor. The public portal name is
// org.freedesktop.portal.Desktop, which is not under this prefix.
inline constexpr const char *IMPL_DESKTOP_BUS_NAME = "org.freedesktop.impl.portal.desktop";
inline constexpr const char *IFACE_IMPL_REQUEST = "org.freedesktop.impl.portal.Request";

// How long to wait for a backend Request.Close while the portal name is
// changing. The call runs on the worker, ahead of the signals that tell the
// game the name moved, so a missing backend must not stall that for the
// full synchronous timeout. A live backend returns immediately.
inline constexpr int IMPL_CLOSE_TIMEOUT_MS = 250;

inline constexpr const char *IFACE_PROPERTIES = "org.freedesktop.DBus.Properties";
inline constexpr const char *IFACE_REQUEST = "org.freedesktop.portal.Request";
inline constexpr const char *IFACE_SESSION = "org.freedesktop.portal.Session";
inline constexpr const char *IFACE_GAME_MODE = "org.freedesktop.portal.GameMode";
inline constexpr const char *IFACE_INHIBIT = "org.freedesktop.portal.Inhibit";
inline constexpr const char *IFACE_POWER_PROFILE_MONITOR = "org.freedesktop.portal.PowerProfileMonitor";
inline constexpr const char *IFACE_OPEN_URI = "org.freedesktop.portal.OpenURI";
inline constexpr const char *IFACE_NOTIFICATION = "org.freedesktop.portal.Notification";

inline constexpr const char *PROP_POWER_SAVER_ENABLED = "power-saver-enabled";

// Every non-interactive call is bounded by this timeout so a wedged portal
// service can never stall a game frame indefinitely.
inline constexpr int SYNC_CALL_TIMEOUT_MS = 2000;

// How long a request that shows no UI (Inhibit, CreateMonitor) may go without
// a Response, counted from the call. The portal never answers some of them:
// xdg-desktop-portal sends no Response to an Inhibit whose every bit the
// permission store denies. Past this the request completes with OTHER, its
// Request object is closed, and it is no longer tracked. Requests that can
// show a dialog (OpenURI) wait on the user and get no deadline. An abandoned
// request whose Request.Close the portal never confirmed is forgotten this
// long after it was given up.
inline constexpr int REQUEST_DEADLINE_MS = 10000;
static_assert(REQUEST_DEADLINE_MS > SYNC_CALL_TIMEOUT_MS,
		"a request's call must time out before its deadline");

// How often the deadline sweep runs while any request is waiting on it.
inline constexpr unsigned int REQUEST_SWEEP_INTERVAL_MS = 250;

// Connecting to the session bus (authentication and Hello) is allowed longer:
// on a cold login the bus may be busy activating services. connect_bus()
// connects asynchronously and gives up after this long.
inline constexpr unsigned int CONNECT_TIMEOUT_MS = 5000;

// After giving up, how long connect_bus() waits for the cancelled attempt to
// report back before abandoning it.
inline constexpr unsigned int CONNECT_CANCEL_GRACE_MS = 250;

// What game_mode_register() returns when RegisterGame got no reply within
// SYNC_CALL_TIMEOUT_MS. Not a portal code: the portal answers 0 or -1. The
// call may still go through, as when the portal is waiting on gamemoded to
// start, so the registration is unknown, not refused.
inline constexpr int GAME_MODE_UNANSWERED = -2;

// Every org.freedesktop.portal.Session object lives under this prefix.
inline constexpr const char *PORTAL_SESSION_PATH_PREFIX = "/org/freedesktop/portal/desktop/session/";

// org.freedesktop.portal.OpenURI.SchemeSupported was added in interface
// version 5.
inline constexpr int OPEN_URI_SCHEME_SUPPORTED_MIN_VERSION = 5;

} // namespace xdg_portals

#endif // XDG_PORTALS_PORTAL_CONSTANTS_H
