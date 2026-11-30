# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends Control

## Interactive demo for every portal surface the addon exposes.
##
## It is also the quickest way to check a real desktop session: run the project
## and the log pane shows exactly what the running portal service answered.

var _inhibit_handle: String = ""

@onready var _log: RichTextLabel = %Log
@onready var _status: Label = %Status


func _ready() -> void:
	DesktopServices.capabilities_changed.connect(_refresh_status)
	DesktopServices.power_saver_changed.connect(_on_power_saver_changed)
	DesktopServices.request_completed.connect(_on_request_completed)
	DesktopServices.notification_action_invoked.connect(_on_action_invoked)
	DesktopServices.portal_error.connect(_on_portal_error)
	DesktopServices.session_monitor_changed.connect(_on_session_monitor_changed)
	DesktopServices.screensaver_changed.connect(_on_screensaver_changed)
	DesktopServices.session_state_changed.connect(_on_session_state_changed)

	%QueryGameModeButton.pressed.connect(_on_query_game_mode)
	%RequestGameModeButton.pressed.connect(_on_request_game_mode)
	%ReleaseGameModeButton.pressed.connect(_on_release_game_mode)
	%InhibitButton.pressed.connect(_on_inhibit)
	%CloseInhibitButton.pressed.connect(_on_close_inhibit)
	%PowerSaverButton.pressed.connect(_on_power_saver)
	%SessionMonitorButton.pressed.connect(_on_toggle_session_monitor)
	%OpenUriButton.pressed.connect(_on_open_uri)
	%SchemeButton.pressed.connect(_on_scheme_supported)
	%NotifyButton.pressed.connect(_on_notify)
	%RemoveNotifyButton.pressed.connect(_on_remove_notify)

	_refresh_status()


func _refresh_status() -> void:
	if not DesktopServices.is_available():
		_status.text = (
			"Portals unavailable (%s backend): %s"
			% [DesktopServices.get_backend_name(), DesktopServices.get_unavailable_reason()]
		)
		return

	# Capability names, not interface names: a backend that is not a portal
	# serves capabilities without any org.freedesktop.portal.* interface
	# existing, and the version is appended only where there is one to show.
	var present: PackedStringArray = []
	for capability: int in DesktopServices.Capability.values():
		if not DesktopServices.has_capability(capability):
			continue
		var label: String = DesktopServices.Capability.keys()[capability]
		var version: int = DesktopServices.get_interface_version(capability)
		present.append(label if version < 0 else "%s v%d" % [label, version])
	_status.text = (
		"Backend: %s — %s"
		% [
			DesktopServices.get_backend_name(),
			", ".join(present) if present.size() > 0 else "no capabilities available"
		]
	)


func _on_query_game_mode() -> void:
	var status: int = DesktopServices.query_game_mode()
	_write("GameMode status: %s" % _game_mode_name(status))


func _on_request_game_mode() -> void:
	_write("RegisterGame: %s" % ("ok" if DesktopServices.request_game_mode() else "failed"))


func _on_release_game_mode() -> void:
	_write("UnregisterGame: %s" % ("ok" if DesktopServices.release_game_mode() else "failed"))


func _on_inhibit() -> void:
	var flags: int = DesktopServices.InhibitFlags.IDLE | DesktopServices.InhibitFlags.SUSPEND
	_inhibit_handle = DesktopServices.inhibit(flags, "Demo cutscene")
	_write("Inhibit handle: %s" % (_inhibit_handle if not _inhibit_handle.is_empty() else "<none>"))


func _on_close_inhibit() -> void:
	if _inhibit_handle.is_empty():
		_write("No inhibition to close.")
		return
	_write(
		(
			"Close(%s): %s"
			% [
				_inhibit_handle,
				"ok" if DesktopServices.close_request(_inhibit_handle) else "failed"
			]
		)
	)
	_inhibit_handle = ""


func _on_power_saver() -> void:
	var enabled: Variant = DesktopServices.is_power_saver_enabled()
	_write("power-saver-enabled: %s" % ("unknown" if enabled == null else str(enabled)))


func _on_open_uri() -> void:
	var uri: String = %UriEdit.text
	var handle: String = DesktopServices.open_uri(uri, %AskCheck.button_pressed)
	_write("OpenURI(%s) handle: %s" % [uri, handle if not handle.is_empty() else "<rejected>"])


func _on_scheme_supported() -> void:
	var scheme: String = %SchemeEdit.text
	var supported: Variant = DesktopServices.is_scheme_supported(scheme)
	_write("SchemeSupported(%s): %s" % [scheme, "unknown" if supported == null else str(supported)])


func _on_notify() -> void:
	# Clicking the notification or its button both report the action "open".
	# There is no target value attached to either.
	var button := DesktopServicesNotificationButton.new("Open manual", "open")
	var ok: bool = DesktopServices.add_notification(
		"demo",
		"Godot XDG Portals",
		"Posted from the demo project.",
		DesktopServices.NotificationPriority.NORMAL,
		"open",
		[button]
	)
	_write(
		(
			"AddNotification: %s (default action 'open', button 'Open manual')"
			% ("ok" if ok else "failed")
		)
	)


func _on_remove_notify() -> void:
	_write(
		(
			"RemoveNotification: %s"
			% ("ok" if DesktopServices.remove_notification("demo") else "failed")
		)
	)


func _on_toggle_session_monitor() -> void:
	if DesktopServices.is_session_monitor_active():
		_write(
			(
				"stop_session_monitor: %s"
				% ("ok" if DesktopServices.stop_session_monitor() else "failed")
			)
		)
		return
	_write(
		(
			"start_session_monitor: %s"
			% ("started" if DesktopServices.start_session_monitor() else "unavailable")
		)
	)


func _on_session_monitor_changed(active: bool) -> void:
	_write("[signal] session_monitor_changed: %s" % active)
	%SessionMonitorButton.text = "Stop session monitor" if active else "Start session monitor"


func _on_screensaver_changed(active: bool) -> void:
	_write("[signal] screensaver_changed: %s" % active)


func _on_session_state_changed(state: int) -> void:
	_write("[signal] session_state_changed: %s" % DesktopServices.SessionState.find_key(state))


func _on_power_saver_changed(enabled: bool) -> void:
	_write("[signal] power_saver_changed: %s" % enabled)


func _on_request_completed(handle: String, response: int, results: Dictionary) -> void:
	_write("[signal] request_completed: %s -> %s %s" % [handle, _response_name(response), results])
	# Success means the inhibition is held. Any later non-success for the same
	# handle means the portal dropped it; close_request would hit a dead path.
	if handle == _inhibit_handle and response != DesktopServices.Response.SUCCESS:
		_inhibit_handle = ""


func _on_action_invoked(id: String, action: String, parameters: Array) -> void:
	_write("[signal] notification_action_invoked: %s / %s %s" % [id, action, parameters])


func _on_portal_error(context: String, message: String) -> void:
	_write("[error] %s: %s" % [context, message])


func _write(line: String) -> void:
	_log.append_text("%s\n" % line)


func _game_mode_name(status: int) -> String:
	match status:
		DesktopServices.GameModeStatus.NOT_REGISTERED:
			return "not registered"
		DesktopServices.GameModeStatus.REGISTERED:
			return "registered"
		DesktopServices.GameModeStatus.ACTIVE_FOR_OTHERS:
			return "active for another process"
		_:
			return "unknown"


func _response_name(response: int) -> String:
	match response:
		DesktopServices.Response.SUCCESS:
			return "success"
		DesktopServices.Response.CANCELLED:
			return "cancelled"
		_:
			return "other"
