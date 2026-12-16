# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends DesktopServicesTestCase

## Seeded property and fuzz loops over the facade's own parsing and state
## machines. Each loop compares the facade with a small reference model, or
## checks invariants after every step, over inputs a portal or a caller could
## produce. The seeds are fixed, so a failure reproduces exactly; the failing
## seed and step are in the message.

const Facade := DesktopServicesTestCase.FACADE_SCRIPT
const SESSION_PREFIX := "/org/freedesktop/portal/desktop/session/"
const SESSION_A := SESSION_PREFIX + "1_42/session_a"
const SESSION_B := SESSION_PREFIX + "1_42/session_b"
const SEEDS: Array[int] = [1, 7, 42, 1337, 20261215]

## Pieces a URI or a scheme is assembled from: ASCII scheme characters, the
## characters the scheme grammar refuses, percent-encoding, path tricks, and
## non-ASCII text that case-folds or looks like ASCII.
const URI_PIECES: PackedStringArray = [
	"a",
	"Z",
	"h",
	"t",
	"p",
	"s",
	"f",
	"i",
	"l",
	"e",
	"F",
	"I",
	"L",
	"E",
	"0",
	"9",
	"+",
	"-",
	".",
	":",
	"/",
	"//",
	"?",
	"#",
	"%",
	"%2F",
	"%00",
	"%3A",
	"..",
	"../",
	"~",
	" ",
	"\t",
	"_",
	"@",
	"[",
	"]",
	"é",
	"ß",
	"İ",
	"ı",
	"K",
	"ﬁ",
	"😀",
	"​",
	"file",
	"FILE",
	"File:",
]

## Values a portal could put where a session handle belongs.
const SESSION_VALUES: Array = [
	SESSION_A,
	SESSION_B,
	"",
	"not-a-path",
	"/org/freedesktop/portal/desktop/request/1_42/token",
	42,
	true,
	["/org/freedesktop/portal/desktop/session/1_42/session_a"],
	{"path": SESSION_A},
	null,
]

# --- URIs and schemes ---------------------------------------------------------


func test_open_uri_forwards_exactly_the_uris_with_a_valid_non_file_scheme() -> void:
	for seed_value in SEEDS:
		var rng := RandomNumberGenerator.new()
		rng.seed = seed_value
		for step in 400:
			var uri := _random_text(rng, 24)
			if rng.randi_range(0, 2) == 0:
				uri = _random_scheme(rng) + ":" + uri
			mock.clear_calls()
			var errors := capture(portal, "portal_error")
			var handle: String = portal.open_uri(uri)
			var expected := _reference_uri_accepted(uri)
			var where := "seed %d step %d uri %s" % [seed_value, step, JSON.stringify(uri)]
			assert_eq(handle.is_empty(), not expected, "handle iff accepted: " + where)
			var calls := mock.calls_to("open_uri")
			assert_eq(calls.size(), 1 if expected else 0, "backend reached iff accepted: " + where)
			if expected and calls.size() == 1:
				assert_eq(calls[0]["args"][0], uri, "the URI is forwarded verbatim: " + where)
			assert_eq(errors.size(), 0 if expected else 1, "one error per rejection: " + where)


func test_long_uris_are_forwarded_unchanged() -> void:
	var rng := RandomNumberGenerator.new()
	rng.seed = 99
	for length: int in [1024, 65536, 1 << 20]:
		var body := ""
		while body.length() < length:
			body += URI_PIECES[rng.randi_range(0, URI_PIECES.size() - 1)]
		var uri := "https://example.org/" + body.replace(":", "%3A")
		mock.clear_calls()
		assert_ne(portal.open_uri(uri), "", "a %d-character URI is accepted" % length)
		assert_eq(mock.calls_to("open_uri")[0]["args"][0], uri, "and forwarded unchanged")


func test_file_scheme_never_reaches_the_backend_in_any_case() -> void:
	var tails: PackedStringArray = [
		":///etc/passwd", ":/etc/passwd", ":", ":relative/../x", "://host/%2e%2e/x"
	]
	for mask in 16:
		var scheme := ""
		for i in 4:
			var c := "file"[i]
			scheme += c.to_upper() if (mask >> i) & 1 else c
		for tail in tails:
			mock.clear_calls()
			assert_eq(portal.open_uri(scheme + tail), "", "%s%s is refused" % [scheme, tail])
			assert_eq(mock.calls_to("open_uri").size(), 0)
		assert_eq(portal.is_scheme_supported(scheme), false, "%s is never supported" % scheme)


func test_is_scheme_supported_matches_the_scheme_grammar() -> void:
	for seed_value in SEEDS:
		var rng := RandomNumberGenerator.new()
		rng.seed = seed_value
		for step in 300:
			var scheme := (
				_random_scheme(rng) if rng.randi_range(0, 1) == 0 else _random_text(rng, 8)
			)
			mock.clear_calls()
			var answer: Variant = portal.is_scheme_supported(scheme)
			var where := "seed %d step %d scheme %s" % [seed_value, step, JSON.stringify(scheme)]
			if not _reference_scheme_valid(scheme):
				assert_null(answer, "an invalid scheme is unknown: " + where)
				assert_eq(mock.calls.size(), 0, "and never asked: " + where)
			elif scheme.to_lower() == "file":
				assert_eq(answer, false, where)
			else:
				assert_eq(answer, true, where)
				var calls := mock.calls_to("scheme_supported")
				assert_eq(calls.size(), 1, where)
				if calls.size() == 1:
					assert_eq(calls[0]["args"][0], scheme.to_lower(), "lower-cased: " + where)


# --- Inhibit flags ------------------------------------------------------------


func test_only_documented_flag_masks_reach_the_backend() -> void:
	var rng := RandomNumberGenerator.new()
	rng.seed = 4242
	var flags_list: Array[int] = []
	for flags in range(-40, 80):
		flags_list.append(flags)
	for _i in 60:
		flags_list.append(rng.randi() | (rng.randi() << 32))
	flags_list.append_array([1 << 31, 1 << 32, -(1 << 63), (1 << 63) - 1, 15 | (1 << 40)])
	for flags in flags_list:
		mock.clear_calls()
		var handle: String = portal.inhibit(flags, "fuzz")
		var valid := flags >= 1 and flags <= 15
		assert_eq(handle.is_empty(), not valid, "flags %d" % flags)
		var calls := mock.calls_to("inhibit")
		assert_eq(calls.size(), 1 if valid else 0, "flags %d" % flags)
		if valid and calls.size() == 1:
			assert_eq(calls[0]["args"][0], flags, "flags %d are forwarded unchanged" % flags)


func test_every_completion_is_forwarded_once_with_its_payload() -> void:
	var rng := RandomNumberGenerator.new()
	rng.seed = 77
	var completions := capture(portal, "request_completed")
	for step in 200:
		var handle: String = portal.inhibit(rng.randi_range(1, 15), "fuzz")
		var response := rng.randi_range(0, 2)
		var results := {"step": step, "payload": _random_value(rng, 3)}
		completions.clear()
		mock.complete_request(handle, response, results)
		assert_eq(completions.size(), 1, "step %d completes once" % step)
		if completions.size() == 1:
			assert_eq(completions[0], [handle, response, results], "step %d" % step)


# --- Notifications ------------------------------------------------------------


func test_notification_text_rules_match_the_reference() -> void:
	for seed_value in SEEDS:
		var rng := RandomNumberGenerator.new()
		rng.seed = seed_value
		for step in 80:
			var default_action := _random_action(rng)
			var buttons: Array = []
			for _i in rng.randi_range(0, 10):
				buttons.append(
					DesktopServicesNotificationButton.new(_random_action(rng), _random_action(rng))
				)
			mock.clear_calls()
			var posted: bool = portal.add_notification(
				"id", "Title", "", Facade.NotificationPriority.NORMAL, default_action, buttons
			)
			var expected := _reference_notification_ok(default_action, buttons)
			var where := "seed %d step %d" % [seed_value, step]
			assert_eq(posted, expected, where)
			assert_eq(mock.calls_to("add_notification").size(), 1 if expected else 0, where)


# --- Session monitor ----------------------------------------------------------


func test_a_malformed_session_handle_does_not_activate_the_monitor() -> void:
	for value: Variant in SESSION_VALUES:
		after_each()
		before_each()
		var changes := capture(portal, "session_monitor_changed")
		var errors := capture(portal, "portal_error")
		assert_true(portal.start_session_monitor())
		mock.complete_request(
			"%s1" % mock.next_handle_prefix, Facade.Response.SUCCESS, {"session_handle": value}
		)
		var valid: bool = value is String and String(value).begins_with(SESSION_PREFIX)
		var where := "session_handle %s" % [_describe_value(value)]
		assert_eq(portal.is_session_monitor_active(), valid, where)
		assert_eq(changes, [[true]] if valid else [], where)
		assert_eq(errors.size(), 0 if valid else 1, "a refusal is reported: " + where)
		mock.clear_calls()
		portal.stop_session_monitor()
		for call in mock.calls_to("close_session"):
			assert_true(_is_session(call["args"][0]), "only a session is closed: " + where)


func test_session_monitor_invariants_hold_over_random_event_sequences() -> void:
	for seed_value in SEEDS:
		after_each()
		before_each()
		_run_session_monitor_sequence(seed_value, 600)


func _run_session_monitor_sequence(seed_value: int, steps: int) -> void:
	var rng := RandomNumberGenerator.new()
	rng.seed = seed_value
	var model := {"active": false, "state": 0, "screensaver": null}
	var changes := capture(portal, "session_monitor_changed")
	var screensaver := capture(portal, "screensaver_changed")
	var states := capture(portal, "session_state_changed")
	var public := capture(portal, "request_completed")
	var created := 0
	var outstanding: Array[String] = []
	for step in steps:
		var where := "seed %d step %d" % [seed_value, step]
		changes.clear()
		screensaver.clear()
		states.clear()
		public.clear()
		mock.clear_calls()
		var foreign := 0
		var event := rng.randi_range(0, 8)
		var active_before: bool = portal.is_session_monitor_active()
		match event:
			0:
				portal.start_session_monitor()
			1:
				portal.stop_session_monitor()
			2:
				# The portal answers one of the monitor's requests, once.
				if not outstanding.is_empty():
					var handle: String = outstanding.pop_at(
						rng.randi_range(0, outstanding.size() - 1)
					)
					var value: Variant = SESSION_VALUES[rng.randi_range(
						0, SESSION_VALUES.size() - 1
					)]
					var results := {"session_handle": value} if rng.randi_range(0, 4) > 0 else {}
					mock.complete_request(handle, rng.randi_range(0, 3), results)
			3:
				# Another client's request: public, and no business of the monitor.
				mock.complete_request(
					"/org/freedesktop/portal/desktop/request/1_7/other",
					0,
					{"session_handle": SESSION_A}
				)
				foreign = 1
			4, 5:
				var session: Variant = SESSION_VALUES[rng.randi_range(0, 3)]
				var saver: Variant = [null, true, false][rng.randi_range(0, 2)]
				mock.emit_inhibit_state(session, saver, rng.randi_range(-1, 5))
			6:
				mock.emit_session_closed(SESSION_VALUES[rng.randi_range(0, 3)])
			7:
				var available := rng.randi_range(0, 1) == 0
				mock.emit_portal_presence(available)
			8:
				portal.refresh_capabilities()
		for _call in mock.calls_to("create_inhibit_monitor"):
			created += 1
			outstanding.append("%s%d" % [mock.next_handle_prefix, created])
		var active: bool = portal.is_session_monitor_active()
		# Activation is announced only as a change, and the last announcement
		# is the current state.
		var announced := active_before
		for change in changes:
			assert_ne(change[0], announced, "a repeated activation is not a change: " + where)
			announced = change[0]
		assert_eq(announced, active, "the last announcement is the state: " + where)
		# A state is reported only as a change, only while active, and in range.
		var last_state: int = model["state"] if active_before else 0
		for emitted in states:
			var value: int = emitted[0]
			assert_true(value >= 1 and value <= 3, "state %d in range: %s" % [value, where])
			assert_ne(value, last_state, "a repeated state is not a change: " + where)
			last_state = value
		var last_saver: Variant = model["screensaver"] if active_before else null
		for emitted in screensaver:
			assert_ne(emitted[0], last_saver, "a repeated screensaver is not a change: " + where)
			last_saver = emitted[0]
		model["state"] = portal.get_session_state()
		model["screensaver"] = portal.is_screensaver_active()
		if not active:
			assert_eq(portal.get_session_state(), Facade.SessionState.UNKNOWN, where)
			assert_null(portal.is_screensaver_active(), where)
		# Only the foreign request is public; the monitor's own never are.
		assert_eq(public.size(), foreign, "public completions: " + where)
		if foreign == 1:
			assert_eq(active, active_before, "a foreign answer changes nothing: " + where)
		# Only real session handles are ever sent to the portal.
		for method in ["close_session", "inhibit_query_end_response"]:
			for call in mock.calls_to(method):
				assert_true(
					_is_session(call["args"][0]),
					"%s(%s): %s" % [method, _describe_value(call["args"][0]), where]
				)
		for call in mock.calls_to("inhibit_query_end_response"):
			assert_eq(
				states.back() if not states.is_empty() else [-1],
				[Facade.SessionState.QUERY_END],
				"a query is answered only after QUERY_END is reported: " + where
			)
			assert_true(active, "only an active monitor answers: " + where)


# --- Helpers --------------------------------------------------------------------


func _is_session(value: Variant) -> bool:
	return value is String and String(value).begins_with(SESSION_PREFIX)


func _describe_value(value: Variant) -> String:
	return "%s(%s)" % [type_string(typeof(value)), value]


func _random_text(rng: RandomNumberGenerator, max_pieces: int) -> String:
	var text := ""
	for _i in rng.randi_range(0, max_pieces):
		text += URI_PIECES[rng.randi_range(0, URI_PIECES.size() - 1)]
	return text


func _random_scheme(rng: RandomNumberGenerator) -> String:
	const FIRST := "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
	const REST := FIRST + "0123456789+-."
	if rng.randi_range(0, 5) == 0:
		return ["file", "FILE", "File", "fIlE", "https", "mailto", "steam"][rng.randi_range(0, 6)]
	var scheme := FIRST[rng.randi_range(0, FIRST.length() - 1)]
	for _i in rng.randi_range(0, 8):
		scheme += REST[rng.randi_range(0, REST.length() - 1)]
	return scheme


func _random_action(rng: RandomNumberGenerator) -> String:
	match rng.randi_range(0, 7):
		0:
			return ""
		1:
			return "a".repeat(rng.randi_range(120, 136))
		2:
			return "act" + char(rng.randi_range(1, 31))
		3:
			return "act" + char(127)
		4:
			return "dup"
		_:
			return "action-%d" % rng.randi_range(0, 9)


func _random_value(rng: RandomNumberGenerator, depth: int) -> Variant:
	var value: Variant = null
	match rng.randi_range(0, 6 if depth > 0 else 3):
		0:
			value = rng.randi()
		1:
			value = rng.randf()
		2:
			value = _random_text(rng, 6)
		3:
			value = rng.randi_range(0, 1) == 1
		4:
			value = PackedByteArray([rng.randi_range(0, 255), rng.randi_range(0, 255)])
		5:
			value = [_random_value(rng, depth - 1), _random_value(rng, depth - 1)]
		_:
			value = {_random_text(rng, 2): _random_value(rng, depth - 1)}
	return value


## RFC 3986: ALPHA *( ALPHA / DIGIT / "+" / "-" / "." ), ASCII only.
func _reference_scheme_valid(scheme: String) -> bool:
	var regex := RegEx.create_from_string("^[A-Za-z][A-Za-z0-9+.\\-]*$")
	return regex.search(scheme) != null


func _reference_uri_accepted(uri: String) -> bool:
	var colon := uri.find(":")
	if colon <= 0:
		return false
	var scheme := uri.substr(0, colon)
	return _reference_scheme_valid(scheme) and scheme.to_lower() != "file"


func _reference_text_ok(text: String) -> bool:
	if text.is_empty() or text.length() > 128:
		return false
	for i in text.length():
		var c := text.unicode_at(i)
		if c < 32 or c == 127:
			return false
	return true


func _reference_notification_ok(default_action: String, buttons: Array) -> bool:
	if not default_action.is_empty() and not _reference_text_ok(default_action):
		return false
	if buttons.size() > Facade.MAX_NOTIFICATION_BUTTONS:
		return false
	var seen := {}
	for button: DesktopServicesNotificationButton in buttons:
		if not _reference_text_ok(button.label) or not _reference_text_ok(button.action):
			return false
		if seen.has(button.action):
			return false
		seen[button.action] = true
	return true
