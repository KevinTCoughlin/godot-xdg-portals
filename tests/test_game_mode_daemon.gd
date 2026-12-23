# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends DesktopServicesTestCase

## GameMode holds across a gamemoded restart. The daemon, not the portal,
## holds registrations, so a new daemon instance has to be given them again.


func test_daemon_restart_takes_the_hold_again() -> void:
	assert_true(portal.request_game_mode(4242))
	mock.clear_calls()
	mock.emit_game_mode_daemon_presence(false)
	assert_eq(mock.calls.size(), 0, "the daemon going away is not probed")
	mock.emit_game_mode_daemon_presence(true)
	var registrations := mock.calls_to("game_mode_register")
	assert_eq(registrations.size(), 1, "the new gamemoded gets the registration back")
	if registrations.size() == 1:
		assert_eq(registrations[0]["args"][0], 4242, "for the pid that was held")
	assert_true(portal.request_game_mode(4242), "the hold is taken again")
	assert_eq(mock.calls_to("game_mode_register").size(), 1, "and not registered twice")
	assert_true(portal.release_game_mode(4242))
	assert_eq(mock.calls_to("game_mode_unregister").size(), 1, "the new hold is released")


func test_daemon_restart_does_not_take_a_released_hold() -> void:
	assert_true(portal.request_game_mode())
	assert_true(portal.release_game_mode())
	mock.clear_calls()
	mock.emit_game_mode_daemon_presence(false)
	mock.emit_game_mode_daemon_presence(true)
	assert_eq(mock.calls.size(), 0, "nothing was held, so nothing is registered")


func test_release_while_the_daemon_is_gone_is_local() -> void:
	assert_true(portal.request_game_mode())
	mock.clear_calls()
	mock.emit_game_mode_daemon_presence(false)
	assert_true(portal.release_game_mode(), "gamemoded already dropped the hold")
	assert_eq(mock.calls.size(), 0, "UnregisterGame would start a daemon that never had the pid")
	assert_false(portal.release_game_mode(), "the hold is gone")
	mock.emit_game_mode_daemon_presence(true)
	assert_eq(mock.calls.size(), 0, "a released hold is not registered again")


func test_request_while_the_daemon_is_gone_registers_now() -> void:
	assert_true(portal.request_game_mode())
	mock.clear_calls()
	mock.emit_game_mode_daemon_presence(false)
	assert_true(portal.request_game_mode(), "the request goes to the bus, not the stale hold")
	assert_eq(mock.calls_to("game_mode_register").size(), 1)
	mock.emit_game_mode_daemon_presence(true)
	assert_eq(mock.calls_to("game_mode_register").size(), 1, "already registered with it")


func test_rejected_retake_is_dropped_and_reported() -> void:
	assert_true(portal.request_game_mode())
	mock.emit_game_mode_daemon_presence(false)
	mock.next_game_mode_result = -1
	var errors := capture(portal, "portal_error")
	mock.emit_game_mode_daemon_presence(true)
	assert_eq(errors.size(), 1, "the lost hold is reported")
	mock.clear_calls()
	assert_false(portal.release_game_mode(), "no hold is claimed after the rejection")
	assert_eq(mock.calls.size(), 0)


func test_a_retake_error_handler_can_release_a_pid_still_waiting() -> void:
	assert_true(portal.request_game_mode(4242))
	assert_true(portal.request_game_mode(4343))
	mock.emit_game_mode_daemon_presence(false)
	mock.clear_calls()
	mock.next_game_mode_result = -1
	var releases: Array[bool] = []
	portal.portal_error.connect(
		func(_context: String, _message: String) -> void:
			releases.append(portal.release_game_mode(4343)),
		CONNECT_ONE_SHOT
	)

	mock.emit_game_mode_daemon_presence(true)

	assert_eq(releases, [true], "the error handler can cancel the remaining retake")
	var registrations := mock.calls_to("game_mode_register")
	assert_eq(registrations.size(), 1, "the released pid must not go back on the bus")
	assert_eq(registrations[0]["args"][0], 4242)
	assert_eq(mock.calls_to("game_mode_unregister").size(), 0, "no hold reached the daemon")


func test_daemon_restart_during_a_portal_gap_waits_for_the_portal() -> void:
	assert_true(portal.request_game_mode())
	mock.clear_calls()
	mock.emit_portal_presence(false)
	mock.emit_game_mode_daemon_presence(false)
	mock.emit_game_mode_daemon_presence(true)
	assert_eq(mock.calls.size(), 0, "the unowned portal name is not called")
	mock.emit_portal_presence(true)
	assert_eq(mock.calls_to("game_mode_register").size(), 1, "registered once the portal is back")


func test_exit_after_the_daemon_went_away_does_not_unregister() -> void:
	assert_true(portal.request_game_mode())
	mock.clear_calls()
	mock.emit_game_mode_daemon_presence(false)
	portal._exit_tree()
	assert_eq(mock.calls_to("game_mode_unregister").size(), 0, "gamemoded already dropped the pid")


func test_portal_restart_while_the_daemon_is_gone_waits_for_the_daemon() -> void:
	assert_true(portal.request_game_mode(4242))
	mock.emit_game_mode_daemon_presence(false)
	mock.emit_portal_presence(false)
	mock.clear_calls()
	mock.next_game_mode_result = -1
	var errors := capture(portal, "portal_error")
	mock.emit_portal_presence(true)
	assert_eq(
		mock.calls_to("game_mode_register").size(),
		0,
		"no daemon has appeared, so RegisterGame would fail or start one"
	)
	assert_eq(errors.size(), 0, "nothing was lost to report")
	mock.next_game_mode_result = 0
	mock.emit_game_mode_daemon_presence(true)
	var registrations := mock.calls_to("game_mode_register")
	assert_eq(registrations.size(), 1, "the hold goes to the daemon once it is back")
	if registrations.size() == 1:
		assert_eq(registrations[0]["args"][0], 4242, "for the pid that was held")


func test_unanswered_registration_after_daemon_restart_is_released() -> void:
	assert_true(portal.request_game_mode(4242))
	mock.emit_game_mode_daemon_presence(false)
	mock.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	mock.emit_game_mode_daemon_presence(true)
	mock.next_game_mode_result = 0
	assert_true(portal.release_game_mode(4242))
	assert_eq(mock.calls_to("game_mode_unregister").size(), 1)


func test_retake_error_handler_exiting_tree_does_not_recreate_backend() -> void:
	assert_true(portal.request_game_mode(4242))
	assert_true(portal.request_game_mode(4343))
	mock.emit_game_mode_daemon_presence(false)
	mock.clear_calls()
	mock.next_game_mode_result = -1
	portal.portal_error.connect(
		func(_context: String, _message: String) -> void: portal._exit_tree(), CONNECT_ONE_SHOT
	)
	mock.emit_game_mode_daemon_presence(true)

	assert_null(portal._backend, "exiting during GameMode retake must not recreate a backend")
	assert_eq(
		mock.calls_to("game_mode_register").size(),
		1,
		"the remaining pid must not be retried after _exit_tree"
	)


class _ErroringRetakeMock:
	extends DesktopServicesMockBackend

	func game_mode_register(pid: int) -> int:
		var result := super.game_mode_register(pid)
		emit_error("GameMode.RegisterGame", "register error for %d" % pid)
		return result


func test_swapping_or_exiting_during_retake_does_not_emit_stale_failure_error() -> void:
	var old := _ErroringRetakeMock.new()
	portal.set_backend(old)
	assert_true(portal.request_game_mode(4242))
	assert_true(portal.request_game_mode(4343))
	old.emit_game_mode_daemon_presence(false)
	old.clear_calls()

	var replacement := DesktopServicesMockBackend.new()
	var errors := capture(portal, "portal_error")
	portal.portal_error.connect(
		func(_context: String, _message: String) -> void: portal.set_backend(replacement),
		CONNECT_ONE_SHOT
	)
	old.emit_game_mode_daemon_presence(true)

	assert_eq(portal.get_backend(), replacement)
	assert_eq(
		errors.size(),
		1,
		"a backend swap during retake must not emit a second stale retake failure error"
	)
	assert_eq(old.calls_to("game_mode_register").size(), 1)

	var exiting := _ErroringRetakeMock.new()
	portal.set_backend(exiting)
	assert_true(portal.request_game_mode(4242))
	exiting.emit_game_mode_daemon_presence(false)
	errors.clear()
	portal.portal_error.connect(
		func(_context: String, _message: String) -> void: portal._exit_tree(), CONNECT_ONE_SHOT
	)
	exiting.emit_game_mode_daemon_presence(true)

	assert_null(portal._backend)
	assert_eq(
		errors.size(),
		1,
		"exiting the tree during retake must not emit a stale retake failure error"
	)
