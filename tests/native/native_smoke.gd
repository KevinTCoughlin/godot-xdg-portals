# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends SceneTree

## End-to-end check of the native backend against the scripted fake portal in
## tests/native/fake_portal.c.
##
## This is not part of the default suite: it needs a session bus and the fake
## portal running, which scripts/run_native_smoke.sh arranges. It covers the
## parts of the native layer that do not need a human — bus connection, handle
## prediction, synchronous calls, and the three asynchronous signal paths — and
## deliberately does not stand in for the desktop checks in
## docs/native-testing.md.
##
## XDG_PORTALS_SMOKE_MODE names the fake portal's behaviour for this run; the
## harness starts the fixture to match. See scripts/run_native_smoke.sh.

const TIMEOUT_SECONDS := 15.0

## The never-answer pass waits out REQUEST_DEADLINE_MS (src/portal_constants.h)
## and the fixture's late grant after it.
const NEVER_ANSWER_TIMEOUT_SECONDS := 30.0

## REQUEST_DEADLINE_MS in src/portal_constants.h, and how late past it a
## missed deadline may be reported: the sweep runs every 250 ms, plus slack
## for a loaded CI machine.
const REQUEST_DEADLINE_MSEC := 10000
const DEADLINE_SLACK_MSEC := 1000

## LATE_GRANT_MS in tests/native/fake_portal.c.
const LATE_GRANT_MSEC := 11500

## The bus connection must give up within this long against a bus that never
## answers: CONNECT_TIMEOUT_MS in src/portal_constants.h, plus slack for a
## loaded CI machine.
const WEDGED_BUS_LIMIT_MSEC := 8000

var _failures: PackedStringArray = []
var _portal: Node = null
var _backend: DesktopServicesBackend = null
var _mode: String = ""
## Set by [_on_capabilities_refreshed] during the restart pass.
var _saw_capability_refresh: bool = false


func _initialize() -> void:
	_mode = OS.get_environment("XDG_PORTALS_SMOKE_MODE")
	if _mode.is_empty():
		_mode = "default"
	print("native smoke mode: %s" % _mode)

	var watchdog: SceneTreeTimer = create_timer(
		NEVER_ANSWER_TIMEOUT_SECONDS if _mode == "never-answer" else TIMEOUT_SECONDS
	)
	watchdog.timeout.connect(_on_timeout)

	if not ClassDB.class_exists(&"XdgPortalNative"):
		_fail("the XdgPortalNative extension is not loaded")
		_finish()
		return

	if _mode == "wedged-bus":
		_check_wedged_bus()
		_finish()
		return

	_backend = DesktopServicesNativeBackend.create()
	if _backend == null or not _backend.is_available():
		_fail("the native backend could not reach the session bus")
		_finish()
		return

	_portal = load("res://addons/xdg_portals/desktop_services.gd").new()
	_portal.set_backend(_backend)

	match _mode:
		"default", "immediate":
			_check_discovery()
			_check_game_mode()
			_check_open_uri_validation()
			_check_notification_sync()
			_check_teardown_mid_request()
			await _check_async_paths()
			await _check_close_before_grant()
			await _check_failed_session_monitor()
			await _check_session_monitor()
		"slow-start":
			await _check_slow_start()
		"restart":
			await _check_restart()
		"activation":
			await _check_activation()
		"gamemode-restart":
			await _check_game_mode_daemon_restart()
		"stale-read":
			_check_stale_power_read()
		"slow-reply":
			await _check_slow_reply()
		"never-answer":
			await _check_never_answer()
		"orphan-inhibit":
			await _check_orphan_inhibit()
		_:
			_fail("unknown smoke mode '%s'" % _mode)
	_finish()


func _check_discovery() -> void:
	_expect(_portal.get_backend_name() == "native", "the native backend should be selected")
	_expect(_portal.is_available(), "portals should be available against the fake service")
	_expect(
		_portal.get_interface_version(_portal.Capability.OPEN_URI) == 5,
		"OpenURI version should be read from the service"
	)
	_expect(
		_portal.get_interface_version(_portal.Capability.INHIBIT) == 3,
		"Inhibit version should be read from the service"
	)
	for capability: int in _portal.Capability.values():
		_expect(
			_portal.has_capability(capability),
			"capability %s should be discovered" % _portal.Capability.keys()[capability]
		)
		_expect(
			_portal.get_interface_version(capability) >= 0,
			"and the native backend should report a portal version for it"
		)
	# Exercised here rather than in the mock suite: this is the one path that
	# reads the mask through the real native backend.
	_expect(
		_portal.get_supported_inhibit_flags() == _portal.INHIBIT_FLAGS_MASK,
		(
			"the portal can request every documented inhibit bit, got %d"
			% _portal.get_supported_inhibit_flags()
		)
	)


func _check_game_mode() -> void:
	# QueryStatus: 0 inactive, 1 active for another process, 2 active and
	# registered by this one. The immediate pass starts with another game
	# holding GameMode.
	var before: int = (
		_portal.GameModeStatus.ACTIVE_FOR_OTHERS
		if _mode == "immediate"
		else _portal.GameModeStatus.NOT_REGISTERED
	)
	_expect(
		_portal.query_game_mode() == before,
		"before registering, GameMode reports %s, got %s" % [before, _portal.query_game_mode()]
	)
	_expect(_portal.request_game_mode(), "RegisterGame should succeed")
	_expect(
		_portal.query_game_mode() == _portal.GameModeStatus.REGISTERED,
		"after registering, this process is registered, got %s" % _portal.query_game_mode()
	)
	# The portal rejects a second RegisterGame for a pid it already knows. The
	# facade must still report success, and one release must drop the only hold.
	_expect(_portal.request_game_mode(), "a second request does not take a second hold")
	_expect(
		_portal.query_game_mode() == _portal.GameModeStatus.REGISTERED,
		"the process stays registered after the second request"
	)
	_expect(_portal.release_game_mode(), "UnregisterGame should succeed")
	_expect(
		_portal.query_game_mode() == before,
		"after releasing, GameMode is back to %s, got %s" % [before, _portal.query_game_mode()]
	)
	_expect(not _portal.release_game_mode(), "releasing a pid this facade does not hold fails")
	_expect(
		_portal.query_game_mode() == before,
		"that release did not change GameMode, got %s" % _portal.query_game_mode()
	)


func _check_open_uri_validation() -> void:
	_expect(_portal.is_scheme_supported("https") == true, "https should be supported")
	_expect(_portal.is_scheme_supported("ftp") == false, "ftp should be unsupported")
	_expect(_portal.is_scheme_supported("file") == false, "file: is always refused")
	_expect(_portal.open_uri("file:///etc/passwd") == "", "file: URIs never reach the bus")
	_expect(_portal.open_uri("FILE:///etc/passwd") == "", "file: is refused case-insensitively")


func _check_notification_sync() -> void:
	_expect(
		_portal.add_notification("smoke", "Title", "Body", _portal.NotificationPriority.HIGH),
		"AddNotification should succeed"
	)
	_expect(_portal.remove_notification("smoke"), "RemoveNotification should succeed")


## Destroys a second extension instance while its OpenURI call is still in
## flight, so teardown has a cancelled reply to deliver. Under --sanitize this
## catches a use-after-free on that path. It cannot catch the reply never being
## delivered: GLib keeps the abandoned call reachable, so LeakSanitizer stays
## quiet. XDG_PORTALS_DEBUG=1 shows "Operation was cancelled" when it is.
func _check_teardown_mid_request() -> void:
	var doomed: DesktopServicesNativeBackend = DesktopServicesNativeBackend.create()
	if doomed == null or not doomed.is_available():
		_fail("a second native backend could not be created")
		return
	var handle: String = doomed.open_uri("https://godotengine.org", false, "")
	_expect(handle != "", "a request can be started on a backend about to be destroyed")
	# Drops the only reference: the extension tears down here, mid-request.
	doomed.shutdown()
	_expect(not doomed.is_available(), "a shut-down backend reports unavailable")


func _check_async_paths() -> void:
	# Inhibit: the fake service deliberately returns a different object path.
	# Completion must retain the handle returned to the caller, while Close must
	# use the real path supplied by the service.
	var handle: String = _portal.inhibit(_portal.InhibitFlags.IDLE, "Smoke test")
	_expect(
		handle.begins_with("/org/freedesktop/portal/desktop/request/"),
		"inhibit should predict a request handle, got '%s'" % handle
	)
	var inhibit_result: Array = await _portal.request_completed
	_expect(inhibit_result[0] == handle, "completion should use the caller's handle")
	_expect(inhibit_result[1] == _portal.Response.SUCCESS, "the fake service answers 0")
	_expect(
		_portal.close_request(handle), "Close should resolve the caller's handle to the portal path"
	)
	var inhibit_results: Dictionary = inhibit_result[2]
	_expect(
		str(inhibit_results.get("session_handle", "")).ends_with("_actual"),
		"the results dictionary is forwarded, got %s" % [inhibit_results]
	)

	# A request the portal ended (response 2) with a results payload: the code
	# is forwarded as OTHER and each value keeps its type.
	var other_handle: String = _portal.inhibit(_portal.InhibitFlags.IDLE, "smoke-other")
	_expect(other_handle != "", "a second inhibit should return a handle")
	var other_result: Array = await _portal.request_completed
	_expect(other_result[0] == other_handle, "the response should arrive on its own handle")
	_expect(
		other_result[1] == _portal.Response.OTHER,
		"response 2 is reported as OTHER, got %s" % [other_result[1]]
	)
	var details: Dictionary = other_result[2]
	_expect_same(details.get("uris"), ["https://a.example/", "https://b.example/"], "as results")
	_expect_same(details.get("count"), 3, "u results")
	_expect_same(details.get("ratio"), 0.25, "d results")
	_expect_same(details.get("granted"), true, "b results")

	# OpenURI: the fake service answers 1, proving the real response code is
	# forwarded rather than assumed to be a success.
	var uri_handle: String = _portal.open_uri("https://godotengine.org")
	_expect(uri_handle != "", "open_uri should return a handle")
	var uri_result: Array = await _portal.request_completed
	_expect(uri_result[0] == uri_handle, "the response should arrive on the OpenURI handle")
	_expect(uri_result[1] == _portal.Response.CANCELLED, "a cancelled request is reported as such")

	await _check_hostile_responses()

	# Notification actions. The "smoke" notification posted earlier also gets
	# an action from the fake service, so match on the id rather than taking
	# the first emission.
	_portal.add_notification("smoke-action", "Title")
	var action: Array = await _action_for("smoke-action")
	_expect(action[0] == "smoke-action", "the action should name the notification")
	_expect(action[1] == "open-folder", "the action name should be forwarded")
	_expect(action[2] == ["slot-3"], "the action parameters should be converted")

	# The fake portal rejects this id unless the payload is exactly this
	# default action and these two buttons, with no target variant. The action
	# that comes back is the default action we sent, so a client that dropped
	# the field would not see "open".
	var buttons: Array[DesktopServicesNotificationButton] = [
		DesktopServicesNotificationButton.new("Open", "open"),
		DesktopServicesNotificationButton.new("Dismiss", "dismiss"),
	]
	var posted: bool = _portal.add_notification(
		"smoke-actions", "Title", "Body", _portal.NotificationPriority.HIGH, "open", buttons
	)
	_expect(posted, "AddNotification with a default action and buttons should succeed")
	if posted:
		var chosen: Array = await _action_for("smoke-actions")
		_expect(chosen[1] == "open", "the invoked action is the default action that was sent")

	# Container types: `ay` arrives as bytes, and a dictionary keyed by
	# integers keeps its keys.
	_portal.add_notification("smoke-types", "Title")
	var typed: Array = await _action_for("smoke-types")
	var parameters: Array = typed[2]
	_expect(parameters.size() == 3, "three typed parameters arrive, got %s" % [parameters])
	if parameters.size() == 3:
		_expect(
			parameters[1] is PackedByteArray and parameters[1] == PackedByteArray([1, 2, 255]),
			"ay converts to PackedByteArray, got %s" % type_string(typeof(parameters[1]))
		)
		_expect(
			parameters[2] is Dictionary and parameters[2] == {1: "one", 2: "two"},
			"a{us} converts to a Dictionary keyed by int, got %s" % [parameters[2]]
		)

	await _check_scalar_conversion()
	await _check_power_saver_transition()


## The game closes an inhibit in the frame it asked for it, before the portal
## has exported the Request object (the "export-late" reason in
## fake_portal.c). xdg-desktop-portal handles Inhibit in a thread, so the
## Close fails there too. The close still counts: the grant that follows is
## released, never reported, and nothing is left held.
func _check_close_before_grant() -> void:
	var completions: Array = []
	var record := func(handle: String, response: int, _r: Dictionary) -> void:
		completions.append([handle, response])
	_portal.request_completed.connect(record)
	var errors: Array = []
	var record_error := func(context: String, message: String) -> void:
		errors.append([context, message])
	_portal.portal_error.connect(record_error)

	var handle: String = _portal.inhibit(_portal.InhibitFlags.IDLE, "export-late")
	_expect(handle != "", "inhibit should return a handle")
	_expect(_portal.close_request(handle), "closing a pending inhibit is accepted")
	# Past EXPORT_LATE_MS in fake_portal.c, and the Close the grant needs.
	await create_timer(0.8).timeout
	_expect(
		completions.filter(func(c: Array) -> bool: return c[0] == handle).is_empty(),
		"a request closed by the game is not reported, got %s" % [completions]
	)
	var held: int = await _held_inhibitions()
	_expect(held == 0, "the late grant is released, the fixture holds %d" % held)
	# Closing twice is a no-op: false, with no bus call and no error.
	_expect(not _portal.close_request(handle), "a released handle cannot be closed again")
	# Answered while the main thread is busy: the answer is already queued when
	# the close is accepted, and must not be reported after it.
	handle = _portal.inhibit(_portal.InhibitFlags.IDLE, "busy frame")
	OS.delay_msec(500)
	_expect(_portal.close_request(handle), "closing an answered inhibit is accepted")
	await create_timer(0.2).timeout
	_expect(completions.is_empty(), "its queued answer is dropped, got %s" % [completions])
	_expect(errors.is_empty(), "and no close raises portal_error, got %s" % [errors])
	_portal.request_completed.disconnect(record)
	_portal.portal_error.disconnect(record_error)


## A portal that misbehaves every way a Response can (HOSTILE_URI in
## fake_portal.c): wrong signatures, answers on paths nobody asked for, a
## forged Response from a connection that does not own the portal name, an
## undocumented code with oversized and deeply nested results, then a
## duplicate. Exactly one completion comes through: the portal's own, with its
## code reported as OTHER and its results intact.
func _check_hostile_responses() -> void:
	var completions: Array = []
	var record := func(handle: String, response: int, results: Dictionary) -> void:
		completions.append([handle, response, results])
	_portal.request_completed.connect(record)
	var handle: String = _portal.open_uri("https://hostile.example/")
	_expect(handle != "", "open_uri should return a handle for the hostile portal")
	var started := Time.get_ticks_msec()
	while completions.is_empty() and Time.get_ticks_msec() - started < 5000:
		await create_timer(0.05).timeout
	# Long enough for the duplicate, sent straight after, to arrive.
	await create_timer(0.5).timeout
	_portal.request_completed.disconnect(record)

	_expect(completions.size() == 1, "one completion, got %d" % completions.size())
	if completions.is_empty():
		return
	var completion: Array = completions[0]
	_expect(completion[0] == handle, "the completion is for the hostile request")
	_expect(
		completion[1] == _portal.Response.OTHER,
		"an undocumented response code is reported as OTHER, got %s" % [completion[1]]
	)
	var results: Dictionary = completion[2]
	_expect(not results.has("spoofed"), "a Response from a non-owner is ignored")
	var big: Variant = results.get("big")
	_expect(
		big is Array and big.size() == 100000 and big[99999] == "item-99999",
		"a 100000-element array arrives whole"
	)
	_expect_same(results.get("deep"), 7, "24 nested variants unwrap")
	_expect_same(results.get("text"), "h\u00e9llo \u2713 \U01f600", "non-ASCII text")
	_expect_same(results.get("path"), "/org/example/odd_path_9", "an object path")
	_expect_same(results.get("bytes"), PackedByteArray([0xff, 0xfe, 0x00, 0x80]), "non-UTF-8 bytes")
	_expect_same(results.get("max"), 9223372036854775807, "a t above INT64_MAX is clamped")


## A running portal ends CreateMonitor with response 2. That is a failure to
## report, not a restart to wait out: no presence change follows it.
func _check_failed_session_monitor() -> void:
	var errors: Array = []
	var record := func(context: String, message: String) -> void: errors.append([context, message])
	_portal.portal_error.connect(record)
	var changes: Array = []
	var record_change := func(active: bool) -> void: changes.append(active)
	_portal.session_monitor_changed.connect(record_change)

	_expect(_portal.start_session_monitor("smoke-refuse"), "CreateMonitor should start")
	var deadline := Time.get_ticks_msec() + 3000
	while errors.is_empty() and Time.get_ticks_msec() < deadline:
		await create_timer(0.05).timeout
	_expect(
		errors.size() == 1 and errors[0][0] == "Inhibit.CreateMonitor",
		"a monitor the portal could not start is reported, got %s" % [errors]
	)
	_expect(changes.is_empty(), "and nothing became active, got %s" % [changes])
	_expect(not _portal.stop_session_monitor(), "so there is no monitor left to stop")
	_portal.portal_error.disconnect(record)
	_portal.session_monitor_changed.disconnect(record_change)


## CreateMonitor through to Session.Close. The fake portal reports the session
## running, then locks the screen and queries the end of the session. It sends
## ENDING only once a QueryEndResponse names this session, so seeing ENDING
## proves the facade acknowledged the query, to the right session, on its own.
## In the immediate pass the first state arrives before the Response that names
## its session.
func _check_session_monitor() -> void:
	var states: Array = []
	var record := func(state: int) -> void: states.append(state)
	_portal.session_state_changed.connect(record)
	var completions: Array = []
	var record_completion := func(handle: String, _r: int, _d: Dictionary) -> void:
		completions.append(handle)
	_portal.request_completed.connect(record_completion)

	_expect(_portal.start_session_monitor(), "CreateMonitor should start")
	var active: bool = await _portal.session_monitor_changed
	_expect(active, "the monitor becomes active")
	while not states.has(_portal.SessionState.ENDING):
		await _portal.session_state_changed
	_expect(
		(
			states
			== [
				_portal.SessionState.RUNNING,
				_portal.SessionState.QUERY_END,
				_portal.SessionState.ENDING,
			]
		),
		"running, query end, then ending once the query is acknowledged, got %s" % [states]
	)
	_expect(_portal.is_screensaver_active() == true, "the screensaver state is reported")
	_expect(completions.is_empty(), "the monitor's request is not a public completion")
	_expect(_portal.stop_session_monitor(), "Session.Close reaches the portal")
	_expect(not _portal.is_session_monitor_active(), "and the monitor is inactive")
	_portal.session_state_changed.disconnect(record)
	_portal.request_completed.disconnect(record_completion)


## Every GVariant type a portal can send, through ActionInvoked's `av`
## parameters: each basic type at the edge of its range (a `t` above INT64_MAX
## is clamped, not wrapped), then the containers that are not byte arrays.
func _check_scalar_conversion() -> void:
	_portal.add_notification("smoke-scalars", "Title")
	var scalars: Array = await _action_for("smoke-scalars")
	var expected: Array = [
		"slot-3",
		true,
		255,
		-32768,
		65535,
		-2147483648,
		4294967295,
		-9223372036854775807 - 1,
		9223372036854775807,
		42,
		-1.5,
		"/org/example/Path",
		"a{sv}",
		"nested",
		["pair", 9],
		PackedByteArray(),
		["x", 2],
		{"k": 5},
		[],
	]
	var parameters: Array = scalars[2]
	_expect(
		parameters.size() == expected.size(),
		"%d parameters arrive, got %d: %s" % [expected.size(), parameters.size(), parameters]
	)
	for i in mini(parameters.size(), expected.size()):
		_expect_same(parameters[i], expected[i], "parameter %d" % i)


## Waits for the action on notification [param id], ignoring any other.
func _action_for(id: String) -> Array:
	while true:
		var action: Array = await _portal.notification_action_invoked
		if action[0] == id:
			return action
		print("  ...  ignoring an action for '%s'" % action[0])
	return []


## The fake service toggles power-saver every 300 ms, alternating a
## PropertiesChanged that carries the new value with one that only invalidates
## the property. Both have to move the cached state: a client that ignores
## invalidation keeps the first value, and later carried updates repeat it.
func _check_power_saver_transition() -> void:
	var initial: Variant = _portal.is_power_saver_enabled()
	_expect(initial != null, "the power-saver property should be readable")
	var distinct: Array = []
	var latest: Variant = initial
	for _attempt in range(8):
		# A single-argument signal yields that argument directly, not an array.
		latest = await _portal.power_saver_changed
		_expect(
			_portal.is_power_saver_enabled() == latest,
			(
				"the cached state should follow the notification, got %s"
				% [_portal.is_power_saver_enabled()]
			)
		)
		if distinct.is_empty() or distinct[distinct.size() - 1] != latest:
			distinct.append(latest)
		if distinct.size() >= 2:
			break
	_expect(
		distinct.size() >= 2,
		"a carried value and an invalidation both update power-saver state, saw %s" % [distinct]
	)


## The fixture emits power-saver enabled, then answers every Get with false.
## Construction has already finished, so the cache must still say enabled:
## the Get is older than the signal that arrived while it was in flight.
func _check_stale_power_read() -> void:
	_expect(
		_portal.is_power_saver_enabled() == true,
		(
			"a stale startup read must not overwrite the change signal, got %s"
			% [_portal.is_power_saver_enabled()]
		)
	)


## The portal took longer than the client's timeout to answer its first
## property read. The follow-up read then emits power-saver disabled and
## replies enabled. Change notifications must still be delivered, and the
## stale reply must not overwrite the notified state.
func _check_slow_start() -> void:
	var changed: bool = await _portal.power_saver_changed
	_expect(
		changed == false, "power_saver_changed arrived despite the slow start, got %s" % [changed]
	)
	_portal.refresh_capabilities()
	_expect(
		_portal.has_capability(_portal.Capability.POWER_PROFILE_MONITOR),
		"the power profile monitor is discovered once the portal answers"
	)
	_expect(
		_portal.is_power_saver_enabled() == changed,
		"the cached state follows the notification, got %s" % [_portal.is_power_saver_enabled()]
	)


## The portal exits after answering OpenURI, without ever sending its
## Response, and a fresh instance takes its place.
func _check_restart() -> void:
	# A monitor active before the crash must be asked of the new instance:
	# the requests the exit ends are reported after the name is lost, so they
	# do not read as a refusal from a running portal.
	var monitor_changes: Array = []
	var record_monitor := func(active: bool) -> void: monitor_changes.append(active)
	_portal.session_monitor_changed.connect(record_monitor)
	_expect(_portal.start_session_monitor(), "CreateMonitor should start")
	var monitor_errors: Array = []
	var record_error := func(context: String, _message: String) -> void:
		if context == "Inhibit.CreateMonitor":
			monitor_errors.append(context)
	_portal.portal_error.connect(record_error)

	# Granted before the crash, so the restart has an inhibition to drop. A
	# caller that only saw the success would keep believing the session is
	# inhibited after the Request object died with the old portal.
	var inhibit_handle: String = _portal.inhibit(_portal.InhibitFlags.IDLE, "Held across restart")
	_expect(inhibit_handle != "", "inhibit should return a handle")
	var inhibit_ok: Array = await _portal.request_completed
	_expect(
		inhibit_ok[0] == inhibit_handle, "the inhibition is acknowledged on the caller's handle"
	)
	_expect(inhibit_ok[1] == _portal.Response.SUCCESS, "and the first instance grants it")

	_saw_capability_refresh = false
	_portal.capabilities_changed.connect(_on_capabilities_refreshed)
	# The public order: capabilities_changed, then the OTHERs the loss caused,
	# so a handler that retries on OTHER sees the state after the change.
	var events: Array = []
	var record_caps := func() -> void: events.append("capabilities_changed")
	var record_done := func(handle: String, response: int, _r: Dictionary) -> void:
		events.append([handle, response, _portal.has_capability(_portal.Capability.INHIBIT)])
	_portal.capabilities_changed.connect(record_caps)
	_portal.request_completed.connect(record_done)

	var uri_handle: String = _portal.open_uri("https://godotengine.org")
	_expect(uri_handle != "", "open_uri should return a handle")
	var lost: Dictionary = {}
	for _completion in 2:
		var result: Array = await _portal.request_completed
		lost[result[0]] = result[1]
	_portal.capabilities_changed.disconnect(record_caps)
	_portal.request_completed.disconnect(record_done)
	_expect(
		events.size() >= 3 and events[0] is String,
		"capabilities_changed comes before the requests the loss ended, got %s" % [events]
	)
	for event: Variant in events:
		if event is Array:
			_expect(
				not event[2],
				"a handler of that OTHER already sees inhibition unavailable, got %s" % [events]
			)
	_expect(
		int(lost.get(uri_handle, -1)) == _portal.Response.OTHER,
		"the pending request completes as OTHER when the portal goes away, got %s" % [lost]
	)
	_expect(
		int(lost.get(inhibit_handle, -1)) == _portal.Response.OTHER,
		"a held inhibition is reported as ended, got %s" % [lost]
	)
	# Disappearance drops the cache and emits capabilities_changed before the
	# new instance is probed. A version of 5 with no signal yet is the
	# pre-crash cache, not the refresh.
	var restored := false
	for _attempt in range(4):
		var version: int = _portal.get_interface_version(_portal.Capability.OPEN_URI)
		if (
			_saw_capability_refresh
			and version == 5
			and _portal.has_capability(_portal.Capability.OPEN_URI)
		):
			restored = true
			break
		await _portal.capabilities_changed
	_expect(restored, "capabilities are refreshed when the new portal appears")
	_expect(
		_portal.get_interface_version(_portal.Capability.OPEN_URI) == 5,
		"the refreshed OpenURI version comes from the new instance"
	)

	# The restarted instance toggles power-saver like the first one did. Seeing
	# that proves the signal subscriptions followed the new owner.
	var changed: bool = await _portal.power_saver_changed
	_expect(true, "power_saver_changed arrives from the restarted portal")
	_expect(
		_portal.is_power_saver_enabled() == changed, "the cached state follows the new instance"
	)

	var handle: String = _portal.inhibit(_portal.InhibitFlags.IDLE, "After restart")
	_expect(handle != "", "inhibit works against the restarted portal")
	var inhibit_result: Array = await _portal.request_completed
	_expect(inhibit_result[0] == handle, "its completion uses the caller's handle")
	_expect(inhibit_result[1] == _portal.Response.SUCCESS, "and the new instance answers 0")
	_expect(_portal.close_request(handle), "Close reaches the restarted portal")

	var deadline := Time.get_ticks_msec() + 3000
	while monitor_changes != [true, false, true] and Time.get_ticks_msec() < deadline:
		await create_timer(0.05).timeout
	_expect(
		monitor_changes == [true, false, true],
		(
			"the session monitor ends with the old portal and is active again, got %s"
			% [monitor_changes]
		)
	)
	_expect(monitor_errors.is_empty(), "and the restart is not reported as a refusal")
	_portal.session_monitor_changed.disconnect(record_monitor)
	_portal.portal_error.disconnect(record_error)


## The portal holds the Inhibit reply past SYNC_CALL_TIMEOUT_MS, then grants
## the inhibition. The caller is told OTHER, so it holds no handle to close:
## the client itself must close the request the late grant created, or the
## session stays inhibited until the game exits. The fixture reports every
## Request.Close as an ActionInvoked named "fixture-request-closed".
func _check_slow_reply() -> void:
	var completions: Array = []
	var record := func(handle: String, response: int, _r: Dictionary) -> void:
		completions.append([handle, response])
	_portal.request_completed.connect(record)
	var closed: Array = []
	var record_close := func(id: String, _action: String, parameters: Array) -> void:
		if id == "fixture-request-closed":
			closed.append_array(parameters)
	_portal.notification_action_invoked.connect(record_close)

	var handle: String = _portal.inhibit(_portal.InhibitFlags.IDLE, "Slow portal")
	_expect(handle != "", "inhibit should return a handle")
	# The reply is held 2.6 s; the client gives up at 2 s. Wait past the late
	# grant and its Response for whatever the client does about it.
	var deadline := Time.get_ticks_msec() + 5000
	while closed.is_empty() and Time.get_ticks_msec() < deadline:
		await create_timer(0.1).timeout
	_expect(
		completions == [[handle, _portal.Response.OTHER]],
		"the timed-out call completes once, as OTHER, got %s" % [completions]
	)
	_expect(
		closed == [handle],
		"the request the late grant created is closed by the client, got %s" % [closed]
	)
	var held: int = await _held_inhibitions()
	_expect(held == 0, "and the fixture holds no inhibition, got %d" % held)
	_portal.request_completed.disconnect(record)
	_portal.notification_action_invoked.disconnect(record_close)

	# RegisterGame is held the same way, and registers the pid after the call
	# timed out. The release must still reach it, or GameMode stays on.
	_expect(not _portal.request_game_mode(), "an unanswered RegisterGame is not a hold")
	await create_timer(1.0).timeout
	_expect(
		_portal.query_game_mode() == _portal.GameModeStatus.REGISTERED, "the late call registered"
	)
	_expect(_portal.release_game_mode(), "release unregisters the late registration")
	_expect(
		_portal.query_game_mode() == _portal.GameModeStatus.NOT_REGISTERED,
		"and nothing is left registered, got %s" % _portal.query_game_mode()
	)


## The fixture never sends a Response. Inhibit and CreateMonitor show no UI,
## so each completes as OTHER at REQUEST_DEADLINE_MS and its Request object is
## closed. OpenURI waits on the user and is never timed out. Two inhibits
## answer after the client gave up: "late-grant" is exported and granted only
## after the deadline, so the client's first Close fails and the grant must
## still be released; "grant-after-close" sends a Response after a Close the
## portal accepted, which must be ignored.
func _check_never_answer() -> void:
	var started: int = Time.get_ticks_msec()
	var completions: Dictionary = {}
	var record := func(handle: String, response: int, _r: Dictionary) -> void:
		if not completions.has(handle):
			completions[handle] = []
		completions[handle].append([response, Time.get_ticks_msec() - started])
	_portal.request_completed.connect(record)
	var closed: Array = []
	var record_close := func(id: String, _action: String, parameters: Array) -> void:
		if id == "fixture-request-closed":
			closed.append_array(parameters)
	_portal.notification_action_invoked.connect(record_close)
	var errors: Array = []
	var record_error := func(context: String, _message: String) -> void: errors.append(context)
	_portal.portal_error.connect(record_error)

	var silent: String = _portal.inhibit(_portal.InhibitFlags.IDLE, "never")
	var late: String = _portal.inhibit(_portal.InhibitFlags.IDLE, "late-grant")
	var crossed: String = _portal.inhibit(_portal.InhibitFlags.IDLE, "grant-after-close")
	var uri: String = _portal.open_uri("https://godotengine.org")
	_expect(
		silent != "" and late != "" and crossed != "" and uri != "", "every request has a handle"
	)
	_expect(_portal.start_session_monitor(), "CreateMonitor should start")

	# Past the late grant, and the Close that must follow it.
	while Time.get_ticks_msec() - started < LATE_GRANT_MSEC + 1500:
		await create_timer(0.1).timeout

	for handle: String in [silent, late, crossed]:
		var seen: Array = completions.get(handle, [])
		_expect(
			seen.size() == 1 and seen[0][0] == _portal.Response.OTHER,
			"an unanswered inhibit completes once, as OTHER, got %s" % [seen]
		)
		if seen.size() == 1:
			_expect(
				(
					seen[0][1] >= REQUEST_DEADLINE_MSEC - 100
					and seen[0][1] <= REQUEST_DEADLINE_MSEC + DEADLINE_SLACK_MSEC
				),
				"at the deadline, after %d ms" % seen[0][1]
			)
		# The fixture answers Inhibit on a path of its own: the predicted one
		# with "_actual" added. The close must reach that one.
		_expect(
			closed.has(handle + "_actual"),
			"its Request object is closed at the portal's path, closed %s" % [closed]
		)
	_expect(
		not completions.has(uri),
		"OpenURI waits on the user and is not timed out, got %s" % [completions]
	)
	_expect(
		errors.count("Inhibit.CreateMonitor") >= 1 and not _portal.is_session_monitor_active(),
		"a monitor the portal never answers is reported as failed, got %s" % [errors]
	)
	# Three inhibits and the monitor's request; the late grant's first Close
	# failed, so it is listed once, after the grant.
	_expect(closed.size() == 4, "four requests are closed, got %s" % [closed])
	var held: int = await _held_inhibitions()
	_expect(held == 0, "the late grant left no inhibition held, got %d" % held)
	_expect(_portal.close_request(uri), "the interactive request is still open to close")
	_portal.request_completed.disconnect(record)
	_portal.notification_action_invoked.disconnect(record_close)
	_portal.portal_error.disconnect(record_error)


## The backend keeps a granted inhibition when the frontend name is dropped and
## taken again. Closing the backend Request releases it, so a later inhibit
## is the only one held.
func _check_orphan_inhibit() -> void:
	var handle: String = _portal.inhibit(_portal.InhibitFlags.IDLE, "Held across restart")
	_expect(handle != "", "inhibit should return a handle")
	var granted: Array = await _portal.request_completed
	_expect(granted[0] == handle, "the inhibition is acknowledged on the caller's handle")
	_expect(granted[1] == _portal.Response.SUCCESS, "and the first instance grants it")
	_expect(await _held_inhibitions() == 1, "the backend holds that inhibition")

	var events: Array = []
	var record_caps := func() -> void: events.append("capabilities_changed")
	_portal.capabilities_changed.connect(record_caps)
	var inhibit_errors: PackedStringArray = []
	var record_error := func(context: String, message: String) -> void:
		if context == "Inhibit.Inhibit":
			inhibit_errors.append(message)
	_portal.portal_error.connect(record_error)

	var uri_handle: String = _portal.open_uri("https://godotengine.org")
	_expect(uri_handle != "", "open_uri should return a handle")
	var lost: Dictionary = {}
	for _completion in 2:
		var result: Array = await _portal.request_completed
		lost[result[0]] = result[1]
	_expect(
		events.size() >= 1 and events[0] == "capabilities_changed",
		"capabilities_changed comes before the requests the loss ended, got %s" % [events]
	)
	_expect(
		int(lost.get(uri_handle, -1)) == _portal.Response.OTHER,
		"the pending request completes as OTHER, got %s" % [lost]
	)
	_expect(
		int(lost.get(handle, -1)) == _portal.Response.OTHER,
		"the held inhibition is reported ended, got %s" % [lost]
	)
	_expect(inhibit_errors.size() == 1, "one inhibit error, got %s" % [inhibit_errors])
	_expect(
		inhibit_errors[0].contains("inhibition ended"),
		"the backend release succeeded, got %s" % inhibit_errors[0]
	)

	var restored := false
	for _attempt in range(4):
		if _portal.has_capability(_portal.Capability.INHIBIT):
			restored = true
			break
		await _portal.capabilities_changed
	_expect(restored, "the portal name came back")
	var held_after: int = await _held_inhibitions()
	_expect(held_after == 0, "the backend inhibitor was released, got %d" % held_after)

	# The game still wants the session inhibited, so it asks again.
	var again: String = _portal.inhibit(_portal.InhibitFlags.IDLE, "After restart")
	_expect(again != "", "inhibit works once the portal is back")
	var again_result: Array = await _portal.request_completed
	_expect(again_result[0] == again, "its completion uses the caller's handle")
	_expect(again_result[1] == _portal.Response.SUCCESS, "and the new instance grants it")
	var held_retry: int = await _held_inhibitions()
	_expect(held_retry == 1, "the retry holds one inhibition, got %d" % held_retry)
	_expect(_portal.close_request(again), "Close reaches the portal")
	var held_closed: int = await _held_inhibitions()
	_expect(held_closed == 0, "close_request releases it, got %d" % held_closed)

	_portal.capabilities_changed.disconnect(record_caps)
	_portal.portal_error.disconnect(record_error)


## The portal exits. An Inhibit sent while its name is unowned is held by the
## bus, which starts a new instance and delivers it there. The client sees that
## owner as a replacement and reports the request lost; what the new instance
## grants must be closed, or the session stays inhibited with no handle left.
## Sent through the backend: the facade refuses once it has seen the loss, but
## a game calling in the same frame, before that signal, sends it just as well.
func _check_activation() -> void:
	var lost: Array = []
	var record := func(handle: String, response: int, _r: Dictionary) -> void:
		lost.append([handle, response])
	_backend.request_completed.connect(record)
	_expect(_portal.open_uri("https://godotengine.org") != "", "open_uri should start")
	var present: bool = await _backend.portal_presence_changed
	_expect(not present, "the portal name is reported lost")
	var handle: String = _backend.inhibit(_portal.InhibitFlags.IDLE, "Sent while unowned", "")
	_expect(handle != "", "inhibit is sent to the unowned name")
	present = await _backend.portal_presence_changed
	_expect(present, "the bus started a new instance for it")
	var deadline := Time.get_ticks_msec() + 3000
	while lost.size() < 2 and Time.get_ticks_msec() < deadline:
		await create_timer(0.1).timeout
	await create_timer(0.5).timeout
	_expect(
		lost.has([handle, _portal.Response.OTHER]) and lost.size() == 2,
		"the inhibit is reported lost once, with the OpenURI, got %s" % [lost]
	)
	var held: int = await _held_inhibitions()
	_expect(held == 0, "and the new instance holds nothing, got %d" % held)
	_backend.request_completed.disconnect(record)


## How many inhibitions the fixture has granted and not seen closed.
func _held_inhibitions() -> int:
	_portal.add_notification("fixture-held-inhibitions", "Title")
	var held: Array = await _action_for("fixture-held-inhibitions")
	return int(held[2][0]) if held[2].size() == 1 else -1


## gamemoded restarts after this process registered, and forgets the pid. The
## facade must notice through the daemon's bus name and register again.
func _check_game_mode_daemon_restart() -> void:
	_expect(_portal.request_game_mode(), "RegisterGame should succeed")
	var went_away: bool = await _backend.game_mode_daemon_presence_changed
	_expect(not went_away, "the daemon's name is reported lost first")
	var came_back: bool = await _backend.game_mode_daemon_presence_changed
	_expect(came_back, "then a new daemon instance is reported")
	# The facade connected before this await, so it has already registered.
	_expect(
		_portal.query_game_mode() == _portal.GameModeStatus.REGISTERED,
		"the hold is registered with the new daemon, got %s" % _portal.query_game_mode()
	)
	_expect(_portal.request_game_mode(), "the facade still reports the hold")
	_expect(_portal.release_game_mode(), "UnregisterGame reaches the new daemon")
	_expect(
		_portal.query_game_mode() == _portal.GameModeStatus.NOT_REGISTERED,
		"after releasing, nothing is registered, got %s" % _portal.query_game_mode()
	)


## The session bus address points at a socket that never answers. Creating the
## backend must give up in bounded time and say why.
##
## Only the extension sees that address: it is set in this process just before
## the backend is created and put back straight after, because Godot talks to
## the session bus itself, with no timeout, and would hang before the test ran.
func _check_wedged_bus() -> void:
	var wedged: String = OS.get_environment("XDG_PORTALS_SMOKE_WEDGED_BUS")
	if wedged.is_empty():
		_fail("XDG_PORTALS_SMOKE_WEDGED_BUS is not set; run this through run_native_smoke.sh")
		return
	var real_bus: String = OS.get_environment("DBUS_SESSION_BUS_ADDRESS")
	OS.set_environment("DBUS_SESSION_BUS_ADDRESS", wedged)
	var started: int = Time.get_ticks_msec()
	var backend: DesktopServicesNativeBackend = DesktopServicesNativeBackend.create()
	var elapsed: int = Time.get_ticks_msec() - started
	OS.set_environment("DBUS_SESSION_BUS_ADDRESS", real_bus)
	_expect(backend != null, "the backend is still constructed")
	_expect(
		elapsed < WEDGED_BUS_LIMIT_MSEC,
		"connecting gave up after %d ms (limit %d)" % [elapsed, WEDGED_BUS_LIMIT_MSEC]
	)
	if backend != null:
		_expect(not backend.is_available(), "a bus that never answers is unavailable")
		_expect(
			backend.get_unavailable_reason().containsn("timed out"),
			"the reason says the connection timed out: '%s'" % backend.get_unavailable_reason()
		)
		backend.shutdown()


## Equal in value and in type: 1 and 1.0, or 1 and true, are not the same.
func _expect_same(actual: Variant, expected: Variant, what: String) -> void:
	_expect(
		typeof(actual) == typeof(expected) and actual == expected,
		(
			"%s: expected %s %s, got %s %s"
			% [what, type_string(typeof(expected)), expected, type_string(typeof(actual)), actual]
		)
	)


func _expect(condition: bool, message: String) -> void:
	if condition:
		print("  ok   %s" % message)
	else:
		_fail(message)


func _fail(message: String) -> void:
	_failures.append(message)
	print("  FAIL %s" % message)


func _on_capabilities_refreshed() -> void:
	_saw_capability_refresh = true


func _on_timeout() -> void:
	_fail("timed out after %.0f seconds waiting for the fake portal" % TIMEOUT_SECONDS)
	_finish()


func _finish() -> void:
	if _portal != null:
		# `_finish()` can run from inside a signal callback, where the facade is
		# still locked; deferring the free avoids tearing it down mid-emission.
		_portal.call_deferred("free")
		_portal = null
	print("")
	print("native smoke (%s): %d failure(s)" % [_mode, _failures.size()])
	quit(1 if _failures.size() > 0 else 0)
