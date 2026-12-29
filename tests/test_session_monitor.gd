# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends DesktopServicesTestCase

## Session monitoring: org.freedesktop.portal.Inhibit.CreateMonitor,
## StateChanged, QueryEndResponse and org.freedesktop.portal.Session.

const Facade := DesktopServicesTestCase.FACADE_SCRIPT
const SESSION := "/org/freedesktop/portal/desktop/session/mock/session_1"


## Starts a monitor and answers its request, as a portal that grants it would.
## Returns the request handle.
func _start_monitor(session: String = SESSION) -> String:
	assert_true(portal.start_session_monitor(), "the monitor starts")
	var request := _last_handle()
	mock.complete_request(request, Facade.Response.SUCCESS, {"session_handle": session})
	return request


func _last_handle() -> String:
	return "%s%d" % [mock.next_handle_prefix, mock.calls_to("create_inhibit_monitor").size()]


func test_start_forwards_the_parent_window() -> void:
	assert_true(portal.start_session_monitor("wayland:abc"))
	var calls := mock.calls_to("create_inhibit_monitor")
	assert_eq(calls.size(), 1)
	assert_eq(calls[0]["args"][0], "wayland:abc", "the parent window is forwarded verbatim")
	assert_false(portal.is_session_monitor_active(), "not active until the portal answers")


func test_success_activates_the_monitor_without_a_request_completed() -> void:
	var changes := capture(portal, "session_monitor_changed")
	var completions := capture(portal, "request_completed")
	_start_monitor()
	assert_true(portal.is_session_monitor_active())
	assert_eq(changes, [[true]], "activation is announced once")
	assert_eq(completions.size(), 0, "the monitor's own request is not a public request")


func test_start_is_idempotent_during_create_and_while_pending_or_active() -> void:
	assert_true(portal.start_session_monitor())
	assert_true(portal.start_session_monitor(), "pending: still true")
	mock.complete_request(_last_handle(), Facade.Response.SUCCESS, {"session_handle": SESSION})
	assert_true(portal.start_session_monitor(), "active: still true")
	assert_eq(mock.calls_to("create_inhibit_monitor").size(), 1, "one request in all")
	_check_start_during_create_call()


func _check_start_during_create_call() -> void:
	var backend := _ErroringCreateMonitorMock.new()
	portal.set_backend(backend)
	portal.portal_error.connect(
		func(_context: String, _message: String) -> void:
			if backend.calls_to("create_inhibit_monitor").size() == 1:
				assert_true(portal.start_session_monitor(), "a start is already in progress"),
		CONNECT_ONE_SHOT
	)
	assert_true(portal.start_session_monitor(), "the original start still succeeds")
	assert_eq(backend.calls_to("create_inhibit_monitor").size(), 1, "only one request is sent")
	backend.complete_request(
		"%s1" % backend.next_handle_prefix, Facade.Response.SUCCESS, {"session_handle": SESSION}
	)
	assert_true(portal.is_session_monitor_active(), "the original request activates the monitor")


func test_start_needs_the_inhibit_capability() -> void:
	mock.capabilities[Facade.Capability.INHIBIT] = false
	portal.refresh_capabilities()
	assert_false(portal.start_session_monitor())
	assert_eq(mock.calls.size(), 0, "nothing reaches the backend")


func test_start_needs_inhibit_version_two() -> void:
	mock.interface_versions[Facade.Capability.INHIBIT] = 1
	portal.refresh_capabilities()
	assert_false(portal.start_session_monitor(), "CreateMonitor is new in version 2")
	assert_eq(mock.calls_to("create_inhibit_monitor").size(), 0)


func test_start_reports_a_call_that_could_not_start() -> void:
	mock.next_request_succeeds = false
	assert_false(portal.start_session_monitor())
	mock.next_request_succeeds = true
	assert_true(portal.start_session_monitor(), "nothing is pending, so a retry asks again")
	assert_eq(mock.calls_to("create_inhibit_monitor").size(), 2)


func test_state_is_unknown_until_reported() -> void:
	assert_null(portal.is_screensaver_active(), "no monitor")
	assert_eq(portal.get_session_state(), Facade.SessionState.UNKNOWN)
	_start_monitor()
	assert_null(portal.is_screensaver_active(), "active, but the portal has not said")
	assert_eq(portal.get_session_state(), Facade.SessionState.UNKNOWN)


func test_screensaver_changes_are_reported_once_each() -> void:
	var changes := capture(portal, "screensaver_changed")
	_start_monitor()
	mock.emit_inhibit_state(SESSION, false, 1)
	mock.emit_inhibit_state(SESSION, true, 1)
	mock.emit_inhibit_state(SESSION, true, 1)
	assert_eq(changes, [[false], [true]], "the first answer and the change, not the repeat")
	assert_eq(portal.is_screensaver_active(), true)


func test_an_absent_screensaver_key_keeps_the_last_value() -> void:
	_start_monitor()
	mock.emit_inhibit_state(SESSION, true, 1)
	mock.emit_inhibit_state(SESSION, null, 2)
	assert_eq(portal.is_screensaver_active(), true, "absent is not false")


func test_session_state_changes_are_reported() -> void:
	var states := capture(portal, "session_state_changed")
	_start_monitor()
	mock.emit_inhibit_state(SESSION, false, 1)
	mock.emit_inhibit_state(SESSION, false, 1)
	mock.emit_inhibit_state(SESSION, false, 3)
	assert_eq(states, [[Facade.SessionState.RUNNING], [Facade.SessionState.ENDING]])
	assert_eq(portal.get_session_state(), Facade.SessionState.ENDING)


func test_unknown_session_state_codes_are_ignored() -> void:
	var states := capture(portal, "session_state_changed")
	_start_monitor()
	mock.emit_inhibit_state(SESSION, false, 1)
	mock.emit_inhibit_state(SESSION, false, 0)
	mock.emit_inhibit_state(SESSION, false, 7)
	assert_eq(states.size(), 1, "absent and undocumented codes change nothing")
	assert_eq(portal.get_session_state(), Facade.SessionState.RUNNING)


func test_query_end_is_acknowledged_after_handlers_run() -> void:
	_start_monitor()
	var handler := func(state: int) -> void:
		if state == Facade.SessionState.QUERY_END:
			portal.inhibit(Facade.InhibitFlags.LOGOUT, "Unsaved game")
	portal.session_state_changed.connect(handler)
	mock.clear_calls()
	mock.emit_inhibit_state(SESSION, false, 2)
	var methods: Array = mock.calls.map(func(call: Dictionary) -> String: return call["method"])
	assert_eq(
		methods,
		["inhibit", "inhibit_query_end_response"],
		"the handler's inhibition is asked for before the query is answered"
	)
	assert_eq(mock.calls_to("inhibit_query_end_response")[0]["args"][0], SESSION)


func test_every_query_end_is_acknowledged() -> void:
	_start_monitor()
	mock.emit_inhibit_state(SESSION, false, 2)
	mock.emit_inhibit_state(SESSION, false, 2)
	assert_eq(mock.calls_to("inhibit_query_end_response").size(), 2)


func test_query_end_is_not_acknowledged_for_a_monitor_stopped_by_a_handler() -> void:
	_start_monitor()
	portal.session_state_changed.connect(func(_state: int) -> void: portal.stop_session_monitor())
	mock.emit_inhibit_state(SESSION, false, 2)
	assert_eq(mock.calls_to("inhibit_query_end_response").size(), 0, "the session is gone")
	assert_eq(mock.calls_to("close_session").size(), 1, "it was closed instead")


func test_other_sessions_are_ignored() -> void:
	var changes := capture(portal, "screensaver_changed")
	_start_monitor()
	mock.emit_inhibit_state("/org/freedesktop/portal/desktop/session/other/s", true, 2)
	assert_eq(changes.size(), 0)
	assert_eq(mock.calls_to("inhibit_query_end_response").size(), 0)


func test_state_that_overtakes_the_response_is_applied() -> void:
	var changes := capture(portal, "screensaver_changed")
	assert_true(portal.start_session_monitor())
	mock.emit_inhibit_state(SESSION, true, 1)
	mock.emit_inhibit_state("/org/freedesktop/portal/desktop/session/other/s", false, 3)
	assert_eq(changes.size(), 0, "held until the session is known")
	mock.complete_request(_last_handle(), Facade.Response.SUCCESS, {"session_handle": SESSION})
	assert_eq(changes, [[true]], "applied once the Response names the session")
	assert_eq(portal.get_session_state(), Facade.SessionState.RUNNING, "and not the other's")


func test_stop_closes_the_session_and_forgets_its_state() -> void:
	var changes := capture(portal, "session_monitor_changed")
	_start_monitor()
	mock.emit_inhibit_state(SESSION, true, 1)
	assert_true(portal.stop_session_monitor())
	assert_eq(mock.calls_to("close_session")[0]["args"][0], SESSION)
	assert_false(portal.is_session_monitor_active())
	assert_null(portal.is_screensaver_active())
	assert_eq(portal.get_session_state(), Facade.SessionState.UNKNOWN)
	assert_eq(changes, [[true], [false]])


func test_stop_without_a_monitor_reports_nothing_stopped() -> void:
	assert_false(portal.stop_session_monitor())
	assert_eq(mock.calls_to("close_session").size(), 0)


func test_stop_reports_a_refused_close() -> void:
	_start_monitor()
	mock.next_close_session_succeeds = false
	assert_false(portal.stop_session_monitor())
	assert_false(portal.is_session_monitor_active(), "nothing more is reported regardless")


func test_a_session_created_after_stop_is_closed_on_arrival() -> void:
	var changes := capture(portal, "session_monitor_changed")
	var completions := capture(portal, "request_completed")
	assert_true(portal.start_session_monitor())
	var request := _last_handle()
	assert_true(portal.stop_session_monitor(), "a pending monitor is stopped")
	mock.complete_request(request, Facade.Response.SUCCESS, {"session_handle": SESSION})
	assert_eq(mock.calls_to("close_session")[0]["args"][0], SESSION)
	assert_false(portal.is_session_monitor_active())
	assert_eq(changes.size(), 0, "it never became active")
	assert_eq(completions.size(), 0)


func test_portal_closing_the_session_ends_the_monitor() -> void:
	var errors := capture(portal, "portal_error")
	_start_monitor()
	mock.emit_session_closed(SESSION)
	assert_false(portal.is_session_monitor_active())
	assert_eq(errors.size(), 1, "the closure is reported")
	mock.emit_portal_presence(false)
	mock.emit_portal_presence(true)
	assert_eq(mock.calls_to("create_inhibit_monitor").size(), 1, "a refused monitor is not retried")


func test_closing_another_session_changes_nothing() -> void:
	_start_monitor()
	mock.emit_session_closed("/org/freedesktop/portal/desktop/session/other/s")
	assert_true(portal.is_session_monitor_active())


func test_portal_going_away_ends_the_monitor() -> void:
	var changes := capture(portal, "session_monitor_changed")
	_start_monitor()
	mock.emit_inhibit_state(SESSION, true, 1)
	mock.emit_portal_presence(false)
	assert_false(portal.is_session_monitor_active(), "the session died with the portal")
	assert_null(portal.is_screensaver_active(), "its state is unknown again")
	assert_eq(changes, [[true], [false]])
	assert_true(portal.start_session_monitor() == false, "no capability while the portal is gone")
	assert_eq(mock.calls_to("create_inhibit_monitor").size(), 1, "and nothing is asked of it")


func test_monitor_is_started_again_with_a_new_portal() -> void:
	_start_monitor()
	mock.emit_portal_presence(false)
	mock.emit_portal_presence(true)
	assert_eq(mock.calls_to("create_inhibit_monitor").size(), 2, "asked of the new instance")
	var second := _last_handle()
	mock.complete_request(second, Facade.Response.SUCCESS, {"session_handle": SESSION + "_2"})
	assert_true(portal.is_session_monitor_active())


func test_replacement_without_a_gap_restarts_the_monitor() -> void:
	var changes := capture(portal, "session_monitor_changed")
	_start_monitor()
	mock.emit_portal_presence(true)
	assert_eq(changes, [[true], [false]], "the old instance's session is reported gone")
	assert_eq(mock.calls_to("create_inhibit_monitor").size(), 2)
	mock.complete_request(
		_last_handle(), Facade.Response.SUCCESS, {"session_handle": SESSION + "_2"}
	)

	# On the next replacement, a game starts monitoring from its signal handler.
	var restarted_requests: Array[String] = []
	var handler := func(active: bool) -> void:
		if not active:
			assert_true(portal.start_session_monitor("wayland:replacement"))
			restarted_requests.append(_last_handle())
	portal.session_monitor_changed.connect(handler)
	mock.emit_portal_presence(true)
	portal.session_monitor_changed.disconnect(handler)

	var calls := mock.calls_to("create_inhibit_monitor")
	assert_eq(calls.size(), 3, "the handler already started the replacement monitor")
	assert_eq(calls[2]["args"][0], "wayland:replacement")
	mock.complete_request(
		restarted_requests[0], Facade.Response.SUCCESS, {"session_handle": SESSION + "_3"}
	)
	assert_true(portal.is_session_monitor_active(), "the handler's request is still tracked")


func test_a_pending_request_lost_to_a_restart_is_asked_again() -> void:
	var errors := capture(portal, "portal_error")
	assert_true(portal.start_session_monitor())
	# The order the native backend uses: the name goes, then the request fails.
	mock.emit_portal_presence(false)
	mock.complete_request(_last_handle(), Facade.Response.OTHER)
	mock.emit_portal_presence(true)
	assert_eq(mock.calls_to("create_inhibit_monitor").size(), 2)
	# A new owner without a gap: announced first, then the old request fails.
	var pending := _last_handle()
	mock.emit_portal_presence(true)
	mock.complete_request(pending, Facade.Response.OTHER)
	assert_eq(mock.calls_to("create_inhibit_monitor").size(), 3, "asked of the newest instance")
	mock.complete_request(_last_handle(), Facade.Response.SUCCESS, {"session_handle": SESSION})
	assert_true(portal.is_session_monitor_active())
	assert_eq(errors.size(), 0, "losing the portal is not a refusal")


## Any ending but success from a running portal is its answer: CANCELLED, or
## OTHER when its backend could not start a monitor. Nothing restarts it.
func test_a_refused_or_failed_monitor_is_reported_and_not_retried() -> void:
	var errors := capture(portal, "portal_error")
	var changes := capture(portal, "session_monitor_changed")
	for response: int in [Facade.Response.CANCELLED, Facade.Response.OTHER]:
		errors.clear()
		var asked := mock.calls_to("create_inhibit_monitor").size()
		assert_true(portal.start_session_monitor())
		mock.complete_request(_last_handle(), response)
		assert_false(portal.is_session_monitor_active())
		assert_eq(errors.size(), 1, "response %d is reported" % response)
		assert_false(portal.stop_session_monitor(), "there is no monitor left to stop")
		mock.emit_portal_presence(true)
		assert_eq(
			mock.calls_to("create_inhibit_monitor").size(),
			asked + 1,
			"response %d is not asked again" % response
		)
	assert_eq(changes, [], "nothing became active")


func test_success_without_a_session_handle_is_a_failure() -> void:
	var errors := capture(portal, "portal_error")
	assert_true(portal.start_session_monitor())
	mock.complete_request(_last_handle(), Facade.Response.SUCCESS, {})
	assert_false(portal.is_session_monitor_active(), "no session to monitor")
	assert_eq(errors.size(), 1)


func test_replacing_the_backend_closes_the_session() -> void:
	_start_monitor()
	var old := mock
	portal.set_backend(DesktopServicesMockBackend.new())
	assert_eq(old.calls_to("close_session")[0]["args"][0], SESSION)
	assert_false(portal.is_session_monitor_active())
	_check_create_monitor_reentrancy()


func test_version_two_reports_the_screensaver_only() -> void:
	mock.interface_versions[Facade.Capability.INHIBIT] = 2
	portal.refresh_capabilities()
	_start_monitor()
	mock.emit_inhibit_state(SESSION, true)
	assert_eq(portal.is_screensaver_active(), true)
	assert_eq(portal.get_session_state(), Facade.SessionState.UNKNOWN)


class _ErroringCreateMonitorMock:
	extends DesktopServicesMockBackend

	func create_inhibit_monitor(parent_window: String) -> String:
		var handle := super.create_inhibit_monitor(parent_window)
		emit_error("Inhibit.CreateMonitor", "create_inhibit_monitor reentrancy")
		return handle


func _check_create_monitor_reentrancy() -> void:
	# Case 1: Backend swap while create_inhibit_monitor succeeds must not
	# wedge the replacement backend with the old request handle.
	var old := _ErroringCreateMonitorMock.new()
	portal.set_backend(old)
	var replacement := DesktopServicesMockBackend.new()
	portal.portal_error.connect(
		func(_context: String, _message: String) -> void: portal.set_backend(replacement),
		CONNECT_ONE_SHOT
	)
	assert_false(
		portal.start_session_monitor(),
		"a start whose backend was replaced mid-call must not report success"
	)
	assert_true(
		portal.start_session_monitor("wayland:replacement"),
		"the replacement backend can start its own session monitor"
	)
	var replacement_calls := replacement.calls_to("create_inhibit_monitor")
	assert_eq(
		replacement_calls.size(),
		1,
		"the old handle must not block creating a monitor on the replacement backend"
	)

	# Case 2: Backend swap while create_inhibit_monitor fails must not clear
	# _wanted on a replacement backend that already started monitoring.
	var failing_old := _ErroringCreateMonitorMock.new()
	failing_old.next_request_succeeds = false
	portal.set_backend(failing_old)
	var replacement_two := DesktopServicesMockBackend.new()
	portal.portal_error.connect(
		func(_context: String, _message: String) -> void:
			portal.set_backend(replacement_two)
			assert_true(portal.start_session_monitor("wayland:keep-wanted")),
		CONNECT_ONE_SHOT
	)
	assert_false(portal.start_session_monitor())
	replacement_two.emit_portal_presence(false)
	replacement_two.emit_portal_presence(true)
	assert_eq(
		replacement_two.calls_to("create_inhibit_monitor").size(),
		2,
		"the old failure must not clear _wanted on the replacement monitor"
	)

	# Case 3: Stopping mid-create on the same backend must abandon the
	# returned handle so a late response closes the orphan instead of activating.
	var stopping := _ErroringCreateMonitorMock.new()
	portal.set_backend(stopping)
	portal.portal_error.connect(
		func(_context: String, _message: String) -> void: portal.stop_session_monitor(),
		CONNECT_ONE_SHOT
	)
	assert_false(portal.start_session_monitor(), "a start stopped mid-call must not report success")
	stopping.complete_request(
		"%s1" % stopping.next_handle_prefix, Facade.Response.SUCCESS, {"session_handle": SESSION}
	)
	assert_false(portal.is_session_monitor_active(), "the stopped monitor must stay inactive")
	assert_eq(
		stopping.calls_to("close_session").size(),
		1,
		"a session from a create stopped mid-call must be closed on arrival"
	)
