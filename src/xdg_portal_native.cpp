// SPDX-FileCopyrightText: 2026 Kevin Coughlin
//
// SPDX-License-Identifier: MIT

#include "xdg_portal_native.h"

#include "gvariant_conv.h"
#include "portal_constants.h"

#include <godot_cpp/classes/global_constants.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/utility_functions.hpp>

#include <algorithm>
#include <array>
#include <chrono>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <functional>
#include <memory>
#include <mutex>
#include <utility>
#include <vector>

using namespace godot;

namespace xdg_portals {

namespace {

// Set XDG_PORTALS_DEBUG=1 to trace bus traffic on stderr. Diagnosing portal
// problems otherwise means guessing, because the portal service logs elsewhere.
bool debug_enabled() {
	static const bool enabled = g_getenv("XDG_PORTALS_DEBUG") != nullptr;
	return enabled;
}

#define XDGP_LOG(...)                                 \
	do {                                              \
		if (debug_enabled()) {                        \
			g_printerr("[xdg_portals] " __VA_ARGS__); \
		}                                             \
	} while (0)

// Every handle_token this extension sends starts with this, so a handle under
// this prefix on its own connection is one it issued.
constexpr const char *REQUEST_TOKEN_PREFIX = "godot_xdg_";

// Response code used whenever a request ends without the portal's answer.
constexpr guint32 RESPONSE_OTHER = 2;

// The interfaces whose version is reported by get_interface_versions().
constexpr std::array<const char *, 5> PORTAL_INTERFACES = {
	IFACE_GAME_MODE,
	IFACE_INHIBIT,
	IFACE_POWER_PROFILE_MONITOR,
	IFACE_OPEN_URI,
	IFACE_NOTIFICATION,
};

// Responses held while waiting for a call's reply to name their path. Real
// portals answer on the predicted path, so this only fills when a portal
// answers on a different one faster than its own reply is dispatched; the cap
// keeps other clients' Responses, which a path-less subscription also sees,
// from accumulating.
constexpr std::size_t MAX_UNCLAIMED_RESPONSES = 32;

// Bounds the final drain of the worker's context at teardown. Each iteration
// dispatches one batch of ready sources; a few suffice in practice.
constexpr int MAX_DRAIN_ITERATIONS = 1000;

// One unit of work marshalled onto the worker thread.
//
// This exists because several GLib entry points capture whatever GMainContext
// is thread-default *at call time* and dispatch their work there:
// `g_dbus_connection_call()` dispatches its reply callback through it, and
// `g_dbus_connection_signal_subscribe()` resolves a well-known sender name to
// its current unique name through it. Called bare from Godot's main thread they
// attach to GLib's global default context, which nothing in a Godot process
// ever iterates — replies never arrive and subscribed signals silently never
// match their sender.
//
// Pushing the worker's context as thread-default on the main thread does not
// work either: the running GMainLoop owns that context, so the push fails
// (GLib logs `assertion 'acquired_context' failed`) and leaves the wrong
// context in place. The only correct option is to run those calls *on* the
// worker thread, where the context already is thread-default.
struct WorkerTask {
	std::function<void()> work;
	std::mutex mutex;
	std::condition_variable finished;
	bool done = false;
};

gboolean run_worker_task(gpointer p_data) {
	const auto *task = static_cast<std::shared_ptr<WorkerTask> *>(p_data);
	(*task)->work();
	{
		const std::scoped_lock guard((*task)->mutex);
		(*task)->done = true;
	}
	(*task)->finished.notify_all();
	return G_SOURCE_REMOVE;
}

// Also runs for a task that never ran because the context was torn down first:
// destroying the std::function then releases whatever it captured.
void destroy_worker_task(gpointer p_data) {
	delete static_cast<std::shared_ptr<WorkerTask> *>(p_data);
}

// Payload handed to the async reply callback of an interactive call.
struct RequestCallContext {
	XdgPortalNative *owner = nullptr;
	String handle;
};

struct VariantUnref {
	void operator()(GVariant *p_variant) const { g_variant_unref(p_variant); }
};
using VariantPtr = std::unique_ptr<GVariant, VariantUnref>;

// An interactive call waiting to be issued on the worker. Owns its parameters
// and reply payload until the call takes them, so a task that is dropped
// unrun at teardown leaks neither.
struct PendingCall {
	VariantPtr params;
	std::unique_ptr<RequestCallContext> payload;
};

// Results of a parallel property read. Shared between the waiting caller and
// the reply callbacks, so a caller that gave up never leaves a callback
// writing to freed memory, and a late value is freed with the batch.
struct PropertyBatch {
	std::mutex mutex;
	std::condition_variable finished;
	std::vector<VariantPtr> values;
	std::vector<bool> definitive;
	std::size_t remaining = 0;
};

struct PropertyRead {
	std::shared_ptr<PropertyBatch> batch;
	std::size_t index = 0;
};

// Carried on an async power-saver Get so the reply can be dropped when a
// PropertiesChanged arrived after the call was issued.
struct PowerSaverRead {
	XdgPortalNative *self = nullptr;
	std::uint64_t epoch = 0;
};

// Whether a failed property read is the portal's own answer that the property
// does not exist — worth caching — rather than a timeout or a missing service.
bool is_definitive_absence(const GError *p_error) {
	return p_error != nullptr && p_error->domain == G_DBUS_ERROR &&
			(p_error->code == G_DBUS_ERROR_INVALID_ARGS ||
					p_error->code == G_DBUS_ERROR_UNKNOWN_INTERFACE ||
					p_error->code == G_DBUS_ERROR_UNKNOWN_PROPERTY ||
					p_error->code == G_DBUS_ERROR_UNKNOWN_METHOD ||
					p_error->code == G_DBUS_ERROR_UNKNOWN_OBJECT);
}

void on_property_read(GObject *p_source, GAsyncResult *p_result, gpointer p_user_data) {
	const std::unique_ptr<PropertyRead> read(static_cast<PropertyRead *>(p_user_data));

	GError *error = nullptr;
	GVariant *reply = g_dbus_connection_call_finish(G_DBUS_CONNECTION(p_source), p_result, &error);
	GVariant *value = nullptr;
	bool definitive = false;
	if (reply != nullptr) {
		g_variant_get(reply, "(v)", &value);
		g_variant_unref(reply);
		definitive = true;
	} else {
		definitive = is_definitive_absence(error);
		g_clear_error(&error);
	}

	{
		const std::scoped_lock guard(read->batch->mutex);
		read->batch->values[read->index].reset(value);
		read->batch->definitive[read->index] = definitive;
		read->batch->remaining--;
	}
	read->batch->finished.notify_all();
}

// Outcome of the bounded asynchronous bus connection in connect_bus().
struct ConnectAttempt {
	GDBusConnection *connection = nullptr;
	GError *error = nullptr;
	bool done = false;
};

void on_bus_connected(GObject * /*p_source*/, GAsyncResult *p_result, gpointer p_user_data) {
	const std::unique_ptr<std::shared_ptr<ConnectAttempt>> attempt(
			static_cast<std::shared_ptr<ConnectAttempt> *>(p_user_data));
	(*attempt)->connection = g_dbus_connection_new_for_address_finish(p_result, &(*attempt)->error);
	(*attempt)->done = true;
}

gboolean set_flag(gpointer p_data) {
	*static_cast<bool *>(p_data) = true;
	return G_SOURCE_REMOVE;
}

// Iterates `p_context` until `p_attempt` is done or `p_timeout_ms` passes.
void iterate_until_done(GMainContext *p_context, const ConnectAttempt &p_attempt, guint p_timeout_ms) {
	bool timed_out = false;
	GSource *timer = g_timeout_source_new(p_timeout_ms);
	g_source_set_callback(timer, &set_flag, &timed_out, nullptr);
	g_source_attach(timer, p_context);
	while (!p_attempt.done && !timed_out) {
		g_main_context_iteration(p_context, TRUE);
	}
	g_source_destroy(timer);
	g_source_unref(timer);
}

// The portal spec asks clients to derive the request object path from their own
// unique bus name so they can subscribe before the call is made.
String sanitized_unique_name(GDBusConnection *p_connection) {
	const gchar *unique = g_dbus_connection_get_unique_name(p_connection);
	if (unique == nullptr) {
		return String();
	}
	String name = String::utf8(unique);
	if (name.begins_with(":")) {
		name = name.substr(1);
	}
	return name.replace(".", "_");
}

bool is_valid_scheme(const String &p_scheme) {
	if (p_scheme.is_empty()) {
		return false;
	}
	for (int i = 0; i < p_scheme.length(); i++) {
		const char32_t c = p_scheme[i];
		const bool alpha = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
		const bool digit = c >= '0' && c <= '9';
		if (i == 0) {
			if (!alpha) {
				return false;
			}
		} else if (!alpha && !digit && c != '+' && c != '-' && c != '.') {
			return false;
		}
	}
	return true;
}

} // namespace

XdgPortalNative::XdgPortalNative() {
	if (!connect_bus()) {
		return;
	}
	start_worker();

	// One parallel read seeds the power-saver state and the version cache, so
	// startup costs at most one timeout however many reads are slow, and the
	// facade's first capability refresh is answered from the cache.
	std::vector<std::pair<const char *, const char *>> properties;
	properties.emplace_back(IFACE_POWER_PROFILE_MONITOR, PROP_POWER_SAVER_ENABLED);
	for (const char *interface : PORTAL_INTERFACES) {
		properties.emplace_back(interface, "version");
	}
	guint64 generation = 0;
	std::uint64_t power_epoch = 0;
	{
		const std::scoped_lock guard(state_mutex);
		generation = portal_generation;
		power_epoch = power_saver_epoch;
	}
	std::vector<bool> definitive;
	std::vector<GVariant *> values = read_properties(properties, definitive);

	bool power_known = false;
	if (values[0] != nullptr) {
		if (g_variant_is_of_type(values[0], G_VARIANT_TYPE_BOOLEAN)) {
			// Applied back on this thread, after the worker may already have
			// handled a newer PropertiesChanged. The epoch skips the read then.
			apply_power_saver(g_variant_get_boolean(values[0]), false, power_epoch);
		}
		g_variant_unref(values[0]);
	}
	{
		const std::scoped_lock guard(state_mutex);
		power_known = power_saver_known;
	}
	{
		const std::scoped_lock guard(state_mutex);
		for (std::size_t i = 1; i < values.size(); i++) {
			int version = -1;
			if (values[i] != nullptr) {
				const Variant converted = gvariant_to_variant(values[i]);
				if (converted.get_type() == Variant::INT) {
					version = static_cast<int>(static_cast<int64_t>(converted));
				}
				g_variant_unref(values[i]);
			}
			if (definitive[i] && generation == portal_generation) {
				cached_versions[String::utf8(PORTAL_INTERFACES[i - 1])] = version;
			}
		}
	}

	// A portal that is still starting may not have answered in time. Ask again
	// without waiting; the answer is applied whenever it comes.
	if (!power_known) {
		run_on_worker([this]() { refresh_power_saver_async(); });
	}
}

XdgPortalNative::~XdgPortalNative() {
	teardown();
}

bool XdgPortalNative::connect_bus() {
	context = g_main_context_new();
	cancellable = g_cancellable_new();

	GError *error = nullptr;
	gchar *address = g_dbus_address_get_for_bus_sync(G_BUS_TYPE_SESSION, nullptr, &error);
	if (address == nullptr) {
		unavailable_reason = error != nullptr
				? String::utf8(error->message)
				: String("No session bus address is available.");
		g_clear_error(&error);
		g_clear_object(&cancellable);
		g_main_context_unref(context);
		context = nullptr;
		return false;
	}

	// Creating the connection while our context is the thread-default binds all
	// of its signal dispatching to the worker thread started below. The worker
	// is not running yet, so pushing it here is safe (see WorkerTask above).
	g_main_context_push_thread_default(context);

	// A synchronous connect has no timeout: a bus that accepts the socket and
	// then never answers the handshake would hang the game at startup. Connect
	// asynchronously and iterate the context ourselves, bounded.
	//
	// GDBusConnectionFlags is a bit-flag enum, so an OR of two flags is valid
	// even though no single enumerator equals it. GLib before 2.88 does not mark
	// it G_GNUC_FLAG_ENUM (Ubuntu 24.04 ships 2.80), and without that the
	// analyzer cannot tell.
	const auto attempt = std::make_shared<ConnectAttempt>();
	g_dbus_connection_new_for_address(address,
			static_cast<GDBusConnectionFlags>(G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT | // NOLINT(clang-analyzer-optin.core.EnumCastOutOfRange)
					G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION),
			nullptr, cancellable, &on_bus_connected, new std::shared_ptr<ConnectAttempt>(attempt));
	g_free(address);

	iterate_until_done(context, *attempt, CONNECT_TIMEOUT_MS);
	if (!attempt->done) {
		// Cancelling unblocks the handshake; give the cancellation a moment to
		// be delivered so nothing is left running against our context.
		g_cancellable_cancel(cancellable);
		iterate_until_done(context, *attempt, CONNECT_CANCEL_GRACE_MS);
	}
	g_main_context_pop_thread_default(context);

	if (!attempt->done || attempt->connection == nullptr) {
		const bool timed_out = !attempt->done || g_cancellable_is_cancelled(cancellable);
		if (timed_out) {
			unavailable_reason = vformat("Timed out connecting to the session bus after %d ms.",
					CONNECT_TIMEOUT_MS);
		} else {
			unavailable_reason = attempt->error != nullptr
					? String::utf8(attempt->error->message)
					: String("Could not connect to the session bus.");
		}
		g_clear_error(&attempt->error);
		// If the attempt never finished, GLib still holds a task bound to this
		// context; its reference keeps the context alive, never iterated, and
		// the attempt is abandoned with it.
		g_clear_object(&cancellable);
		g_main_context_unref(context);
		context = nullptr;
		return false;
	}

	connection = attempt->connection;
	attempt->connection = nullptr;

	// A dropped bus must not take the game down with it.
	g_dbus_connection_set_exit_on_close(connection, FALSE);
	return true;
}

void XdgPortalNative::start_worker() {
	loop = g_main_loop_new(context, FALSE);
	// The worker owns the context: it pushes it as thread-default so that every
	// callback dispatched from the loop sees it, and runs the loop until
	// teardown. Nothing else may push this context (see WorkerTask above).
	worker = std::thread([this]() {
		g_main_context_push_thread_default(context);
		// Before the loop runs, so no call made through run_on_worker() can
		// overtake the subscriptions it depends on.
		subscribe_all();
		g_main_loop_run(loop);
		unsubscribe_all();
		// Closing here, with the context still current, lets the cancelled and
		// failed calls it causes be delivered by the drain below.
		g_dbus_connection_close_sync(connection, nullptr, nullptr);
		// Deliver what is still queued: replies to cancelled calls free their
		// payloads, and worker tasks that never ran release what they captured.
		for (int i = 0; i < MAX_DRAIN_ITERATIONS && g_main_context_iteration(context, FALSE); i++) {
		}
		g_main_context_pop_thread_default(context);
	});
}

void XdgPortalNative::subscribe_all() {
	// Every Response from the portal, whatever its path. Subscribing per path
	// cannot work for a portal that answers on a path other than the one
	// predicted: the client learns that path from the call's reply, and a match
	// rule added then can be overtaken by a Response sent straight after it.
	response_subscription = g_dbus_connection_signal_subscribe(connection, PORTAL_BUS_NAME,
			IFACE_REQUEST, "Response", nullptr, nullptr, G_DBUS_SIGNAL_FLAGS_NONE,
			&XdgPortalNative::on_request_response, this, nullptr);
	// Made unconditionally, not only when the interface answered at startup: a
	// portal that was slow or not yet running then would otherwise never be
	// listened to.
	power_saver_subscription = g_dbus_connection_signal_subscribe(connection,
			PORTAL_BUS_NAME, IFACE_PROPERTIES, "PropertiesChanged", PORTAL_OBJECT_PATH,
			IFACE_POWER_PROFILE_MONITOR, G_DBUS_SIGNAL_FLAGS_NONE,
			&XdgPortalNative::on_properties_changed, this, nullptr);
	action_invoked_subscription = g_dbus_connection_signal_subscribe(connection,
			PORTAL_BUS_NAME, IFACE_NOTIFICATION, "ActionInvoked", PORTAL_OBJECT_PATH,
			nullptr, G_DBUS_SIGNAL_FLAGS_NONE,
			&XdgPortalNative::on_action_invoked, this, nullptr);
	// Session monitoring. StateChanged names the session it is for; the facade
	// keeps only its own. Closed arrives on the session's own path, which is
	// not known until CreateMonitor answers, so it is matched on any path.
	inhibit_state_subscription = g_dbus_connection_signal_subscribe(connection,
			PORTAL_BUS_NAME, IFACE_INHIBIT, "StateChanged", PORTAL_OBJECT_PATH,
			nullptr, G_DBUS_SIGNAL_FLAGS_NONE,
			&XdgPortalNative::on_inhibit_state_changed, this, nullptr);
	session_closed_subscription = g_dbus_connection_signal_subscribe(connection,
			PORTAL_BUS_NAME, IFACE_SESSION, "Closed", nullptr,
			nullptr, G_DBUS_SIGNAL_FLAGS_NONE,
			&XdgPortalNative::on_session_closed, this, nullptr);
	// Tells a portal that crashed or restarted apart from one that is just quiet.
	portal_name_watch = g_bus_watch_name_on_connection(connection, PORTAL_BUS_NAME,
			G_BUS_NAME_WATCHER_FLAGS_NONE, &XdgPortalNative::on_portal_appeared,
			&XdgPortalNative::on_portal_vanished, this, nullptr);
	// gamemoded holds GameMode registrations, not the portal. When it restarts
	// they are gone, and the facade has to register again. No auto-start flag:
	// watching must not activate the daemon.
	game_mode_daemon_watch = g_bus_watch_name_on_connection(connection,
			GAME_MODE_DAEMON_BUS_NAME, G_BUS_NAME_WATCHER_FLAGS_NONE,
			&XdgPortalNative::on_game_mode_daemon_appeared,
			&XdgPortalNative::on_game_mode_daemon_vanished, this, nullptr);
	XDGP_LOG("subscribed: response %u, power %u, action %u, state %u, closed %u, watch %u, gamemode watch %u\n",
			response_subscription, power_saver_subscription, action_invoked_subscription,
			inhibit_state_subscription, session_closed_subscription, portal_name_watch,
			game_mode_daemon_watch);
}

void XdgPortalNative::unsubscribe_all() {
	if (request_sweep != nullptr) {
		g_source_destroy(request_sweep);
		request_sweep = nullptr;
	}
	for (guint *id : { &response_subscription, &power_saver_subscription, &action_invoked_subscription,
				 &inhibit_state_subscription, &session_closed_subscription }) {
		if (*id != 0) {
			g_dbus_connection_signal_unsubscribe(connection, *id);
			*id = 0;
		}
	}
	for (guint *id : { &portal_name_watch, &game_mode_daemon_watch }) {
		if (*id != 0) {
			g_bus_unwatch_name(*id);
			*id = 0;
		}
	}
}

void XdgPortalNative::run_on_worker(std::function<void()> p_work) {
	if (context == nullptr) {
		return;
	}
	// A callback dispatched from the loop already runs on the worker.
	if (g_main_context_is_owner(context)) {
		p_work();
		return;
	}

	std::shared_ptr<WorkerTask> task = std::make_shared<WorkerTask>();
	task->work = std::move(p_work);

	// The task owns everything the callback touches, so a timed-out wait can
	// never leave the worker writing to a dead stack frame.
	g_main_context_invoke_full(context, G_PRIORITY_DEFAULT, &run_worker_task,
			new std::shared_ptr<WorkerTask>(task), &destroy_worker_task);

	std::unique_lock<std::mutex> lock(task->mutex);
	if (!task->finished.wait_for(lock, std::chrono::milliseconds(SYNC_CALL_TIMEOUT_MS),
				[&task]() { return task->done; })) {
		XDGP_LOG("timed out waiting for a worker task\n");
	}
}

void XdgPortalNative::teardown() {
	shutting_down.store(true);

	if (cancellable != nullptr) {
		g_cancellable_cancel(cancellable);
	}
	if (loop != nullptr) {
		g_main_loop_quit(loop);
	}
	if (worker.joinable()) {
		worker.join();
	}
	if (loop != nullptr) {
		g_main_loop_unref(loop);
		loop = nullptr;
	}
	{
		const std::scoped_lock guard(state_mutex);
		requests.clear();
		request_paths.clear();
		unclaimed_responses.clear();
		cached_versions.clear();
	}
	if (connection != nullptr) {
		g_object_unref(connection);
		connection = nullptr;
	}
	g_clear_object(&cancellable);
	if (context != nullptr) {
		g_main_context_unref(context);
		context = nullptr;
	}
}

// --- Signal plumbing --------------------------------------------------------

void XdgPortalNative::emit_error(const String &p_context, const String &p_message) {
	if (shutting_down.load()) {
		return;
	}
	call_deferred("emit_signal", "portal_error", p_context, p_message);
}

void XdgPortalNative::emit_request_completed(const String &p_handle, int p_response, const Dictionary &p_results) {
	if (shutting_down.load()) {
		return;
	}
	call_deferred("emit_signal", "request_completed", p_handle, p_response, p_results);
}

// --- Portal lifecycle -------------------------------------------------------

void XdgPortalNative::on_portal_appeared(GDBusConnection * /*p_connection*/, const gchar * /*p_name*/,
		const gchar *p_owner, gpointer p_user_data) {
	auto *self = static_cast<XdgPortalNative *>(p_user_data);
	if (self->shutting_down.load()) {
		return;
	}
	self->dispatch_portal_name_change(String::utf8(p_owner));
}

void XdgPortalNative::on_portal_vanished(GDBusConnection * /*p_connection*/, const gchar * /*p_name*/,
		gpointer p_user_data) {
	auto *self = static_cast<XdgPortalNative *>(p_user_data);
	if (self->shutting_down.load()) {
		return;
	}
	self->dispatch_portal_name_change(String());
}

void XdgPortalNative::dispatch_portal_name_change(const String &p_owner) {
	// Closing a backend Request pumps this context, and the name can move
	// again while that call waits. Keep the latest event and apply it once
	// the one in progress has finished, so the two cannot nest.
	if (handling_portal_name_change) {
		XDGP_LOG("portal name changed again while the previous change was being applied\n");
		portal_name_change_queued = true;
		queued_portal_owner = p_owner;
		return;
	}
	handling_portal_name_change = true;
	apply_portal_name_change(p_owner);
	while (portal_name_change_queued) {
		portal_name_change_queued = false;
		const String owner = queued_portal_owner;
		apply_portal_name_change(owner);
	}
	handling_portal_name_change = false;
}

void XdgPortalNative::apply_portal_name_change(const String &p_owner) {
	if (p_owner.is_empty()) {
		bool was_owned = false;
		{
			const std::scoped_lock guard(state_mutex);
			was_owned = !portal_owner.is_empty();
			portal_owner_seen = true;
			portal_owner = String();
			portal_generation++;
			cached_versions.clear();
			// Nobody is left to report the state; it is unknown until a portal is.
			power_saver_known = false;
		}
		XDGP_LOG("portal name has no owner%s\n", was_owned ? " (it went away)" : "");
		if (was_owned) {
			fail_pending_requests(
					{
							"The portal service went away before answering.",
							"The inhibition ended because the portal service went away.",
							"The portal service went away. The request handle is dead, and the session inhibitor could not be released.",
					},
					false);
		}
		return;
	}

	bool replaced = false;
	{
		const std::scoped_lock guard(state_mutex);
		// The first report is the portal as found at startup; the constructor
		// has already read its state. Any later owner is a new instance.
		replaced = portal_owner_seen && portal_owner != p_owner;
		portal_owner_seen = true;
		portal_owner = p_owner;
		if (replaced) {
			portal_generation++;
			cached_versions.clear();
		}
	}
	XDGP_LOG("portal owned by %s%s\n", p_owner.utf8().get_data(), replaced ? " (new instance)" : "");
	if (replaced) {
		// Requests belong to the instance that died. Whatever it had not
		// answered, it never will. An inhibition it had granted is released
		// through the backend before the caller is told the handle is dead.
		refresh_power_saver_async();
		fail_pending_requests(
				{
						"The portal service was replaced before answering.",
						"The inhibition ended because the portal service was replaced.",
						"The portal service was replaced. The request handle is dead, and the session inhibitor could not be released.",
				},
				true);
	}
}

// Both run on the worker, the only thread that touches the daemon state.
void XdgPortalNative::on_game_mode_daemon_appeared(GDBusConnection * /*p_connection*/,
		const gchar * /*p_name*/, const gchar *p_owner, gpointer p_user_data) {
	auto *self = static_cast<XdgPortalNative *>(p_user_data);
	if (self->shutting_down.load()) {
		return;
	}
	const String owner = String::utf8(p_owner);
	// The first report is the daemon as found at startup; nothing has been
	// registered with an earlier one.
	const bool was_seen = self->game_mode_daemon_seen;
	const String previous = self->game_mode_daemon_owner;
	self->game_mode_daemon_seen = true;
	self->game_mode_daemon_owner = owner;
	if (!was_seen || previous == owner) {
		return;
	}
	XDGP_LOG("gamemode daemon owned by %s (new instance)\n", p_owner);
	if (!previous.is_empty()) {
		// Replaced without an unowned gap: what the old owner held is gone.
		self->emit_game_mode_daemon_presence(false);
	}
	self->emit_game_mode_daemon_presence(true);
}

void XdgPortalNative::on_game_mode_daemon_vanished(GDBusConnection * /*p_connection*/,
		const gchar * /*p_name*/, gpointer p_user_data) {
	auto *self = static_cast<XdgPortalNative *>(p_user_data);
	if (self->shutting_down.load()) {
		return;
	}
	const bool was_owned = !self->game_mode_daemon_owner.is_empty();
	self->game_mode_daemon_seen = true;
	self->game_mode_daemon_owner = String();
	if (was_owned) {
		XDGP_LOG("gamemode daemon name has no owner (it went away)\n");
		self->emit_game_mode_daemon_presence(false);
	}
}

namespace {

// A backend bus name: the well-known name itself, or one suffix of it.
bool is_impl_desktop_name(const char *p_name) {
	if (!g_str_has_prefix(p_name, IMPL_DESKTOP_BUS_NAME)) {
		return false;
	}
	const char next = p_name[strlen(IMPL_DESKTOP_BUS_NAME)];
	return next == '\0' || next == '.';
}

bool bus_name_less(const String &p_a, const String &p_b) {
	const CharString a_utf8 = p_a.utf8();
	const CharString b_utf8 = p_b.utf8();
	return strcmp(a_utf8.get_data(), b_utf8.get_data()) < 0;
}

bool contains_path(const std::vector<String> &p_paths, const String &p_path) {
	return std::any_of(p_paths.begin(), p_paths.end(),
			[&p_path](const String &p_have) { return p_have == p_path; });
}

// Object paths only, each once. Anything else is not a request we exported.
std::vector<String> unique_object_paths(const std::vector<String> &p_paths) {
	std::vector<String> paths;
	for (const String &path : p_paths) {
		if (contains_path(paths, path)) {
			continue;
		}
		if (g_variant_is_object_path(path.utf8().get_data())) {
			paths.push_back(path);
		}
	}
	return paths;
}

enum class ImplCloseResult : std::uint8_t {
	CLOSED,
	ABSENT,
	BLOCKED,
};

// UnknownObject and its kin mean this backend is not holding the request.
// Anything else means we could not ask, so the inhibitor may still be held.
ImplCloseResult close_impl_request(GDBusConnection *p_connection, GCancellable *p_cancellable,
		const char *p_bus_name, const String &p_path) {
	const CharString path = p_path.utf8();
	GError *error = nullptr;
	GVariant *reply = g_dbus_connection_call_sync(p_connection, p_bus_name, path.get_data(),
			IFACE_IMPL_REQUEST, "Close", nullptr, nullptr, G_DBUS_CALL_FLAGS_NO_AUTO_START,
			IMPL_CLOSE_TIMEOUT_MS, p_cancellable, &error);
	if (reply != nullptr) {
		g_variant_unref(reply);
		XDGP_LOG("closed backend request %s on %s\n", path.get_data(), p_bus_name);
		return ImplCloseResult::CLOSED;
	}
	const bool absent = error != nullptr &&
			(g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_METHOD) ||
					g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_OBJECT) ||
					g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_INTERFACE) ||
					g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_NAME_HAS_NO_OWNER) ||
					g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_SERVICE_UNKNOWN));
	const char *message = "?";
	if (error != nullptr) {
		message = error->message;
	}
	XDGP_LOG("backend Close %s %s: %s\n", p_bus_name, path.get_data(), message);
	g_clear_error(&error);
	if (absent) {
		return ImplCloseResult::ABSENT;
	}
	return ImplCloseResult::BLOCKED;
}

struct BackendNames {
	// False when ListNames itself failed. The names are then unknown, which
	// is not the same as an empty result.
	bool listed = false;
	std::vector<String> names;
};

BackendNames list_impl_backend_names(GDBusConnection *p_connection, GCancellable *p_cancellable) {
	BackendNames found;
	GError *error = nullptr;
	GVariant *reply = g_dbus_connection_call_sync(p_connection, "org.freedesktop.DBus",
			"/org/freedesktop/DBus", "org.freedesktop.DBus", "ListNames", nullptr, G_VARIANT_TYPE("(as)"),
			G_DBUS_CALL_FLAGS_NO_AUTO_START, IMPL_CLOSE_TIMEOUT_MS, p_cancellable, &error);
	if (reply == nullptr) {
		const char *message = "?";
		if (error != nullptr) {
			message = error->message;
		}
		XDGP_LOG("could not list bus names: %s\n", message);
		g_clear_error(&error);
		return found;
	}
	found.listed = true;
	GVariantIter *iter = nullptr;
	g_variant_get(reply, "(as)", &iter);
	const gchar *listed = nullptr;
	while (iter != nullptr && g_variant_iter_next(iter, "&s", &listed)) {
		if (is_impl_desktop_name(listed)) {
			found.names.push_back(String::utf8(listed));
		}
	}
	if (iter != nullptr) {
		g_variant_iter_free(iter);
	}
	g_variant_unref(reply);
	std::sort(found.names.begin(), found.names.end(), bus_name_less);
	return found;
}

// True when some backend closed the path, or every backend said it had no
// such request. False when a backend refused the call: it may still hold it.
bool path_was_released(GDBusConnection *p_connection, GCancellable *p_cancellable,
		const std::vector<String> &p_backends, const String &p_path) {
	bool blocked = false;
	for (const String &backend : p_backends) {
		const CharString bus_name = backend.utf8();
		const ImplCloseResult result =
				close_impl_request(p_connection, p_cancellable, bus_name.get_data(), p_path);
		if (result == ImplCloseResult::CLOSED) {
			return true;
		}
		if (result == ImplCloseResult::BLOCKED) {
			blocked = true;
		}
	}
	return !blocked;
}

} // namespace

std::vector<String> XdgPortalNative::release_orphaned_inhibitions(const std::vector<String> &p_paths) {
	std::vector<String> paths = unique_object_paths(p_paths);
	if (paths.empty() || connection == nullptr) {
		return paths;
	}
	const BackendNames backends = list_impl_backend_names(connection, cancellable);
	XDGP_LOG("%zu backend name(s) for %zu inhibition(s)\n", backends.names.size(), paths.size());
	if (!backends.listed) {
		// Unknown whether a backend is still holding these.
		return paths;
	}
	// No separate backend is running. The frontend held the inhibitor, and
	// that process is gone. Inside a Flatpak the backend name is filtered
	// out, which is a different situation: the host backend may still hold it.
	if (backends.names.empty()) {
		if (g_getenv("FLATPAK_ID") != nullptr) {
			return paths;
		}
		return {};
	}
	std::vector<String> unreleased;
	for (const String &path : paths) {
		if (!path_was_released(connection, cancellable, backends.names, path)) {
			unreleased.push_back(path);
		}
	}
	return unreleased;
}

void XdgPortalNative::report_lost_requests(const std::vector<std::pair<String, String>> &p_failed,
		const String &p_reason) {
	for (const auto &request : p_failed) {
		XDGP_LOG("failing %s: %s\n", request.first.utf8().get_data(), p_reason.utf8().get_data());
		emit_error(request.second, p_reason);
		emit_request_completed(request.first, static_cast<int>(RESPONSE_OTHER), Dictionary());
	}
}

void XdgPortalNative::report_lost_inhibitions(const std::vector<std::pair<String, String>> &p_dropped,
		const std::vector<String> &p_unreleased, const String &p_ended, const String &p_unreleased_reason) {
	for (const auto &inhibit : p_dropped) {
		if (contains_path(p_unreleased, inhibit.second)) {
			XDGP_LOG("inhibition %s could not be released: %s\n", inhibit.first.utf8().get_data(),
					p_unreleased_reason.utf8().get_data());
			emit_error("Inhibit.Inhibit", p_unreleased_reason);
		} else {
			XDGP_LOG("inhibition %s ended: %s\n", inhibit.first.utf8().get_data(), p_ended.utf8().get_data());
			emit_error("Inhibit.Inhibit", p_ended);
		}
		emit_request_completed(inhibit.first, static_cast<int>(RESPONSE_OTHER), Dictionary());
	}
}

void XdgPortalNative::fail_pending_requests(const PortalLossReasons &p_reasons, bool p_available) {
	std::vector<std::pair<String, String>> failed;
	// Public handle, then the backend object path.
	std::vector<std::pair<String, String>> dropped_inhibitions;
	std::vector<String> inhibit_paths;
	// Unanswered requests kept routed after the change.
	std::vector<String> kept;
	{
		const std::scoped_lock guard(state_mutex);
		const gint64 now = g_get_monotonic_time();
		for (auto it = requests.begin(); it != requests.end();) {
			Request &request = it->second;
			// Abandoned requests were already reported. Their backend object
			// may still be holding an inhibitor the frontend Close never
			// reached, so they are closed below and not reported again. A
			// request kept from an earlier change was released then.
			if (request.is_inhibit && !request.lost) {
				inhibit_paths.push_back(request.path);
			}
			if (request.answered) {
				// Granted by the instance that is gone, and ended with it.
				if (request.is_inhibit) {
					dropped_inhibitions.emplace_back(it->first, request.path);
				}
				request_paths.erase(request.path);
				request_paths.erase(it->first);
				it = requests.erase(it);
				continue;
			}
			// Unanswered. The call may not have gone to the old instance:
			// one sent just before this client saw the change, or one the
			// bus held for activation, reaches the new owner. Forgetting it
			// would leave whatever that instance grants held, with nobody to
			// close it. Report it lost once, and keep it routed as abandoned.
			if (!request.abandoned) {
				failed.emplace_back(it->first, request.context);
				abandon_locked(request, now);
			}
			request.lost = true;
			kept.push_back(it->first);
			++it;
		}
		unclaimed_responses.clear();
	}
	// Before any signal: a handler that calls inhibit() again on OTHER must
	// find the previous session inhibitor already released.
	const std::vector<String> unreleased = release_orphaned_inhibitions(inhibit_paths);
	// Announced before the failures, which are all queued behind it: a
	// listener then knows these OTHERs come from the change, not from a
	// portal that answered. Collected first, so a request the listener starts
	// against the new instance is not among them.
	emit_portal_presence(p_available);
	report_lost_requests(failed, p_reasons.pending);
	report_lost_inhibitions(dropped_inhibitions, unreleased, p_reasons.inhibit_ended,
			p_reasons.inhibit_unreleased);
	if (kept.empty()) {
		return;
	}
	// Only while a new instance owns the name: a Close to an unowned name
	// reaches nobody. Those requests are closed when an owner appears, or
	// forgotten by the sweep.
	if (p_available) {
		for (const String &handle : kept) {
			send_abandon_close(handle);
		}
	}
	arm_request_sweep();
}

void XdgPortalNative::emit_portal_presence(bool p_available) {
	if (shutting_down.load()) {
		return;
	}
	call_deferred("emit_signal", "portal_presence_changed", Variant(p_available));
}

void XdgPortalNative::emit_game_mode_daemon_presence(bool p_available) {
	if (shutting_down.load()) {
		return;
	}
	call_deferred("emit_signal", "game_mode_daemon_presence_changed", Variant(p_available));
}

// --- Discovery --------------------------------------------------------------

bool XdgPortalNative::is_available() const {
	return connection != nullptr;
}

String XdgPortalNative::get_unavailable_reason() const {
	return unavailable_reason;
}

GVariant *XdgPortalNative::call_portal_sync(const char *p_interface, const char *p_method,
		GVariant *p_params, const GVariantType *p_reply_type, const char *p_context, bool *r_unanswered) {
	if (r_unanswered != nullptr) {
		*r_unanswered = false;
	}
	if (connection == nullptr) {
		if (p_params != nullptr) {
			g_variant_unref(g_variant_ref_sink(p_params));
		}
		return nullptr;
	}

	GError *error = nullptr;
	GVariant *reply = g_dbus_connection_call_sync(connection, PORTAL_BUS_NAME, PORTAL_OBJECT_PATH,
			p_interface, p_method, p_params, p_reply_type, G_DBUS_CALL_FLAGS_NONE,
			SYNC_CALL_TIMEOUT_MS, cancellable, &error);
	if (reply == nullptr) {
		if (error != nullptr) {
			if (r_unanswered != nullptr) {
				*r_unanswered = g_error_matches(error, G_IO_ERROR, G_IO_ERROR_TIMED_OUT) ||
						g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_NO_REPLY);
			}
			emit_error(String::utf8(p_context), String::utf8(error->message));
			g_error_free(error);
		}
		return nullptr;
	}
	return reply;
}

std::vector<GVariant *> XdgPortalNative::read_properties(
		const std::vector<std::pair<const char *, const char *>> &p_properties, std::vector<bool> &r_definitive) {
	r_definitive.assign(p_properties.size(), false);
	std::vector<GVariant *> values(p_properties.size(), nullptr);
	if (connection == nullptr || p_properties.empty()) {
		return values;
	}

	const auto batch = std::make_shared<PropertyBatch>();
	batch->values.resize(p_properties.size());
	batch->definitive.assign(p_properties.size(), false);
	batch->remaining = p_properties.size();
	// Copied into the task: it may run after this frame has returned.
	run_on_worker([this, batch, properties = p_properties]() {
		for (std::size_t i = 0; i < properties.size(); i++) {
			g_dbus_connection_call(connection, PORTAL_BUS_NAME, PORTAL_OBJECT_PATH, IFACE_PROPERTIES,
					"Get", g_variant_new("(ss)", properties[i].first, properties[i].second),
					G_VARIANT_TYPE("(v)"), G_DBUS_CALL_FLAGS_NONE, SYNC_CALL_TIMEOUT_MS, cancellable,
					&on_property_read, new PropertyRead{ batch, i });
		}
	});

	// Each call carries its own SYNC_CALL_TIMEOUT_MS, so in the normal case
	// every one has answered or failed by then. The margin covers dispatch.
	std::unique_lock<std::mutex> lock(batch->mutex);
	if (!batch->finished.wait_for(lock, std::chrono::milliseconds(SYNC_CALL_TIMEOUT_MS + 250),
				[&batch]() { return batch->remaining == 0; })) {
		XDGP_LOG("timed out waiting for %zu property read(s)\n", batch->remaining);
	}
	// Take what has arrived; anything later is freed with the batch.
	for (std::size_t i = 0; i < values.size(); i++) {
		values[i] = batch->values[i].release();
		r_definitive[i] = batch->definitive[i];
	}
	return values;
}

std::vector<int> XdgPortalNative::read_interface_versions(const std::vector<const char *> &p_interfaces) {
	std::vector<int> versions(p_interfaces.size(), -1);
	if (connection == nullptr) {
		return versions;
	}

	std::vector<std::size_t> missing;
	guint64 generation = 0;
	{
		const std::scoped_lock guard(state_mutex);
		generation = portal_generation;
		for (std::size_t i = 0; i < p_interfaces.size(); i++) {
			const auto it = cached_versions.find(String::utf8(p_interfaces[i]));
			if (it != cached_versions.end()) {
				versions[i] = it->second;
			} else {
				missing.push_back(i);
			}
		}
	}
	if (missing.empty()) {
		return versions;
	}

	// A missing interface is an expected outcome, not an error worth surfacing
	// to game code, so these reads do not emit `portal_error`.
	std::vector<std::pair<const char *, const char *>> properties;
	properties.reserve(missing.size());
	for (const std::size_t index : missing) {
		properties.emplace_back(p_interfaces[index], "version");
	}
	std::vector<bool> definitive;
	std::vector<GVariant *> values = read_properties(properties, definitive);

	const std::scoped_lock guard(state_mutex);
	for (std::size_t i = 0; i < missing.size(); i++) {
		int version = -1;
		if (values[i] != nullptr) {
			const Variant converted = gvariant_to_variant(values[i]);
			if (converted.get_type() == Variant::INT) {
				version = static_cast<int>(static_cast<int64_t>(converted));
			}
			g_variant_unref(values[i]);
		}
		versions[missing[i]] = version;
		// Only an answer from the instance the read started against is cached;
		// a timeout is not an answer.
		if (definitive[i] && generation == portal_generation) {
			cached_versions[String::utf8(p_interfaces[missing[i]])] = version;
		}
	}
	return versions;
}

int XdgPortalNative::read_interface_version(const char *p_interface) {
	return read_interface_versions({ p_interface })[0];
}

Dictionary XdgPortalNative::get_interface_versions() {
	const std::vector<const char *> interfaces(PORTAL_INTERFACES.begin(), PORTAL_INTERFACES.end());
	const std::vector<int> versions = read_interface_versions(interfaces);
	Dictionary result;
	for (std::size_t i = 0; i < interfaces.size(); i++) {
		result[String::utf8(interfaces[i])] = versions[i];
	}
	return result;
}

// --- GameMode ---------------------------------------------------------------

int XdgPortalNative::game_mode_query_status(int p_pid) {
	GVariant *reply = call_portal_sync(IFACE_GAME_MODE, "QueryStatus",
			g_variant_new("(i)", static_cast<gint32>(p_pid)), G_VARIANT_TYPE("(i)"),
			"GameMode.QueryStatus");
	if (reply == nullptr) {
		return -1;
	}
	gint32 status = -1;
	g_variant_get(reply, "(i)", &status);
	g_variant_unref(reply);
	return static_cast<int>(status);
}

int XdgPortalNative::game_mode_register(int p_pid) {
	bool unanswered = false;
	GVariant *reply = call_portal_sync(IFACE_GAME_MODE, "RegisterGame",
			g_variant_new("(i)", static_cast<gint32>(p_pid)), G_VARIANT_TYPE("(i)"),
			"GameMode.RegisterGame", &unanswered);
	if (reply == nullptr) {
		// A late registration still holds GameMode. Telling the caller it
		// failed outright would leave it with nothing to release.
		return unanswered ? GAME_MODE_UNANSWERED : -1;
	}
	gint32 result = -1;
	g_variant_get(reply, "(i)", &result);
	g_variant_unref(reply);
	return static_cast<int>(result);
}

int XdgPortalNative::game_mode_unregister(int p_pid) {
	GVariant *reply = call_portal_sync(IFACE_GAME_MODE, "UnregisterGame",
			g_variant_new("(i)", static_cast<gint32>(p_pid)), G_VARIANT_TYPE("(i)"),
			"GameMode.UnregisterGame");
	if (reply == nullptr) {
		return -1;
	}
	gint32 result = -1;
	g_variant_get(reply, "(i)", &result);
	g_variant_unref(reply);
	return static_cast<int>(result);
}

// --- Requests ---------------------------------------------------------------

String XdgPortalNative::own_request_prefix() const {
	const String unique = sanitized_unique_name(connection);
	if (unique.is_empty()) {
		return String();
	}
	return "/org/freedesktop/portal/desktop/request/" + unique + "/" + REQUEST_TOKEN_PREFIX;
}

String XdgPortalNative::begin_request(String &r_token, const char *p_context, bool p_interactive) {
	const String prefix = own_request_prefix();
	if (prefix.is_empty()) {
		return String();
	}

	const std::scoped_lock guard(state_mutex);
	const guint counter = ++handle_counter;
	const String suffix = vformat("%d_%d", static_cast<int64_t>(counter),
			static_cast<int64_t>(g_random_int() & 0x7fffffff));
	r_token = String(REQUEST_TOKEN_PREFIX) + suffix;
	const String handle = prefix + suffix;

	Request request;
	request.path = handle;
	request.context = String::utf8(p_context);
	request.is_inhibit = g_strcmp0(p_context, "Inhibit.Inhibit") == 0;
	if (!p_interactive) {
		request.deadline_us = g_get_monotonic_time() + (static_cast<gint64>(REQUEST_DEADLINE_MS) * 1000);
	}
	requests[handle] = request;
	request_paths[handle] = handle;
	calls_in_flight++;
	return handle;
}

bool XdgPortalNative::abandon_pending(const String &p_handle) {
	const std::scoped_lock guard(state_mutex);
	const auto it = requests.find(p_handle);
	if (it == requests.end() || it->second.answered) {
		return false;
	}
	if (!it->second.abandoned) {
		abandon_locked(it->second, g_get_monotonic_time());
	}
	return true;
}

void XdgPortalNative::forget_request_locked(const String &p_handle) {
	const auto it = requests.find(p_handle);
	if (it == requests.end()) {
		return;
	}
	request_paths.erase(it->second.path);
	request_paths.erase(p_handle);
	requests.erase(it);
}

void XdgPortalNative::call_portal_async(const char *p_interface, const char *p_method,
		GVariant *p_params, const String &p_handle) {
	const auto call = std::make_shared<PendingCall>();
	// `p_params` is floating; sink it here so it survives the hop to the worker.
	call->params.reset(g_variant_ref_sink(p_params));
	call->payload = std::make_unique<RequestCallContext>();
	call->payload->owner = this;
	call->payload->handle = p_handle;

	bool has_deadline = false;
	{
		const std::scoped_lock guard(state_mutex);
		const auto it = requests.find(p_handle);
		has_deadline = it != requests.end() && it->second.deadline_us != 0;
	}

	run_on_worker([this, p_interface, p_method, call, has_deadline]() {
		// The call takes the payload; the parameters are released with `call`.
		g_dbus_connection_call(connection, PORTAL_BUS_NAME, PORTAL_OBJECT_PATH, p_interface,
				p_method, call->params.get(), G_VARIANT_TYPE("(o)"), G_DBUS_CALL_FLAGS_NONE,
				SYNC_CALL_TIMEOUT_MS, cancellable, &XdgPortalNative::on_request_call_finished,
				call->payload.release());
		if (has_deadline) {
			arm_request_sweep();
		}
	});
}

void XdgPortalNative::on_request_call_finished(GObject *p_source, GAsyncResult *p_result, gpointer p_user_data) {
	const std::unique_ptr<RequestCallContext> payload(static_cast<RequestCallContext *>(p_user_data));

	GError *error = nullptr;
	GVariant *reply = g_dbus_connection_call_finish(G_DBUS_CONNECTION(p_source), p_result, &error);
	if (reply == nullptr) {
		XDGP_LOG("async call for %s failed: %s\n", payload->handle.utf8().get_data(),
				error != nullptr ? error->message : "?");
		payload->owner->on_call_failed(payload->handle, error);
		g_clear_error(&error);
		return;
	}

	const gchar *actual = nullptr;
	g_variant_get(reply, "(&o)", &actual);
	const String actual_path = String::utf8(actual != nullptr ? actual : "");
	g_variant_unref(reply);
	XDGP_LOG("async reply for %s: %s\n", payload->handle.utf8().get_data(), actual_path.utf8().get_data());
	payload->owner->on_call_started(payload->handle, actual_path);
}

void XdgPortalNative::on_call_failed(const String &p_handle, const GError *p_error) {
	// No reply in time is not a refusal: the portal may still be working on
	// the call, and a late Inhibit that succeeds holds an inhibition nobody
	// would close. Give up on it the way a missed deadline does: close it, and
	// keep it routed until the portal confirms the close, so a success that
	// overtakes the close is still undone.
	const bool unanswered = p_error != nullptr &&
			(g_error_matches(p_error, G_IO_ERROR, G_IO_ERROR_TIMED_OUT) ||
					g_error_matches(p_error, G_DBUS_ERROR, G_DBUS_ERROR_NO_REPLY));
	bool owned = false;
	bool was_abandoned = false;
	String call_context;
	{
		const std::scoped_lock guard(state_mutex);
		calls_in_flight--;
		// The request may already be gone: completed by a portal restart, or
		// forgotten at teardown.
		const auto it = requests.find(p_handle);
		owned = it != requests.end();
		// A Response that overtook this reply already completed the request:
		// it must not complete a second time, and a successful Inhibit must
		// stay held rather than be forgotten or closed behind the game's back.
		if (owned && it->second.answered) {
			if (calls_in_flight == 0) {
				unclaimed_responses.clear();
			}
			return;
		}
		if (owned) {
			call_context = it->second.context;
			was_abandoned = it->second.abandoned;
			if (unanswered) {
				abandon_locked(it->second, g_get_monotonic_time());
			} else {
				forget_request_locked(p_handle);
			}
		}
		if (calls_in_flight == 0) {
			unclaimed_responses.clear();
		}
	}
	const bool cancelled = p_error != nullptr && g_error_matches(p_error, G_IO_ERROR, G_IO_ERROR_CANCELLED);
	if (!owned || cancelled) {
		return;
	}
	if (unanswered) {
		send_abandon_close(p_handle);
		arm_request_sweep();
	}
	// The game closed it while the call was in flight: a closed request
	// reports nothing, by specification.
	if (was_abandoned) {
		return;
	}
	emit_error(call_context, p_error != nullptr ? String::utf8(p_error->message) : String("The portal call failed."));
	// Complete the request locally: a caller waiting on `request_completed`
	// must never be stranded because the call itself failed.
	emit_request_completed(p_handle, static_cast<int>(RESPONSE_OTHER), Dictionary());
}

void XdgPortalNative::on_call_started(const String &p_handle, const String &p_actual_path) {
	// The portal is allowed to hand back a different handle than the one we
	// predicted. Record the real path first, then drop the predicted one, so
	// there is never a moment when neither routes to the request.
	UnclaimedResponse early;
	bool answered_early = false;
	bool closed_by_caller = false;
	{
		const std::scoped_lock guard(state_mutex);
		calls_in_flight--;
		const auto it = requests.find(p_handle);
		if (it != requests.end() && !p_actual_path.is_empty() && p_actual_path != it->second.path) {
			request_paths[p_actual_path] = p_handle;
			request_paths.erase(it->second.path);
			it->second.path = p_actual_path;
		}
		// Only close_request() abandons a request whose call is still in
		// flight: a deadline is never due before the call times out.
		closed_by_caller = it != requests.end() && it->second.abandoned;
		// A Response on that path may have overtaken this reply.
		for (auto pending = unclaimed_responses.begin(); pending != unclaimed_responses.end(); ++pending) {
			if (pending->path == p_actual_path) {
				early = *pending;
				answered_early = true;
				unclaimed_responses.erase(pending);
				break;
			}
		}
		if (calls_in_flight == 0) {
			unclaimed_responses.clear();
		}
	}
	if (answered_early) {
		XDGP_LOG("delivering an early Response on %s\n", early.path.utf8().get_data());
		deliver_response(early.path, early.response, early.results);
	}
	// The portal exports the Request object before it replies, so the Close
	// that failed earlier can reach it now.
	if (closed_by_caller) {
		send_abandon_close(p_handle);
	}
}

bool XdgPortalNative::deliver_response(const String &p_path, guint32 p_response, const Dictionary &p_results) {
	String handle;
	bool abandoned = false;
	{
		const std::scoped_lock guard(state_mutex);
		const auto path = request_paths.find(p_path);
		if (path == request_paths.end()) {
			return false;
		}
		handle = path->second;
		const auto it = requests.find(handle);
		if (it == requests.end() || it->second.answered) {
			return true;
		}
		// An abandoned request was already reported as OTHER when its reply
		// timed out; whatever it answers now is released below, not kept.
		abandoned = it->second.abandoned;
		if (!abandoned && it->second.is_inhibit && p_response == 0) {
			// The inhibition lasts until the request is closed, so keep the
			// path that close_request() needs.
			it->second.answered = true;
		} else {
			forget_request_locked(handle);
		}
	}
	if (abandoned) {
		XDGP_LOG("late Response %u for abandoned %s\n", p_response, handle.utf8().get_data());
		if (p_response == 0) {
			release_abandoned(p_path, p_results);
		}
		return true;
	}
	emit_request_completed(handle, static_cast<int>(p_response), p_results);
	return true;
}

void XdgPortalNative::on_request_response(GDBusConnection * /*p_connection*/, const gchar * /*p_sender*/,
		const gchar *p_path, const gchar * /*p_interface*/, const gchar * /*p_signal*/, GVariant *p_parameters,
		gpointer p_user_data) {
	auto *self = static_cast<XdgPortalNative *>(p_user_data);
	XDGP_LOG("Response received on %s\n", p_path);
	if (self->shutting_down.load()) {
		return;
	}
	if (!g_variant_is_of_type(p_parameters, G_VARIANT_TYPE("(ua{sv})"))) {
		return;
	}

	guint32 response = RESPONSE_OTHER;
	GVariant *results = nullptr;
	g_variant_get(p_parameters, "(u@a{sv})", &response, &results);
	// Only 0, 1 and 2 are defined. Any other code is reported as OTHER, not
	// passed on as a value the Response enum has no name for: one above
	// INT32_MAX even turned negative on its way to the caller.
	response = std::min(response, RESPONSE_OTHER);
	const Dictionary payload = gvariant_dict_to_dictionary(results);
	if (results != nullptr) {
		g_variant_unref(results);
	}

	const String path = String::utf8(p_path);
	if (self->deliver_response(path, response, payload)) {
		return;
	}

	// Not ours yet, and perhaps never: this subscription also sees other
	// clients' Responses. Hold it only while one of our calls could still name
	// this path.
	const std::scoped_lock guard(self->state_mutex);
	if (self->calls_in_flight > 0) {
		if (self->unclaimed_responses.size() >= MAX_UNCLAIMED_RESPONSES) {
			self->unclaimed_responses.pop_front();
		}
		self->unclaimed_responses.push_back(UnclaimedResponse{ path, response, payload });
	}
}

String XdgPortalNative::inhibit(int p_flags, const String &p_reason, const String &p_parent_window) {
	// Only the four documented bits are accepted; anything else is a caller bug
	// that would otherwise be forwarded verbatim to the portal.
	const int valid_mask = 1 | 2 | 4 | 8;
	if (connection == nullptr || p_flags <= 0 || (p_flags & ~valid_mask) != 0) {
		if (connection != nullptr) {
			emit_error("Inhibit.Inhibit", vformat("Invalid inhibit flags: %d.", p_flags));
		}
		return String();
	}

	String token;
	String handle = begin_request(token, "Inhibit.Inhibit", false);
	if (handle.is_empty()) {
		return String();
	}

	GVariantBuilder options;
	g_variant_builder_init(&options, G_VARIANT_TYPE("a{sv}"));
	g_variant_builder_add(&options, "{sv}", "handle_token", g_variant_new_string(token.utf8().get_data()));
	g_variant_builder_add(&options, "{sv}", "reason", g_variant_new_string(p_reason.utf8().get_data()));

	call_portal_async(IFACE_INHIBIT, "Inhibit",
			g_variant_new("(sua{sv})", p_parent_window.utf8().get_data(),
					static_cast<guint32>(p_flags), &options),
			handle);
	return handle;
}

bool XdgPortalNative::close_request(const String &p_handle) {
	if (connection == nullptr || !p_handle.begins_with("/") || !g_variant_is_object_path(p_handle.utf8().get_data())) {
		return false;
	}

	String actual_path = p_handle;
	{
		const std::scoped_lock guard(state_mutex);
		const auto it = requests.find(p_handle);
		if (it != requests.end()) {
			actual_path = it->second.path;
		} else if (p_handle.begins_with(own_request_prefix())) {
			// One of ours, and no longer tracked: closed already, answered and
			// ended, or released by the addon. Its object is gone, so a second
			// close would only block on the bus to be told so.
			return false;
		}
	}
	GError *error = nullptr;
	GVariant *reply = g_dbus_connection_call_sync(connection, PORTAL_BUS_NAME,
			actual_path.utf8().get_data(), IFACE_REQUEST, "Close", nullptr, nullptr,
			G_DBUS_CALL_FLAGS_NONE, SYNC_CALL_TIMEOUT_MS, cancellable, &error);

	if (reply == nullptr) {
		// A request the portal has not answered may not exist there yet:
		// xdg-desktop-portal handles Inhibit in a thread and exports the
		// Request object only then, so a Close sent in the frame inhibit()
		// was called fails. Giving up on the handle here would leave the
		// grant that follows held, with nobody to close it.
		if (abandon_pending(p_handle)) {
			XDGP_LOG("Close for pending %s failed; it is released when the portal answers\n",
					p_handle.utf8().get_data());
			g_clear_error(&error);
			run_on_worker([this]() { arm_request_sweep(); });
			return true;
		}
		if (error != nullptr) {
			emit_error("Request.Close", String::utf8(error->message));
			g_error_free(error);
		}
		return false;
	}
	g_variant_unref(reply);
	// A closed request emits no Response, by specification.
	const std::scoped_lock guard(state_mutex);
	forget_request_locked(p_handle);
	return true;
}

// --- Inhibit session monitoring -------------------------------------------

namespace {

// A session handle this extension may call: an object path under the portal's
// session prefix. Anything else is refused before it can reach g_variant_new,
// which aborts on an invalid object path.
bool is_session_handle(const String &p_handle) {
	const CharString utf8 = p_handle.utf8();
	return p_handle.begins_with(PORTAL_SESSION_PATH_PREFIX) && g_variant_is_object_path(utf8.get_data());
}

} // namespace

String XdgPortalNative::create_inhibit_monitor(const String &p_parent_window) {
	if (connection == nullptr) {
		return String();
	}

	String token;
	String handle = begin_request(token, "Inhibit.CreateMonitor", false);
	if (handle.is_empty()) {
		return String();
	}
	// The request token is unique per call; reusing it keeps the session path
	// unique too, and the two easy to match up in a bus trace.
	const String session_token = "session_" + token;

	GVariantBuilder options;
	g_variant_builder_init(&options, G_VARIANT_TYPE("a{sv}"));
	g_variant_builder_add(&options, "{sv}", "handle_token", g_variant_new_string(token.utf8().get_data()));
	g_variant_builder_add(&options, "{sv}", "session_handle_token",
			g_variant_new_string(session_token.utf8().get_data()));

	call_portal_async(IFACE_INHIBIT, "CreateMonitor",
			g_variant_new("(sa{sv})", p_parent_window.utf8().get_data(), &options), handle);
	return handle;
}

bool XdgPortalNative::inhibit_query_end_response(const String &p_session_handle) {
	if (connection == nullptr || !is_session_handle(p_session_handle)) {
		return false;
	}
	GVariant *reply = call_portal_sync(IFACE_INHIBIT, "QueryEndResponse",
			g_variant_new("(o)", p_session_handle.utf8().get_data()), nullptr,
			"Inhibit.QueryEndResponse");
	if (reply == nullptr) {
		return false;
	}
	g_variant_unref(reply);
	return true;
}

bool XdgPortalNative::close_session(const String &p_session_handle) {
	if (connection == nullptr || !is_session_handle(p_session_handle)) {
		return false;
	}
	GError *error = nullptr;
	GVariant *reply = g_dbus_connection_call_sync(connection, PORTAL_BUS_NAME,
			p_session_handle.utf8().get_data(), IFACE_SESSION, "Close", nullptr, nullptr,
			G_DBUS_CALL_FLAGS_NONE, SYNC_CALL_TIMEOUT_MS, cancellable, &error);
	if (reply == nullptr) {
		if (error != nullptr) {
			emit_error("Session.Close", String::utf8(error->message));
			g_error_free(error);
		}
		return false;
	}
	g_variant_unref(reply);
	return true;
}

void XdgPortalNative::release_abandoned(const String &p_path, const Dictionary &p_results) {
	// No callback: the calls go out flagged no-reply-expected, so nothing is
	// left to drain at teardown and nothing captures a context.
	XDGP_LOG("closing %s, granted after its caller was told OTHER\n", p_path.utf8().get_data());
	close_request_path_no_reply(p_path);
	const String session = p_results.get("session_handle", String());
	if (is_session_handle(session)) {
		g_dbus_connection_call(connection, PORTAL_BUS_NAME, session.utf8().get_data(), IFACE_SESSION,
				"Close", nullptr, nullptr, G_DBUS_CALL_FLAGS_NO_AUTO_START, -1, nullptr, nullptr, nullptr);
	}
}

void XdgPortalNative::abandon_locked(Request &p_request, gint64 p_now_us) {
	p_request.abandoned = true;
	p_request.forget_at_us = p_now_us + (static_cast<gint64>(REQUEST_DEADLINE_MS) * 1000);
}

void XdgPortalNative::close_request_path_no_reply(const String &p_path) {
	const CharString path = p_path.utf8();
	if (!g_variant_is_object_path(path.get_data())) {
		return;
	}
	// A portal that is not running holds nothing to close; never start one.
	g_dbus_connection_call(connection, PORTAL_BUS_NAME, path.get_data(), IFACE_REQUEST, "Close", nullptr,
			nullptr, G_DBUS_CALL_FLAGS_NO_AUTO_START, -1, nullptr, nullptr, nullptr);
}

void XdgPortalNative::send_abandon_close(const String &p_handle) {
	String path;
	{
		const std::scoped_lock guard(state_mutex);
		const auto it = requests.find(p_handle);
		if (it == requests.end()) {
			return;
		}
		path = it->second.path;
	}
	if (shutting_down.load() || !g_variant_is_object_path(path.utf8().get_data())) {
		return;
	}
	XDGP_LOG("closing %s, given up on\n", path.utf8().get_data());
	auto payload = std::make_unique<RequestCallContext>();
	payload->owner = this;
	payload->handle = p_handle;
	// Sent while the name may be unowned, after a portal change: never start
	// a portal just to close what it cannot be holding.
	g_dbus_connection_call(connection, PORTAL_BUS_NAME, path.utf8().get_data(), IFACE_REQUEST, "Close",
			nullptr, nullptr, G_DBUS_CALL_FLAGS_NO_AUTO_START, SYNC_CALL_TIMEOUT_MS, cancellable,
			&XdgPortalNative::on_abandon_close_finished, payload.release());
}

void XdgPortalNative::on_abandon_close_finished(GObject *p_source, GAsyncResult *p_result, gpointer p_user_data) {
	const std::unique_ptr<RequestCallContext> payload(static_cast<RequestCallContext *>(p_user_data));
	GError *error = nullptr;
	GVariant *reply = g_dbus_connection_call_finish(G_DBUS_CONNECTION(p_source), p_result, &error);
	if (reply == nullptr) {
		// The Request object does not exist (yet): the portal has not finished
		// the call, or ended the request on its own. A Response would have
		// arrived before this error, so if it is coming at all, the call is
		// still being handled. Stay routed until `forget_at_us`, so a late
		// success is released; the sweep closes it once more then.
		XDGP_LOG("Close for abandoned %s failed: %s\n", payload->handle.utf8().get_data(),
				error != nullptr ? error->message : "?");
		g_clear_error(&error);
		return;
	}
	g_variant_unref(reply);
	// Closed. By specification no Response follows a Close, and one sent
	// before it has already been delivered: the portal's messages arrive in
	// order. Nothing is left to route.
	XDGP_LOG("abandoned %s closed\n", payload->handle.utf8().get_data());
	XdgPortalNative *self = payload->owner;
	const std::scoped_lock guard(self->state_mutex);
	const auto it = self->requests.find(payload->handle);
	if (it != self->requests.end() && it->second.abandoned) {
		self->forget_request_locked(payload->handle);
	}
}

void XdgPortalNative::arm_request_sweep() {
	if (request_sweep != nullptr || shutting_down.load() || context == nullptr) {
		return;
	}
	GSource *source = g_timeout_source_new(REQUEST_SWEEP_INTERVAL_MS);
	g_source_set_callback(source, &XdgPortalNative::on_request_sweep, this, nullptr);
	g_source_attach(source, context);
	// The context keeps the only reference; the pointer stays valid while the
	// source is attached, which is until on_request_sweep() removes it or
	// unsubscribe_all() destroys it.
	g_source_unref(source);
	request_sweep = source;
}

gboolean XdgPortalNative::on_request_sweep(gpointer p_user_data) {
	auto *self = static_cast<XdgPortalNative *>(p_user_data);
	if (self->shutting_down.load() || !self->sweep_requests()) {
		self->request_sweep = nullptr;
		return G_SOURCE_REMOVE;
	}
	return G_SOURCE_CONTINUE;
}

bool XdgPortalNative::sweep_requests() {
	// Handle and context of each request given up on now.
	std::vector<std::pair<String, String>> given_up;
	// Handle and path of each abandoned request forgotten now.
	std::vector<std::pair<String, String>> forgotten;
	bool waiting = false;
	const gint64 now = g_get_monotonic_time();
	{
		const std::scoped_lock guard(state_mutex);
		for (auto &entry : requests) {
			Request &request = entry.second;
			if (request.abandoned && now >= request.forget_at_us) {
				forgotten.emplace_back(entry.first, request.path);
			} else if (request.abandoned) {
				waiting = true;
			} else if (!request.answered && request.deadline_us != 0) {
				if (now >= request.deadline_us) {
					abandon_locked(request, now);
					given_up.emplace_back(entry.first, request.context);
				}
				waiting = true;
			}
		}
		for (const auto &request : forgotten) {
			forget_request_locked(request.first);
		}
	}
	// Never confirmed closed. Ask once more, in case the object appeared
	// since; it is no longer tracked either way.
	for (const auto &request : forgotten) {
		XDGP_LOG("forgetting %s, its close never confirmed\n", request.second.utf8().get_data());
		close_request_path_no_reply(request.second);
	}
	for (const auto &request : given_up) {
		XDGP_LOG("%s missed its deadline\n", request.first.utf8().get_data());
		emit_error(request.second, vformat("The portal did not answer within %d ms.", REQUEST_DEADLINE_MS));
		emit_request_completed(request.first, static_cast<int>(RESPONSE_OTHER), Dictionary());
		send_abandon_close(request.first);
	}
	return waiting;
}

void XdgPortalNative::on_inhibit_state_changed(GDBusConnection * /*p_connection*/, const gchar * /*p_sender*/,
		const gchar * /*p_path*/, const gchar * /*p_interface*/, const gchar * /*p_signal*/,
		GVariant *p_parameters, gpointer p_user_data) {
	auto *self = static_cast<XdgPortalNative *>(p_user_data);
	if (self->shutting_down.load()) {
		return;
	}
	if (!g_variant_is_of_type(p_parameters, G_VARIANT_TYPE("(oa{sv})"))) {
		return;
	}

	const gchar *session = nullptr;
	GVariant *state = nullptr;
	g_variant_get(p_parameters, "(&o@a{sv})", &session, &state);
	// Both keys are optional: `session-state` is new in version 3, and a portal
	// may send either alone. An absent key is passed on as unknown, never as a
	// default that reads like an answer. A value of the wrong type is absent.
	Variant screensaver_active;
	gboolean active = FALSE;
	if (g_variant_lookup(state, "screensaver-active", "b", &active)) {
		screensaver_active = static_cast<bool>(active);
	}
	guint32 session_state = 0;
	if (!g_variant_lookup(state, "session-state", "u", &session_state)) {
		session_state = 0;
	}
	g_variant_unref(state);
	XDGP_LOG("StateChanged for %s: session-state %u\n", session, session_state);

	self->call_deferred("emit_signal", "inhibit_state_changed", String::utf8(session), screensaver_active,
			static_cast<int64_t>(session_state));
}

void XdgPortalNative::on_session_closed(GDBusConnection * /*p_connection*/, const gchar * /*p_sender*/,
		const gchar *p_path, const gchar * /*p_interface*/, const gchar * /*p_signal*/,
		GVariant * /*p_parameters*/, gpointer p_user_data) {
	auto *self = static_cast<XdgPortalNative *>(p_user_data);
	if (self->shutting_down.load()) {
		return;
	}
	XDGP_LOG("session %s closed by the portal\n", p_path);
	self->call_deferred("emit_signal", "session_closed", String::utf8(p_path));
}

// --- PowerProfileMonitor ----------------------------------------------------

void XdgPortalNative::apply_power_saver(bool p_enabled, bool p_from_signal, std::uint64_t p_epoch_at_start) {
	bool emit = false;
	{
		const std::scoped_lock guard(state_mutex);
		// A read is issued, then applied when the reply arrives. A
		// PropertiesChanged handled in that window is newer than the value in
		// hand. Overwriting it stuck the game on the stale mode until the next
		// change, which may not come for the rest of the session.
		if (!p_from_signal && p_epoch_at_start != UINT64_MAX && p_epoch_at_start != power_saver_epoch) {
			return;
		}
		if (p_from_signal) {
			power_saver_epoch++;
		}
		// A change notification is reported even when the previous state was
		// unknown. A re-read is reported only when it differs from the last
		// value we had, so a restarted portal does not produce a phantom change.
		emit = p_from_signal ? (!power_saver_known || power_saver_enabled != p_enabled)
							 : (power_saver_known_once && power_saver_enabled != p_enabled);
		power_saver_known = true;
		power_saver_known_once = true;
		power_saver_enabled = p_enabled;
	}
	if (emit && !shutting_down.load()) {
		call_deferred("emit_signal", "power_saver_changed", Variant(p_enabled));
	}
}

void XdgPortalNative::refresh_power_saver_async() {
	// Runs on the worker, so the reply is dispatched there. `this` outlives the
	// call: teardown cancels it and drains the reply before anything is freed.
	// The epoch is snapshotted now: a change signal handled before the reply
	// must win, including when the startup read timed out and this is the
	// first answer.
	std::uint64_t epoch = 0;
	{
		const std::scoped_lock guard(state_mutex);
		epoch = power_saver_epoch;
	}
	g_dbus_connection_call(connection, PORTAL_BUS_NAME, PORTAL_OBJECT_PATH, IFACE_PROPERTIES, "Get",
			g_variant_new("(ss)", IFACE_POWER_PROFILE_MONITOR, PROP_POWER_SAVER_ENABLED),
			G_VARIANT_TYPE("(v)"), G_DBUS_CALL_FLAGS_NONE, SYNC_CALL_TIMEOUT_MS, cancellable,
			&XdgPortalNative::on_power_saver_read, new PowerSaverRead{ this, epoch });
}

void XdgPortalNative::on_power_saver_read(GObject *p_source, GAsyncResult *p_result, gpointer p_user_data) {
	const std::unique_ptr<PowerSaverRead> read(static_cast<PowerSaverRead *>(p_user_data));
	XdgPortalNative *self = read->self;
	GError *error = nullptr;
	GVariant *reply = g_dbus_connection_call_finish(G_DBUS_CONNECTION(p_source), p_result, &error);
	if (reply == nullptr) {
		XDGP_LOG("power-saver re-read failed: %s\n", error != nullptr ? error->message : "?");
		g_clear_error(&error);
		return;
	}
	GVariant *value = nullptr;
	g_variant_get(reply, "(v)", &value);
	if (value != nullptr) {
		if (g_variant_is_of_type(value, G_VARIANT_TYPE_BOOLEAN) && !self->shutting_down.load()) {
			self->apply_power_saver(g_variant_get_boolean(value), false, read->epoch);
		}
		g_variant_unref(value);
	}
	g_variant_unref(reply);
}

void XdgPortalNative::on_properties_changed(GDBusConnection * /*p_connection*/, const gchar * /*p_sender*/,
		const gchar * /*p_path*/, const gchar * /*p_interface*/, const gchar * /*p_signal*/,
		GVariant *p_parameters, gpointer p_user_data) {
	auto *self = static_cast<XdgPortalNative *>(p_user_data);
	if (self->shutting_down.load()) {
		return;
	}
	if (!g_variant_is_of_type(p_parameters, G_VARIANT_TYPE("(sa{sv}as)"))) {
		return;
	}

	const gchar *interface_name = nullptr;
	GVariant *changed = nullptr;
	GVariant *invalidated = nullptr;
	g_variant_get(p_parameters, "(&s@a{sv}@as)", &interface_name, &changed, &invalidated);

	if (interface_name != nullptr && g_strcmp0(interface_name, IFACE_POWER_PROFILE_MONITOR) == 0) {
		bool saw_value = false;
		if (changed != nullptr) {
			GVariant *value = g_variant_lookup_value(changed, PROP_POWER_SAVER_ENABLED, G_VARIANT_TYPE_BOOLEAN);
			if (value != nullptr) {
				self->apply_power_saver(g_variant_get_boolean(value), true);
				g_variant_unref(value);
				saw_value = true;
			}
		}
		// The spec allows a change to be reported as an invalidation, with no
		// new value. Ignoring that leaves the cache stale: the next signal that
		// does carry a value can repeat the value we already have, so nothing
		// is emitted and the game keeps the old power mode.
		if (!saw_value && invalidated != nullptr) {
			const gsize count = g_variant_n_children(invalidated);
			for (gsize i = 0; i < count; i++) {
				const gchar *name = nullptr;
				g_variant_get_child(invalidated, i, "&s", &name);
				if (g_strcmp0(name, PROP_POWER_SAVER_ENABLED) == 0) {
					self->refresh_power_saver_async();
					break;
				}
			}
		}
	}

	if (changed != nullptr) {
		g_variant_unref(changed);
	}
	if (invalidated != nullptr) {
		g_variant_unref(invalidated);
	}
}

int XdgPortalNative::power_saver_state() {
	const std::scoped_lock guard(state_mutex);
	if (!power_saver_known) {
		return -1;
	}
	return power_saver_enabled ? 1 : 0;
}

// --- OpenURI ----------------------------------------------------------------

String XdgPortalNative::open_uri(const String &p_uri, bool p_ask, const String &p_parent_window) {
	if (connection == nullptr) {
		return String();
	}

	const int64_t separator = p_uri.find(":");
	if (separator <= 0) {
		emit_error("OpenURI.OpenURI", "The URI has no scheme.");
		return String();
	}
	const String scheme = p_uri.substr(0, separator);
	if (!is_valid_scheme(scheme)) {
		emit_error("OpenURI.OpenURI", vformat("Malformed URI scheme: %s.", scheme));
		return String();
	}
	// `file:` would hand out a local path descriptor; the addon never opens one.
	if (scheme.to_lower() == "file") {
		emit_error("OpenURI.OpenURI", "The file: scheme is not allowed.");
		return String();
	}

	String token;
	// Interactive even with ask false: the portal shows its chooser when there
	// is no default handler, and may ask before opening, so no deadline.
	String handle = begin_request(token, "OpenURI.OpenURI", true);
	if (handle.is_empty()) {
		return String();
	}

	GVariantBuilder options;
	g_variant_builder_init(&options, G_VARIANT_TYPE("a{sv}"));
	g_variant_builder_add(&options, "{sv}", "handle_token", g_variant_new_string(token.utf8().get_data()));
	g_variant_builder_add(&options, "{sv}", "ask", g_variant_new_boolean(p_ask));

	call_portal_async(IFACE_OPEN_URI, "OpenURI",
			g_variant_new("(ssa{sv})", p_parent_window.utf8().get_data(),
					p_uri.utf8().get_data(), &options),
			handle);
	return handle;
}

int XdgPortalNative::scheme_supported(const String &p_scheme) {
	if (connection == nullptr || !is_valid_scheme(p_scheme)) {
		return -1;
	}
	if (p_scheme.to_lower() == "file") {
		return 0;
	}
	// Cached: this used to cost a bus round-trip per call.
	if (read_interface_version(IFACE_OPEN_URI) < OPEN_URI_SCHEME_SUPPORTED_MIN_VERSION) {
		return -1;
	}

	GVariantBuilder options;
	g_variant_builder_init(&options, G_VARIANT_TYPE("a{sv}"));
	GVariant *reply = call_portal_sync(IFACE_OPEN_URI, "SchemeSupported",
			g_variant_new("(sa{sv})", p_scheme.utf8().get_data(), &options),
			G_VARIANT_TYPE("(b)"), "OpenURI.SchemeSupported");
	if (reply == nullptr) {
		return -1;
	}
	gboolean supported = FALSE;
	g_variant_get(reply, "(b)", &supported);
	g_variant_unref(reply);
	return supported ? 1 : 0;
}

// --- Notification -----------------------------------------------------------

bool XdgPortalNative::add_notification(const String &p_id, const String &p_title,
		const String &p_body, const String &p_priority, const String &p_default_action,
		const PackedStringArray &p_button_labels, const PackedStringArray &p_button_actions) {
	if (connection == nullptr || p_id.is_empty()) {
		return false;
	}
	if (p_button_labels.size() != p_button_actions.size()) {
		emit_error("Notification.AddNotification", "Notification button labels and actions differ in length.");
		return false;
	}

	GVariantBuilder notification;
	g_variant_builder_init(&notification, G_VARIANT_TYPE("a{sv}"));
	g_variant_builder_add(&notification, "{sv}", "title", g_variant_new_string(p_title.utf8().get_data()));
	if (!p_body.is_empty()) {
		g_variant_builder_add(&notification, "{sv}", "body", g_variant_new_string(p_body.utf8().get_data()));
	}
	if (!p_priority.is_empty()) {
		g_variant_builder_add(&notification, "{sv}", "priority", g_variant_new_string(p_priority.utf8().get_data()));
	}
	if (!p_default_action.is_empty()) {
		g_variant_builder_add(&notification, "{sv}", "default-action",
				g_variant_new_string(p_default_action.utf8().get_data()));
	}
	if (p_button_labels.size() > 0) {
		GVariantBuilder buttons;
		g_variant_builder_init(&buttons, G_VARIANT_TYPE("aa{sv}"));
		for (int64_t i = 0; i < p_button_labels.size(); i++) {
			GVariantBuilder button;
			g_variant_builder_init(&button, G_VARIANT_TYPE("a{sv}"));
			g_variant_builder_add(&button, "{sv}", "label",
					g_variant_new_string(p_button_labels[i].utf8().get_data()));
			g_variant_builder_add(&button, "{sv}", "action",
					g_variant_new_string(p_button_actions[i].utf8().get_data()));
			// "a{sv}" consumes the child builder. Only label and action are written.
			g_variant_builder_add(&buttons, "a{sv}", &button);
		}
		g_variant_builder_add(&notification, "{sv}", "buttons", g_variant_builder_end(&buttons));
	}

	GVariant *reply = call_portal_sync(IFACE_NOTIFICATION, "AddNotification",
			g_variant_new("(s@a{sv})", p_id.utf8().get_data(), g_variant_builder_end(&notification)),
			nullptr, "Notification.AddNotification");
	if (reply == nullptr) {
		return false;
	}
	g_variant_unref(reply);
	return true;
}

bool XdgPortalNative::remove_notification(const String &p_id) {
	if (connection == nullptr || p_id.is_empty()) {
		return false;
	}
	GVariant *reply = call_portal_sync(IFACE_NOTIFICATION, "RemoveNotification",
			g_variant_new("(s)", p_id.utf8().get_data()), nullptr, "Notification.RemoveNotification");
	if (reply == nullptr) {
		return false;
	}
	g_variant_unref(reply);
	return true;
}

void XdgPortalNative::on_action_invoked(GDBusConnection * /*p_connection*/, const gchar * /*p_sender*/,
		const gchar * /*p_path*/, const gchar * /*p_interface*/, const gchar * /*p_signal*/,
		GVariant *p_parameters, gpointer p_user_data) {
	auto *self = static_cast<XdgPortalNative *>(p_user_data);
	if (self->shutting_down.load()) {
		return;
	}
	if (!g_variant_is_of_type(p_parameters, G_VARIANT_TYPE("(ssav)"))) {
		return;
	}

	const gchar *id = nullptr;
	const gchar *action = nullptr;
	GVariant *parameters = nullptr;
	g_variant_get(p_parameters, "(&s&s@av)", &id, &action, &parameters);

	Array converted;
	if (parameters != nullptr) {
		const Variant value = gvariant_to_variant(parameters);
		if (value.get_type() == Variant::ARRAY) {
			converted = value;
		}
		g_variant_unref(parameters);
	}

	self->call_deferred("emit_signal", "notification_action_invoked",
			String::utf8(id != nullptr ? id : ""), String::utf8(action != nullptr ? action : ""), converted);
}

// --- Bindings ---------------------------------------------------------------

void XdgPortalNative::_bind_methods() {
	ClassDB::bind_method(D_METHOD("is_available"), &XdgPortalNative::is_available);
	ClassDB::bind_method(D_METHOD("get_unavailable_reason"), &XdgPortalNative::get_unavailable_reason);
	ClassDB::bind_method(D_METHOD("get_interface_versions"), &XdgPortalNative::get_interface_versions);

	ClassDB::bind_method(D_METHOD("game_mode_query_status", "pid"), &XdgPortalNative::game_mode_query_status);
	ClassDB::bind_method(D_METHOD("game_mode_register", "pid"), &XdgPortalNative::game_mode_register);
	ClassDB::bind_method(D_METHOD("game_mode_unregister", "pid"), &XdgPortalNative::game_mode_unregister);

	ClassDB::bind_method(D_METHOD("inhibit", "flags", "reason", "parent_window"), &XdgPortalNative::inhibit);
	ClassDB::bind_method(D_METHOD("close_request", "handle"), &XdgPortalNative::close_request);
	ClassDB::bind_method(D_METHOD("create_inhibit_monitor", "parent_window"), &XdgPortalNative::create_inhibit_monitor);
	ClassDB::bind_method(D_METHOD("inhibit_query_end_response", "session_handle"),
			&XdgPortalNative::inhibit_query_end_response);
	ClassDB::bind_method(D_METHOD("close_session", "session_handle"), &XdgPortalNative::close_session);

	ClassDB::bind_method(D_METHOD("power_saver_state"), &XdgPortalNative::power_saver_state);

	ClassDB::bind_method(D_METHOD("open_uri", "uri", "ask", "parent_window"), &XdgPortalNative::open_uri);
	ClassDB::bind_method(D_METHOD("scheme_supported", "scheme"), &XdgPortalNative::scheme_supported);

	ClassDB::bind_method(D_METHOD("add_notification", "id", "title", "body", "priority", "default_action",
								 "button_labels", "button_actions"),
			&XdgPortalNative::add_notification, DEFVAL(""), DEFVAL(PackedStringArray()),
			DEFVAL(PackedStringArray()));
	ClassDB::bind_method(D_METHOD("remove_notification", "id"), &XdgPortalNative::remove_notification);

	ADD_SIGNAL(MethodInfo("power_saver_changed", PropertyInfo(Variant::BOOL, "enabled")));
	ADD_SIGNAL(MethodInfo("request_completed",
			PropertyInfo(Variant::STRING, "handle"),
			PropertyInfo(Variant::INT, "response"),
			PropertyInfo(Variant::DICTIONARY, "results")));
	ADD_SIGNAL(MethodInfo("notification_action_invoked",
			PropertyInfo(Variant::STRING, "id"),
			PropertyInfo(Variant::STRING, "action"),
			PropertyInfo(Variant::ARRAY, "parameters")));
	ADD_SIGNAL(MethodInfo("portal_error",
			PropertyInfo(Variant::STRING, "context"),
			PropertyInfo(Variant::STRING, "message")));
	ADD_SIGNAL(MethodInfo("portal_presence_changed", PropertyInfo(Variant::BOOL, "available")));
	ADD_SIGNAL(MethodInfo("game_mode_daemon_presence_changed", PropertyInfo(Variant::BOOL, "available")));
	// `screensaver_active` is null when the portal did not say; `session_state`
	// is 0 then, otherwise the portal's 1 running, 2 query end, 3 ending.
	ADD_SIGNAL(MethodInfo("inhibit_state_changed",
			PropertyInfo(Variant::STRING, "session_handle"),
			PropertyInfo(Variant::NIL, "screensaver_active", PROPERTY_HINT_NONE, "", PROPERTY_USAGE_NIL_IS_VARIANT),
			PropertyInfo(Variant::INT, "session_state")));
	ADD_SIGNAL(MethodInfo("session_closed", PropertyInfo(Variant::STRING, "session_handle")));
}

} // namespace xdg_portals
