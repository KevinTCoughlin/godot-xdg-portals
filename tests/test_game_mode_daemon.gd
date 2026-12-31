# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends DesktopServicesTestCase

## GameMode holds across a gamemoded restart. The daemon, not the portal,
## holds registrations, so a new daemon instance has to be given them again.

const Facade := DesktopServicesTestCase.FACADE_SCRIPT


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


class _PresenceChangingRegisterMock:
	extends DesktopServicesMockBackend

	var on_register: Callable = Callable()
	var on_unregister: Callable = Callable()
	var on_query: Callable = Callable()

	func game_mode_register(pid: int) -> int:
		var result := super.game_mode_register(pid)
		if on_register.is_valid():
			on_register.call(pid)
		return result

	func game_mode_unregister(pid: int) -> int:
		var result := super.game_mode_unregister(pid)
		if on_unregister.is_valid():
			on_unregister.call(pid)
		return result

	func game_mode_query_status(pid: int) -> int:
		var status := super.game_mode_query_status(pid)
		if on_query.is_valid():
			on_query.call(pid)
		return status


func test_daemon_loss_or_restart_during_register_does_not_record_stale_hold() -> void:
	# Case 1: daemon exits while RegisterGame returns 0.
	var exiting := _PresenceChangingRegisterMock.new()
	exiting.on_register = func(_pid: int) -> void: exiting.emit_game_mode_daemon_presence(false)
	portal.set_backend(exiting)
	assert_false(
		portal.request_game_mode(4242),
		"a registration on a daemon that vanished mid-call must not report success"
	)
	exiting.clear_calls()
	assert_false(
		portal.release_game_mode(4242),
		"a hold dropped with the daemon must not be recorded as active"
	)
	assert_eq(exiting.calls_to("game_mode_unregister").size(), 0)

	# Case 2: daemon exits while RegisterGame returns GAME_MODE_UNANSWERED.
	var unanswered := _PresenceChangingRegisterMock.new()
	unanswered.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	unanswered.on_register = func(_pid: int) -> void:
		unanswered.emit_game_mode_daemon_presence(false)
	portal.set_backend(unanswered)
	assert_false(portal.request_game_mode(4343))
	unanswered.next_game_mode_result = 0
	unanswered.clear_calls()
	assert_false(
		portal.release_game_mode(4343),
		"an unanswered registration on a vanished daemon must not survive daemon exit"
	)
	assert_eq(unanswered.calls_to("game_mode_unregister").size(), 0)

	# Case 3: full daemon restart (false then true) while RegisterGame returns 0.
	var restarting := _PresenceChangingRegisterMock.new()
	restarting.on_register = func(_pid: int) -> void:
		restarting.emit_game_mode_daemon_presence(false)
		restarting.emit_game_mode_daemon_presence(true)
	portal.set_backend(restarting)
	assert_false(
		portal.request_game_mode(4444),
		"a registration belonging to the pre-restart daemon must not report success"
	)
	restarting.clear_calls()
	assert_false(
		portal.release_game_mode(4444), "the new daemon must not inherit a pre-restart registration"
	)
	assert_eq(restarting.calls_to("game_mode_unregister").size(), 0)

	# Case 4: daemon exits during duplicate-claim query after an unanswered call.
	var query_exit := _PresenceChangingRegisterMock.new()
	query_exit.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	portal.set_backend(query_exit)
	assert_false(portal.request_game_mode(4545))
	query_exit.next_game_mode_result = -1
	query_exit.next_game_mode_status = (
		DesktopServicesTestCase.FACADE_SCRIPT.GameModeStatus.REGISTERED
	)
	query_exit.on_query = func(_pid: int) -> void: query_exit.emit_game_mode_daemon_presence(false)
	assert_false(
		portal.request_game_mode(4545),
		"a duplicate claim on a daemon that vanished during query must not succeed"
	)
	query_exit.clear_calls()
	assert_false(portal.release_game_mode(4545))
	assert_eq(query_exit.calls_to("game_mode_unregister").size(), 0)


func test_portal_loss_during_retake_keeps_lost_hold_and_skips_stale_error() -> void:
	var dropping := _PresenceChangingRegisterMock.new()
	portal.set_backend(dropping)
	assert_true(portal.request_game_mode(4242))
	assert_true(portal.request_game_mode(4343))
	dropping.emit_game_mode_daemon_presence(false)
	dropping.clear_calls()

	var errors := capture(portal, "portal_error")
	dropping.next_game_mode_result = -1
	dropping.on_register = func(pid: int) -> void:
		if pid == 4242:
			dropping.emit_portal_presence(false)
	dropping.emit_game_mode_daemon_presence(true)

	assert_eq(
		errors.size(),
		0,
		"portal disappearance during retake must not emit a stale retake failure error"
	)
	dropping.on_register = Callable()
	dropping.next_game_mode_result = 0
	dropping.clear_calls()
	dropping.emit_portal_presence(true)

	var retaken: Array = dropping.calls_to("game_mode_register").map(
		func(call: Dictionary) -> int: return call["args"][0]
	)
	retaken.sort()
	assert_eq(retaken, [4242, 4343], "both lost holds must be retaken once the portal returns")
	assert_true(portal.release_game_mode(4242))
	assert_true(portal.release_game_mode(4343))


func test_daemon_restart_during_failed_unregister_does_not_restore_hold() -> void:
	var restarting := _PresenceChangingRegisterMock.new()
	portal.set_backend(restarting)
	assert_true(portal.request_game_mode(4646))

	restarting.next_game_mode_result = -1
	restarting.on_unregister = func(_pid: int) -> void:
		restarting.emit_game_mode_daemon_presence(false)
		restarting.emit_game_mode_daemon_presence(true)

	assert_false(
		portal.release_game_mode(4646),
		"a failed unregister across a daemon restart must return false"
	)

	restarting.on_unregister = Callable()
	restarting.next_game_mode_result = 0
	restarting.clear_calls()
	assert_false(
		portal.release_game_mode(4646),
		"the new daemon must not inherit a hold restored after a pre-restart unregister failed"
	)
	assert_eq(restarting.calls_to("game_mode_unregister").size(), 0)
	assert_true(portal.request_game_mode(4646))
	assert_eq(
		restarting.calls_to("game_mode_register").size(),
		1,
		"a request after the restart must register with the new daemon"
	)


func test_daemon_restart_during_failed_unanswered_unregister_does_not_restore() -> void:
	var restarting := _PresenceChangingRegisterMock.new()
	restarting.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	portal.set_backend(restarting)
	assert_false(portal.request_game_mode(4747))

	restarting.next_game_mode_result = -1
	restarting.on_unregister = func(_pid: int) -> void:
		restarting.emit_game_mode_daemon_presence(false)
		restarting.emit_game_mode_daemon_presence(true)

	assert_false(portal.release_game_mode(4747))
	restarting.on_unregister = Callable()
	restarting.next_game_mode_result = 0
	restarting.clear_calls()
	assert_false(
		portal.release_game_mode(4747),
		"a pre-restart failed unanswered unregister must not be restored on the new daemon"
	)
	assert_eq(restarting.calls_to("game_mode_unregister").size(), 0)


func test_daemon_restart_during_retake_skips_stale_error() -> void:
	var restarting := _PresenceChangingRegisterMock.new()
	portal.set_backend(restarting)
	assert_true(portal.request_game_mode(4848))
	assert_true(portal.request_game_mode(4949))
	restarting.emit_game_mode_daemon_presence(false)
	restarting.clear_calls()

	var errors := capture(portal, "portal_error")
	var restarted := [false]
	restarting.on_register = func(pid: int) -> void:
		if pid == 4848 and not restarted[0]:
			restarted[0] = true
			restarting.emit_game_mode_daemon_presence(false)
			restarting.emit_game_mode_daemon_presence(true)

	restarting.emit_game_mode_daemon_presence(true)

	assert_true(restarted[0], "precondition: daemon restarted mid-retake")
	assert_eq(
		errors.size(),
		0,
		"a daemon restart (false then true) during retake must not emit a stale retake error"
	)


func test_daemon_loss_or_restart_during_retake_keeps_lost_hold() -> void:
	# Case 1: daemon restarts (false then true) while RegisterGame runs during retake.
	var restarting := _PresenceChangingRegisterMock.new()
	portal.set_backend(restarting)
	assert_true(portal.request_game_mode(4848))
	assert_true(portal.request_game_mode(4949))
	restarting.emit_game_mode_daemon_presence(false)
	restarting.clear_calls()

	var errors := capture(portal, "portal_error")
	var restarted := [false]
	restarting.on_register = func(pid: int) -> void:
		if pid == 4848 and not restarted[0]:
			restarted[0] = true
			restarting.emit_game_mode_daemon_presence(false)
			restarting.emit_game_mode_daemon_presence(true)

	restarting.emit_game_mode_daemon_presence(true)

	assert_true(restarted[0], "precondition: daemon restarted mid-retake")
	assert_eq(errors.size(), 0, "no stale retake error on daemon restart")
	restarting.clear_calls()
	assert_true(portal.release_game_mode(4848), "4848 must be retaken after daemon restart")
	assert_true(portal.release_game_mode(4949), "4949 must be retaken after daemon restart")
	assert_eq(restarting.calls_to("game_mode_unregister").size(), 2)

	# Case 2: daemon disappears mid-retake and returns later.
	var dropping := _PresenceChangingRegisterMock.new()
	portal.set_backend(dropping)
	assert_true(portal.request_game_mode(5151))
	assert_true(portal.request_game_mode(5252))
	dropping.emit_game_mode_daemon_presence(false)
	dropping.clear_calls()

	errors.clear()
	dropping.next_game_mode_result = -1
	dropping.on_register = func(pid: int) -> void:
		if pid == 5151:
			dropping.on_register = Callable()
			dropping.emit_game_mode_daemon_presence(false)
	dropping.emit_game_mode_daemon_presence(true)

	assert_eq(errors.size(), 0, "no stale retake error when daemon disappears mid-retake")
	dropping.next_game_mode_result = 0
	dropping.clear_calls()
	dropping.emit_game_mode_daemon_presence(true)

	var retaken: Array = dropping.calls_to("game_mode_register").map(
		func(call: Dictionary) -> int: return call["args"][0]
	)
	retaken.sort()
	assert_eq(retaken, [5151, 5252], "both lost holds must be retaken once the daemon returns")
	assert_true(portal.release_game_mode(5151))
	assert_true(portal.release_game_mode(5252))

	# Case 3: daemon restarts while RegisterGame returns GAME_MODE_UNANSWERED during retake.
	var unanswered := _PresenceChangingRegisterMock.new()
	portal.set_backend(unanswered)
	assert_true(portal.request_game_mode(5353))
	unanswered.emit_game_mode_daemon_presence(false)
	unanswered.clear_calls()

	errors.clear()
	restarted[0] = false
	unanswered.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	unanswered.on_register = func(pid: int) -> void:
		if pid == 5353 and not restarted[0]:
			restarted[0] = true
			unanswered.next_game_mode_result = 0
			unanswered.emit_game_mode_daemon_presence(false)
			unanswered.emit_game_mode_daemon_presence(true)
	unanswered.emit_game_mode_daemon_presence(true)

	assert_true(restarted[0], "precondition: daemon restarted mid-unanswered retake")
	assert_eq(errors.size(), 0, "no stale retake error on unanswered daemon restart")
	unanswered.clear_calls()
	assert_true(portal.release_game_mode(5353), "5353 must be retaken on the new daemon")
	assert_eq(unanswered.calls_to("game_mode_unregister").size(), 1)
	assert_false(portal.release_game_mode(5353))


func test_failed_release_does_not_shadow_reentrant_unanswered_request() -> void:
	var reentrant := _PresenceChangingRegisterMock.new()
	portal.set_backend(reentrant)
	assert_true(portal.request_game_mode(82))

	reentrant.next_game_mode_result = -1
	reentrant.on_unregister = func(pid: int) -> void:
		reentrant.on_unregister = Callable()
		reentrant.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
		assert_false(portal.request_game_mode(pid))
		reentrant.next_game_mode_result = -1

	assert_false(portal.release_game_mode(82), "failed unregister returns false")

	# The reentrant request left pid 82 unanswered, not actively held:
	# a follow-up request must hit the bus rather than return true locally,
	# and a single successful release must clear all tracking for pid 82.
	reentrant.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	reentrant.clear_calls()
	assert_false(
		portal.request_game_mode(82),
		"must not shadow the reentrant unanswered request with a restored hold"
	)
	assert_eq(reentrant.calls_to("game_mode_register").size(), 1)
	reentrant.next_game_mode_result = 0
	reentrant.clear_calls()
	assert_true(portal.release_game_mode(82), "single release clears the unanswered request")
	assert_eq(reentrant.calls_to("game_mode_unregister").size(), 1)
	reentrant.clear_calls()
	assert_false(
		portal.release_game_mode(82),
		"must not keep a phantom hold in _game_mode_pids after releasing the unanswered request"
	)
	assert_eq(reentrant.calls_to("game_mode_unregister").size(), 0)


func test_reentrant_unanswered_does_not_overlap_with_active_hold() -> void:
	# Case 1: reentrant request_game_mode succeeds while outer call returns UNANSWERED.
	var overlap := _PresenceChangingRegisterMock.new()
	portal.set_backend(overlap)
	var entered := [false]
	overlap.on_register = func(pid: int) -> void:
		if not entered[0]:
			entered[0] = true
			overlap.next_game_mode_result = 0
			assert_true(portal.request_game_mode(pid))
			overlap.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	overlap.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	assert_false(portal.request_game_mode(83))
	overlap.on_register = Callable()
	overlap.next_game_mode_result = 0
	overlap.clear_calls()
	assert_true(portal.release_game_mode(83), "single release clears the active hold")
	assert_eq(overlap.calls_to("game_mode_unregister").size(), 1)
	overlap.clear_calls()
	assert_false(
		portal.release_game_mode(83),
		"unanswered tracking must not leave a phantom hold in _game_mode_pids"
	)
	assert_eq(overlap.calls_to("game_mode_unregister").size(), 0)

	# Case 2: duplicate-claim query reentrantly records UNANSWERED before outer claims hold.
	var query_reentrant := _PresenceChangingRegisterMock.new()
	portal.set_backend(query_reentrant)
	query_reentrant.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	assert_false(portal.request_game_mode(84))
	query_reentrant.next_game_mode_result = -1
	query_reentrant.next_game_mode_status = (
		DesktopServicesTestCase.FACADE_SCRIPT.GameModeStatus.REGISTERED
	)
	query_reentrant.on_query = func(pid: int) -> void:
		query_reentrant.on_query = Callable()
		query_reentrant.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
		assert_false(portal.request_game_mode(pid))
		query_reentrant.next_game_mode_result = -1
	assert_true(portal.request_game_mode(84))
	query_reentrant.next_game_mode_result = 0
	query_reentrant.clear_calls()
	assert_true(portal.release_game_mode(84), "single release clears the claimed hold")
	assert_eq(query_reentrant.calls_to("game_mode_unregister").size(), 1)
	query_reentrant.clear_calls()
	assert_false(
		portal.release_game_mode(84),
		"claimed hold must clear unanswered tracking so release does not leave a phantom hold"
	)
	assert_eq(query_reentrant.calls_to("game_mode_unregister").size(), 0)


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
	var dropping := _PresenceChangingRegisterMock.new()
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
	var exiting := _PresenceChangingRegisterMock.new()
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
	var overlap := _PresenceChangingRegisterMock.new()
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


func test_portal_restart_during_retake_keeps_hold_and_skips_stale_error() -> void:
	# Case 1: portal restarts (false then true) while RegisterGame returns -1.
	var restarting := _PresenceChangingRegisterMock.new()
	portal.set_backend(restarting)
	assert_true(portal.request_game_mode(4242))
	assert_true(portal.request_game_mode(4343))
	restarting.emit_game_mode_daemon_presence(false)
	restarting.clear_calls()

	var errors := capture(portal, "portal_error")
	var restarted := [false]
	restarting.on_register = func(pid: int) -> void:
		if pid == 4242 and not restarted[0]:
			restarted[0] = true
			restarting.next_game_mode_result = 0
			restarting.emit_portal_presence(false)
			restarting.emit_portal_presence(true)
	restarting.next_game_mode_result = -1
	restarting.emit_game_mode_daemon_presence(true)

	assert_true(restarted[0], "precondition: portal restarted mid-retake")
	assert_eq(errors.size(), 0, "portal restart during retake must not emit a stale error")
	restarting.clear_calls()
	assert_true(portal.release_game_mode(4242), "4242 must be retaken after portal restart")
	assert_true(portal.release_game_mode(4343), "4343 must be retaken after portal restart")
	assert_eq(restarting.calls_to("game_mode_unregister").size(), 2)

	# Case 2: gapless portal replacement (true only) while RegisterGame returns -1.
	var gapless := _PresenceChangingRegisterMock.new()
	portal.set_backend(gapless)
	assert_true(portal.request_game_mode(4444))
	assert_true(portal.request_game_mode(4545))
	gapless.emit_game_mode_daemon_presence(false)
	gapless.clear_calls()

	errors.clear()
	restarted[0] = false
	gapless.on_register = func(pid: int) -> void:
		if pid == 4444 and not restarted[0]:
			restarted[0] = true
			gapless.next_game_mode_result = 0
			gapless.emit_portal_presence(true)
	gapless.next_game_mode_result = -1
	gapless.emit_game_mode_daemon_presence(true)

	assert_true(restarted[0], "precondition: portal replaced mid-retake")
	assert_eq(errors.size(), 0, "gapless portal replacement must not emit a stale error")
	gapless.clear_calls()
	assert_true(portal.release_game_mode(4444), "4444 must be retaken after replacement")
	assert_true(portal.release_game_mode(4545), "4545 must be retaken after replacement")
	assert_eq(gapless.calls_to("game_mode_unregister").size(), 2)

	# Case 3: portal restarts without GAME_MODE capability -> hold stays lost, no error.
	var degraded := _PresenceChangingRegisterMock.new()
	portal.set_backend(degraded)
	assert_true(portal.request_game_mode(4646))
	degraded.emit_game_mode_daemon_presence(false)
	degraded.clear_calls()

	errors.clear()
	degraded.next_game_mode_result = -1
	degraded.on_register = func(_pid: int) -> void:
		degraded.on_register = Callable()
		degraded.capabilities[Facade.Capability.GAME_MODE] = false
		degraded.emit_portal_presence(false)
		degraded.emit_portal_presence(true)
	degraded.emit_game_mode_daemon_presence(true)

	assert_eq(errors.size(), 0)
	degraded.capabilities[Facade.Capability.GAME_MODE] = true
	degraded.next_game_mode_result = 0
	degraded.clear_calls()
	degraded.emit_portal_presence(true)
	assert_eq(degraded.calls_to("game_mode_register").size(), 1)
	assert_true(portal.release_game_mode(4646))

	# Case 4: portal restarts while RegisterGame returns GAME_MODE_UNANSWERED.
	var unanswered := _PresenceChangingRegisterMock.new()
	portal.set_backend(unanswered)
	assert_true(portal.request_game_mode(4747))
	unanswered.emit_game_mode_daemon_presence(false)
	unanswered.clear_calls()

	errors.clear()
	unanswered.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	unanswered.on_register = func(_pid: int) -> void:
		unanswered.on_register = Callable()
		unanswered.emit_portal_presence(false)
		unanswered.emit_portal_presence(true)
	unanswered.emit_game_mode_daemon_presence(true)

	assert_eq(errors.size(), 0)
	unanswered.next_game_mode_result = 0
	unanswered.clear_calls()
	assert_true(portal.release_game_mode(4747))
	assert_eq(unanswered.calls_to("game_mode_unregister").size(), 1)
	assert_false(portal.release_game_mode(4747))


func test_failed_release_while_daemon_signal_is_pending_keeps_hold() -> void:
	# RegisterGame can D-Bus-activate gamemoded before the deferred
	# game_mode_daemon_presence_changed(true) signal arrives.
	mock.emit_game_mode_daemon_presence(false)
	assert_true(portal.request_game_mode(5050))
	mock.next_game_mode_result = -1
	mock.clear_calls()
	assert_false(portal.release_game_mode(5050), "failed unregister returns false")
	assert_eq(mock.calls_to("game_mode_unregister").size(), 1)
	mock.next_game_mode_result = 0
	assert_true(
		portal.release_game_mode(5050),
		"a hold registered before the daemon signal must stay tracked after failed unregister"
	)
	assert_eq(mock.calls_to("game_mode_unregister").size(), 2)

	# Same window for an unanswered registration followed by a failed unregister.
	mock.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	assert_false(portal.request_game_mode(5051))
	mock.next_game_mode_result = -1
	mock.clear_calls()
	assert_false(portal.release_game_mode(5051), "failed unanswered unregister returns false")
	assert_eq(mock.calls_to("game_mode_unregister").size(), 1)
	mock.next_game_mode_result = 0
	assert_true(
		portal.release_game_mode(5051),
		"an unanswered pid registered before the daemon signal must stay tracked for retry"
	)
	assert_eq(mock.calls_to("game_mode_unregister").size(), 2)

	# Same window when retrying an unanswered registration gets -1 and UNKNOWN status.
	mock.next_game_mode_result = DesktopServicesBackend.GAME_MODE_UNANSWERED
	assert_false(portal.request_game_mode(5052))
	mock.next_game_mode_result = -1
	mock.next_game_mode_status = Facade.GameModeStatus.UNKNOWN
	assert_false(portal.request_game_mode(5052))
	mock.next_game_mode_result = 0
	mock.clear_calls()
	assert_true(
		portal.release_game_mode(5052),
		"an UNKNOWN retry before the daemon signal must keep the unanswered pid"
	)
	assert_eq(mock.calls_to("game_mode_unregister").size(), 1)


func test_retake_does_not_resurrect_hold_released_during_restart() -> void:
	# Case 1: daemon restarts while RegisterGame runs, and the caller re-acquires
	# then explicitly releases the pid before the outer call returns -1.
	var restarting := _PresenceChangingRegisterMock.new()
	portal.set_backend(restarting)
	assert_true(portal.request_game_mode(5454))
	restarting.emit_game_mode_daemon_presence(false)
	restarting.clear_calls()

	var triggered := [false]
	var errors := capture(portal, "portal_error")
	restarting.next_game_mode_result = -1
	restarting.on_register = func(pid: int) -> void:
		if pid == 5454 and not triggered[0]:
			triggered[0] = true
			restarting.emit_game_mode_daemon_presence(false)
			restarting.emit_game_mode_daemon_presence(true)
			restarting.next_game_mode_result = 0
			assert_true(portal.request_game_mode(pid))
			assert_true(portal.release_game_mode(pid))
			restarting.next_game_mode_result = -1

	restarting.emit_game_mode_daemon_presence(true)

	assert_true(triggered[0], "precondition: daemon restarted and pid was released mid-retake")
	assert_eq(
		restarting.calls_to("game_mode_register").size(),
		2,
		"outer retake must not re-register a hold released after a daemon restart"
	)
	assert_eq(errors.size(), 0, "outer retake must not emit a failure error for a released hold")
	restarting.next_game_mode_result = 0
	restarting.clear_calls()
	assert_false(
		portal.release_game_mode(5454),
		"a hold released after a daemon restart must not be resurrected by the outer retake"
	)
	assert_eq(restarting.calls_to("game_mode_unregister").size(), 0)
	restarting.emit_game_mode_daemon_presence(false)
	restarting.emit_game_mode_daemon_presence(true)
	assert_eq(
		restarting.calls_to("game_mode_register").size(),
		0,
		"a released hold must not be re-registered on a subsequent daemon restart"
	)

	# Case 2: same window with a portal restart instead of a daemon restart.
	var portal_restart := _PresenceChangingRegisterMock.new()
	portal.set_backend(portal_restart)
	assert_true(portal.request_game_mode(5555))
	portal_restart.emit_game_mode_daemon_presence(false)
	portal_restart.clear_calls()

	triggered[0] = false
	errors.clear()
	portal_restart.next_game_mode_result = -1
	portal_restart.on_register = func(pid: int) -> void:
		if pid == 5555 and not triggered[0]:
			triggered[0] = true
			portal_restart.emit_portal_presence(false)
			portal_restart.emit_portal_presence(true)
			portal_restart.next_game_mode_result = 0
			assert_true(portal.request_game_mode(pid))
			assert_true(portal.release_game_mode(pid))
			portal_restart.next_game_mode_result = -1

	portal_restart.emit_game_mode_daemon_presence(true)

	assert_true(triggered[0], "precondition: portal restarted and pid was released mid-retake")
	assert_eq(
		portal_restart.calls_to("game_mode_register").size(),
		2,
		"outer retake must not re-register a hold released after a portal restart"
	)
	assert_eq(errors.size(), 0, "outer retake must not emit a failure error for a released hold")
	portal_restart.next_game_mode_result = 0
	portal_restart.clear_calls()
	assert_false(
		portal.release_game_mode(5555),
		"a hold released after a portal restart must not be resurrected by the outer retake"
	)
	assert_eq(portal_restart.calls_to("game_mode_unregister").size(), 0)

	# Case 3: releasing during a non-restarting failed retake skips the stale error.
	var plain := _PresenceChangingRegisterMock.new()
	portal.set_backend(plain)
	assert_true(portal.request_game_mode(5656))
	plain.emit_game_mode_daemon_presence(false)
	plain.clear_calls()
	errors.clear()
	plain.next_game_mode_result = -1
	plain.on_register = func(pid: int) -> void:
		plain.on_register = Callable()
		plain.next_game_mode_result = 0
		assert_true(portal.request_game_mode(pid))
		assert_true(portal.release_game_mode(pid))
		plain.next_game_mode_result = -1

	plain.emit_game_mode_daemon_presence(true)

	assert_eq(
		errors.size(),
		0,
		"a hold explicitly released during retake must not emit a retake failure error"
	)
