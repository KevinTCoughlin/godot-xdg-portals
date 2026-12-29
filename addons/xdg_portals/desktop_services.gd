# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends Node

## Typed, sandbox-safe access to selected XDG Desktop Portal APIs.
##
## This node is installed as the [code]DesktopServices[/code] autoload by the
## [code]xdg_portals[/code] plugin. It is the only class game code needs: it
## validates arguments, hides D-Bus entirely, and delegates to a backend that is
## chosen at startup ([DesktopServicesNativeBackend] on Linux with a session bus,
## [DesktopServicesNullBackend] everywhere else) or injected by tests
## ([DesktopServicesMockBackend]).
##
## Unknown state is reported honestly. Reads that cannot be answered return
## [code]null[/code] or [constant GameModeStatus.UNKNOWN]; operations that could
## not be performed return [code]false[/code] or an empty handle. No call ever
## reports success for something that did not happen.
##
## [codeblock]
## func _ready() -> void:
##     if DesktopServices.has_capability(DesktopServices.Capability.GAME_MODE):
##         DesktopServices.request_game_mode()
##     DesktopServices.request_completed.connect(_on_request_completed)
##     var handle := DesktopServices.inhibit(DesktopServices.InhibitFlags.IDLE, "Cutscene")
## [/codeblock]

## Emitted after backend selection or injection, once capabilities have been
## re-discovered. Also emitted when the portal bus name is lost: every cached
## capability is dropped until a new owner appears, without probing the bus.
signal capabilities_changed

## Emitted when the desktop's power-saver state changes.
signal power_saver_changed(enabled: bool)

## Emitted when a request finishes. [param response] is a
## [enum Response] value and [param handle] is the string returned by
## [method inhibit] or [method open_uri]. The request behind
## [method start_session_monitor] is not reported here; see
## [signal session_monitor_changed].
##
## After a portal restart, [signal capabilities_changed] is always emitted
## before the [code]OTHER[/code] completions the restart caused, so a handler
## that retries reaches the new instance. An [method inhibit] the portal does
## not answer within 10 seconds completes with [code]OTHER[/code].
signal request_completed(handle: String, response: int, results: Dictionary)

## Emitted when the session monitor started by [method start_session_monitor]
## becomes active, and when it stops: on [method stop_session_monitor], when the
## portal closes it, or when the portal service goes away. A monitor lost to a
## portal restart is started again with the new instance.
signal session_monitor_changed(active: bool)

## Emitted when the screensaver turns on or off, while the session monitor is
## active. Pausing here is how a game stops running behind a locked screen.
signal screensaver_changed(active: bool)

## Emitted when the session moves to another [enum SessionState], while the
## session monitor is active.
##
## [constant SessionState.QUERY_END] means the session is asking whether it may
## end. The facade acknowledges the query to the portal once every handler of
## this signal has returned, so a handler that needs time (an unsaved game) can
## call [method inhibit] with [constant InhibitFlags.LOGOUT] first, and the
## session will not proceed until that handle is closed. Do the saving after
## returning; the portal expects the acknowledgement within a second.
signal session_state_changed(state: SessionState)

## Emitted when the user activates an action on a notification posted with
## [method add_notification]. [param action] is the default action or a button
## action from that call.
signal notification_action_invoked(id: String, action: String, parameters: Array)

## Emitted when a portal call fails. [param context] names the D-Bus member.
signal portal_error(context: String, message: String)

## Bit flags accepted by [method inhibit]. They may be combined with [code]|[/code].
enum InhibitFlags {
	LOGOUT = 1,  ## Prevent the session from logging out.
	USER_SWITCH = 2,  ## Prevent switching to another user session.
	SUSPEND = 4,  ## Prevent the machine from suspending.
	IDLE = 8,  ## Prevent the session from marking itself idle.
}

## Result of [method query_game_mode].
##
## The numeric values are this addon's, not the portal's: the portal answers
## [code]QueryStatus[/code] with 0 (inactive), 1 (active), 2 (active and the
## process is registered) or -1 (failed), and the backend translates. Compare
## against the names, never against raw integers.
enum GameModeStatus {
	UNKNOWN = -1,  ## The status could not be determined.
	NOT_REGISTERED = 0,  ## GameMode is inactive; nothing is registered with it.
	REGISTERED = 1,  ## GameMode is active and the process is registered with it.
	## Deprecated: never returned. GameMode has no such status; it was a
	## misreading of the portal's code 2, which means [constant REGISTERED].
	REJECTED = 2,
	## GameMode is active for another process, but this one is not registered.
	ACTIVE_FOR_OTHERS = 3,
}

## Response code carried by [signal request_completed].
enum Response {
	SUCCESS = 0,  ## The request completed successfully.
	CANCELLED = 1,  ## The user dismissed the request.
	OTHER = 2,  ## The request ended for any other reason, including failure.
}

## Session state reported by [method get_session_state]. The values match the
## portal's [code]session-state[/code] codes.
enum SessionState {
	UNKNOWN = 0,  ## Not monitored, or the portal has not said.
	RUNNING = 1,  ## The session is running normally.
	QUERY_END = 2,  ## The session is asking whether it may end.
	ENDING = 3,  ## The session is ending.
}

## Priority accepted by [method add_notification].
enum NotificationPriority {
	LOW = 0,
	NORMAL = 1,
	HIGH = 2,
	URGENT = 3,
}

## Capability keys returned by [method get_capabilities].
enum Capability {
	GAME_MODE = 0,
	INHIBIT = 1,
	POWER_PROFILE_MONITOR = 2,
	OPEN_URI = 3,
	NOTIFICATION = 4,
}

## Every bit [method inhibit] accepts.
const INHIBIT_FLAGS_MASK: int = (
	InhibitFlags.LOGOUT | InhibitFlags.USER_SWITCH | InhibitFlags.SUSPEND | InhibitFlags.IDLE
)

## [enum Capability] to portal interface name.
##
## Descriptive, not the mechanism: capability availability comes from the
## backend (see [method has_capability]), and a backend that is not a portal
## serves capabilities without any of these interfaces existing. Useful for
## diagnostics and for the Linux backend's own translation.
const INTERFACE_NAMES: Dictionary = {
	Capability.GAME_MODE: "org.freedesktop.portal.GameMode",
	Capability.INHIBIT: "org.freedesktop.portal.Inhibit",
	Capability.POWER_PROFILE_MONITOR: "org.freedesktop.portal.PowerProfileMonitor",
	Capability.OPEN_URI: "org.freedesktop.portal.OpenURI",
	Capability.NOTIFICATION: "org.freedesktop.portal.Notification",
}

## Minimum [code]org.freedesktop.portal.Inhibit[/code] version exposing
## [code]CreateMonitor[/code], which [method start_session_monitor] needs.
const SESSION_MONITOR_MIN_VERSION: int = 2

## Minimum [code]org.freedesktop.portal.Inhibit[/code] version that reports
## [code]session-state[/code] and accepts [code]QueryEndResponse[/code]. Older
## portals report the screensaver only.
const SESSION_STATE_MIN_VERSION: int = 3

## Minimum [code]org.freedesktop.portal.OpenURI[/code] version exposing
## [code]SchemeSupported[/code].
const SCHEME_SUPPORTED_MIN_VERSION: int = 5

## Most buttons [method add_notification] will attach. The portal defines no
## limit; this one keeps a notification from turning into a menu.
const MAX_NOTIFICATION_BUTTONS: int = 8

const _MAX_NOTIFICATION_TEXT_LENGTH: int = 128

const _PRIORITY_NAMES: PackedStringArray = ["low", "normal", "high", "urgent"]

var _backend: DesktopServicesBackend = null
var _capabilities: Dictionary = {}
var _interface_versions: Dictionary = {}
## Pids registered by [method request_game_mode] and not yet released, so
## leaving the tree or swapping backends can release them.
var _game_mode_pids: Dictionary = {}
## Pids held by [method request_game_mode] whose registration [code]gamemoded[/code]
## dropped when it went away. They are registered again when a daemon is back
## and the portal can be reached, unless they are released first.
var _game_mode_lost_pids: Dictionary = {}
## Pids whose [code]RegisterGame[/code] got no answer in time. The portal may
## have registered them anyway, for instance once gamemoded had started, so
## [method release_game_mode] still unregisters them.
var _game_mode_unanswered_pids: Dictionary = {}
## False after the backend reports [code]gamemoded[/code] gone, until it reports
## a new instance. Lost holds wait for that instance: registering them earlier
## would fail, or start a daemon the user stopped. Backends that never emit
## [signal DesktopServicesBackend.game_mode_daemon_presence_changed] leave this true.
var _game_mode_daemon_present: bool = true
var _game_mode_daemon_gen: int = 0
## Set when [method _exit_tree] drops the backend. [method _ready] runs only
## once, so a later [method _enter_tree] (plugin reload, reparent) selects again.
var _restore_on_enter: bool = false
## True while [method _exit_tree] is announcing teardown, so signal handlers
## cannot lazily instantiate a fresh default backend during exit.
var _exiting_tree: bool = false
## False after the portal bus name loses its owner, until a new one appears.
## Backends that never emit [signal DesktopServicesBackend.portal_presence_changed]
## leave this true. While it is false, cached capabilities are empty so calls
## fail locally instead of blocking on an unowned, activatable name.
var _portal_name_owned: bool = true
var _session_monitor := DesktopServicesSessionMonitor.new()


func _enter_tree() -> void:
	if _restore_on_enter and _backend == null:
		_ensure_backend()


func _init() -> void:
	_session_monitor.active_changed.connect(_on_session_monitor_active_changed)
	_session_monitor.screensaver_changed.connect(_on_screensaver_changed)
	_session_monitor.session_state_changed.connect(_on_session_state_changed)
	_session_monitor.error.connect(_on_session_monitor_error)


func _ready() -> void:
	# Autoloads keep running while the tree is paused; portal state changes are
	# still worth forwarding then.
	process_mode = Node.PROCESS_MODE_ALWAYS
	_ensure_backend()


func _exit_tree() -> void:
	if _backend == null:
		return
	var backend := _backend
	# Release while the backend is still the active one, so a signal delivered
	# from that call still has somewhere to go. A handler that swaps backends
	# mid-release keeps the replacement.
	_release_held_game_mode(backend)
	var monitor_was_active := _session_monitor.drop() if _backend == backend else false
	if _backend != backend:
		if monitor_was_active and not _session_monitor.is_active():
			_session_monitor.announce_dropped()
		return
	_disconnect_backend(backend)
	backend.shutdown()
	_backend = null
	_capabilities = {}
	_interface_versions = {}
	_restore_on_enter = true
	if monitor_was_active:
		_session_monitor.announce_dropped()


# --- Backend management -------------------------------------------------------


## Replaces the active backend. Tests use this to inject an
## [DesktopServicesMockBackend]; the previous backend is shut down and disconnected.
## Passing the already active backend leaves it unchanged.
func set_backend(backend: DesktopServicesBackend) -> void:
	if backend == null:
		push_error(
			"DesktopServices.set_backend() requires a backend; use DesktopServicesNullBackend.new()."
		)
		return
	if backend == _backend:
		return

	var monitor_was_active := false
	while _backend != null:
		var previous := _backend
		# A registration belongs to the backend that made it; the next one
		# cannot release it.
		_release_held_game_mode(previous)
		if _backend == previous:
			monitor_was_active = _session_monitor.drop() or monitor_was_active
		if _backend != previous:
			if _backend == backend:
				if monitor_was_active and not _session_monitor.is_active():
					_session_monitor.announce_dropped()
				return
			continue
		_disconnect_backend(previous)
		previous.shutdown()
		_backend = null

	# The replacement has not reported a disappearance. Release above still
	# saw the previous backend's flag.
	_portal_name_owned = true
	_game_mode_daemon_present = true
	_backend = backend
	_session_monitor.backend = backend
	_session_monitor.portal_owned = true
	_restore_on_enter = false
	_connect_backend(_backend)
	_read_capabilities()
	if monitor_was_active:
		_session_monitor.announce_dropped()
	if _backend == backend:
		capabilities_changed.emit()


## The backend currently in use, selecting the default one if needed.
func get_backend() -> DesktopServicesBackend:
	_ensure_backend()
	return _backend


## Short name of the active backend: "native", "macos", "null" or "mock".
func get_backend_name() -> String:
	_ensure_backend()
	return _backend.get_backend_name() if _backend != null else "none"


## Whether portal calls can be attempted at all on this machine.
func is_available() -> bool:
	if _exiting_tree and _backend == null:
		return false
	# Every capability check funnels through here, so this is where the facade
	# guarantees a backend exists even if it is used before `_ready()` runs.
	_ensure_backend()
	return _backend.is_available()


## Explains why portals are unavailable. Empty when they are available.
func get_unavailable_reason() -> String:
	if is_available():
		return ""
	if _backend != null and _backend.has_method("get_unavailable_reason"):
		return String(_backend.call("get_unavailable_reason"))
	return "XDG Desktop Portals are not available on this platform."


# --- Capability discovery -----------------------------------------------------


## Re-reads capabilities, and any portal interface versions behind them, from
## the backend and emits [signal capabilities_changed].
func refresh_capabilities() -> void:
	if _exiting_tree and _backend == null:
		return
	_ensure_backend()
	_read_capabilities()
	capabilities_changed.emit()


func _read_capabilities() -> void:
	if not _portal_name_owned:
		_capabilities = {}
		_interface_versions = {}
		return
	_capabilities = _backend.get_capabilities()
	_interface_versions = {}
	for capability: int in Capability.values():
		_interface_versions[capability] = _backend.get_interface_version(capability)


## Maps every [enum Capability] to whether it is usable right now.
func get_capabilities() -> Dictionary:
	var capabilities: Dictionary = {}
	for capability: int in Capability.values():
		capabilities[capability] = has_capability(capability)
	return capabilities


## Whether [param capability] can be used with the current backend.
func has_capability(capability: Capability) -> bool:
	if not is_available():
		return false
	return bool(_capabilities.get(capability, false))


## Version of the [b]portal interface[/b] behind [param capability], or
## [code]-1[/code] when there is none to report.
##
## This is portal-specific and is not how availability is decided — use
## [method has_capability] for that. A backend that is not a portal has no
## interface to version and answers [code]-1[/code] for everything while still
## serving the capabilities it does have.
func get_interface_version(capability: Capability) -> int:
	if not is_available():
		return -1
	return int(_interface_versions.get(capability, -1))


# --- org.freedesktop.portal.GameMode -----------------------------------------


## Queries whether [param pid] is registered with GameMode. [code]0[/code] means
## the current process. Returns [constant GameModeStatus.REGISTERED] only when
## GameMode is active [i]and[/i] [param pid] is registered;
## [constant GameModeStatus.ACTIVE_FOR_OTHERS] when another process holds it;
## [constant GameModeStatus.UNKNOWN] when the status could not be determined.
func query_game_mode(pid: int = 0) -> GameModeStatus:
	if not has_capability(Capability.GAME_MODE):
		return GameModeStatus.UNKNOWN
	var status: int = _backend.game_mode_query_status(_resolve_pid(pid))
	match status:
		GameModeStatus.NOT_REGISTERED, GameModeStatus.REGISTERED:
			return status as GameModeStatus
		GameModeStatus.ACTIVE_FOR_OTHERS:
			return status as GameModeStatus
		_:
			# Includes REJECTED, which no backend reports.
			return GameModeStatus.UNKNOWN


## Asks GameMode to apply its optimisations to [param pid] ([code]0[/code] for
## this process). Returns [code]false[/code] when the request did not succeed.
##
## Idempotent for a pid this facade already registered: a second call returns
## [code]true[/code] without calling [code]RegisterGame[/code] again, since the
## portal rejects duplicates with [code]-1[/code]. A rejection when this facade
## holds nothing returns [code]false[/code] and records no hold; use
## [method query_game_mode] to tell those apart. Held registrations are released
## on tree exit or [method set_backend], and retaken after a [code]gamemoded[/code]
## restart when daemon presence is observable. An unanswered call returns
## [code]false[/code] but may still register the pid: [method release_game_mode]
## unregisters it, and a later duplicate refusal claims it if registered.
func request_game_mode(pid: int = 0) -> bool:
	if not has_capability(Capability.GAME_MODE):
		return false
	var resolved: int = _resolve_pid(pid)
	if _game_mode_pids.has(resolved):
		return true
	var backend := _backend
	var daemon_gen := _game_mode_daemon_gen
	# A hold gamemoded dropped is asked for now, not when the daemon returns.
	_game_mode_lost_pids.erase(resolved)
	var result: int = backend.game_mode_register(resolved)
	if _backend != backend or _game_mode_daemon_gen != daemon_gen:
		return false
	if result == DesktopServicesBackend.GAME_MODE_UNANSWERED:
		if not _game_mode_pids.has(resolved):
			_game_mode_unanswered_pids[resolved] = true
		return false
	var unanswered: bool = _game_mode_unanswered_pids.has(resolved)
	_game_mode_unanswered_pids.erase(resolved)
	if result != 0:
		# A duplicate refusal after an unanswered call claims our late registration.
		var dup := unanswered and query_game_mode(resolved) == GameModeStatus.REGISTERED
		if not dup or _backend != backend or _game_mode_daemon_gen != daemon_gen:
			return false
		# A reentrant call during query_game_mode may have re-added resolved.
		_game_mode_unanswered_pids.erase(resolved)
	_game_mode_pids[resolved] = true
	return true


## Releases a registration made with [method request_game_mode]. Returns
## [code]false[/code] without calling [code]UnregisterGame[/code] when nothing
## is held for [param pid] (unanswered requests are still unregistered). A hold
## [code]gamemoded[/code] dropped on exit is released locally.
func release_game_mode(pid: int = 0) -> bool:
	var resolved: int = _resolve_pid(pid)
	if _game_mode_lost_pids.erase(resolved):
		return true
	if not has_capability(Capability.GAME_MODE):
		return false
	# Drop first so a reentrant swap cannot unregister twice or clear the new hold.
	var was_unanswered := _game_mode_unanswered_pids.erase(resolved)
	if not was_unanswered and not _game_mode_pids.erase(resolved):
		return false
	var backend := _backend
	var daemon_gen := _game_mode_daemon_gen
	if backend.game_mode_unregister(resolved) != 0:
		var same := _backend == backend and _game_mode_daemon_gen == daemon_gen
		var held := _game_mode_pids.has(resolved) or _game_mode_unanswered_pids.has(resolved)
		if same and _game_mode_daemon_present and not held:
			(_game_mode_unanswered_pids if was_unanswered else _game_mode_pids)[resolved] = true
		return false
	return true


# --- org.freedesktop.portal.Inhibit ------------------------------------------


## Asks the session to suppress [param flags] (a mask of [enum InhibitFlags])
## while explaining why with [param reason].
##
## Returns the request handle to pass to [method close_request], or an empty
## string when the request could not be started. While the portal that granted
## it is still running, the inhibition stays active until the handle is closed
## or the application exits. If that portal exits or is replaced,
## [signal request_completed] fires again for the same handle with
## [enum Response] [code]OTHER[/code]: the handle is dead, and
## [method close_request] has nothing to reach. The addon then closes the
## backend Request at that path, which is what releases the session inhibitor
## a backend such as [code]xdg-desktop-portal-gtk[/code] would otherwise keep
## ([url=https://github.com/KevinTCoughlin/godot-xdg-portals/issues/53]#53[/url]).
## Call this again when the game still wants the session inhibited: that takes
## a new inhibition in place of the one just released. Inside a Flatpak the
## backend name is not visible, so the release cannot be made and the
## [signal portal_error] says the inhibitor may still be held. On GNOME it then
## stays after the game exits, until the user restarts
## [code]xdg-desktop-portal-gtk[/code] or logs out.
func inhibit(flags: int, reason: String, parent_window: String = "") -> String:
	if not has_capability(Capability.INHIBIT):
		return ""
	if flags <= 0 or (flags & ~INHIBIT_FLAGS_MASK) != 0:
		push_error("DesktopServices.inhibit() called with invalid flags: %d." % flags)
		portal_error.emit("Inhibit.Inhibit", "Invalid inhibit flags: %d." % flags)
		return ""
	return _backend.inhibit(flags, reason, parent_window)


## Mask of [enum InhibitFlags] bits [method inhibit] can ask the current backend
## for, or [code]0[/code] when inhibition is unavailable.
##
## Use it to find out what a platform can request before asking:
##
## [codeblock]
## var wanted := DesktopServices.InhibitFlags.IDLE | DesktopServices.InhibitFlags.SUSPEND
## if wanted & DesktopServices.get_supported_inhibit_flags() == wanted:
##     handle = DesktopServices.inhibit(wanted, "Cutscene")
## [/codeblock]
##
## This is a static property of the backend, not a report of what the session
## did: a desktop that quietly ignores a bit it advertises is indistinguishable
## from one that acts on it, because the portal returns a request handle and
## never says which bits it honoured. [method inhibit] is unchanged by this — it
## still forwards any valid mask, and the portal remains free to ignore parts of
## it.
func get_supported_inhibit_flags() -> int:
	if not has_capability(Capability.INHIBIT):
		return 0
	return _backend.get_supported_inhibit_flags()


## Closes a request handle returned by [method inhibit] or [method open_uri],
## cancelling it if it is still pending.
func close_request(handle: String) -> bool:
	# An unowned name makes Close block for the sync timeout and can activate
	# a portal the session is already restarting. The handle, if any, was
	# already reported dead when the name was lost, and the backend Request
	# was closed then. This call would not reach the frontend object.
	if handle.is_empty() or not is_available() or not _portal_name_owned:
		return false
	return _backend.close_request(handle)


# --- Session monitoring (org.freedesktop.portal.Inhibit) ---------------------


## Starts reporting screensaver and session state through
## [signal screensaver_changed] and [signal session_state_changed].
##
## Returns [code]false[/code] when inhibition is unavailable, the portal is older
## than [constant SESSION_MONITOR_MIN_VERSION], or the request could not be
## started. Otherwise the monitor becomes active asynchronously, announced by
## [signal session_monitor_changed]. Calling it again while a monitor is active
## or starting returns [code]true[/code] and starts nothing.
##
## Portals older than [constant SESSION_STATE_MIN_VERSION] report the screensaver
## only; [method get_session_state] then stays [constant SessionState.UNKNOWN].
func start_session_monitor(parent_window: String = "") -> bool:
	if _exiting_tree and _backend == null:
		return false
	_ensure_backend()
	return _session_monitor.start(parent_window, _can_monitor_session())


## Stops the session monitor. Returns [code]false[/code] when there was nothing
## to stop, or when the portal refused to close the session. Either way no more
## state is reported, and the getters fall back to unknown.
func stop_session_monitor() -> bool:
	return _session_monitor.stop()


## Whether a monitoring session is active and reporting state.
func is_session_monitor_active() -> bool:
	return _session_monitor.is_active()


## Whether the screensaver is active, or [code]null[/code] when unknown: no
## active monitor, or the portal has not said yet.
func is_screensaver_active() -> Variant:
	return _session_monitor.get_screensaver_active()


## The session's [enum SessionState], or [constant SessionState.UNKNOWN] when no
## monitor is active or the portal has not said.
func get_session_state() -> SessionState:
	return _session_monitor.get_state() as SessionState


# --- org.freedesktop.portal.PowerProfileMonitor ------------------------------


## Whether the desktop is in power-saver mode, or [code]null[/code] when the
## state is unknown. Changes are reported by [signal power_saver_changed].
func is_power_saver_enabled() -> Variant:
	if not has_capability(Capability.POWER_PROFILE_MONITOR):
		return null
	var state: int = _backend.power_saver_state()
	if state < 0:
		return null
	return state == 1


# --- org.freedesktop.portal.OpenURI ------------------------------------------


## Opens [param uri] in the user's preferred handler. Set [param ask] to force
## the "open with" chooser.
##
## Returns a request handle whose outcome arrives via [signal request_completed],
## or an empty string when the URI was rejected or the call could not be started.
## [code]file:[/code] URIs are always rejected, case-insensitively.
func open_uri(uri: String, ask: bool = false, parent_window: String = "") -> String:
	if not has_capability(Capability.OPEN_URI):
		return ""
	var scheme: String = _scheme_of(uri)
	if scheme.is_empty():
		portal_error.emit("OpenURI.OpenURI", "Malformed or missing URI scheme: %s." % uri)
		return ""
	if scheme == "file":
		portal_error.emit("OpenURI.OpenURI", "The file: scheme is not allowed.")
		return ""
	return _backend.open_uri(uri, ask, parent_window)


## Whether the portal can open [param scheme], or [code]null[/code] when the
## running portal is too old to answer (interface version below
## [constant SCHEME_SUPPORTED_MIN_VERSION]) or the scheme is malformed.
func is_scheme_supported(scheme: String) -> Variant:
	if not has_capability(Capability.OPEN_URI):
		return null
	if not _is_valid_scheme(scheme):
		return null
	if scheme.to_lower() == "file":
		# Rejected by this addon regardless of what the portal reports.
		return false
	if get_interface_version(Capability.OPEN_URI) < SCHEME_SUPPORTED_MIN_VERSION:
		return null
	var supported: int = _backend.scheme_supported(scheme.to_lower())
	if supported < 0:
		return null
	return supported == 1


# --- org.freedesktop.portal.Notification -------------------------------------


## Posts a notification under [param id]. Reusing an id replaces the previous
## notification.
##
## [param default_action] is the action reported when the user activates the
## notification itself. Leave it empty for none. [param buttons] are
## [DesktopServicesNotificationButton] values: a visible label and an action
## token, and nothing else. There is no target payload. Pressing a button or
## the notification reports that action on [signal notification_action_invoked].
##
## An empty id, a button that is not a [DesktopServicesNotificationButton], an
## empty or control-character label or action, a repeated button action, more
## than [constant MAX_NOTIFICATION_BUTTONS] buttons, or a default action with a
## control character is rejected locally: the call returns [code]false[/code],
## emits [signal portal_error], and nothing reaches the bus. An empty default
## action is "no default action", not an error.
func add_notification(
	id: String,
	title: String,
	body: String = "",
	priority: NotificationPriority = NotificationPriority.NORMAL,
	default_action: String = "",
	buttons: Array = []
) -> bool:
	if not has_capability(Capability.NOTIFICATION):
		return false
	if id.is_empty():
		push_error("DesktopServices.add_notification() requires a non-empty id.")
		portal_error.emit("Notification.AddNotification", "A notification id must not be empty.")
		return false
	var priority_name := _priority_name(priority)
	if priority_name.is_empty():
		var message := (
			"Notification priority %d is not a NotificationPriority value." % int(priority)
		)
		push_error("DesktopServices.add_notification(): %s" % message)
		portal_error.emit("Notification.AddNotification", message)
		return false
	var rejection := _notification_rejection(default_action, buttons)
	if not rejection.is_empty():
		push_error("DesktopServices.add_notification(): %s" % rejection)
		portal_error.emit("Notification.AddNotification", rejection)
		return false
	return _backend.add_notification(id, title, body, priority_name, default_action, buttons)


## Withdraws the notification previously posted under [param id].
func remove_notification(id: String) -> bool:
	if not has_capability(Capability.NOTIFICATION):
		return false
	if id.is_empty():
		return false
	return _backend.remove_notification(id)


# --- Internals ----------------------------------------------------------------


## Selects the default backend on first use. The facade is usable before
## [method _ready] runs — an autoload may be reached from another autoload's
## [method Node._ready], and tests construct the node outside the tree.
func _ensure_backend() -> void:
	if _backend == null and not _exiting_tree:
		_restore_on_enter = false
		set_backend(_create_default_backend())


# One early return per platform and failure mode, each with its own reason, reads
# more plainly than threading a result variable through nested branches.
# gdlint: disable=max-returns
func _create_default_backend() -> DesktopServicesBackend:
	if OS.has_feature("web"):
		return DesktopServicesNullBackend.new("Desktop services are unavailable in a web build.")

	if OS.get_name() == "macOS":
		# macOS backs one capability of the five; the rest report unavailable
		# through the same contract the null backend uses.
		var mac: DesktopServicesMacBackend = DesktopServicesMacBackend.create()
		if mac != null:
			return mac
		return DesktopServicesNullBackend.new(
			"The MacPowerMonitor extension is not loaded; build it or use a release archive."
		)

	if OS.get_name() != "Linux":
		return DesktopServicesNullBackend.new(
			"XDG Desktop Portals are only available on Linux; running on %s." % OS.get_name()
		)

	var native: DesktopServicesNativeBackend = DesktopServicesNativeBackend.create()
	if native == null:
		return DesktopServicesNullBackend.new(
			"The XdgPortalNative extension is not loaded; build it or use a release archive."
		)
	if not native.is_available():
		var reason: String = native.get_unavailable_reason()
		native.shutdown()
		if reason.is_empty():
			return DesktopServicesNullBackend.new("Could not reach the session bus.")
		return DesktopServicesNullBackend.new("Could not reach the session bus: %s" % reason)
	return native


# gdlint: enable=max-returns


## Releases GameMode holds on [param backend] (best effort; skipped while
## unowned), dropping each hold first so a reentrant swap stays clean.
func _release_held_game_mode(backend: DesktopServicesBackend) -> void:
	for pid: int in _game_mode_pids.keys() + _game_mode_unanswered_pids.keys():
		if _backend != backend or not _portal_name_owned:
			break
		var held := _game_mode_pids.erase(pid)
		if _game_mode_unanswered_pids.erase(pid) or held:
			backend.game_mode_unregister(pid)
	if _backend == backend:
		_game_mode_pids.clear()
		_game_mode_unanswered_pids.clear()
		_game_mode_lost_pids.clear()


## Re-registers holds dropped by [code]gamemoded[/code] once it and the portal
## are reachable. A pid the new daemon rejects is dropped and reported.
func _retake_lost_game_mode() -> void:
	var backend := _backend
	var daemon_gen := _game_mode_daemon_gen
	# Retry only still-pending pids in case a handler mutates state mid-loop.
	for pid: int in _game_mode_lost_pids.keys():
		var stale := _backend != backend or _game_mode_daemon_gen != daemon_gen
		if stale or not _game_mode_daemon_present or not _portal_name_owned:
			return
		if not has_capability(Capability.GAME_MODE):
			return
		if not _game_mode_lost_pids.has(pid):
			continue
		if not request_game_mode(pid):
			stale = _backend != backend or _game_mode_daemon_gen != daemon_gen
			if stale or not _game_mode_daemon_present:
				return
			if not _portal_name_owned or not has_capability(Capability.GAME_MODE):
				if not _game_mode_unanswered_pids.has(pid) and not _game_mode_pids.has(pid):
					_game_mode_lost_pids[pid] = true
				return
			portal_error.emit(
				"GameMode.RegisterGame",
				"Could not register pid %d with GameMode again after gamemoded restarted." % pid
			)


func _can_monitor_session() -> bool:
	return (
		has_capability(Capability.INHIBIT)
		and get_interface_version(Capability.INHIBIT) >= SESSION_MONITOR_MIN_VERSION
	)


func _connect_backend(backend: DesktopServicesBackend) -> void:
	backend.power_saver_changed.connect(_on_power_saver_changed)
	backend.request_completed.connect(_on_request_completed)
	backend.notification_action_invoked.connect(_on_notification_action_invoked)
	backend.portal_error.connect(_on_portal_error)
	backend.portal_presence_changed.connect(_on_portal_presence_changed)
	backend.game_mode_daemon_presence_changed.connect(_on_game_mode_daemon_presence_changed)
	backend.inhibit_state_changed.connect(_on_inhibit_state_changed)
	backend.session_closed.connect(_on_session_closed)


func _disconnect_backend(backend: DesktopServicesBackend) -> void:
	_disconnect_signal(backend.power_saver_changed, _on_power_saver_changed)
	_disconnect_signal(backend.request_completed, _on_request_completed)
	_disconnect_signal(backend.notification_action_invoked, _on_notification_action_invoked)
	_disconnect_signal(backend.portal_error, _on_portal_error)
	_disconnect_signal(backend.portal_presence_changed, _on_portal_presence_changed)
	_disconnect_signal(
		backend.game_mode_daemon_presence_changed, _on_game_mode_daemon_presence_changed
	)
	_disconnect_signal(backend.inhibit_state_changed, _on_inhibit_state_changed)
	_disconnect_signal(backend.session_closed, _on_session_closed)


func _disconnect_signal(sig: Signal, callback: Callable) -> void:
	if sig.is_connected(callback):
		sig.disconnect(callback)


func _on_power_saver_changed(enabled: bool) -> void:
	power_saver_changed.emit(enabled)


func _on_request_completed(handle: String, response: int, results: Dictionary) -> void:
	if _session_monitor.handle_request_completed(handle, response, results):
		return
	request_completed.emit(handle, response, results)


func _on_inhibit_state_changed(
	session_handle: String, screensaver_active: Variant, session_state: int
) -> void:
	_session_monitor.handle_state_changed(session_handle, screensaver_active, session_state)


func _on_session_closed(session_handle: String) -> void:
	_session_monitor.handle_session_closed(session_handle)


func _on_session_monitor_error(context: String, message: String) -> void:
	portal_error.emit(context, message)


func _on_session_monitor_active_changed(active: bool) -> void:
	var was_exiting := _exiting_tree
	if not active and _backend == null and _restore_on_enter:
		_exiting_tree = true
	session_monitor_changed.emit(active)
	_exiting_tree = was_exiting


func _on_screensaver_changed(active: bool) -> void:
	screensaver_changed.emit(active)


func _on_session_state_changed(state: int) -> void:
	session_state_changed.emit(state as SessionState)


func _on_notification_action_invoked(id: String, action: String, parameters: Array) -> void:
	notification_action_invoked.emit(id, action, parameters)


func _on_portal_error(context: String, message: String) -> void:
	portal_error.emit(context, message)


## A new portal instance is up: re-read its capabilities, retire any session
## from the old instance, then announce and resume GameMode/session monitoring.
## Disappearance drops cached capabilities locally without probing an unowned
## name; GameMode holds stay with gamemoded until it drops them itself.
func _on_portal_presence_changed(available: bool) -> void:
	var backend := _backend
	if not available and not _portal_name_owned:
		return
	_portal_name_owned = available
	_session_monitor.portal_owned = available
	_read_capabilities()
	_session_monitor.handle_portal_lost()
	if _backend != backend or _portal_name_owned != available:
		return
	capabilities_changed.emit()
	if not available or _backend != backend or not _portal_name_owned:
		return
	_retake_lost_game_mode()
	if _backend == backend and _portal_name_owned:
		_session_monitor.resume_after_portal_appeared(_can_monitor_session())


## gamemoded, not the portal, holds GameMode registrations. When it goes away
## every hold is gone with it. Those are kept as lost, not released: the game
## still wants them, and the next instance gets them back.
func _on_game_mode_daemon_presence_changed(available: bool) -> void:
	_game_mode_daemon_present = available
	if available:
		_retake_lost_game_mode()
		return
	_game_mode_daemon_gen += 1
	for pid: int in _game_mode_pids.keys():
		_game_mode_lost_pids[pid] = true
	_game_mode_pids.clear()
	# A late registration, if there was one, went with the daemon.
	_game_mode_unanswered_pids.clear()


func _resolve_pid(pid: int) -> int:
	return OS.get_process_id() if pid == 0 else pid


## Empty when [param default_action] and [param buttons] may be posted.
## Otherwise the reason they were rejected, for [signal portal_error].
func _notification_rejection(default_action: String, buttons: Array) -> String:
	var reason := ""
	var default_problem := _notification_text_problem(default_action)
	if not default_action.is_empty() and not default_problem.is_empty():
		reason = "The default action %s." % default_problem
	elif buttons.size() > MAX_NOTIFICATION_BUTTONS:
		reason = "At most %d notification buttons are accepted." % MAX_NOTIFICATION_BUTTONS
	else:
		var seen: Dictionary = {}
		for button in buttons:
			# The parameter is an untyped Array on purpose: a GDScript literal
			# such as [button] is untyped, and a typed parameter would reject
			# that call before this function could report it honestly.
			if not button is DesktopServicesNotificationButton:
				reason = "Each button must be a DesktopServicesNotificationButton."
			else:
				var typed: DesktopServicesNotificationButton = button
				var label_problem := _notification_text_problem(typed.label)
				var action_problem := _notification_text_problem(typed.action)
				if not label_problem.is_empty():
					reason = "A notification button label %s." % label_problem
				elif not action_problem.is_empty():
					reason = "A notification button action %s." % action_problem
				elif seen.has(typed.action):
					reason = (
						"Notification button actions must be unique; '%s' is repeated."
						% typed.action
					)
				else:
					seen[typed.action] = true
			if not reason.is_empty():
				break
	return reason


## Empty when [param text] may be used as a label or an action token.
## Otherwise a sentence fragment: "must not be empty", and so on. An action is
## a token the game gets back, not a D-Bus value the game builds.
func _notification_text_problem(text: String) -> String:
	if text.is_empty():
		return "must not be empty"
	if text.length() > _MAX_NOTIFICATION_TEXT_LENGTH:
		return "must be at most %d characters" % _MAX_NOTIFICATION_TEXT_LENGTH
	for index: int in text.length():
		var c: int = text.unicode_at(index)
		if c < 32 or c == 127:
			return "must not contain a control character"
	return ""


## The portal name for [param priority], or empty when it is not one of
## [enum NotificationPriority]. Out-of-range values used to be clamped, so a
## bad call posted [code]urgent[/code] instead of failing.
func _priority_name(priority: NotificationPriority) -> String:
	var index := int(priority)
	if index < 0 or index >= _PRIORITY_NAMES.size():
		return ""
	return _PRIORITY_NAMES[index]


## Returns the lowercase scheme of [param uri], or an empty string when the URI
## carries no syntactically valid scheme.
func _scheme_of(uri: String) -> String:
	var separator: int = uri.find(":")
	if separator <= 0:
		return ""
	var scheme: String = uri.substr(0, separator)
	if not _is_valid_scheme(scheme):
		return ""
	return scheme.to_lower()


## RFC 3986 scheme syntax: ALPHA *( ALPHA / DIGIT / "+" / "-" / "." ).
func _is_valid_scheme(scheme: String) -> bool:
	if scheme.is_empty():
		return false
	for index: int in scheme.length():
		var c: int = scheme.unicode_at(index)
		var alpha: bool = (c >= 65 and c <= 90) or (c >= 97 and c <= 122)
		var digit: bool = c >= 48 and c <= 57
		if index == 0:
			if not alpha:
				return false
		elif not alpha and not digit and c != 43 and c != 45 and c != 46:
			return false
	return true
