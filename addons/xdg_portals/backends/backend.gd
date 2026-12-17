# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
class_name DesktopServicesBackend
extends RefCounted

## Backend contract used by the [code]DesktopServices[/code] facade.
##
## Every method has an honest default: unknown state is reported as [code]-1[/code],
## [code]false[/code] or an empty handle, never as a fabricated success. Concrete
## backends are [DesktopServicesNullBackend], [DesktopServicesMockBackend] and
## [DesktopServicesNativeBackend].

## Emitted when the compositor reports a change to the power-saver state.
signal power_saver_changed(enabled: bool)

## Emitted when an interactive portal request finishes.
signal request_completed(handle: String, response: int, results: Dictionary)

## Emitted when the user activates an action on a posted notification.
signal notification_action_invoked(id: String, action: String, parameters: Array)

## Emitted when a portal call fails. [param context] is the D-Bus member that failed.
signal portal_error(context: String, message: String)

## Emitted when the portal service appears or disappears after startup.
## [param available] is true when a process owns the portal bus name.
##
## The native backend emits this. Other backends never do, which is the same
## as a portal that stays up for the whole session: the facade only refreshes
## capabilities when a new owner appears.
##
## A backend that emits it does so before it completes, with
## [code]Response.OTHER[/code], the requests the change ended. The facade
## relies on that order to tell a request lost to a restart from one the
## running portal ended.
signal portal_presence_changed(available: bool)

## Emitted when the GameMode daemon ([code]gamemoded[/code]) goes away or a new
## instance appears after startup. [param available] is true when a process
## owns its bus name. The daemon holds every registration, so a new instance
## holds none of the ones the old one had.
##
## The native backend emits this when it can see the daemon's name, which a
## Flatpak sandbox cannot. Other backends never do, which is the same as a
## daemon that stays up for the whole session.
signal game_mode_daemon_presence_changed(available: bool)

## Emitted when the portal reports the state of a monitoring session started
## with [method create_inhibit_monitor]. [param screensaver_active] is
## [code]null[/code] when the portal did not say. [param session_state] is the
## portal's own code (1 running, 2 query end, 3 ending), or 0 when it did not
## say. The facade keeps only its own session's states.
signal inhibit_state_changed(
	session_handle: String, screensaver_active: Variant, session_state: int
)

## Emitted when the portal closes a session on its own.
signal session_closed(session_handle: String)

## What [method game_mode_register] returns when the portal did not answer in
## time. Not a portal code: the call may still register the pid, so the
## registration is unknown rather than refused.
const GAME_MODE_UNANSWERED := -2


## Short identifier used for diagnostics, e.g. [code]"native"[/code].
func get_backend_name() -> String:
	return "abstract"


## Whether portal calls can be attempted at all.
func is_available() -> bool:
	return false


## Maps [code]DesktopServices.Capability[/code] values to whether this backend
## can serve them. A capability missing from the dictionary is unavailable, so
## the empty default is the honest answer for a backend that serves nothing.
##
## This is the mechanism the facade uses for [code]has_capability()[/code].
## Every backend can answer it, whatever it is built on.
func get_capabilities() -> Dictionary:
	return {}


## Version of the portal interface behind [param _capability], or [code]-1[/code].
##
## Portal-specific, and an extra rather than the mechanism: a backend that is
## not a portal has no interface to version and inherits [code]-1[/code], which
## already means "no answer" everywhere else in this API. Do not use this to
## decide whether a capability is available — that is
## [method get_capabilities].
func get_interface_version(_capability: int) -> int:
	return -1


## Returns a [code]DesktopServices.GameModeStatus[/code] value. A portal-backed
## implementation translates the portal's own codes, which are numbered
## differently; see [method DesktopServicesNativeBackend.game_mode_status_from_portal].
func game_mode_query_status(_pid: int) -> int:
	return -1


## Returns 0 on success and -1 on failure, matching the portal interface, or
## [constant GAME_MODE_UNANSWERED] when the portal did not answer in time.
func game_mode_register(_pid: int) -> int:
	return -1


## Returns 0 on success and -1 on failure, matching the portal interface.
func game_mode_unregister(_pid: int) -> int:
	return -1


## Returns the request handle, or an empty string when nothing was started.
func inhibit(_flags: int, _reason: String, _parent_window: String) -> String:
	return ""


## Mask of the [code]DesktopServices.InhibitFlags[/code] bits this backend can ask for.
##
## This declares what is *requestable*, not what a session actually did with the
## request: the portal answers [code]Inhibit[/code] with a request handle and
## never enumerates the bits it acted on, so a compositor that ignores one is
## indistinguishable from one that honours it. A backend that cannot inhibit at
## all reports [code]0[/code].
func get_supported_inhibit_flags() -> int:
	return 0


## Closes a pending request handle.
func close_request(_handle: String) -> bool:
	return false


## Starts a session monitor. Returns the request handle, or an empty string when
## nothing was started. A successful completion carries the session in
## [code]results["session_handle"][/code].
func create_inhibit_monitor(_parent_window: String) -> String:
	return ""


## Acknowledges a query-end state for [param _session_handle].
func inhibit_query_end_response(_session_handle: String) -> bool:
	return false


## Closes a session created by [method create_inhibit_monitor].
func close_session(_session_handle: String) -> bool:
	return false


## -1 unknown, 0 disabled, 1 enabled.
func power_saver_state() -> int:
	return -1


## Returns the request handle, or an empty string when nothing was started.
func open_uri(_uri: String, _ask: bool, _parent_window: String) -> String:
	return ""


## -1 unknown, 0 unsupported, 1 supported.
func scheme_supported(_scheme: String) -> int:
	return -1


## [param _priority] is one of "low", "normal", "high" or "urgent".
## [param _default_action] is empty when the notification has none.
## [param _buttons] holds [DesktopServicesNotificationButton] values; an empty
## array means no buttons. Neither carries a target variant.
func add_notification(
	_id: String,
	_title: String,
	_body: String,
	_priority: String,
	_default_action: String = "",
	_buttons: Array = []
) -> bool:
	return false


func remove_notification(_id: String) -> bool:
	return false


## Releases any native resources held by the backend.
func shutdown() -> void:
	pass
