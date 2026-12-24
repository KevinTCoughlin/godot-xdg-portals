# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends DesktopServicesTestCase

## Backend injection, the null backend contract, and default backend selection.


func test_injected_backend_is_active() -> void:
	assert_eq(portal.get_backend_name(), "mock", "the injected mock should be active")
	assert_true(portal.is_available(), "the mock reports portals as available")


func test_set_backend_emits_capabilities_changed() -> void:
	var emissions := capture(portal, "capabilities_changed")
	portal.set_backend(DesktopServicesMockBackend.new())
	assert_eq(emissions.size(), 1, "swapping a backend re-discovers capabilities")


func test_setting_the_active_backend_is_a_no_op() -> void:
	assert_true(portal.request_game_mode())
	var emissions := capture(portal, "capabilities_changed")
	portal.set_backend(portal.get_backend())
	assert_eq(mock.calls_to("shutdown").size(), 0, "the active backend must stay live")
	assert_eq(mock.calls_to("game_mode_unregister").size(), 0, "the hold must stay active")
	assert_eq(emissions.size(), 0, "the backend did not change")


func test_set_backend_rejects_null() -> void:
	# push_error() is expected here; the previous backend must survive.
	portal.set_backend(null)
	assert_eq(portal.get_backend_name(), "mock", "a null argument must not clear the backend")


func test_set_backend_disconnects_the_previous_backend() -> void:
	var previous := mock
	var emissions := capture(portal, "power_saver_changed")
	portal.set_backend(DesktopServicesMockBackend.new())
	previous.emit_power_saver(true)
	assert_eq(emissions.size(), 0, "signals from a replaced backend must not be forwarded")


func test_null_backend_reports_unavailable() -> void:
	portal.set_backend(DesktopServicesNullBackend.new("no session bus"))
	assert_false(portal.is_available(), "the null backend is never available")
	assert_eq(portal.get_unavailable_reason(), "no session bus", "the reason is surfaced verbatim")


func test_null_backend_reports_unknown_state_honestly() -> void:
	portal.set_backend(DesktopServicesNullBackend.new())
	assert_eq(
		portal.query_game_mode(), DesktopServicesTestCase.FACADE_SCRIPT.GameModeStatus.UNKNOWN
	)
	assert_null(portal.is_power_saver_enabled(), "unknown power state is null")
	assert_null(portal.is_scheme_supported("https"), "unknown scheme support is null")
	assert_eq(portal.inhibit(8, "reason"), "", "an unavailable inhibit yields no handle")
	assert_eq(
		portal.open_uri("https://godotengine.org"), "", "an unavailable open yields no handle"
	)
	assert_false(portal.request_game_mode(), "an unavailable operation is never a success")
	assert_false(portal.add_notification("id", "title"), "an unavailable notification fails")
	assert_false(portal.remove_notification("id"), "an unavailable removal fails")
	assert_false(portal.close_request("/some/handle"), "there is nothing to close")


func test_null_backend_reports_every_interface_as_absent() -> void:
	portal.set_backend(DesktopServicesNullBackend.new())
	for capability: int in DesktopServicesTestCase.FACADE_SCRIPT.INTERFACE_NAMES:
		assert_eq(portal.get_interface_version(capability), -1, "no interface is exported")
		assert_false(portal.has_capability(capability), "no capability is present")


func test_backend_is_selected_before_ready_runs() -> void:
	# Regression: the facade used to pick its backend only in `_ready()`, so an
	# autoload reached from another autoload's `_ready()` saw no backend at all
	# and reported the "none" backend instead of degrading to the null one.
	var standalone: Node = DesktopServicesTestCase.FACADE_SCRIPT.new()
	assert_ne(
		standalone.get_backend_name(),
		"none",
		"a facade outside the tree must still choose a backend"
	)
	assert_not_null(standalone.get_backend())
	standalone.free()


func test_null_backend_reason_reaches_the_facade() -> void:
	# Regression: the null backend carried its reason in a plain field the facade
	# never read, so every unavailable session reported the same generic text.
	var backend := DesktopServicesNullBackend.new("headless session, no D-Bus")
	assert_true(
		backend.has_method("get_unavailable_reason"),
		"the facade discovers the reason through this method"
	)
	portal.set_backend(backend)
	assert_eq(portal.get_unavailable_reason(), "headless session, no D-Bus")


func test_exit_tree_releases_and_disconnects() -> void:
	assert_true(portal.request_game_mode())
	var emissions := capture(portal, "power_saver_changed")
	portal._exit_tree()
	mock.emit_power_saver(true)
	assert_eq(emissions.size(), 0, "a shut-down backend must not forward signals")
	assert_eq(
		mock.calls_to("game_mode_unregister").size(), 1, "the hold is released on the way out"
	)
	assert_eq(mock.calls_to("shutdown").size(), 1, "the backend is shut down")
	assert_null(portal._backend, "the facade drops its reference")


func test_exit_tree_is_safe_to_call_twice() -> void:
	assert_true(portal.request_game_mode())
	portal._exit_tree()
	portal._exit_tree()
	assert_eq(mock.calls_to("game_mode_unregister").size(), 1, "the hold is released once")
	assert_eq(mock.calls_to("shutdown").size(), 1, "shutdown runs once")


func test_exit_tree_allows_a_new_backend() -> void:
	assert_true(portal.request_game_mode())
	portal._exit_tree()
	var replacement := DesktopServicesMockBackend.new()
	portal.set_backend(replacement)
	assert_true(portal.is_available(), "the replacement is the live backend")
	assert_true(portal.request_game_mode(), "calls work again after a reload")
	assert_eq(mock.calls_to("game_mode_register").size(), 1, "the old backend is not reused")
	assert_eq(replacement.calls_to("game_mode_register").size(), 1)


func test_swapping_backend_from_monitor_drop_closes_only_the_old_session() -> void:
	var session := "/org/freedesktop/portal/desktop/session/mock/session_1"
	assert_true(portal.start_session_monitor())
	mock.complete_request(
		"%s1" % mock.next_handle_prefix,
		DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
		{"session_handle": session}
	)
	var first := mock
	var second := DesktopServicesMockBackend.new()
	var third := DesktopServicesMockBackend.new()
	portal.session_monitor_changed.connect(
		func(active: bool) -> void:
			if not active:
				portal.set_backend(third),
		CONNECT_ONE_SHOT
	)
	portal.set_backend(second)

	assert_eq(portal.get_backend(), third, "the handler's backend replacement is kept")
	assert_eq(first.calls_to("close_session").size(), 1, "the old session closes on its owner")
	assert_eq(second.calls_to("close_session").size(), 0)
	assert_eq(
		third.calls_to("close_session").size(),
		0,
		"the old session must not be closed on the replacement"
	)
	assert_eq(third.calls_to("shutdown").size(), 0, "the replacement stays live")


func test_restart_from_inactive_during_backend_swap_targets_replacement() -> void:
	var session := "/org/freedesktop/portal/desktop/session/mock/session_1"
	assert_true(portal.start_session_monitor())
	mock.complete_request(
		"%s1" % mock.next_handle_prefix,
		DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
		{"session_handle": session}
	)
	var old := mock
	var replacement := DesktopServicesMockBackend.new()
	var restarted: Array[bool] = []
	var handler := func(active: bool) -> void:
		if not active:
			restarted.append(portal.start_session_monitor("wayland:after-swap"))
	portal.session_monitor_changed.connect(handler)
	portal.set_backend(replacement)
	portal.session_monitor_changed.disconnect(handler)

	assert_eq(restarted, [true], "the handler restarts monitoring on the replacement")
	assert_eq(
		old.calls_to("create_inhibit_monitor").size(),
		1,
		"the outgoing backend must not receive a new monitor request"
	)
	assert_eq(old.calls_to("close_session").size(), 1, "the old session is closed on its backend")
	var replacement_calls := replacement.calls_to("create_inhibit_monitor")
	assert_eq(replacement_calls.size(), 1, "the replacement receives the restart")
	if replacement_calls.size() == 1:
		assert_eq(replacement_calls[0]["args"][0], "wayland:after-swap")
		replacement.complete_request(
			"%s1" % replacement.next_handle_prefix,
			DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
			{"session_handle": session + "_new"}
		)
	assert_true(portal.is_session_monitor_active(), "the replacement monitor activates")


func test_restarting_monitor_during_exit_tree_does_not_wedge_reload() -> void:
	var session := "/org/freedesktop/portal/desktop/session/mock/session_1"
	assert_true(portal.start_session_monitor())
	mock.complete_request(
		"%s1" % mock.next_handle_prefix,
		DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
		{"session_handle": session}
	)
	var old := mock
	var restarted: Array[bool] = []
	portal.session_monitor_changed.connect(
		func(active: bool) -> void:
			if not active:
				restarted.append(portal.start_session_monitor()),
		CONNECT_ONE_SHOT
	)
	portal._exit_tree()

	assert_eq(restarted, [false], "cannot start a monitor while leaving the tree")
	assert_eq(
		old.calls_to("create_inhibit_monitor").size(),
		1,
		"the shut-down backend must not receive a new monitor request"
	)
	assert_eq(old.calls_to("close_session").size(), 1, "the old session is closed")
	assert_null(portal._backend, "leaving the tree does not recreate a default backend")

	var replacement := DesktopServicesMockBackend.new()
	portal.set_backend(replacement)
	assert_true(portal.start_session_monitor(), "monitoring starts cleanly after reload")
	assert_eq(
		replacement.calls_to("create_inhibit_monitor").size(),
		1,
		"no dead request from the old backend wedges the monitor"
	)


func test_unavailable_reason_during_exit_tree_does_not_recreate_backend() -> void:
	var session := "/org/freedesktop/portal/desktop/session/mock/session_1"
	assert_true(portal.start_session_monitor())
	mock.complete_request(
		"%s1" % mock.next_handle_prefix,
		DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
		{"session_handle": session}
	)
	var reasons: Array[String] = []
	var seen_backends: Array = []
	var seen_names: Array[String] = []
	portal.session_monitor_changed.connect(
		func(active: bool) -> void:
			if not active:
				reasons.append(portal.get_unavailable_reason())
				portal.refresh_capabilities()
				seen_backends.append(portal.get_backend())
				seen_names.append(portal.get_backend_name()),
		CONNECT_ONE_SHOT
	)
	portal._exit_tree()
	assert_eq(reasons.size(), 1, "get_unavailable_reason returns without crashing")
	if reasons.size() == 1:
		assert_ne(reasons[0], "", "an exiting facade still returns a non-empty reason")
	assert_eq(seen_backends, [null], "get_backend returns null while leaving the tree")
	assert_eq(seen_names, ["none"], "get_backend_name reports none while leaving the tree")
	assert_null(portal._backend, "teardown queries must not recreate a default backend")
	assert_true(
		portal._restore_on_enter, "teardown queries must preserve _restore_on_enter for reload"
	)


func test_stop_closes_session_before_announcing_backend_swap() -> void:
	var session := "/org/freedesktop/portal/desktop/session/mock/session_1"
	assert_true(portal.start_session_monitor())
	mock.complete_request(
		"%s1" % mock.next_handle_prefix,
		DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
		{"session_handle": session}
	)
	var first := mock
	var second := DesktopServicesMockBackend.new()
	portal.session_monitor_changed.connect(
		func(active: bool) -> void:
			if not active:
				portal.set_backend(second),
		CONNECT_ONE_SHOT
	)
	assert_true(portal.stop_session_monitor())
	assert_eq(portal.get_backend(), second, "the handler's backend replacement is kept")
	assert_eq(first.calls_to("close_session").size(), 1, "the old session closes on its owner")
	assert_eq(
		second.calls_to("close_session").size(),
		0,
		"the old session must not be closed on the replacement"
	)


func test_stop_closes_session_before_announcing_exit_tree() -> void:
	var session := "/org/freedesktop/portal/desktop/session/mock/session_1"
	assert_true(portal.start_session_monitor())
	mock.complete_request(
		"%s1" % mock.next_handle_prefix,
		DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
		{"session_handle": session}
	)
	var first := mock
	portal.session_monitor_changed.connect(
		func(active: bool) -> void:
			if not active:
				portal._exit_tree(),
		CONNECT_ONE_SHOT
	)
	assert_true(portal.stop_session_monitor())
	assert_eq(first.calls_to("close_session").size(), 1, "the session closes before exit")
	assert_null(portal._backend, "exit_tree leaves no backend behind")


func test_exiting_tree_from_capabilities_changed_on_portal_return_skips_restart() -> void:
	var session := "/org/freedesktop/portal/desktop/session/mock/session_1"
	assert_true(portal.start_session_monitor())
	mock.complete_request(
		"%s1" % mock.next_handle_prefix,
		DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
		{"session_handle": session}
	)
	mock.emit_portal_presence(false)
	var old := mock
	portal.capabilities_changed.connect(func() -> void: portal._exit_tree(), CONNECT_ONE_SHOT)
	mock.emit_portal_presence(true)

	assert_null(portal._backend, "exiting during portal return must not recreate a backend")
	assert_eq(
		old.calls_to("create_inhibit_monitor").size(),
		1,
		"no monitor restart should run after _exit_tree"
	)


func test_swapping_backend_from_capabilities_changed_on_portal_return_keeps_monitor() -> void:
	var session := "/org/freedesktop/portal/desktop/session/mock/session_1"
	assert_true(portal.start_session_monitor())
	mock.complete_request(
		"%s1" % mock.next_handle_prefix,
		DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
		{"session_handle": session}
	)
	mock.emit_portal_presence(false)
	var replacement := DesktopServicesMockBackend.new()
	portal.capabilities_changed.connect(
		func() -> void:
			portal.set_backend(replacement)
			assert_true(portal.start_session_monitor("wayland:replacement")),
		CONNECT_ONE_SHOT
	)
	mock.emit_portal_presence(true)

	var replacement_calls := replacement.calls_to("create_inhibit_monitor")
	assert_eq(
		replacement_calls.size(),
		1,
		"the old portal return must not abandon or duplicate the replacement's monitor"
	)
	if replacement_calls.size() == 1:
		replacement.complete_request(
			"%s1" % replacement.next_handle_prefix,
			DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
			{"session_handle": session + "_replacement"}
		)
	assert_true(portal.is_session_monitor_active())
	assert_eq(replacement.calls_to("close_session").size(), 0)


func test_swapping_backend_from_monitor_loss_skips_stale_capabilities_changed() -> void:
	var session := "/org/freedesktop/portal/desktop/session/mock/session_1"
	assert_true(portal.start_session_monitor())
	mock.complete_request(
		"%s1" % mock.next_handle_prefix,
		DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
		{"session_handle": session}
	)
	var replacement := DesktopServicesMockBackend.new()
	var emissions := capture(portal, "capabilities_changed")
	portal.session_monitor_changed.connect(
		func(active: bool) -> void:
			if not active:
				portal.set_backend(replacement),
		CONNECT_ONE_SHOT
	)
	mock.emit_portal_presence(false)

	assert_eq(portal.get_backend(), replacement)
	assert_eq(
		emissions.size(),
		1,
		"capabilities_changed fires once for set_backend, not again for the disconnected backend"
	)


func test_reentering_the_tree_selects_a_fresh_backend() -> void:
	# The runner's tree is not live, so add/remove never emit these. Call them
	# in the order a reparent uses: exit, then enter. `_ready` does not run again.
	portal._exit_tree()
	assert_eq(mock.calls_to("shutdown").size(), 1)
	portal._enter_tree()
	var restored: Object = portal._backend
	assert_not_null(restored, "re-entry selects a backend without waiting for a call")
	assert_ne(restored, mock, "re-entry must not keep the shut-down backend")
	var selected: String = portal.get_backend_name()
	assert_true(
		selected == "null" or selected == "native" or selected == "macos",
		"re-entry selects a real backend, got %s" % selected
	)
	portal._exit_tree()


func test_default_backend_never_crashes() -> void:
	# Exercises the real selection path: on CI (headless, no session bus) this
	# must land on the null backend; on a desktop it may pick the native one.
	var standalone: Node = DesktopServicesTestCase.FACADE_SCRIPT.new()
	Engine.get_main_loop().root.add_child(standalone)
	var name: String = standalone.get_backend_name()
	assert_true(name == "null" or name == "native", "unexpected default backend: %s" % name)
	if name == "null":
		assert_false(standalone.is_available(), "the null backend is not available")
		assert_ne(standalone.get_unavailable_reason(), "", "an unavailable backend explains itself")
	Engine.get_main_loop().root.remove_child(standalone)
	standalone.free()


func test_swapping_backend_during_exit_tree_game_mode_release_keeps_replacement_state() -> void:
	var old := _ErroringUnregisterMock.new()
	portal.set_backend(old)
	assert_true(portal.request_game_mode(100))
	assert_true(portal.request_game_mode(101))
	var session := "/org/freedesktop/portal/desktop/session/mock/session_1"
	assert_true(portal.start_session_monitor())
	old.complete_request(
		"%s1" % old.next_handle_prefix,
		DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
		{"session_handle": session}
	)

	var replacement := DesktopServicesMockBackend.new()
	var restarted: Array[bool] = []
	portal.portal_error.connect(
		func(_context: String, _message: String) -> void:
			portal.set_backend(replacement)
			assert_true(portal.request_game_mode(200))
			restarted.append(portal.start_session_monitor("wayland:after-exit-swap")),
		CONNECT_ONE_SHOT
	)

	portal._exit_tree()

	assert_eq(portal.get_backend(), replacement, "the handler's replacement backend is kept")
	var old_unregisters := old.calls_to("game_mode_unregister")
	assert_eq(
		old_unregisters.size(), 2, "each held pid is unregistered once on the outgoing backend"
	)
	if old_unregisters.size() == 2:
		assert_eq(old_unregisters[0]["args"][0], 100)
		assert_eq(old_unregisters[1]["args"][0], 101)
	assert_eq(old.calls_to("shutdown").size(), 1)
	assert_eq(old.calls.back()["method"], "shutdown", "no backend call happens after shutdown")
	assert_eq(old.calls_to("close_session").size(), 1, "the old session closes on its owner")
	assert_eq(restarted, [true], "the replacement monitor starts cleanly")
	assert_eq(
		replacement.calls_to("close_session").size(),
		0,
		"exit_tree must not drop the replacement backend's monitor"
	)
	var replacement_monitors := replacement.calls_to("create_inhibit_monitor")
	assert_eq(replacement_monitors.size(), 1)
	if replacement_monitors.size() == 1:
		replacement.complete_request(
			"%s1" % replacement.next_handle_prefix,
			DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
			{"session_handle": session + "_replacement"}
		)
	assert_true(
		portal.is_session_monitor_active(), "the replacement monitor stays tracked and activates"
	)
	assert_true(
		portal.release_game_mode(200), "the replacement backend's GameMode hold must not be cleared"
	)
	var replacement_unregisters := replacement.calls_to("game_mode_unregister")
	assert_eq(replacement_unregisters.size(), 1)
	if replacement_unregisters.size() == 1:
		assert_eq(replacement_unregisters[0]["args"][0], 200)


func test_swapping_to_target_during_set_backend_game_mode_release_keeps_state() -> void:
	var old := _ErroringUnregisterMock.new()
	portal.set_backend(old)
	assert_true(portal.request_game_mode(100))
	var session := "/org/freedesktop/portal/desktop/session/mock/session_1"
	assert_true(portal.start_session_monitor())
	old.complete_request(
		"%s1" % old.next_handle_prefix,
		DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
		{"session_handle": session}
	)

	var replacement := DesktopServicesMockBackend.new()
	portal.portal_error.connect(
		func(_context: String, _message: String) -> void:
			portal.set_backend(replacement)
			assert_true(portal.request_game_mode(200))
			assert_true(portal.start_session_monitor("wayland:after-swap")),
		CONNECT_ONE_SHOT
	)

	portal.set_backend(replacement)

	assert_eq(portal.get_backend(), replacement)
	assert_eq(
		old.calls_to("game_mode_unregister").size(),
		1,
		"reentrant set_backend must not unregister the same pid twice"
	)
	assert_eq(
		replacement.calls_to("close_session").size(),
		0,
		"outer set_backend must not drop the target backend's monitor"
	)
	replacement.complete_request(
		"%s1" % replacement.next_handle_prefix,
		DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
		{"session_handle": session + "_target"}
	)
	assert_true(portal.is_session_monitor_active(), "the target backend's monitor stays active")
	assert_true(
		portal.release_game_mode(200), "the target backend's GameMode hold must not be cleared"
	)
	assert_eq(replacement.calls_to("game_mode_unregister").size(), 1)


class _ErroringRegisterMock:
	extends DesktopServicesMockBackend

	func game_mode_register(pid: int) -> int:
		var result := super.game_mode_register(pid)
		emit_error("GameMode.RegisterGame", "register failed for %d" % pid)
		return result


class _ErroringUnregisterMock:
	extends DesktopServicesMockBackend

	func game_mode_unregister(pid: int) -> int:
		var result := super.game_mode_unregister(pid)
		emit_error("GameMode.UnregisterGame", "unregister failed for %d" % pid)
		return result


func test_swapping_backend_during_request_game_mode_does_not_poison_replacement() -> void:
	var old := _ErroringRegisterMock.new()
	portal.set_backend(old)
	var replacement := DesktopServicesMockBackend.new()
	portal.portal_error.connect(
		func(_context: String, _message: String) -> void: portal.set_backend(replacement),
		CONNECT_ONE_SHOT
	)

	assert_false(
		portal.request_game_mode(100),
		"a registration on a replaced backend must not report a hold on the replacement"
	)
	assert_eq(portal.get_backend(), replacement)
	assert_true(
		portal.request_game_mode(100), "the replacement backend can register the pid itself"
	)
	assert_eq(
		replacement.calls_to("game_mode_register").size(),
		1,
		"the old backend's result must not short-circuit registration on the replacement"
	)

	var old_unanswered := _ErroringRegisterMock.new()
	old_unanswered.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	portal.set_backend(old_unanswered)
	var replacement_two := DesktopServicesMockBackend.new()
	portal.portal_error.connect(
		func(_context: String, _message: String) -> void: portal.set_backend(replacement_two),
		CONNECT_ONE_SHOT
	)

	assert_false(portal.request_game_mode(101))
	assert_eq(portal.get_backend(), replacement_two)
	assert_false(
		portal.release_game_mode(101),
		"an unanswered result on the old backend must not become an unanswered hold on replacement"
	)
	assert_eq(replacement_two.calls_to("game_mode_unregister").size(), 0)


func test_swapping_backend_during_release_game_mode_keeps_replacement_hold() -> void:
	var old := _ErroringUnregisterMock.new()
	portal.set_backend(old)
	assert_true(portal.request_game_mode(100))
	var replacement := DesktopServicesMockBackend.new()
	portal.portal_error.connect(
		func(_context: String, _message: String) -> void:
			portal.set_backend(replacement)
			assert_true(portal.request_game_mode(100)),
		CONNECT_ONE_SHOT
	)

	assert_true(portal.release_game_mode(100))
	assert_eq(portal.get_backend(), replacement)
	assert_eq(
		old.calls_to("game_mode_unregister").size(),
		1,
		"reentrant set_backend must not unregister the same pid twice on the old backend"
	)
	assert_true(
		portal.release_game_mode(100),
		"returning from the old unregister must not erase the replacement backend's hold"
	)
	assert_eq(replacement.calls_to("game_mode_unregister").size(), 1)


class _ErroringCloseSessionMock:
	extends DesktopServicesMockBackend

	func close_session(session_handle: String) -> bool:
		var result := super.close_session(session_handle)
		emit_error("Session.Close", "close failed for %s" % session_handle)
		return result


func test_close_session_reentrancy_guards_stop_and_exit_tree() -> void:
	var old := _ErroringCloseSessionMock.new()
	portal.set_backend(old)
	var session := "/org/freedesktop/portal/desktop/session/mock/session_1"
	assert_true(portal.start_session_monitor())
	old.complete_request(
		"%s1" % old.next_handle_prefix,
		DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
		{"session_handle": session}
	)

	var replacement := DesktopServicesMockBackend.new()
	var changes := capture(portal, "session_monitor_changed")
	portal.portal_error.connect(
		func(_context: String, _message: String) -> void:
			portal.set_backend(replacement)
			assert_true(portal.start_session_monitor())
			replacement.complete_request(
				"%s1" % replacement.next_handle_prefix,
				DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
				{"session_handle": session + "_replacement"}
			),
		CONNECT_ONE_SHOT
	)

	assert_true(portal.stop_session_monitor())
	assert_eq(portal.get_backend(), replacement)
	assert_true(portal.is_session_monitor_active())
	assert_eq(
		changes,
		[[true]],
		"stopping the old monitor must not emit inactive after the replacement monitor activated"
	)

	for use_stop: bool in [true, false]:
		var exiting := _ErroringCloseSessionMock.new()
		portal.set_backend(exiting)
		assert_true(portal.start_session_monitor())
		exiting.complete_request(
			"%s1" % exiting.next_handle_prefix,
			DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
			{"session_handle": session}
		)
		portal.portal_error.connect(
			func(_context: String, _message: String) -> void: portal._exit_tree(), CONNECT_ONE_SHOT
		)
		var restarted: Array[bool] = []
		portal.session_monitor_changed.connect(
			func(active: bool) -> void:
				if not active:
					restarted.append(portal.start_session_monitor())
					portal.refresh_capabilities(),
			CONNECT_ONE_SHOT
		)
		if use_stop:
			portal.stop_session_monitor()
		else:
			portal._exit_tree()
		assert_eq(
			restarted,
			[false],
			"monitor drop after reentrant _exit_tree (stop=%s) must not start a monitor" % use_stop
		)
		assert_null(
			portal._backend,
			(
				"monitor drop after reentrant _exit_tree (stop=%s) must not recreate a backend"
				% use_stop
			)
		)
	_check_start_during_close_session_drop()


func test_swapping_backend_during_session_closed_and_query_end_skips_stale_followups() -> void:
	var session := "/org/freedesktop/portal/desktop/session/mock/session_1"
	assert_true(portal.start_session_monitor())
	mock.complete_request(
		"%s1" % mock.next_handle_prefix,
		DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
		{"session_handle": session}
	)
	var old := mock
	var replacement := DesktopServicesMockBackend.new()
	var errors := capture(portal, "portal_error")
	portal.session_monitor_changed.connect(
		func(active: bool) -> void:
			if not active:
				portal.set_backend(replacement),
		CONNECT_ONE_SHOT
	)
	old.emit_session_closed(session)
	assert_eq(portal.get_backend(), replacement)
	assert_eq(
		errors.size(), 0, "Session.Closed from the old backend must not report onto the replacement"
	)

	assert_true(portal.start_session_monitor())
	replacement.complete_request(
		"%s1" % replacement.next_handle_prefix,
		DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
		{"session_handle": session}
	)
	var third := DesktopServicesMockBackend.new()
	portal.session_state_changed.connect(
		func(_state: int) -> void:
			portal.set_backend(third)
			assert_true(portal.start_session_monitor())
			third.complete_request(
				"%s1" % third.next_handle_prefix,
				DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
				{"session_handle": session}
			),
		CONNECT_ONE_SHOT
	)
	replacement.emit_inhibit_state(
		session, true, DesktopServicesTestCase.FACADE_SCRIPT.SessionState.QUERY_END
	)
	assert_eq(portal.get_backend(), third)
	assert_eq(
		third.calls_to("inhibit_query_end_response").size(),
		0,
		"QUERY_END from the old backend must not be acknowledged on the replacement backend"
	)


func _check_start_during_close_session_drop() -> void:
	var session := "/org/freedesktop/portal/desktop/session/mock/session_1"

	# Case 1: set_backend() calls drop() -> close_session() while _backend is
	# still the outgoing backend and _session_monitor.backend is already null.
	var old := _ErroringCloseSessionMock.new()
	portal.set_backend(old)
	assert_true(portal.start_session_monitor())
	old.complete_request(
		"%s1" % old.next_handle_prefix,
		DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
		{"session_handle": session}
	)
	var replacement := DesktopServicesMockBackend.new()
	var during_swap: Array[bool] = []
	portal.portal_error.connect(
		func(_context: String, _message: String) -> void:
			during_swap.append(portal.start_session_monitor("wayland:during-swap")),
		CONNECT_ONE_SHOT
	)

	portal.set_backend(replacement)

	assert_eq(
		during_swap,
		[false],
		"start_session_monitor during drop's close_session must fail cleanly without crashing"
	)
	assert_eq(portal.get_backend(), replacement)
	assert_eq(
		old.calls_to("create_inhibit_monitor").size(),
		1,
		"outgoing backend must not receive a new monitor request during drop"
	)
	assert_eq(replacement.calls_to("create_inhibit_monitor").size(), 0)
	replacement.emit_portal_presence(false)
	replacement.emit_portal_presence(true)
	assert_eq(
		replacement.calls_to("create_inhibit_monitor").size(),
		0,
		"a refused start during drop must not leak _wanted onto the replacement backend"
	)
	assert_true(
		portal.start_session_monitor("wayland:after-swap"),
		"monitoring still starts cleanly on the replacement backend"
	)

	# Case 2: _exit_tree() calls drop() -> close_session() with the same gap.
	var exiting := _ErroringCloseSessionMock.new()
	portal.set_backend(exiting)
	assert_true(portal.start_session_monitor())
	exiting.complete_request(
		"%s1" % exiting.next_handle_prefix,
		DesktopServicesTestCase.FACADE_SCRIPT.Response.SUCCESS,
		{"session_handle": session}
	)
	var during_exit: Array[bool] = []
	portal.portal_error.connect(
		func(_context: String, _message: String) -> void:
			during_exit.append(portal.start_session_monitor("wayland:during-exit")),
		CONNECT_ONE_SHOT
	)

	portal._exit_tree()

	assert_eq(
		during_exit,
		[false],
		"start_session_monitor during _exit_tree drop must fail cleanly without crashing"
	)
	assert_eq(
		exiting.calls_to("create_inhibit_monitor").size(),
		1,
		"outgoing backend must not receive a new monitor request during _exit_tree"
	)
	assert_null(portal._backend, "_exit_tree still clears the backend")
	var reloaded := DesktopServicesMockBackend.new()
	portal.set_backend(reloaded)
	reloaded.emit_portal_presence(false)
	reloaded.emit_portal_presence(true)
	assert_eq(
		reloaded.calls_to("create_inhibit_monitor").size(),
		0,
		"a refused start during _exit_tree must not leak _wanted after reload"
	)
