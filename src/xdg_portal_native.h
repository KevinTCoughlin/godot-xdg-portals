// SPDX-FileCopyrightText: 2026 Kevin Coughlin
//
// SPDX-License-Identifier: MIT

#ifndef XDG_PORTALS_XDG_PORTAL_NATIVE_H
#define XDG_PORTALS_XDG_PORTAL_NATIVE_H

#include <gio/gio.h>

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/packed_string_array.hpp>
#include <godot_cpp/variant/string.hpp>

#include <atomic>
#include <cstdint>
#include <functional>
#include <list>
#include <map>
#include <mutex>
#include <thread>
#include <utility>
#include <vector>

namespace xdg_portals {

// Native GIO-backed bridge to org.freedesktop.portal.Desktop.
//
// Threading model
// ---------------
// The class owns a private GDBusConnection bound to a private GMainContext that
// is driven by one worker thread. All incoming D-Bus signals are therefore
// dispatched on that worker thread and are handed to Godot with
// `call_deferred()`, so script code only ever sees them on the main thread.
//
// The worker makes every signal subscription, and the portal and GameMode
// daemon name watches, as it starts: before any call can be issued, and whether or not the portal is
// running yet. Subscriptions name the portal's well-known name as sender, so
// they follow whichever process owns it.
//
// Outgoing calls are of two kinds:
//   * Non-interactive calls (property reads, GameMode, Notification, Request
//     .Close, Session.Close, QueryEndResponse) are bounded by
//     SYNC_CALL_TIMEOUT_MS.
//   * Request calls (Inhibit, CreateMonitor, OpenURI) predict their request
//     handle and are issued asynchronously. One subscription to every
//     `org.freedesktop.portal.Request::Response` from the portal routes each
//     Response to its request by object path. They never block the caller.
//     Inhibit and CreateMonitor show no UI, so their Response is due within
//     REQUEST_DEADLINE_MS. OpenURI may wait on the user and has no deadline.
//
// A request always completes: with the portal's Response, or locally with
// RESPONSE_OTHER (2) when the call fails, its reply times out, a non-
// interactive request misses its deadline, or the portal goes away first.
// Giving up on a request closes its Request object and stops tracking it once
// the portal confirms the close. A late success that still arrives is closed,
// not reported, so OTHER never leaves anything held. A request still
// unanswered when the portal name changes owner is completed with OTHER the
// same way, and closed on the new owner: its call may have reached that
// instance instead of the old one. An Inhibit that had
// already succeeded is completed again the same way if that portal instance
// exits. The frontend Request dies with it, so the addon first closes the
// backend Request at the same path: that Close is what releases the session
// inhibitor, and the frontend can no longer send it. The caller is told the
// handle is dead and, if it still wants the session inhibited, calls
// inhibit() again. Inside Flatpak the backend name is not visible, so that
// Close cannot be sent and the session inhibitor may outlive the handle.
class XdgPortalNative : public godot::RefCounted {
	// The macro body is godot-cpp's; its generated casts are not ours to restyle.
	GDCLASS(XdgPortalNative, godot::RefCounted) // NOLINT(misc-const-correctness,modernize-use-auto)

public:
	XdgPortalNative();
	~XdgPortalNative() override;

	// --- Discovery -----------------------------------------------------------
	bool is_available() const;
	godot::String get_unavailable_reason() const;
	// Interface name -> version, or -1 when the interface is not exported.
	// Cached per portal instance; the cache is dropped when the portal restarts.
	godot::Dictionary get_interface_versions();

	// --- org.freedesktop.portal.GameMode -------------------------------------
	// Each returns the portal's own code. For QueryStatus: 0 inactive, 1 active,
	// 2 active and registered by `p_pid`, -1 failed or unknown. RegisterGame
	// returns GAME_MODE_UNANSWERED when the portal did not answer in time: it
	// may still register the pid, so the caller must not assume it did not.
	int game_mode_query_status(int p_pid);
	int game_mode_register(int p_pid);
	int game_mode_unregister(int p_pid);

	// --- org.freedesktop.portal.Inhibit --------------------------------------
	// Returns the request handle, or an empty string when the call could not be
	// started at all.
	godot::String inhibit(int p_flags, const godot::String &p_reason, const godot::String &p_parent_window);
	// Request.Close. For a request the portal has not answered yet, a Close
	// that fails because the object is not exported yet still counts: the
	// request is then given up on, released when the portal answers, and never
	// reported. Returns true then too.
	bool close_request(const godot::String &p_handle);

	// Session monitoring, version 2 and later. Starts CreateMonitor and returns
	// its request handle, or an empty string when the call could not be
	// started. A successful Response carries `session_handle`, after which
	// StateChanged for that session is emitted as `inhibit_state_changed`.
	godot::String create_inhibit_monitor(const godot::String &p_parent_window);
	// QueryEndResponse, version 3 and later. Bounded and synchronous.
	bool inhibit_query_end_response(const godot::String &p_session_handle);
	// org.freedesktop.portal.Session.Close. A session the portal closes itself
	// is reported as `session_closed` instead.
	bool close_session(const godot::String &p_session_handle);

	// --- org.freedesktop.portal.PowerProfileMonitor --------------------------
	// -1 unknown, 0 disabled, 1 enabled.
	int power_saver_state();

	// --- org.freedesktop.portal.OpenURI --------------------------------------
	godot::String open_uri(const godot::String &p_uri, bool p_ask, const godot::String &p_parent_window);
	// -1 unknown (interface or method unavailable), 0 unsupported, 1 supported.
	int scheme_supported(const godot::String &p_scheme);

	// --- org.freedesktop.portal.Notification ---------------------------------
	// `p_button_labels` and `p_button_actions` are parallel. The portal value is
	// built from those two strings only: a button has no target variant.
	bool add_notification(const godot::String &p_id, const godot::String &p_title,
			const godot::String &p_body, const godot::String &p_priority,
			const godot::String &p_default_action, const godot::PackedStringArray &p_button_labels,
			const godot::PackedStringArray &p_button_actions);
	bool remove_notification(const godot::String &p_id);

protected:
	static void _bind_methods();

private:
	// An interactive request, keyed by the handle returned to the caller.
	struct Request {
		// Where the portal's Request object lives: the predicted handle until
		// the call returns, then whatever path the portal answered with.
		godot::String path;
		// The D-Bus member that started it, for error reports.
		godot::String context;
		bool is_inhibit = false;
		// An Inhibit request answered with success stays open, holding the
		// inhibition, until it is closed; it is no longer pending.
		bool answered = false;
		// The addon gave up on it (its call's reply timed out, or it missed its
		// deadline) and the caller was told OTHER, or the caller closed it
		// before the portal had exported it. Request.Close has been sent.
		// Until the portal confirms that close, or `forget_at_us` passes, the
		// request stays routed: whatever a late success grants is released,
		// never reported.
		bool abandoned = false;
		// A portal name change completed it locally while it was unanswered.
		// The call may still have reached the instance that owns the name
		// now: one sent before this client saw the change, or one the bus
		// held while it started the portal. It stays routed, abandoned, so
		// whatever that instance grants is released, and the backend
		// inhibitor it may name is released only once.
		bool lost = false;
		// Monotonic time (g_get_monotonic_time) at which an unanswered
		// non-interactive request is given up. 0 for an interactive request,
		// which waits on the user for as long as the user takes.
		gint64 deadline_us = 0;
		// Monotonic time at which an abandoned request whose close the portal
		// never confirmed is closed once more and forgotten.
		gint64 forget_at_us = 0;
	};

	// A Response that arrived for a path no request claims yet. It can only be
	// ours while a call is in flight, because the portal may answer on a path
	// the client learns only from that call's reply.
	struct UnclaimedResponse {
		godot::String path;
		guint32 response = 2;
		godot::Dictionary results;
	};

	// Worker-thread plumbing.
	GMainContext *context = nullptr;
	GMainLoop *loop = nullptr;
	GDBusConnection *connection = nullptr;
	GCancellable *cancellable = nullptr;
	std::thread worker;
	std::atomic<bool> shutting_down{ false };

	// Touched only on the worker thread.
	guint response_subscription = 0;
	guint power_saver_subscription = 0;
	guint action_invoked_subscription = 0;
	guint inhibit_state_subscription = 0;
	guint session_closed_subscription = 0;
	guint portal_name_watch = 0;
	guint game_mode_daemon_watch = 0;
	// Attached while any request has a deadline or is waiting to be
	// forgotten; it removes itself when none is left. Not owned: the context
	// holds the only reference.
	GSource *request_sweep = nullptr;
	// Whether the GameMode daemon's name has been reported at least once, and
	// its owner then. Empty means unowned.
	bool game_mode_daemon_seen = false;
	godot::String game_mode_daemon_owner;
	// Set while a portal name change is being applied. Closing a backend
	// Request is synchronous and pumps this context, so another name event
	// can arrive in the middle; it is kept and applied afterwards.
	bool handling_portal_name_change = false;
	bool portal_name_change_queued = false;
	// Owner for the queued event. Empty means the name vanished.
	godot::String queued_portal_owner;

	godot::String unavailable_reason;

	// Guards everything below.
	mutable std::mutex state_mutex;
	bool power_saver_known = false;
	// Whether the state has ever been known, so a re-read after the portal
	// restarts can tell a change from a first answer.
	bool power_saver_known_once = false;
	bool power_saver_enabled = false;
	// Bumped on every change signal. A read applied after it returns can see
	// that a signal arrived while it was in flight and must not overwrite it.
	std::uint64_t power_saver_epoch = 0;
	// Whether the portal name has been reported owned or unowned at least once,
	// and by whom. An empty owner means nobody owns it right now.
	bool portal_owner_seen = false;
	godot::String portal_owner;
	// Bumped on every owner change, so a read that started against one portal
	// instance cannot fill the cache for the next.
	guint64 portal_generation = 0;
	std::map<godot::String, int> cached_versions;
	std::map<godot::String, Request> requests;
	// Object path -> public handle, for routing Response signals.
	std::map<godot::String, godot::String> request_paths;
	// A list, not a deque: erasing from the middle of a deque move-assigns the
	// later elements, and godot-cpp 4.4's Dictionary move-assignment leaks
	// the Dictionary it overwrites.
	std::list<UnclaimedResponse> unclaimed_responses;
	int calls_in_flight = 0;
	guint handle_counter = 0;

	// Helpers.
	bool connect_bus();
	void start_worker();
	// Run on the worker as it starts and as it stops.
	void subscribe_all();
	void unsubscribe_all();
	void teardown();
	// Runs `p_work` on the worker thread, where the private GMainContext is
	// thread-default, and waits for it (bounded by SYNC_CALL_TIMEOUT_MS). Every
	// GLib call that captures the thread-default context must go through this.
	// `p_work` must own everything it touches: after a timeout it may still run
	// later, when the caller's stack frame is gone.
	void run_on_worker(std::function<void()> p_work);

	// Synchronous, bounded call against the portal object. Returns nullptr and
	// emits `portal_error` on failure. `r_unanswered`, when given, is set when
	// the failure was no reply in time: the portal may still act on the call.
	GVariant *call_portal_sync(const char *p_interface, const char *p_method, GVariant *p_params,
			const GVariantType *p_reply_type, const char *p_context, bool *r_unanswered = nullptr);
	// Reads several properties in parallel, bounded by one SYNC_CALL_TIMEOUT_MS
	// for the lot. Each result is the unboxed value, owned by the caller, or
	// nullptr. `r_definitive` says, per property, whether the answer may be
	// cached: a value, or the portal saying the interface does not exist.
	std::vector<GVariant *> read_properties(const std::vector<std::pair<const char *, const char *>> &p_properties,
			std::vector<bool> &r_definitive);
	// Versions for `p_interfaces`, from the cache where possible.
	std::vector<int> read_interface_versions(const std::vector<const char *> &p_interfaces);
	int read_interface_version(const char *p_interface);

	// The start of every request handle this instance issues: the request
	// path prefix, its sanitized unique name, and the token prefix. Empty
	// without a connection.
	godot::String own_request_prefix() const;
	// Predicts the handle for the next request and registers it, so a Response
	// is routed to it however early it arrives. `p_interactive` is false for a
	// request that shows no UI, which then gets a deadline.
	godot::String begin_request(godot::String &r_token, const char *p_context, bool p_interactive);
	// Fires an interactive call. On failure the request is completed locally with
	// RESPONSE_OTHER so callers are never left waiting forever.
	void call_portal_async(const char *p_interface, const char *p_method, GVariant *p_params,
			const godot::String &p_handle);
	// The two outcomes of an interactive call's reply, on the worker.
	void on_call_failed(const godot::String &p_handle, const GError *p_error);
	void on_call_started(const godot::String &p_handle, const godot::String &p_actual_path);
	// Routes a Response to its request and completes it. Returns false when no
	// request claims `p_path`.
	bool deliver_response(const godot::String &p_path, guint32 p_response, const godot::Dictionary &p_results);
	// Closes, without waiting, what a late success granted to an abandoned
	// request: the Request object, and the session it names if any. Worker only.
	void release_abandoned(const godot::String &p_path, const godot::Dictionary &p_results);
	// Marks a request given up on. It stays routed until the portal confirms
	// the close that send_abandon_close() sends, or until REQUEST_DEADLINE_MS
	// from now. Called with state_mutex held.
	static void abandon_locked(Request &p_request, gint64 p_now_us);
	// Gives up on `p_handle` if the portal has not answered it, for a Close
	// the game sent that could not reach it: whatever it grants later is
	// released, and it is not reported. Returns false when it is not pending.
	bool abandon_pending(const godot::String &p_handle);
	// Sends Request.Close for a request given up on, at its current path; a
	// confirmed close forgets it. Worker only, without state_mutex.
	void send_abandon_close(const godot::String &p_handle);
	// Request.Close on `p_path`, flagged no-reply-expected. Worker only.
	void close_request_path_no_reply(const godot::String &p_path);
	// Starts the sweep that enforces deadlines, if it is not running. Worker only.
	void arm_request_sweep();
	// Gives up on every request past its deadline, and forgets every abandoned
	// request whose close was never confirmed. Returns whether any request is
	// still waiting on the sweep. Worker only.
	bool sweep_requests();
	// Applies one portal name event. `p_owner` empty means the name vanished.
	// A reentrant event, from the synchronous backend Close below, is queued.
	void dispatch_portal_name_change(const godot::String &p_owner);
	void apply_portal_name_change(const godot::String &p_owner);
	// The three sentences a portal-name change reports. One value, so the
	// sentences cannot be passed in the wrong order.
	struct PortalLossReasons {
		// Requests the old instance had not answered.
		godot::String pending;
		// Inhibitions whose backend request was closed, or that no surviving
		// backend was holding.
		godot::String inhibit_ended;
		// Inhibitions whose backend request could not be closed.
		godot::String inhibit_unreleased;
	};
	// Reports the portal name's new state as `portal_presence_changed`, then
	// completes every unanswered request with RESPONSE_OTHER, and every Inhibit
	// that had already succeeded as well. Before those signals, each Inhibit
	// path is closed on the portal backends that outlive the frontend, so the
	// session inhibitor is released when that Close can be delivered. The
	// unanswered requests are not forgotten: they are given up on, and closed
	// on the new owner when `p_available`, in case their call reached it.
	void fail_pending_requests(const PortalLossReasons &p_reasons, bool p_available);
	// Closes each path on every running backend under IMPL_DESKTOP_BUS_NAME.
	// Returns the paths a backend may still be holding. Worker only.
	std::vector<godot::String> release_orphaned_inhibitions(const std::vector<godot::String> &p_paths);
	void report_lost_requests(const std::vector<std::pair<godot::String, godot::String>> &p_failed,
			const godot::String &p_reason);
	void report_lost_inhibitions(const std::vector<std::pair<godot::String, godot::String>> &p_dropped,
			const std::vector<godot::String> &p_unreleased, const godot::String &p_ended,
			const godot::String &p_unreleased_reason);
	void forget_request_locked(const godot::String &p_handle);
	void emit_portal_presence(bool p_available);
	void emit_game_mode_daemon_presence(bool p_available);

	// `p_epoch_at_start` is `power_saver_epoch` from before a read was issued,
	// when that read's result is applied later and not in bus order. The
	// default applies unconditionally, which is correct for a signal and for
	// a reply handled on the worker before the next message.
	void apply_power_saver(bool p_enabled, bool p_from_signal,
			std::uint64_t p_epoch_at_start = UINT64_MAX);
	void refresh_power_saver_async();

	void emit_error(const godot::String &p_context, const godot::String &p_message);
	void emit_request_completed(const godot::String &p_handle, int p_response, const godot::Dictionary &p_results);

	static void on_request_response(GDBusConnection *p_connection, const gchar *p_sender,
			const gchar *p_path, const gchar *p_interface, const gchar *p_signal,
			GVariant *p_parameters, gpointer p_user_data);
	static void on_properties_changed(GDBusConnection *p_connection, const gchar *p_sender,
			const gchar *p_path, const gchar *p_interface, const gchar *p_signal,
			GVariant *p_parameters, gpointer p_user_data);
	static void on_action_invoked(GDBusConnection *p_connection, const gchar *p_sender,
			const gchar *p_path, const gchar *p_interface, const gchar *p_signal,
			GVariant *p_parameters, gpointer p_user_data);
	static void on_inhibit_state_changed(GDBusConnection *p_connection, const gchar *p_sender,
			const gchar *p_path, const gchar *p_interface, const gchar *p_signal,
			GVariant *p_parameters, gpointer p_user_data);
	static void on_session_closed(GDBusConnection *p_connection, const gchar *p_sender,
			const gchar *p_path, const gchar *p_interface, const gchar *p_signal,
			GVariant *p_parameters, gpointer p_user_data);
	static void on_portal_appeared(GDBusConnection *p_connection, const gchar *p_name,
			const gchar *p_owner, gpointer p_user_data);
	static void on_portal_vanished(GDBusConnection *p_connection, const gchar *p_name, gpointer p_user_data);
	static void on_game_mode_daemon_appeared(GDBusConnection *p_connection, const gchar *p_name,
			const gchar *p_owner, gpointer p_user_data);
	static void on_game_mode_daemon_vanished(GDBusConnection *p_connection, const gchar *p_name,
			gpointer p_user_data);
	static void on_request_call_finished(GObject *p_source, GAsyncResult *p_result, gpointer p_user_data);
	static void on_abandon_close_finished(GObject *p_source, GAsyncResult *p_result, gpointer p_user_data);
	static gboolean on_request_sweep(gpointer p_user_data);
	static void on_power_saver_read(GObject *p_source, GAsyncResult *p_result, gpointer p_user_data);
};

} // namespace xdg_portals

#endif // XDG_PORTALS_XDG_PORTAL_NATIVE_H
