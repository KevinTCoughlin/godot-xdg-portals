# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends DesktopServicesTestCase

## org.freedesktop.portal.GameMode coverage.

const Facade := DesktopServicesTestCase.FACADE_SCRIPT


func test_query_reports_registered() -> void:
	mock.next_game_mode_status = Facade.GameModeStatus.REGISTERED
	assert_eq(portal.query_game_mode(), Facade.GameModeStatus.REGISTERED)


func test_query_reports_active_for_others() -> void:
	mock.next_game_mode_status = Facade.GameModeStatus.ACTIVE_FOR_OTHERS
	assert_eq(portal.query_game_mode(), Facade.GameModeStatus.ACTIVE_FOR_OTHERS)


func test_query_never_reports_the_deprecated_rejected_status() -> void:
	mock.next_game_mode_status = Facade.GameModeStatus.REJECTED
	assert_eq(
		portal.query_game_mode(),
		Facade.GameModeStatus.UNKNOWN,
		"GameMode has no rejected state; a backend claiming one is not believed"
	)


func test_existing_enum_values_are_unchanged() -> void:
	assert_eq(Facade.GameModeStatus.UNKNOWN, -1)
	assert_eq(Facade.GameModeStatus.NOT_REGISTERED, 0)
	assert_eq(Facade.GameModeStatus.REGISTERED, 1)
	assert_eq(Facade.GameModeStatus.REJECTED, 2)


func test_native_backend_translates_portal_codes() -> void:
	# org.freedesktop.portal.GameMode.QueryStatus: 0 inactive, 1 active,
	# 2 active and registered by this pid, -1 failed.
	var translate := DesktopServicesNativeBackend.game_mode_status_from_portal
	assert_eq(translate.call(0), Facade.GameModeStatus.NOT_REGISTERED, "0 is inactive")
	assert_eq(
		translate.call(1),
		Facade.GameModeStatus.ACTIVE_FOR_OTHERS,
		"1 is active for someone else, not registered"
	)
	assert_eq(translate.call(2), Facade.GameModeStatus.REGISTERED, "2 is registered")
	assert_eq(translate.call(-1), Facade.GameModeStatus.UNKNOWN, "-1 is a failed query")
	assert_eq(translate.call(3), Facade.GameModeStatus.UNKNOWN, "undocumented codes are unknown")


func test_query_maps_unrecognised_status_to_unknown() -> void:
	mock.next_game_mode_status = 42
	assert_eq(
		portal.query_game_mode(),
		Facade.GameModeStatus.UNKNOWN,
		"an out-of-range status must not leak through as a valid value"
	)


func test_query_defaults_to_the_current_process() -> void:
	portal.query_game_mode()
	var calls := mock.calls_to("game_mode_query_status")
	assert_eq(calls.size(), 1)
	assert_eq(calls[0]["args"][0], OS.get_process_id(), "pid 0 means this process")


func test_query_forwards_an_explicit_pid() -> void:
	portal.query_game_mode(4242)
	assert_eq(mock.calls_to("game_mode_query_status")[0]["args"][0], 4242)


func test_request_succeeds_on_zero() -> void:
	mock.next_game_mode_result = 0
	assert_true(portal.request_game_mode(), "0 is the GameMode success code")
	assert_eq(mock.calls_to("game_mode_register").size(), 1)


func test_request_fails_on_negative_result() -> void:
	mock.next_game_mode_result = -1
	assert_false(portal.request_game_mode(), "-1 is the GameMode failure code")


func test_release_forwards_a_held_pid() -> void:
	mock.next_game_mode_result = 0
	assert_true(portal.request_game_mode(99))
	mock.clear_calls()
	assert_true(portal.release_game_mode(99))
	assert_eq(mock.calls_to("game_mode_unregister")[0]["args"][0], 99)


func test_release_without_a_hold_does_not_touch_the_bus() -> void:
	assert_false(portal.release_game_mode(99))
	assert_eq(mock.calls.size(), 0, "UnregisterGame is not called for a pid we never registered")


func test_release_fails_on_negative_result_and_keeps_the_hold() -> void:
	assert_true(portal.request_game_mode())
	mock.next_game_mode_result = -1
	mock.clear_calls()
	assert_false(portal.release_game_mode())
	assert_eq(mock.calls_to("game_mode_unregister").size(), 1)
	# The daemon still has the registration, so leaving the tree tries again.
	mock.next_game_mode_result = 0
	portal._exit_tree()
	assert_eq(mock.calls_to("game_mode_unregister").size(), 2)


func test_request_is_idempotent_for_one_hold() -> void:
	assert_true(portal.request_game_mode())
	assert_true(portal.request_game_mode(), "a second request is still a success")
	assert_eq(mock.calls_to("game_mode_register").size(), 1, "RegisterGame is not called twice")
	assert_true(portal.release_game_mode())
	assert_eq(mock.calls_to("game_mode_unregister").size(), 1, "one release drops the only hold")
	portal.set_backend(DesktopServicesMockBackend.new())
	assert_eq(mock.calls_to("game_mode_unregister").size(), 1, "and nothing is left to release")


func test_pid_zero_and_the_real_pid_are_one_hold() -> void:
	assert_true(portal.request_game_mode(0))
	assert_true(portal.request_game_mode(OS.get_process_id()))
	assert_eq(mock.calls_to("game_mode_register").size(), 1)


func test_holds_for_different_pids_are_independent() -> void:
	assert_true(portal.request_game_mode(1))
	assert_true(portal.request_game_mode(2))
	assert_eq(mock.calls_to("game_mode_register").size(), 2)
	assert_true(portal.release_game_mode(1))
	var releases := mock.calls_to("game_mode_unregister")
	assert_eq(releases.size(), 1)
	assert_eq(releases[0]["args"][0], 1)
	portal._exit_tree()
	releases = mock.calls_to("game_mode_unregister")
	assert_eq(releases.size(), 2)
	assert_eq(releases[1]["args"][0], 2, "the other pid is released on the way out")


func test_rejected_request_is_not_a_hold() -> void:
	# What the portal does when the pid is already registered by someone else,
	# including the engine's own GameMode integration: RegisterGame returns -1.
	mock.next_game_mode_result = -1
	assert_false(portal.request_game_mode())
	mock.clear_calls()
	assert_false(portal.release_game_mode())
	assert_eq(mock.calls.size(), 0, "release must not unregister a hold this facade does not own")


func test_missing_capability_short_circuits_every_call() -> void:
	mock.capabilities[Facade.Capability.GAME_MODE] = false
	portal.refresh_capabilities()
	assert_eq(portal.query_game_mode(), Facade.GameModeStatus.UNKNOWN)
	assert_false(portal.request_game_mode())
	assert_false(portal.release_game_mode())
	assert_eq(mock.calls.size(), 0, "no bus traffic when the interface is absent")


func test_swapping_backends_releases_held_game_mode() -> void:
	assert_true(portal.request_game_mode())
	var held_by: DesktopServicesMockBackend = mock
	portal.set_backend(DesktopServicesMockBackend.new())
	var releases := held_by.calls_to("game_mode_unregister")
	assert_eq(releases.size(), 1, "the old backend's registration is released before it goes")
	if releases.size() == 1:
		assert_eq(releases[0]["args"][0], OS.get_process_id())


func test_released_game_mode_is_not_released_again() -> void:
	assert_true(portal.request_game_mode())
	assert_true(portal.release_game_mode())
	portal.set_backend(DesktopServicesMockBackend.new())
	assert_eq(mock.calls_to("game_mode_unregister").size(), 1, "only the explicit release")


func test_failed_registration_is_not_released() -> void:
	mock.next_game_mode_result = -1
	assert_false(portal.request_game_mode())
	portal.set_backend(DesktopServicesMockBackend.new())
	assert_eq(mock.calls_to("game_mode_unregister").size(), 0, "nothing was held")


func test_portal_gap_keeps_the_hold_and_skips_the_bus() -> void:
	assert_true(portal.request_game_mode())
	mock.clear_calls()
	mock.emit_portal_presence(false)
	assert_false(portal.request_game_mode(), "the capability is gone for the gap")
	assert_false(portal.release_game_mode(), "release is not attempted while the name is unowned")
	assert_eq(mock.calls.size(), 0)
	mock.emit_portal_presence(true)
	assert_true(portal.request_game_mode(), "the hold is still the one gamemoded has")
	assert_eq(mock.calls_to("game_mode_register").size(), 0, "RegisterGame is not repeated")
	assert_true(portal.release_game_mode())
	assert_eq(mock.calls_to("game_mode_unregister").size(), 1)


func test_exit_while_the_portal_is_down_does_not_unregister() -> void:
	assert_true(portal.request_game_mode())
	mock.clear_calls()
	mock.emit_portal_presence(false)
	portal._exit_tree()
	assert_eq(
		mock.calls_to("game_mode_unregister").size(),
		0,
		"UnregisterGame would block on the unowned name"
	)


func test_leaving_the_tree_releases_held_game_mode() -> void:
	assert_true(portal.request_game_mode(4242))
	# What the engine calls when the autoload leaves the tree at exit. The
	# runner's tree is not live while tests run, so it is called directly.
	portal._exit_tree()
	var releases := mock.calls_to("game_mode_unregister")
	assert_eq(releases.size(), 1, "an autoload leaving the tree releases GameMode")
	if releases.size() == 1:
		assert_eq(releases[0]["args"][0], 4242, "for the pid that was registered")


func test_unanswered_request_is_released_anyway() -> void:
	# The portal did not answer in time; it may have registered the pid after.
	mock.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	assert_false(portal.request_game_mode(77), "an unanswered call is not a hold yet")
	mock.next_game_mode_result = 0
	mock.clear_calls()
	assert_true(portal.release_game_mode(77), "the late registration is released")
	assert_eq(mock.calls_to("game_mode_unregister").size(), 1)
	mock.clear_calls()
	assert_false(portal.release_game_mode(77), "and only once")
	assert_eq(mock.calls.size(), 0)


func test_duplicate_after_an_unanswered_request_takes_the_hold() -> void:
	mock.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	assert_false(portal.request_game_mode(77))
	# The late call went through: the portal refuses a second one.
	mock.next_game_mode_result = -1
	mock.next_game_mode_status = Facade.GameModeStatus.REGISTERED
	assert_true(portal.request_game_mode(77), "the late registration is this facade's hold")
	mock.next_game_mode_result = 0
	assert_true(portal.release_game_mode(77))
	assert_eq(mock.calls_to("game_mode_unregister").size(), 1)


func test_duplicate_without_an_unanswered_request_is_still_refused() -> void:
	mock.next_game_mode_result = -1
	mock.next_game_mode_status = Facade.GameModeStatus.REGISTERED
	assert_false(portal.request_game_mode(77), "another client's registration is not ours")
	mock.clear_calls()
	assert_false(portal.release_game_mode(77))
	assert_eq(mock.calls.size(), 0, "so it is never unregistered")


func test_unanswered_request_is_released_on_exit() -> void:
	mock.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	assert_false(portal.request_game_mode(78))
	mock.next_game_mode_result = 0
	portal._exit_tree()
	assert_eq(mock.calls_to("game_mode_unregister").size(), 1, "the late registration goes too")


func test_release_unanswered_failure_keeps_tracking_for_retry_and_exit() -> void:
	mock.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	assert_false(portal.request_game_mode(80))
	mock.next_game_mode_result = -1
	mock.clear_calls()
	assert_false(portal.release_game_mode(80), "failed unregister returns false")
	assert_eq(mock.calls_to("game_mode_unregister").size(), 1)
	# A failed unregister must keep tracking the unanswered pid so a later
	# release or exit can retry unregistering the possible late registration.
	mock.next_game_mode_result = 0
	assert_true(portal.release_game_mode(80), "retry unregisters the unanswered pid")
	assert_eq(mock.calls_to("game_mode_unregister").size(), 2)
	# Also verify exit retries after a failed release.
	mock.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	assert_false(portal.request_game_mode(81))
	mock.next_game_mode_result = -1
	mock.clear_calls()
	assert_false(portal.release_game_mode(81))
	mock.next_game_mode_result = 0
	portal._exit_tree()
	assert_eq(mock.calls_to("game_mode_unregister").size(), 2, "exit retries the failed release")


func test_daemon_exit_forgets_an_unanswered_request() -> void:
	mock.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	assert_false(portal.request_game_mode(79))
	mock.emit_game_mode_daemon_presence(false)
	mock.clear_calls()
	assert_false(portal.release_game_mode(79), "gamemoded dropped it with everything else")
	assert_eq(mock.calls.size(), 0)


class _CallbackGameModeMock:
	extends DesktopServicesMockBackend

	var on_register: Callable = Callable()
	var on_query: Callable = Callable()

	func game_mode_register(pid: int) -> int:
		var result := super.game_mode_register(pid)
		if on_register.is_valid():
			on_register.call(pid)
		return result

	func game_mode_query_status(pid: int) -> int:
		var status := super.game_mode_query_status(pid)
		if on_query.is_valid():
			on_query.call(pid)
		return status


func test_failed_duplicate_check_with_unknown_status_keeps_unanswered_pid() -> void:
	# Case 1: QueryStatus returns UNKNOWN after a rejected retry of an unanswered call.
	mock.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	assert_false(portal.request_game_mode(85))
	mock.next_game_mode_result = -1
	mock.next_game_mode_status = Facade.GameModeStatus.UNKNOWN
	assert_false(portal.request_game_mode(85))
	mock.next_game_mode_result = 0
	mock.clear_calls()
	assert_true(
		portal.release_game_mode(85),
		"an UNKNOWN status must keep the unanswered pid so release can still unregister it"
	)
	assert_eq(mock.calls_to("game_mode_unregister").size(), 1)

	# Case 2: portal disappears mid-retry so query_game_mode returns UNKNOWN locally.
	var dropping := _CallbackGameModeMock.new()
	portal.set_backend(dropping)
	dropping.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	assert_false(portal.request_game_mode(86))
	dropping.next_game_mode_result = -1
	dropping.on_register = func(_pid: int) -> void:
		dropping.on_register = Callable()
		dropping.emit_portal_presence(false)
	assert_false(portal.request_game_mode(86))
	dropping.next_game_mode_result = 0
	dropping.emit_portal_presence(true)
	dropping.clear_calls()
	assert_true(
		portal.release_game_mode(86),
		"portal loss during retry must keep the unanswered pid for release once portal returns"
	)
	assert_eq(dropping.calls_to("game_mode_unregister").size(), 1)

	# Case 3: NOT_REGISTERED and ACTIVE_FOR_OTHERS still clear the unanswered pid.
	for definitive_status: int in [
		Facade.GameModeStatus.NOT_REGISTERED, Facade.GameModeStatus.ACTIVE_FOR_OTHERS
	]:
		var clear_mock := DesktopServicesMockBackend.new()
		portal.set_backend(clear_mock)
		clear_mock.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
		assert_false(portal.request_game_mode(87))
		clear_mock.next_game_mode_result = -1
		clear_mock.next_game_mode_status = definitive_status
		assert_false(portal.request_game_mode(87))
		clear_mock.next_game_mode_result = 0
		clear_mock.clear_calls()
		assert_false(portal.release_game_mode(87))
		assert_eq(clear_mock.calls_to("game_mode_unregister").size(), 0)

	# Case 4: daemon exit during QueryStatus returning UNKNOWN does not restore it.
	var exiting := _CallbackGameModeMock.new()
	portal.set_backend(exiting)
	exiting.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	assert_false(portal.request_game_mode(88))
	exiting.next_game_mode_result = -1
	exiting.next_game_mode_status = Facade.GameModeStatus.UNKNOWN
	exiting.on_query = func(_pid: int) -> void:
		exiting.on_query = Callable()
		exiting.emit_game_mode_daemon_presence(false)
	assert_false(portal.request_game_mode(88))
	exiting.next_game_mode_result = 0
	exiting.clear_calls()
	assert_false(portal.release_game_mode(88))
	assert_eq(exiting.calls_to("game_mode_unregister").size(), 0)

	# Case 5: reentrant request succeeding during QueryStatus returning UNKNOWN stays disjoint.
	var overlap := _CallbackGameModeMock.new()
	portal.set_backend(overlap)
	overlap.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	assert_false(portal.request_game_mode(89))
	overlap.next_game_mode_result = -1
	overlap.next_game_mode_status = Facade.GameModeStatus.UNKNOWN
	overlap.on_query = func(pid: int) -> void:
		overlap.on_query = Callable()
		overlap.next_game_mode_result = 0
		assert_true(portal.request_game_mode(pid))
		overlap.next_game_mode_result = -1
	assert_false(portal.request_game_mode(89))
	overlap.next_game_mode_result = 0
	overlap.clear_calls()
	assert_true(portal.release_game_mode(89))
	assert_eq(overlap.calls_to("game_mode_unregister").size(), 1)
	overlap.clear_calls()
	assert_false(portal.release_game_mode(89))
	assert_eq(overlap.calls_to("game_mode_unregister").size(), 0)
