# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
class_name DesktopServicesSessionMonitor
extends RefCounted

## State machine behind [method DesktopServices.start_session_monitor].
##
## Game code never uses this directly: the facade owns one, feeds it the
## backend's signals and forwards what it emits. It exists so the monitor's
## lifecycle — a request whose Response may lose the race with the first
## [code]StateChanged[/code], a session that dies with the portal, a query-end
## that must be acknowledged after the game had its say — is in one place.
##
## States are the portal's [code]session-state[/code] codes, which are also the
## values of [enum DesktopServices.SessionState].

signal active_changed(active: bool)
signal screensaver_changed(active: bool)
signal session_state_changed(state: int)
signal error(context: String, message: String)

const STATE_UNKNOWN := 0
const STATE_RUNNING := 1
const STATE_QUERY_END := 2
const STATE_ENDING := 3

## Response codes, as [enum DesktopServices.Response] numbers them.
const _RESPONSE_SUCCESS := 0
const _RESPONSE_CANCELLED := 1

## Most [code]StateChanged[/code] signals held while the request that names
## their session is still pending.
const _MAX_EARLY_STATES := 8

## Where every portal session object lives. A [code]session_handle[/code]
## outside it is malformed: the backend refuses to call it, so a monitor on it
## could never be answered or closed.
const _SESSION_PATH_PREFIX := "/org/freedesktop/portal/desktop/session/"

## Set by the facade whenever its backend changes.
var backend: DesktopServicesBackend = null
## Mirrors the facade's view of the portal bus name. While it is unowned,
## nothing is called: a call would block, or activate a restarting portal.
var portal_owned: bool = true

## Whether the game asked for a monitor and has not stopped it. Survives a
## portal restart, so the monitor follows the new instance.
var _wanted: bool = false
var _parent_window: String = ""
## The pending [code]CreateMonitor[/code] request, or empty.
var _request: String = ""
## The active monitoring session, or empty.
var _session: String = ""
## Requests for a monitor that was stopped or lost before they finished. A
## session one of them still creates is closed on arrival.
var _abandoned: Dictionary = {}
## [code]StateChanged[/code] arguments that arrived before the Response naming
## their session. The portal may send them in either order.
var _early: Array = []
var _screensaver: Variant = null
var _state: int = STATE_UNKNOWN
## Bumped on lifecycle transitions so an in-flight CreateMonitor call that
## returns after a stop, drop, or portal loss cannot clobber newer state.
var _epoch: int = 0
## Epoch of the CreateMonitor call on the stack, before it returns a handle.
var _creating_epoch: int = -1


func is_active() -> bool:
	return not _session.is_empty()


func get_screensaver_active() -> Variant:
	return _screensaver


func get_state() -> int:
	return _state


## [param can_monitor] is whether the backend can serve a monitor right now.
func start(parent_window: String, can_monitor: bool) -> bool:
	if not can_monitor or backend == null:
		return false
	_wanted = true
	_parent_window = parent_window
	if is_active() or not _request.is_empty():
		return true
	return _create()


func stop() -> bool:
	var owner := backend
	var owned := portal_owned
	var had_monitor := _wanted or is_active() or not _request.is_empty()
	_epoch += 1
	_wanted = false
	_abandon_request()
	var session := _session
	var was_active := is_active()
	_session = ""
	_screensaver = null
	_state = STATE_UNKNOWN
	var closed := true
	if not session.is_empty() and owned and owner != null:
		closed = owner.close_session(session)
	if was_active and not is_active():
		active_changed.emit(false)
	return closed if not session.is_empty() else had_monitor


## Closes the monitor before [member backend] is replaced or shut down, without
## emitting [signal active_changed] yet. The caller announces the drop via
## [method announce_dropped] once the backend swap or teardown completes, so a
## handler never sees the dying backend or leaves a dead request behind.
## Returns whether a monitor was active.
func drop() -> bool:
	var owner := backend
	var owned := portal_owned
	var session := _session
	var was_active := is_active()
	_epoch += 1
	backend = null
	_wanted = false
	_request = ""
	_abandoned.clear()
	_early.clear()
	_session = ""
	_screensaver = null
	_state = STATE_UNKNOWN
	if not session.is_empty() and owned and owner != null:
		owner.close_session(session)
	return was_active


## Announces that a monitor active before [method drop] has ended.
func announce_dropped() -> void:
	active_changed.emit(false)


## Returns true when [param handle] was a monitor request, which is then not a
## public [signal DesktopServices.request_completed].
func handle_request_completed(handle: String, response: int, results: Dictionary) -> bool:
	if not handle.is_empty() and handle == _request:
		_request = ""
		_on_created(response, results)
		return true
	if _abandoned.has(handle):
		_abandoned.erase(handle)
		var orphan := _session_handle_of(results)
		if response == _RESPONSE_SUCCESS and not orphan.is_empty() and portal_owned:
			backend.close_session(orphan)
		return true
	return false


func handle_state_changed(session: String, screensaver_active: Variant, portal_state: int) -> void:
	if session.is_empty():
		return
	if session == _session:
		_apply(session, screensaver_active, portal_state)
		return
	# A new session's first state may beat the Response that names it. Hold a
	# few until then; anything else is another client's.
	if not _request.is_empty() and _early.size() < _MAX_EARLY_STATES:
		_early.append([session, screensaver_active, portal_state])


func handle_session_closed(session: String) -> void:
	if session.is_empty() or session != _session:
		return
	var owner := backend
	# Closed by the portal on purpose: asking again would only be refused.
	_wanted = false
	_end()
	if backend == owner:
		error.emit("Session.Closed", "The portal closed the session monitor.")


## The portal bus name lost its owner. The session died with it; the monitor
## stays wanted.
func handle_portal_lost() -> void:
	_epoch += 1
	_abandon_request()
	_end()


## Starts a still-wanted monitor on the new portal instance, unless a signal
## handler already started or stopped one.
func resume_after_portal_appeared(can_monitor: bool) -> void:
	if _wanted and can_monitor and not is_active() and _request.is_empty():
		_create()


func _create() -> bool:
	# A backend signal can reenter start() before the request handle is known.
	# Coalesce starts for this lifecycle, but allow a new one after stop or loss.
	if _creating_epoch == _epoch:
		return true
	var owner := backend
	if owner == null:
		_wanted = false
		return false
	_epoch += 1
	var epoch := _epoch
	_creating_epoch = epoch
	var handle: String = owner.create_inhibit_monitor(_parent_window)
	if _creating_epoch == epoch:
		_creating_epoch = -1
	if backend != owner or _epoch != epoch or not _wanted:
		if not handle.is_empty() and backend == owner:
			_abandoned[handle] = true
		return false
	if handle.is_empty():
		_wanted = false
		return false
	_request = handle
	return true


## Forgets the pending request without cancelling it: a session it still
## creates is closed when its Response arrives.
func _abandon_request() -> void:
	if not _request.is_empty():
		_abandoned[_request] = true
		_request = ""
	_early.clear()


## Clears the active session and every state it reported, and announces it.
func _end() -> void:
	var was_active := is_active()
	_session = ""
	_screensaver = null
	_state = STATE_UNKNOWN
	if was_active:
		active_changed.emit(false)


func _on_created(response: int, results: Dictionary) -> void:
	var early := _early
	_early = []
	var session := _session_handle_of(results) if response == _RESPONSE_SUCCESS else ""
	if session.is_empty():
		# A request lost to a portal restart never gets here: the backend
		# reports the presence change first, which abandons it. Any other
		# ending is the running portal's answer, and asking again would get
		# the same one.
		_wanted = false
		match response:
			_RESPONSE_SUCCESS:
				error.emit("Inhibit.CreateMonitor", "The portal answered without a session handle.")
			_RESPONSE_CANCELLED:
				error.emit("Inhibit.CreateMonitor", "The session monitor was refused.")
			_:
				error.emit(
					"Inhibit.CreateMonitor", "The portal could not start the session monitor."
				)
		return
	var owner := backend
	_session = session
	active_changed.emit(true)
	for held: Array in early:
		if held[0] == session and _session == session and backend == owner:
			_apply(session, held[1], held[2])


func _apply(session: String, screensaver_active: Variant, portal_state: int) -> void:
	var owner := backend
	if screensaver_active != null:
		var active := bool(screensaver_active)
		if _screensaver == null or bool(_screensaver) != active:
			_screensaver = active
			screensaver_changed.emit(active)
	# A handler above may have stopped the monitor or swapped backends.
	if _session != session or backend != owner:
		return
	if portal_state < STATE_RUNNING or portal_state > STATE_ENDING:
		# Absent (0) or undocumented: no answer, not a change.
		return
	if portal_state != _state:
		_state = portal_state
		session_state_changed.emit(portal_state)
	# Every query is answered, after the handlers had their chance to inhibit,
	# and only for the session still being monitored on the same backend.
	if (
		portal_state == STATE_QUERY_END
		and _session == session
		and backend == owner
		and portal_owned
	):
		backend.inhibit_query_end_response(session)


## The session a CreateMonitor answer names, or "" when it names none. Only a
## string under the portal's session path counts: [method str] would turn an
## int, a bool or a container into text that looks like a handle.
static func _session_handle_of(results: Dictionary) -> String:
	var value: Variant = results.get("session_handle", "")
	if not value is String or not String(value).begins_with(_SESSION_PATH_PREFIX):
		return ""
	return value
