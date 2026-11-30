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

// Connecting to the session bus (authentication and Hello) is allowed longer:
// on a cold login the bus may be busy activating services. connect_bus()
// connects asynchronously and gives up after this long.
inline constexpr unsigned int CONNECT_TIMEOUT_MS = 5000;

// After giving up, how long connect_bus() waits for the cancelled attempt to
// report back before abandoning it.
inline constexpr unsigned int CONNECT_CANCEL_GRACE_MS = 250;

// Every org.freedesktop.portal.Session object lives under this prefix.
inline constexpr const char *PORTAL_SESSION_PATH_PREFIX = "/org/freedesktop/portal/desktop/session/";

// org.freedesktop.portal.OpenURI.SchemeSupported was added in interface
// version 5.
inline constexpr int OPEN_URI_SCHEME_SUPPORTED_MIN_VERSION = 5;

} // namespace xdg_portals

#endif // XDG_PORTALS_PORTAL_CONSTANTS_H
