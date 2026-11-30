# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
class_name DesktopServicesMockBackend
extends DesktopServicesBackend

## Fully scripted backend used by the test suite and by games that want to
## exercise portal code paths without a desktop session.
##
## Every call is recorded in [member calls] and answered from the public
## [code]next_*[/code] fields, so tests stay deterministic: no timers, no bus, no
## sleeping. Interactive requests are completed by calling
## [method complete_request] explicitly.
##
## [codeblock]
## var mock := DesktopServicesMockBackend.new()
## mock.next_game_mode_status = DesktopServices.GameModeStatus.REGISTERED
## DesktopServices.set_backend(mock)
## [/codeblock]

## Source of the default flag mask; see [DesktopServicesNativeBackend] for why this is
## preloaded rather than read off the autoload.
const _FACADE := preload("res://addons/xdg_portals/desktop_services.gd")

## Ordered log of every backend call: [code]{"method": String, "args": Array}[/code].
var calls: Array[Dictionary] = []

## Whether the mock reports portals as reachable.
var available: bool = true

## Which capabilities the mock reports. Keyed by
## [code]DesktopServices.Capability[/code]; set one to [code]false[/code] to
## exercise a backend that cannot serve it.
var capabilities: Dictionary = {
	_FACADE.Capability.GAME_MODE: true,
	_FACADE.Capability.INHIBIT: true,
	_FACADE.Capability.POWER_PROFILE_MONITOR: true,
	_FACADE.Capability.OPEN_URI: true,
	_FACADE.Capability.NOTIFICATION: true,
}
## Portal interface versions, keyed by the same [code]Capability[/code] values.
## Only meaningful for version-gated members such as `SchemeSupported`; lower one
## to exercise an older portal.
var interface_versions: Dictionary = {
	_FACADE.Capability.GAME_MODE: 1,
	_FACADE.Capability.INHIBIT: 3,
	_FACADE.Capability.POWER_PROFILE_MONITOR: 1,
	_FACADE.Capability.OPEN_URI: 5,
	_FACADE.Capability.NOTIFICATION: 2,
}

## Value returned by [method game_mode_query_status]: a
## [code]GameModeStatus[/code], not a raw portal code.
var next_game_mode_status: int = 0
## Value returned by [method game_mode_register] and [method game_mode_unregister].
var next_game_mode_result: int = 0
## Handle returned by [method inhibit] and [method open_uri]; a per-call counter
## is appended so handles are unique but predictable.
var next_handle_prefix: String = "/org/freedesktop/portal/desktop/request/mock/token"
## When false, interactive calls return an empty handle.
var next_request_succeeds: bool = true
## Value returned by [method close_request].
var next_close_succeeds: bool = true
## Mask returned by [method get_supported_inhibit_flags]. Defaults to every
## documented bit; set it lower to exercise a backend that can request less.
var next_supported_inhibit_flags: int = _FACADE.INHIBIT_FLAGS_MASK
## -1 unknown, 0 disabled, 1 enabled.
var next_power_saver_state: int = 0
## -1 unknown, 0 unsupported, 1 supported.
var next_scheme_supported: int = 1
## Value returned by the notification methods.
var next_notification_succeeds: bool = true
## Value returned by [method close_session].
var next_close_session_succeeds: bool = true
## Value returned by [method inhibit_query_end_response].
var next_query_end_response_succeeds: bool = true

var _handle_counter: int = 0


func get_backend_name() -> String:
	return "mock"


func is_available() -> bool:
	return available


func get_capabilities() -> Dictionary:
	return capabilities.duplicate()


## An unavailable capability has no interface to version, so this reports
## [code]-1[/code] regardless of [member interface_versions]. A real portal
## cannot export a version for an interface it does not have, and a mock that
## could express that would let a test pass against an impossible desktop.
func get_interface_version(capability: int) -> int:
	if not bool(capabilities.get(capability, false)):
		return -1
	return int(interface_versions.get(capability, -1))


func game_mode_query_status(pid: int) -> int:
	_record("game_mode_query_status", [pid])
	return next_game_mode_status


func game_mode_register(pid: int) -> int:
	_record("game_mode_register", [pid])
	return next_game_mode_result


func game_mode_unregister(pid: int) -> int:
	_record("game_mode_unregister", [pid])
	return next_game_mode_result


func inhibit(flags: int, reason: String, parent_window: String) -> String:
	_record("inhibit", [flags, reason, parent_window])
	return _next_handle()


func close_request(handle: String) -> bool:
	_record("close_request", [handle])
	return next_close_succeeds


func get_supported_inhibit_flags() -> int:
	return next_supported_inhibit_flags


## Returns a request handle like [method inhibit]. Complete it with
## [method complete_request], passing [code]{"session_handle": ...}[/code] as the
## portal would.
func create_inhibit_monitor(parent_window: String) -> String:
	_record("create_inhibit_monitor", [parent_window])
	return _next_handle()


func inhibit_query_end_response(session_handle: String) -> bool:
	_record("inhibit_query_end_response", [session_handle])
	return next_query_end_response_succeeds


func close_session(session_handle: String) -> bool:
	_record("close_session", [session_handle])
	return next_close_session_succeeds


func power_saver_state() -> int:
	return next_power_saver_state


func open_uri(uri: String, ask: bool, parent_window: String) -> String:
	_record("open_uri", [uri, ask, parent_window])
	return _next_handle()


func scheme_supported(scheme: String) -> int:
	_record("scheme_supported", [scheme])
	return next_scheme_supported


func add_notification(
	id: String,
	title: String,
	body: String,
	priority: String,
	default_action: String = "",
	buttons: Array = []
) -> bool:
	_record("add_notification", [id, title, body, priority, default_action, buttons])
	return next_notification_succeeds


func remove_notification(id: String) -> bool:
	_record("remove_notification", [id])
	return next_notification_succeeds


func shutdown() -> void:
	_record("shutdown", [])


# --- Test drivers -------------------------------------------------------------


## Emits [signal DesktopServicesBackend.request_completed] as the portal would.
func complete_request(handle: String, response: int, results: Dictionary = {}) -> void:
	request_completed.emit(handle, response, results)


## Emits [signal DesktopServicesBackend.power_saver_changed] and updates the cached state.
func emit_power_saver(enabled: bool) -> void:
	next_power_saver_state = 1 if enabled else 0
	power_saver_changed.emit(enabled)


## Emits [signal DesktopServicesBackend.notification_action_invoked].
func emit_action(id: String, action: String, parameters: Array = []) -> void:
	notification_action_invoked.emit(id, action, parameters)


## Emits [signal DesktopServicesBackend.portal_error].
func emit_error(context: String, message: String) -> void:
	portal_error.emit(context, message)


## Emits [signal DesktopServicesBackend.portal_presence_changed].
func emit_portal_presence(available: bool) -> void:
	portal_presence_changed.emit(available)


## Emits [signal DesktopServicesBackend.game_mode_daemon_presence_changed].
func emit_game_mode_daemon_presence(available: bool) -> void:
	game_mode_daemon_presence_changed.emit(available)


## Emits [signal DesktopServicesBackend.inhibit_state_changed]. Pass
## [code]null[/code] or [code]0[/code] for a key the portal left out.
func emit_inhibit_state(
	session_handle: String, screensaver_active: Variant, session_state: int = 0
) -> void:
	inhibit_state_changed.emit(session_handle, screensaver_active, session_state)


## Emits [signal DesktopServicesBackend.session_closed].
func emit_session_closed(session_handle: String) -> void:
	session_closed.emit(session_handle)


## Returns the recorded calls for [param method], in order.
func calls_to(method: String) -> Array[Dictionary]:
	var matches: Array[Dictionary] = []
	for call in calls:
		if call["method"] == method:
			matches.append(call)
	return matches


## Forgets every recorded call.
func clear_calls() -> void:
	calls.clear()


func _record(method: String, args: Array) -> void:
	calls.append({"method": method, "args": args})


func _next_handle() -> String:
	if not next_request_succeeds:
		return ""
	_handle_counter += 1
	return "%s%d" % [next_handle_prefix, _handle_counter]
