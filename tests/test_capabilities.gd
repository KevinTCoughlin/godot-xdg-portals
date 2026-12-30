# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends DesktopServicesTestCase

## Capability and interface-version discovery, plus error forwarding.

const Facade := DesktopServicesTestCase.FACADE_SCRIPT


func test_all_capabilities_are_present_with_the_default_mock() -> void:
	var capabilities: Dictionary = portal.get_capabilities()
	assert_eq(capabilities.size(), Facade.INTERFACE_NAMES.size())
	for capability: int in capabilities:
		assert_true(capabilities[capability], "capability %d should be present" % capability)


func test_interface_versions_are_reported() -> void:
	assert_eq(portal.get_interface_version(Facade.Capability.OPEN_URI), 5)
	assert_eq(portal.get_interface_version(Facade.Capability.INHIBIT), 3)


func test_absent_interface_reports_version_minus_one() -> void:
	mock.capabilities[Facade.Capability.GAME_MODE] = false
	portal.refresh_capabilities()
	assert_eq(portal.get_interface_version(Facade.Capability.GAME_MODE), -1)
	assert_false(portal.has_capability(Facade.Capability.GAME_MODE))
	assert_false(portal.get_capabilities()[Facade.Capability.GAME_MODE])


func test_unavailable_backend_reports_no_capabilities() -> void:
	mock.available = false
	portal.refresh_capabilities()
	assert_false(portal.is_available())
	for capability: int in Facade.Capability.values():
		assert_false(
			portal.has_capability(capability),
			"an unreachable backend serves nothing, whatever it last reported"
		)
		assert_eq(
			portal.get_interface_version(capability),
			-1,
			"and has no interface version to report either"
		)


func test_refresh_capabilities_emits_the_signal() -> void:
	var emissions := capture(portal, "capabilities_changed")
	portal.refresh_capabilities()
	portal.refresh_capabilities()
	assert_eq(emissions.size(), 2)


func test_capabilities_track_backend_changes() -> void:
	mock.capabilities[Facade.Capability.NOTIFICATION] = false
	portal.refresh_capabilities()
	assert_false(portal.has_capability(Facade.Capability.NOTIFICATION))
	mock.capabilities[Facade.Capability.NOTIFICATION] = true
	portal.refresh_capabilities()
	assert_true(portal.has_capability(Facade.Capability.NOTIFICATION))


func test_available_backend_reports_no_unavailable_reason() -> void:
	assert_eq(portal.get_unavailable_reason(), "")


func test_portal_return_refreshes_capabilities() -> void:
	mock.capabilities[Facade.Capability.OPEN_URI] = false
	mock.emit_portal_presence(true)
	assert_false(portal.has_capability(Facade.Capability.OPEN_URI))
	mock.capabilities[Facade.Capability.OPEN_URI] = true
	var emissions := capture(portal, "capabilities_changed")
	mock.emit_portal_presence(true)
	assert_true(portal.has_capability(Facade.Capability.OPEN_URI))
	assert_eq(portal.get_interface_version(Facade.Capability.OPEN_URI), 5)
	assert_eq(emissions.size(), 1, "a new portal owner refreshes capabilities")


func test_portal_disappearance_drops_capabilities_without_probing() -> void:
	# A probe would observe this version. Disappearance must not look.
	mock.interface_versions[Facade.Capability.OPEN_URI] = 1
	var emissions := capture(portal, "capabilities_changed")
	mock.emit_portal_presence(false)
	assert_eq(emissions.size(), 1, "losing the name reports the drop")
	assert_false(portal.has_capability(Facade.Capability.OPEN_URI))
	assert_false(portal.has_capability(Facade.Capability.GAME_MODE))
	assert_null(portal.is_power_saver_enabled(), "unknown while the name is unowned")
	assert_eq(
		portal.get_interface_version(Facade.Capability.OPEN_URI),
		-1,
		"the cache is dropped rather than re-read from the unowned name"
	)
	assert_eq(portal.open_uri("https://example.com"), "")
	assert_eq(portal.inhibit(Facade.InhibitFlags.IDLE, "Cutscene"), "")
	assert_false(portal.add_notification("save", "Saved"))
	assert_false(portal.close_request("/org/freedesktop/portal/desktop/request/x/y"))
	assert_eq(mock.calls.size(), 0, "nothing reaches the bus while the name is unowned")
	mock.emit_portal_presence(false)
	assert_eq(emissions.size(), 1, "a repeated disappearance is not another change")
	mock.interface_versions[Facade.Capability.OPEN_URI] = 5
	mock.emit_portal_presence(true)
	assert_true(portal.has_capability(Facade.Capability.OPEN_URI))
	assert_eq(portal.get_interface_version(Facade.Capability.OPEN_URI), 5)
	assert_eq(emissions.size(), 2, "the new owner is probed")


func test_portal_errors_are_forwarded() -> void:
	var errors := capture(portal, "portal_error")
	mock.emit_error("OpenURI.OpenURI", "org.freedesktop.DBus.Error.ServiceUnknown")
	assert_eq(errors.size(), 1)
	assert_eq(errors[0][0], "OpenURI.OpenURI")
	assert_eq(errors[0][1], "org.freedesktop.DBus.Error.ServiceUnknown")


func test_interface_name_mapping_is_complete() -> void:
	# Every declared capability must name a real portal interface, otherwise
	# discovery would silently report it as absent forever.
	for capability: int in Facade.Capability.values():
		assert_true(
			Facade.INTERFACE_NAMES.has(capability),
			"capability %d has no interface name" % capability
		)
		assert_true(
			String(Facade.INTERFACE_NAMES[capability]).begins_with("org.freedesktop.portal.")
		)


func test_starting_monitor_from_capabilities_changed_on_portal_return_is_kept() -> void:
	var session := "/org/freedesktop/portal/desktop/session/mock/session_1"
	assert_true(portal.start_session_monitor())
	mock.complete_request(
		"%s1" % mock.next_handle_prefix, Facade.Response.SUCCESS, {"session_handle": session}
	)
	mock.emit_portal_presence(false)
	var started_handles: Array[String] = []
	portal.capabilities_changed.connect(
		func() -> void:
			assert_true(portal.start_session_monitor("wayland:from-caps"))
			started_handles.append(
				"%s%d" % [mock.next_handle_prefix, mock.calls_to("create_inhibit_monitor").size()]
			),
		CONNECT_ONE_SHOT
	)
	mock.emit_portal_presence(true)

	var calls := mock.calls_to("create_inhibit_monitor")
	assert_eq(calls.size(), 2, "only the handler's restart request should be sent")
	if calls.size() >= 2:
		assert_eq(calls[1]["args"][0], "wayland:from-caps")
	assert_eq(started_handles.size(), 1)
	if started_handles.size() == 1:
		mock.complete_request(
			started_handles[0], Facade.Response.SUCCESS, {"session_handle": session + "_caps"}
		)
	assert_true(portal.is_session_monitor_active(), "the handler's monitor activates")
	assert_eq(
		mock.calls_to("close_session").size(),
		0,
		"the handler's request must not be abandoned as an orphan"
	)


func test_stopping_monitor_from_capabilities_changed_on_gapless_replacement_skips_close() -> void:
	var session := "/org/freedesktop/portal/desktop/session/mock/session_1"
	assert_true(portal.start_session_monitor())
	mock.complete_request(
		"%s1" % mock.next_handle_prefix, Facade.Response.SUCCESS, {"session_handle": session}
	)
	var active_during_caps: Array[bool] = []
	portal.capabilities_changed.connect(
		func() -> void:
			active_during_caps.append(portal.is_session_monitor_active())
			assert_true(portal.stop_session_monitor()),
		CONNECT_ONE_SHOT
	)
	mock.emit_portal_presence(true)

	assert_eq(
		active_during_caps,
		[false],
		"the old portal's session is already ended before capabilities_changed"
	)
	assert_eq(
		mock.calls_to("close_session").size(),
		0,
		"stopping after replacement must not call close_session on the new portal"
	)
	assert_eq(
		mock.calls_to("create_inhibit_monitor").size(),
		1,
		"a monitor stopped during capabilities_changed must not restart"
	)


func test_reentrant_portal_restart_skips_stale_presence_callbacks() -> void:
	# Case 1: nested portal restart (false then true) inside session_monitor_changed(false)
	# during a gapless replacement must not emit a duplicate stale capabilities_changed.
	var session := "/org/freedesktop/portal/desktop/session/mock/session_1"
	assert_true(portal.start_session_monitor())
	mock.complete_request(
		"%s1" % mock.next_handle_prefix, Facade.Response.SUCCESS, {"session_handle": session}
	)
	var caps := capture(portal, "capabilities_changed")
	var nested := [false]
	portal.session_monitor_changed.connect(
		func(active: bool) -> void:
			if not active and not nested[0]:
				nested[0] = true
				mock.emit_portal_presence(false)
				mock.emit_portal_presence(true),
		CONNECT_ONE_SHOT
	)
	mock.emit_portal_presence(true)

	assert_true(nested[0], "precondition: nested restart ran during monitor drop")
	assert_eq(
		caps.size(), 2, "stale outer gapless replacement must not emit a third capabilities_changed"
	)

	# Case 2: nested portal restart inside capabilities_changed must not fall through
	# to _retake_lost_game_mode() or resume_after_portal_appeared() on the outer frame.
	var fresh := DesktopServicesMockBackend.new()
	portal.set_backend(fresh)
	assert_true(portal.request_game_mode(6262))
	fresh.emit_portal_presence(false)
	fresh.emit_game_mode_daemon_presence(false)
	fresh.emit_game_mode_daemon_presence(true)
	fresh.clear_calls()
	nested[0] = false
	portal.capabilities_changed.connect(
		func() -> void:
			if not nested[0]:
				nested[0] = true
				fresh.capabilities[Facade.Capability.GAME_MODE] = false
				fresh.emit_portal_presence(false)
				fresh.emit_portal_presence(true)
				fresh.capabilities[Facade.Capability.GAME_MODE] = true
				portal.refresh_capabilities(),
		CONNECT_ONE_SHOT
	)
	fresh.emit_portal_presence(true)

	assert_true(nested[0], "precondition: nested restart ran during capabilities_changed")
	assert_eq(
		fresh.calls_to("game_mode_register").size(),
		0,
		"stale outer gapless replacement must not retake GameMode after a newer presence change"
	)


func test_set_backend_skips_stale_capabilities_changed_after_presence_change() -> void:
	var session := "/org/freedesktop/portal/desktop/session/mock/session_1"
	assert_true(portal.start_session_monitor())
	mock.complete_request(
		"%s1" % mock.next_handle_prefix, Facade.Response.SUCCESS, {"session_handle": session}
	)
	var replacement := DesktopServicesMockBackend.new()
	var caps := capture(portal, "capabilities_changed")
	var nested := [false]
	portal.session_monitor_changed.connect(
		func(active: bool) -> void:
			if not active and not nested[0]:
				nested[0] = true
				replacement.emit_portal_presence(false),
		CONNECT_ONE_SHOT
	)

	portal.set_backend(replacement)

	assert_true(nested[0], "precondition: presence loss ran during monitor drop")
	assert_eq(
		caps.size(),
		1,
		"set_backend must not emit a duplicate stale capabilities_changed after presence loss"
	)
	assert_false(
		portal.has_capability(Facade.Capability.OPEN_URI),
		"capabilities stay cleared after replacement portal loss"
	)


func test_refresh_capabilities_during_portal_gap_does_not_probe_or_restore_capabilities() -> void:
	var counting := _ProbeCountingMock.new()
	portal.set_backend(counting)
	counting.emit_portal_presence(false)
	counting.clear_probes()
	counting.clear_calls()

	var emissions := capture(portal, "capabilities_changed")
	portal.refresh_capabilities()

	assert_eq(emissions.size(), 1, "refresh_capabilities still signals")
	assert_eq(
		counting.capability_probes,
		0,
		"refresh_capabilities must not probe an unowned portal bus name"
	)
	assert_eq(
		counting.version_probes,
		0,
		"refresh_capabilities must not read interface versions from an unowned portal"
	)
	assert_false(
		portal.has_capability(Facade.Capability.OPEN_URI),
		"capabilities stay empty while the portal bus name is unowned"
	)
	assert_false(
		portal.has_capability(Facade.Capability.INHIBIT),
		"inhibit stays unavailable while the portal bus name is unowned"
	)
	assert_eq(
		portal.get_interface_version(Facade.Capability.OPEN_URI),
		-1,
		"interface versions stay unknown while the portal bus name is unowned"
	)
	assert_eq(portal.open_uri("https://example.com"), "")
	assert_eq(portal.inhibit(Facade.InhibitFlags.IDLE, "Cutscene"), "")
	assert_false(
		portal.start_session_monitor(), "session monitor must not start while portal_owned is false"
	)
	assert_eq(counting.calls.size(), 0, "no portal calls reach the bus during the gap")

	counting.emit_portal_presence(true)
	assert_true(
		portal.has_capability(Facade.Capability.OPEN_URI),
		"capabilities return once a portal owns the bus name again"
	)
	assert_eq(counting.capability_probes, 1, "the new portal owner is probed once")


class _ProbeCountingMock:
	extends DesktopServicesMockBackend
	var capability_probes: int = 0
	var version_probes: int = 0

	func get_capabilities() -> Dictionary:
		capability_probes += 1
		return super.get_capabilities()

	func get_interface_version(capability: int) -> int:
		version_probes += 1
		return super.get_interface_version(capability)

	func clear_probes() -> void:
		capability_probes = 0
		version_probes = 0


func test_native_backend_shutdown_disconnects_signals_and_clears_versions() -> void:
	var fake := _FakeNativePortal.new()
	var backend := DesktopServicesNativeBackend.new()
	backend._bind(fake)
	var caps := backend.get_capabilities()
	assert_true(bool(caps[Facade.Capability.OPEN_URI]), "open_uri capability discovered")
	assert_eq(
		backend.get_interface_version(Facade.Capability.OPEN_URI),
		5,
		"interface version cached before shutdown"
	)

	var power := capture(backend, "power_saver_changed")
	var requests := capture(backend, "request_completed")
	var actions := capture(backend, "notification_action_invoked")
	var errors := capture(backend, "portal_error")
	var presence := capture(backend, "portal_presence_changed")
	var daemon := capture(backend, "game_mode_daemon_presence_changed")
	var states := capture(backend, "inhibit_state_changed")
	var closed := capture(backend, "session_closed")

	fake.emit_all()
	assert_eq(power.size(), 1, "power_saver_changed forwarded while bound")
	assert_eq(requests.size(), 1, "request_completed forwarded while bound")
	assert_eq(actions.size(), 1, "notification_action_invoked forwarded while bound")
	assert_eq(errors.size(), 1, "portal_error forwarded while bound")
	assert_eq(presence.size(), 1, "portal_presence_changed forwarded while bound")
	assert_eq(daemon.size(), 1, "game_mode_daemon_presence_changed forwarded while bound")
	assert_eq(states.size(), 1, "inhibit_state_changed forwarded while bound")
	assert_eq(closed.size(), 1, "session_closed forwarded while bound")

	backend.shutdown()
	backend.shutdown()
	assert_false(backend.is_available(), "a shut-down native backend reports unavailable")
	assert_eq(
		backend.get_interface_version(Facade.Capability.OPEN_URI),
		-1,
		"cached interface versions are cleared on shutdown"
	)

	fake.emit_all()
	assert_eq(power.size(), 1, "power_saver_changed is disconnected on shutdown")
	assert_eq(requests.size(), 1, "request_completed is disconnected on shutdown")
	assert_eq(actions.size(), 1, "notification_action_invoked is disconnected on shutdown")
	assert_eq(errors.size(), 1, "portal_error is disconnected on shutdown")
	assert_eq(presence.size(), 1, "portal_presence_changed is disconnected on shutdown")
	assert_eq(daemon.size(), 1, "game_mode_daemon_presence_changed is disconnected on shutdown")
	assert_eq(states.size(), 1, "inhibit_state_changed is disconnected on shutdown")
	assert_eq(closed.size(), 1, "session_closed is disconnected on shutdown")


func test_native_shutdown_stops_forwarding_signals() -> void:
	var backend := DesktopServicesNativeBackend.new()
	backend._bind(mock)
	var emissions := capture(backend, "power_saver_changed")
	mock.emit_power_saver(true)
	assert_eq(emissions.size(), 1)

	backend.shutdown()
	backend.shutdown()
	mock.emit_power_saver(false)
	assert_eq(emissions.size(), 1, "a retained source cannot signal through a stopped backend")


class _FakeNativePortal:
	extends RefCounted

	signal power_saver_changed(enabled: bool)
	signal request_completed(handle: String, response: int, results: Dictionary)
	signal notification_action_invoked(id: String, action: String, parameters: Array)
	signal portal_error(context: String, message: String)
	signal portal_presence_changed(available: bool)
	signal game_mode_daemon_presence_changed(available: bool)
	signal inhibit_state_changed(
		session_handle: String, screensaver_active: Variant, session_state: int
	)
	signal session_closed(session_handle: String)

	func is_available() -> bool:
		return true

	func get_interface_versions() -> Dictionary:
		return {"org.freedesktop.portal.OpenURI": 5}

	func emit_all() -> void:
		power_saver_changed.emit(true)
		request_completed.emit("/req/1", 0, {})
		notification_action_invoked.emit("id", "act", [])
		portal_error.emit("ctx", "msg")
		portal_presence_changed.emit(true)
		game_mode_daemon_presence_changed.emit(true)
		inhibit_state_changed.emit("/sess/1", true, 1)
		session_closed.emit("/sess/1")
