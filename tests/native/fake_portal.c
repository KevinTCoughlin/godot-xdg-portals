// SPDX-FileCopyrightText: 2026 Kevin Coughlin
//
// SPDX-License-Identifier: MIT
//
// A scripted stand-in for org.freedesktop.portal.Desktop.
//
// It exists so the native backend can be exercised end-to-end on a private
// session bus, with no desktop, no display and no real portal service. It
// implements exactly the surface this addon uses, answers deterministically,
// and drives the asynchronous paths (Request.Response, PropertiesChanged,
// ActionInvoked, StateChanged) on a fixed schedule.
//
// It is a test fixture, not a portal implementation: it is never installed and
// never shipped in a release archive.
//
// Options select the misbehaviour a smoke pass needs (see
// scripts/run_native_smoke.sh, which runs one pass per mode):
//
//   --response-delay MS      Delay before Request::Response (default 50). 0
//                            sends it straight after the method reply, which
//                            is what exposes a client that subscribes late.
//                            For CreateMonitor, 0 also sends the session's
//                            first StateChanged before its Response.
//   --gamemode-other-active  QueryStatus reports GameMode active (1) for a pid
//                            that has not registered, as when another game
//                            holds it.
//   --first-get-delay MS     Stall the whole service for MS before answering
//                            the first property read, like a portal still
//                            starting up. The follow-up power-saver Get then
//                            emits disabled and replies enabled, so a client
//                            that applies that reply overwrites the signal.
//   --exit-after-open-uri    Answer OpenURI, then exit without ever sending its
//                            Response, like a portal that crashed mid-request.
//   --orphan-backend         Also own a portal-backend bus name, and export
//                            org.freedesktop.impl.portal.Request at each
//                            granted Inhibit path. OpenURI drops the frontend
//                            name and takes it again; the backend name and
//                            its Request objects stay, the way
//                            xdg-desktop-portal-gtk keeps a session inhibitor
//                            after the frontend exits. A second backend name
//                            owns nothing, so a Close there is UnknownObject.
//   --stale-power-get        Emit power-saver enabled, then answer every Get
//                            with false and do not toggle. The reply is older
//                            than the signal.
//   --gamemode-daemon-restart
//                            Also own com.feralinteractive.GameMode, as
//                            gamemoded does. After the first RegisterGame,
//                            give the name up, forget every registration and
//                            take the name again, like a daemon restart.
//   --slow-inhibit-reply MS  Hold every Inhibit method reply for MS, longer
//                            than the client waits, then export the Request
//                            object, reply, grant the inhibition and send
//                            Response 0, like a portal that was still
//                            starting. Until then a Request.Close for it
//                            fails: the object does not exist yet.
//   --slow-gamemode-reply MS Hold every RegisterGame reply for MS, longer than
//                            the client waits, then register the pid and
//                            reply 0, like a portal waiting on gamemoded to
//                            start. The registration holds after the client
//                            was told the call got no answer.
//   --never-respond          Answer Inhibit, CreateMonitor and OpenURI with
//                            their handle and never send a Response, like a
//                            portal whose permission store denies every
//                            inhibit bit. Two Inhibit reasons misbehave
//                            further: "late-grant" exports its Request
//                            object only LATE_GRANT_MS after the call and
//                            grants it then, so a Close before that fails;
//                            "grant-after-close" accepts its Close and still
//                            sends Response 0 on that path 300 ms later.
//
// In every mode, an Inhibit with the reason "export-late" is answered at once,
// but its Request object is exported, and the inhibition granted, only
// EXPORT_LATE_MS later, like xdg-desktop-portal handling the call in a
// thread. A Request.Close before that fails: the object does not exist yet.
//
// Every successful Request.Close is reported back as ActionInvoked
// ("fixture-request-closed", "closed", [path]) in the last two modes, so the
// client can be seen releasing what it gave up on. In every mode, posting a
// notification with the id "fixture-held-inhibitions" is answered with
// ActionInvoked ("fixture-held-inhibitions", "held", [count]): the number of
// inhibitions granted and not yet closed.
//
// In every mode, an OpenURI for HOSTILE_URI is answered by a portal that
// misbehaves every way a Response can: a wrong signature twice, Responses on
// request paths nobody asked for (more than the client holds unclaimed), a
// Response on the real path from a connection that does not own the portal
// name, then the real Response with an undocumented code (G_MAXUINT32) and
// oversized, deeply nested and non-ASCII results, then a duplicate Response 0.
//   --wedged-bus PATH        Do not act as a portal at all: listen on the unix
//                            socket PATH and never answer, like a session bus
//                            that accepts connections and then hangs.

#include <gio/gio.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#define PORTAL_PATH "/org/freedesktop/portal/desktop"

static GMainLoop *loop = NULL;
static GDBusConnection *bus = NULL;
static guint owner_id = 0;

static const gchar *INTROSPECTION_XML =
		"<node>"
		"  <interface name='org.freedesktop.portal.GameMode'>"
		"    <method name='QueryStatus'>"
		"      <arg type='i' name='pid' direction='in'/>"
		"      <arg type='i' name='result' direction='out'/>"
		"    </method>"
		"    <method name='RegisterGame'>"
		"      <arg type='i' name='pid' direction='in'/>"
		"      <arg type='i' name='result' direction='out'/>"
		"    </method>"
		"    <method name='UnregisterGame'>"
		"      <arg type='i' name='pid' direction='in'/>"
		"      <arg type='i' name='result' direction='out'/>"
		"    </method>"
		"    <property name='version' type='u' access='read'/>"
		"  </interface>"
		"  <interface name='org.freedesktop.portal.Inhibit'>"
		"    <method name='Inhibit'>"
		"      <arg type='s' name='window' direction='in'/>"
		"      <arg type='u' name='flags' direction='in'/>"
		"      <arg type='a{sv}' name='options' direction='in'/>"
		"      <arg type='o' name='handle' direction='out'/>"
		"    </method>"
		"    <method name='CreateMonitor'>"
		"      <arg type='s' name='window' direction='in'/>"
		"      <arg type='a{sv}' name='options' direction='in'/>"
		"      <arg type='o' name='handle' direction='out'/>"
		"    </method>"
		"    <method name='QueryEndResponse'>"
		"      <arg type='o' name='session_handle' direction='in'/>"
		"    </method>"
		"    <signal name='StateChanged'>"
		"      <arg type='o' name='session_handle'/>"
		"      <arg type='a{sv}' name='state'/>"
		"    </signal>"
		"    <property name='version' type='u' access='read'/>"
		"  </interface>"
		"  <interface name='org.freedesktop.portal.PowerProfileMonitor'>"
		"    <property name='power-saver-enabled' type='b' access='read'/>"
		"    <property name='version' type='u' access='read'/>"
		"  </interface>"
		"  <interface name='org.freedesktop.portal.OpenURI'>"
		"    <method name='OpenURI'>"
		"      <arg type='s' name='parent_window' direction='in'/>"
		"      <arg type='s' name='uri' direction='in'/>"
		"      <arg type='a{sv}' name='options' direction='in'/>"
		"      <arg type='o' name='handle' direction='out'/>"
		"    </method>"
		"    <method name='SchemeSupported'>"
		"      <arg type='s' name='scheme' direction='in'/>"
		"      <arg type='a{sv}' name='options' direction='in'/>"
		"      <arg type='b' name='supported' direction='out'/>"
		"    </method>"
		"    <property name='version' type='u' access='read'/>"
		"  </interface>"
		"  <interface name='org.freedesktop.portal.Notification'>"
		"    <method name='AddNotification'>"
		"      <arg type='s' name='id' direction='in'/>"
		"      <arg type='a{sv}' name='notification' direction='in'/>"
		"    </method>"
		"    <method name='RemoveNotification'>"
		"      <arg type='s' name='id' direction='in'/>"
		"    </method>"
		"    <signal name='ActionInvoked'>"
		"      <arg type='s' name='id'/>"
		"      <arg type='s' name='action'/>"
		"      <arg type='av' name='parameter'/>"
		"    </signal>"
		"    <property name='version' type='u' access='read'/>"
		"  </interface>"
		"  <interface name='org.freedesktop.portal.Session'>"
		"    <method name='Close'/>"
		"    <signal name='Closed'>"
		"      <arg type='a{sv}' name='details'/>"
		"    </signal>"
		"  </interface>"
		"  <interface name='org.freedesktop.portal.Request'>"
		"    <method name='Close'/>"
		"    <signal name='Response'>"
		"      <arg type='u' name='response'/>"
		"      <arg type='a{sv}' name='results'/>"
		"    </signal>"
		"  </interface>"
		"  <interface name='org.freedesktop.impl.portal.Request'>"
		"    <method name='Close'/>"
		"  </interface>"
		"</node>";

static GDBusNodeInfo *introspection = NULL;
static gboolean power_saver_enabled = TRUE;
// How many times power-saver has been toggled. Odd toggles carry the new value
// in PropertiesChanged; even toggles only invalidate the property, which is
// what a portal is allowed to do instead.
static guint power_toggles = 0;
static const GDBusInterfaceVTable VTABLE;

// Options; see the header comment.
static guint response_delay_ms = 50;
static gboolean gamemode_other_active = FALSE;
static guint first_get_delay_ms = 0;
// Set by --first-get-delay. The startup Get times out, so the client re-reads.
// That second power-saver Get emits the new state and replies with the old
// one: applying the reply is the slow-start cache bug.
static gboolean slow_start = FALSE;
static guint power_saver_gets = 0;
static gboolean exit_after_open_uri = FALSE;
// --orphan-backend: the frontend name can be dropped and taken again while
// the backend Request objects, on this same connection, stay exported.
static gboolean orphan_backend = FALSE;
static gboolean ignore_portal_name_loss = FALSE;
static guint impl_owner_id = 0;
static guint decoy_owner_id = 0;
static GDBusConnection *decoy_connection = NULL;
#define IMPL_BUS_NAME "org.freedesktop.impl.portal.desktop.fixture"
#define DECOY_BUS_NAME "org.freedesktop.impl.portal.desktop.decoy"
static gboolean gamemode_daemon_restart = FALSE;
static gboolean gamemode_daemon_restarted = FALSE;
static guint gamemode_daemon_owner_id = 0;
// The first power-saver Get emits the real value, then replies with the
// opposite. Later Gets keep lying, so a client that applies the reply cannot
// be rescued by a follow-up read. No periodic toggle: the signal's value is
// what the cache must keep.
static gboolean stale_power_get = FALSE;
static gboolean lied_about_power = FALSE;

// Pids registered through RegisterGame, so QueryStatus answers from state
// rather than a constant: 0 inactive, 1 active for others, 2 active and
// registered by this pid, as org.freedesktop.portal.GameMode specifies.
static GHashTable *registered_pids = NULL;

// The one monitoring session CreateMonitor has created, and its owner. A
// QueryEndResponse naming anything else is refused.
static gchar *monitor_session = NULL;
static gchar *monitor_sender = NULL;

// --slow-inhibit-reply: how long each Inhibit reply is held, 0 for not at all.
static guint slow_inhibit_reply_ms = 0;
// --slow-gamemode-reply: the same for RegisterGame.
static guint slow_gamemode_reply_ms = 0;
// --never-respond, and how long its "late-grant" Inhibit waits to exist.
static gboolean never_respond = FALSE;
#define LATE_GRANT_MS 11500
// The "export-late" Inhibit reason, in every mode.
#define EXPORT_LATE_MS 300

// Request objects by path (registration id), the paths a client closed, and
// the Inhibit requests granted and not closed since.
static GHashTable *request_objects = NULL;
// Backend Request registrations (org.freedesktop.impl.portal.Request), by path.
static GHashTable *impl_request_objects = NULL;
static GHashTable *closed_requests = NULL;
static GHashTable *held_inhibitions = NULL;
// --never-respond "grant-after-close" requests, answered only once closed.
static GHashTable *grant_after_close_requests = NULL;

static gboolean reports_closes(void) {
	return slow_inhibit_reply_ms > 0 || never_respond;
}

typedef struct {
	gchar *handle;
	gchar *sender;
	guint32 response;
	// Adds a value of each kind a portal's results can carry.
	gboolean detailed;
	// For CreateMonitor: the session handle the results carry. NULL reports
	// the request handle there instead, which the Inhibit check relies on.
	gchar *session;
	// A granted Inhibit holds an inhibition until its request is closed.
	gboolean is_inhibit;
	// Sent even though the request was closed: a portal breaking the rule
	// that no Response follows a Close. Holds nothing.
	gboolean after_close;
} PendingResponse;

static void pending_response_free(gpointer data) {
	PendingResponse *pending = data;
	g_free(pending->handle);
	g_free(pending->sender);
	g_free(pending->session);
	g_free(pending);
}

// Emits org.freedesktop.portal.Request::Response on the predicted handle path.
static gboolean emit_response(gpointer data) {
	PendingResponse *pending = data;
	const gboolean closed = g_hash_table_contains(closed_requests, pending->handle);
	if (closed && !pending->after_close) {
		// A closed request gets no Response, by specification.
		printf("fake-portal: no Response on closed %s\n", pending->handle);
		fflush(stdout);
		return G_SOURCE_REMOVE;
	}
	if (pending->is_inhibit && pending->response == 0 && !closed) {
		g_hash_table_add(held_inhibitions, g_strdup(pending->handle));
	}
	GVariantBuilder results;
	g_variant_builder_init(&results, G_VARIANT_TYPE("a{sv}"));
	g_variant_builder_add(&results, "{sv}", "session_handle",
			g_variant_new_string(pending->session != NULL ? pending->session : pending->handle));
	if (pending->detailed) {
		static const gchar *const uris[] = { "https://a.example/", "https://b.example/", NULL };
		g_variant_builder_add(&results, "{sv}", "uris", g_variant_new_strv(uris, -1));
		g_variant_builder_add(&results, "{sv}", "count", g_variant_new_uint32(3));
		g_variant_builder_add(&results, "{sv}", "ratio", g_variant_new_double(0.25));
		g_variant_builder_add(&results, "{sv}", "granted", g_variant_new_boolean(TRUE));
	}

	GError *err = NULL;
	gboolean ok = g_dbus_connection_emit_signal(bus, pending->sender, pending->handle,
			"org.freedesktop.portal.Request", "Response",
			g_variant_new("(u@a{sv})", pending->response, g_variant_builder_end(&results)), &err);
	printf("fake-portal: emit Response to %s on %s: %s\n", pending->sender, pending->handle,
			ok ? "ok" : err->message);
	fflush(stdout);
	g_clear_error(&err);
	return G_SOURCE_REMOVE;
}

// An ActionInvoked the fixture will emit. `action` NULL means the historical
// stand-in "open-folder", used when the notification named no default action.
typedef struct {
	gchar *id;
	gchar *action;
} ScheduledAction;

static void scheduled_action_free(gpointer data) {
	ScheduledAction *scheduled = data;
	g_free(scheduled->id);
	g_free(scheduled->action);
	g_free(scheduled);
}

typedef struct {
	gchar *label;
	gchar *action;
} ParsedButton;

// Copies a string field. Empty is allowed for title, body and priority, and
// rejected for an action or a button label: those are tokens the addon
// promises to send non-empty.
static gchar *assign_string_field(const gchar *key, GVariant *value, gchar **slot, gboolean allow_empty) {
	if (*slot != NULL) {
		return g_strdup_printf("duplicate %s", key);
	}
	if (!g_variant_is_of_type(value, G_VARIANT_TYPE_STRING)) {
		return g_strdup_printf("%s is not a string", key);
	}
	const gchar *text = g_variant_get_string(value, NULL);
	if (!allow_empty && text[0] == '\0') {
		return g_strdup_printf("%s is empty", key);
	}
	*slot = g_strdup(text);
	return NULL;
}

static void free_parsed_buttons(ParsedButton *parsed, guint count) {
	for (guint i = 0; i < count; i++) {
		g_free(parsed[i].label);
		g_free(parsed[i].action);
	}
}

// Each button is exactly {label, action}, both strings. A `target` key, or
// any other key, is a client building a variant this addon must not send.
static gchar *parse_buttons(GVariant *value, ParsedButton *parsed, guint *r_count) {
	if (!g_variant_is_of_type(value, G_VARIANT_TYPE("aa{sv}"))) {
		return g_strdup("buttons is not aa{sv}");
	}
	const gsize count = g_variant_n_children(value);
	if (count > 16) {
		return g_strdup("too many buttons");
	}
	for (gsize i = 0; i < count; i++) {
		GVariant *button = g_variant_get_child_value(value, i);
		gchar *label = NULL;
		gchar *action = NULL;
		gchar *reason = NULL;
		GVariantIter fields;
		g_variant_iter_init(&fields, button);
		GVariant *field = NULL;
		while (reason == NULL && (field = g_variant_iter_next_value(&fields)) != NULL) {
			const gchar *key = NULL;
			GVariant *item = NULL;
			g_variant_get(field, "{&sv}", &key, &item);
			if (g_strcmp0(key, "label") == 0) {
				reason = assign_string_field("button label", item, &label, FALSE);
			} else if (g_strcmp0(key, "action") == 0) {
				reason = assign_string_field("button action", item, &action, FALSE);
			} else {
				reason = g_strdup_printf("button has unexpected key %s", key);
			}
			g_clear_pointer(&item, g_variant_unref);
			g_variant_unref(field);
		}
		if (reason == NULL && (label == NULL || action == NULL)) {
			reason = g_strdup("button is missing label or action");
		}
		if (reason == NULL) {
			parsed[*r_count].label = g_steal_pointer(&label);
			parsed[*r_count].action = g_steal_pointer(&action);
			*r_count += 1;
		}
		g_free(label);
		g_free(action);
		g_variant_unref(button);
		if (reason != NULL) {
			return reason;
		}
	}
	return NULL;
}

// The id "smoke-actions" is the native smoke test's notification. The payload
// has to be exactly what that test posts, including both buttons and no target,
// or AddNotification fails and the test cannot pass by accident.
static gchar *smoke_actions_rejection(const gchar *title, const gchar *body, const gchar *priority,
		const gchar *default_action, const ParsedButton *parsed, guint count) {
	if (g_strcmp0(title, "Title") != 0 || g_strcmp0(body, "Body") != 0 || g_strcmp0(priority, "high") != 0 ||
			g_strcmp0(default_action, "open") != 0) {
		return g_strdup("smoke-actions fields are not title/body/priority high/default-action open");
	}
	if (count != 2 || g_strcmp0(parsed[0].label, "Open") != 0 || g_strcmp0(parsed[0].action, "open") != 0 ||
			g_strcmp0(parsed[1].label, "Dismiss") != 0 || g_strcmp0(parsed[1].action, "dismiss") != 0) {
		return g_strdup("smoke-actions buttons are not Open/open then Dismiss/dismiss");
	}
	return NULL;
}

// NULL when the payload is acceptable. On success *r_default_action is a copy
// of default-action, or NULL when that key was absent.
static gchar *notification_rejection(GVariant *notification, const gchar *id, gchar **r_default_action) {
	*r_default_action = NULL;
	gchar *reason = NULL;
	gchar *title = NULL;
	gchar *body = NULL;
	gchar *priority = NULL;
	gchar *default_action = NULL;
	ParsedButton parsed[16];
	guint n_buttons = 0;
	memset(parsed, 0, sizeof(parsed));

	GVariantIter entries;
	g_variant_iter_init(&entries, notification);
	GVariant *entry = NULL;
	while (reason == NULL && (entry = g_variant_iter_next_value(&entries)) != NULL) {
		const gchar *key = NULL;
		GVariant *value = NULL;
		g_variant_get(entry, "{&sv}", &key, &value);
		if (g_strcmp0(key, "title") == 0) {
			reason = assign_string_field("title", value, &title, TRUE);
		} else if (g_strcmp0(key, "body") == 0) {
			reason = assign_string_field("body", value, &body, TRUE);
		} else if (g_strcmp0(key, "priority") == 0) {
			reason = assign_string_field("priority", value, &priority, TRUE);
		} else if (g_strcmp0(key, "default-action") == 0) {
			reason = assign_string_field("default-action", value, &default_action, FALSE);
		} else if (g_strcmp0(key, "buttons") == 0) {
			reason = parse_buttons(value, parsed, &n_buttons);
		} else {
			reason = g_strdup_printf("unexpected key %s", key);
		}
		g_clear_pointer(&value, g_variant_unref);
		g_variant_unref(entry);
	}
	if (reason == NULL && g_strcmp0(id, "smoke-actions") == 0) {
		reason = smoke_actions_rejection(title, body, priority, default_action, parsed, n_buttons);
	}
	if (reason == NULL && default_action != NULL) {
		*r_default_action = g_strdup(default_action);
	}
	g_free(title);
	g_free(body);
	g_free(priority);
	g_free(default_action);
	free_parsed_buttons(parsed, n_buttons);
	return reason;
}

static gboolean emit_action_invoked(gpointer data) {
	ScheduledAction *scheduled = data;
	const gchar *id = scheduled->id;
	const gchar *action = scheduled->action != NULL ? scheduled->action : "open-folder";
	GVariantBuilder parameters;
	g_variant_builder_init(&parameters, G_VARIANT_TYPE("av"));
	g_variant_builder_add(&parameters, "v", g_variant_new_string("slot-3"));
	if (g_strcmp0(id, "smoke-types") == 0) {
		// Container types the client must convert faithfully: a byte array and
		// a dictionary whose keys are not strings.
		static const guint8 bytes[] = { 1, 2, 255 };
		g_variant_builder_add(&parameters, "v",
				g_variant_new_fixed_array(G_VARIANT_TYPE_BYTE, bytes, sizeof(bytes), 1));
		GVariantBuilder by_number;
		g_variant_builder_init(&by_number, G_VARIANT_TYPE("a{us}"));
		g_variant_builder_add(&by_number, "{us}", 1, "one");
		g_variant_builder_add(&by_number, "{us}", 2, "two");
		g_variant_builder_add(&parameters, "v", g_variant_builder_end(&by_number));
	} else if (g_strcmp0(id, "smoke-scalars") == 0) {
		// One of every basic type, at the edges of its range, then the
		// containers that are not byte arrays or dictionaries.
		g_variant_builder_add(&parameters, "v", g_variant_new_boolean(TRUE));
		g_variant_builder_add(&parameters, "v", g_variant_new_byte(255));
		g_variant_builder_add(&parameters, "v", g_variant_new_int16(G_MININT16));
		g_variant_builder_add(&parameters, "v", g_variant_new_uint16(G_MAXUINT16));
		g_variant_builder_add(&parameters, "v", g_variant_new_int32(G_MININT32));
		g_variant_builder_add(&parameters, "v", g_variant_new_uint32(G_MAXUINT32));
		g_variant_builder_add(&parameters, "v", g_variant_new_int64(G_MININT64));
		// Above INT64_MAX: clamped, not wrapped to a negative number.
		g_variant_builder_add(&parameters, "v", g_variant_new_uint64(G_MAXUINT64));
		g_variant_builder_add(&parameters, "v", g_variant_new_uint64(42));
		g_variant_builder_add(&parameters, "v", g_variant_new_double(-1.5));
		g_variant_builder_add(&parameters, "v", g_variant_new_object_path("/org/example/Path"));
		g_variant_builder_add(&parameters, "v", g_variant_new_signature("a{sv}"));
		// A variant inside the variant is unwrapped all the way.
		g_variant_builder_add(&parameters, "v",
				g_variant_new_variant(g_variant_new_string("nested")));
		g_variant_builder_add(&parameters, "v", g_variant_new("(si)", "pair", 9));
		g_variant_builder_add(&parameters, "v", g_variant_new_parsed("@ay []"));
		g_variant_builder_add(&parameters, "v", g_variant_new_parsed("[<'x'>, <int32 2>]"));
		g_variant_builder_add(&parameters, "v", g_variant_new_parsed("{'k': <int32 5>}"));
		g_variant_builder_add(&parameters, "v", g_variant_new_parsed("@ai []"));
	}

	g_dbus_connection_emit_signal(bus, NULL, PORTAL_PATH,
			"org.freedesktop.portal.Notification", "ActionInvoked",
			g_variant_new("(ss@av)", id, action, g_variant_builder_end(&parameters)), NULL);
	return G_SOURCE_REMOVE;
}

static gboolean toggle_power_saver(gpointer data) {
	(void)data;
	power_saver_enabled = !power_saver_enabled;
	power_toggles++;

	GVariant *changed_body = NULL;
	GVariant *invalidated_body = NULL;
	if (power_toggles % 2 == 0) {
		GVariantBuilder changed;
		g_variant_builder_init(&changed, G_VARIANT_TYPE("a{sv}"));
		changed_body = g_variant_builder_end(&changed);
		const gchar *names[] = { "power-saver-enabled", NULL };
		invalidated_body = g_variant_new_strv(names, -1);
	} else {
		GVariantBuilder changed;
		g_variant_builder_init(&changed, G_VARIANT_TYPE("a{sv}"));
		g_variant_builder_add(&changed, "{sv}", "power-saver-enabled",
				g_variant_new_boolean(power_saver_enabled));
		changed_body = g_variant_builder_end(&changed);
		invalidated_body = g_variant_new_strv(NULL, 0);
	}

	g_dbus_connection_emit_signal(bus, NULL, PORTAL_PATH,
			"org.freedesktop.DBus.Properties", "PropertiesChanged",
			g_variant_new("(s@a{sv}@as)", "org.freedesktop.portal.PowerProfileMonitor",
					changed_body, invalidated_body),
			NULL);
	return G_SOURCE_CONTINUE;
}

// Rebuilds the request path the client predicted, so the fixture also proves the
// client's handle derivation matches the portal specification.
static gchar *request_path_for(const gchar *sender, GVariant *options) {
	const gchar *token = NULL;
	if (!g_variant_lookup(options, "handle_token", "&s", &token)) {
		token = "t";
	}
	gchar *escaped = g_strdup(sender[0] == ':' ? sender + 1 : sender);
	for (gchar *c = escaped; *c != '\0'; c++) {
		if (*c == '.') {
			*c = '_';
		}
	}
	gchar *path = g_strdup_printf("%s/request/%s/%s", PORTAL_PATH, escaped, token);
	g_free(escaped);
	return path;
}

static void schedule_response(const gchar *sender, gchar *handle, guint32 response,
		gboolean detailed, gboolean is_inhibit) {
	PendingResponse *pending = g_new0(PendingResponse, 1);
	pending->handle = handle;
	pending->sender = g_strdup(sender);
	pending->response = response;
	pending->detailed = detailed;
	pending->is_inhibit = is_inhibit;
	g_timeout_add_full(G_PRIORITY_DEFAULT, response_delay_ms, emit_response, pending,
			pending_response_free);
}

#define HOSTILE_URI "https://hostile.example/"
// More strangers than the client's MAX_UNCLAIMED_RESPONSES (32).
#define HOSTILE_STRANGERS 40
#define HOSTILE_BIG_ARRAY 100000
#define HOSTILE_NESTING 24

typedef struct {
	gchar *sender;
	gchar *handle;
} HostileRequest;

static void hostile_request_free(gpointer data) {
	HostileRequest *hostile = data;
	g_free(hostile->sender);
	g_free(hostile->handle);
	g_free(hostile);
}

static void emit_to(GDBusConnection *connection, const gchar *destination, const gchar *path,
		const gchar *what, GVariant *parameters) {
	GError *err = NULL;
	const gboolean ok = g_dbus_connection_emit_signal(connection, destination, path,
			"org.freedesktop.portal.Request", "Response", parameters, &err);
	printf("fake-portal: hostile %s on %s: %s\n", what, path, ok ? "ok" : err->message);
	fflush(stdout);
	g_clear_error(&err);
}

static GVariant *hostile_results(void) {
	GVariantBuilder results;
	g_variant_builder_init(&results, G_VARIANT_TYPE("a{sv}"));
	GVariantBuilder big;
	g_variant_builder_init(&big, G_VARIANT_TYPE("as"));
	for (guint i = 0; i < HOSTILE_BIG_ARRAY; i++) {
		gchar *item = g_strdup_printf("item-%u", i);
		g_variant_builder_add(&big, "s", item);
		g_free(item);
	}
	g_variant_builder_add(&results, "{sv}", "big", g_variant_builder_end(&big));
	GVariant *deep = g_variant_new_int32(7);
	for (guint i = 0; i < HOSTILE_NESTING; i++) {
		deep = g_variant_new_variant(deep);
	}
	g_variant_builder_add(&results, "{sv}", "deep", deep);
	g_variant_builder_add(&results, "{sv}", "text", g_variant_new_string("h\xc3\xa9llo \xe2\x9c\x93 \xf0\x9f\x98\x80"));
	g_variant_builder_add(&results, "{sv}", "path", g_variant_new_object_path("/org/example/odd_path_9"));
	static const guint8 bytes[] = { 0xff, 0xfe, 0x00, 0x80 };
	g_variant_builder_add(&results, "{sv}", "bytes",
			g_variant_new_fixed_array(G_VARIANT_TYPE_BYTE, bytes, sizeof(bytes), sizeof(guint8)));
	g_variant_builder_add(&results, "{sv}", "max", g_variant_new_uint64(G_MAXUINT64));
	return g_variant_builder_end(&results);
}

static gboolean emit_hostile_responses(gpointer data) {
	const HostileRequest *hostile = data;
	emit_to(bus, hostile->sender, hostile->handle, "(u)", g_variant_new("(u)", 0));
	GVariantBuilder strings;
	g_variant_builder_init(&strings, G_VARIANT_TYPE("a{ss}"));
	emit_to(bus, hostile->sender, hostile->handle, "(ua{ss})",
			g_variant_new("(ua{ss})", 0, &strings));

	gchar *prefix = g_path_get_dirname(hostile->handle);
	for (guint i = 0; i < HOSTILE_STRANGERS; i++) {
		gchar *stranger = g_strdup_printf("%s/stranger_%u", prefix, i);
		emit_to(bus, hostile->sender, stranger, "stranger",
				g_variant_new("(u@a{sv})", 0, g_variant_new_array(G_VARIANT_TYPE("{sv}"), NULL, 0)));
		g_free(stranger);
	}
	g_free(prefix);

	// Unicast from a connection that owns no portal name: only the sender
	// check stands between this and a forged success.
	GError *error = NULL;
	gchar *address = g_dbus_address_get_for_bus_sync(G_BUS_TYPE_SESSION, NULL, &error);
	GDBusConnection *spoofer = address == NULL ? NULL : g_dbus_connection_new_for_address_sync(address, G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT | G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION, NULL, NULL, &error);
	g_free(address);
	if (spoofer == NULL) {
		g_printerr("fake-portal: spoofing connection: %s\n", error->message);
		g_clear_error(&error);
	} else {
		GVariantBuilder spoofed;
		g_variant_builder_init(&spoofed, G_VARIANT_TYPE("a{sv}"));
		g_variant_builder_add(&spoofed, "{sv}", "spoofed", g_variant_new_boolean(TRUE));
		emit_to(spoofer, hostile->sender, hostile->handle, "spoofed",
				g_variant_new("(ua{sv})", 0, &spoofed));
		g_dbus_connection_flush_sync(spoofer, NULL, NULL);
		g_dbus_connection_close_sync(spoofer, NULL, NULL);
		g_object_unref(spoofer);
	}

	emit_to(bus, hostile->sender, hostile->handle, "real",
			g_variant_new("(u@a{sv})", G_MAXUINT32, hostile_results()));
	emit_to(bus, hostile->sender, hostile->handle, "duplicate",
			g_variant_new("(u@a{sv})", 0, g_variant_new_array(G_VARIANT_TYPE("{sv}"), NULL, 0)));
	return G_SOURCE_REMOVE;
}

// Exports a Request object at `path`, as a portal does before it replies.
static gboolean export_request(GDBusConnection *connection, const gchar *path, GError **error) {
	const guint id = g_dbus_connection_register_object(connection, path,
			g_dbus_node_info_lookup_interface(introspection, "org.freedesktop.portal.Request"),
			&VTABLE, NULL, NULL, error);
	if (id == 0) {
		return FALSE;
	}
	g_hash_table_insert(request_objects, g_strdup(path), GUINT_TO_POINTER(id));
	return TRUE;
}

// The backend's Request, at the same path the frontend uses. Closing it is
// what drops the session inhibitor. It lives on this connection, so it
// survives the frontend name being released.
static gboolean export_impl_request(GDBusConnection *connection, const gchar *path, GError **error) {
	const guint id = g_dbus_connection_register_object(connection, path,
			g_dbus_node_info_lookup_interface(introspection, "org.freedesktop.impl.portal.Request"),
			&VTABLE, NULL, NULL, error);
	if (id == 0) {
		return FALSE;
	}
	g_hash_table_insert(impl_request_objects, g_strdup(path), GUINT_TO_POINTER(id));
	return TRUE;
}

static void unregister_impl_request(GDBusConnection *connection, const gchar *path) {
	gpointer id = NULL;
	if (g_hash_table_lookup_extended(impl_request_objects, path, NULL, &id)) {
		g_dbus_connection_unregister_object(connection, GPOINTER_TO_UINT(id));
		g_hash_table_remove(impl_request_objects, path);
	}
}

// The session path a client predicts from its session_handle_token, built the
// same way as a request path.
static gchar *session_path_for(const gchar *sender, GVariant *options) {
	const gchar *token = NULL;
	if (!g_variant_lookup(options, "session_handle_token", "&s", &token)) {
		token = "s";
	}
	gchar *escaped = g_strdup(sender[0] == ':' ? sender + 1 : sender);
	for (gchar *c = escaped; *c != '\0'; c++) {
		if (*c == '.') {
			*c = '_';
		}
	}
	gchar *path = g_strdup_printf("%s/session/%s/%s", PORTAL_PATH, escaped, token);
	g_free(escaped);
	return path;
}

// Emits org.freedesktop.portal.Inhibit::StateChanged for the monitoring session.
static void emit_state_changed(gboolean screensaver_active, guint32 session_state) {
	if (monitor_session == NULL) {
		return;
	}
	GVariantBuilder state;
	g_variant_builder_init(&state, G_VARIANT_TYPE("a{sv}"));
	g_variant_builder_add(&state, "{sv}", "screensaver-active", g_variant_new_boolean(screensaver_active));
	g_variant_builder_add(&state, "{sv}", "session-state", g_variant_new_uint32(session_state));
	GError *err = NULL;
	gboolean ok = g_dbus_connection_emit_signal(bus, monitor_sender, PORTAL_PATH,
			"org.freedesktop.portal.Inhibit", "StateChanged",
			g_variant_new("(o@a{sv})", monitor_session, g_variant_builder_end(&state)), &err);
	printf("fake-portal: StateChanged %s screensaver=%d state=%u: %s\n", monitor_session,
			screensaver_active, session_state, ok ? "ok" : err->message);
	fflush(stdout);
	g_clear_error(&err);
}

static gboolean emit_running(gpointer data) {
	(void)data;
	emit_state_changed(FALSE, 1);
	return G_SOURCE_REMOVE;
}

// The screen locks and the session asks whether it may end. The client must
// answer with QueryEndResponse; only then does the session move on.
static gboolean emit_query_end(gpointer data) {
	(void)data;
	emit_state_changed(TRUE, 2);
	return G_SOURCE_REMOVE;
}

static gboolean quit_loop(gpointer data) {
	(void)data;
	printf("fake-portal: exiting with a request still pending\n");
	fflush(stdout);
	g_main_loop_quit(loop);
	return G_SOURCE_REMOVE;
}

static void on_name_acquired(GDBusConnection *connection, const gchar *name, gpointer user_data);
static void on_name_lost(GDBusConnection *connection, const gchar *name, gpointer user_data);

static void on_backend_name_acquired(GDBusConnection *connection, const gchar *name, gpointer user_data) {
	(void)connection;
	(void)user_data;
	printf("fake-portal: backend owns %s\n", name);
	fflush(stdout);
}

static void on_backend_name_lost(GDBusConnection *connection, const gchar *name, gpointer user_data) {
	(void)connection;
	(void)user_data;
	g_printerr("fake-portal: backend lost %s\n", name);
}

// Takes the frontend name again after an intentional drop. The backend name
// was never released, so its Request objects are still on `bus`.
static gboolean reacquire_portal_name(gpointer data) {
	(void)data;
	ignore_portal_name_loss = FALSE;
	printf("fake-portal: taking the portal name again\n");
	fflush(stdout);
	owner_id = g_bus_own_name_on_connection(bus, "org.freedesktop.portal.Desktop",
			G_BUS_NAME_OWNER_FLAGS_NONE, on_name_acquired, on_name_lost, NULL, NULL);
	return G_SOURCE_REMOVE;
}

// Drops the frontend name and, a moment later, takes it again. Backend
// inhibitors are not touched: that is the client's job, via impl Request.Close.
static gboolean drop_portal_name(gpointer data) {
	(void)data;
	if (owner_id == 0) {
		return G_SOURCE_REMOVE;
	}
	printf("fake-portal: dropping the portal name; %u backend inhibition(s) still held\n",
			g_hash_table_size(held_inhibitions));
	fflush(stdout);
	ignore_portal_name_loss = TRUE;
	const guint id = owner_id;
	owner_id = 0;
	g_bus_unown_name(id);
	g_timeout_add(100, reacquire_portal_name, NULL);
	return G_SOURCE_REMOVE;
}

static void on_gamemode_daemon_acquired(GDBusConnection *connection, const gchar *name,
		gpointer user_data) {
	(void)connection;
	(void)user_data;
	printf("fake-portal: gamemoded owns %s\n", name);
	fflush(stdout);
}

static void own_gamemode_daemon_name(void) {
	gamemode_daemon_owner_id = g_bus_own_name_on_connection(bus,
			"com.feralinteractive.GameMode", G_BUS_NAME_OWNER_FLAGS_NONE,
			on_gamemode_daemon_acquired, NULL, NULL, NULL);
}

static gboolean start_gamemode_daemon(gpointer data) {
	(void)data;
	own_gamemode_daemon_name();
	return G_SOURCE_REMOVE;
}

// gamemoded exits: its name is released and every registration goes with it.
// A new instance takes the name a little later, knowing nobody.
static gboolean restart_gamemode_daemon(gpointer data) {
	(void)data;
	printf("fake-portal: gamemoded restarting, dropping %u registration(s)\n",
			g_hash_table_size(registered_pids));
	fflush(stdout);
	g_bus_unown_name(gamemode_daemon_owner_id);
	gamemode_daemon_owner_id = 0;
	g_hash_table_remove_all(registered_pids);
	g_timeout_add(100, start_gamemode_daemon, NULL);
	return G_SOURCE_REMOVE;
}

static gint32 game_mode_status_for(gint32 pid) {
	if (g_hash_table_contains(registered_pids, GINT_TO_POINTER(pid))) {
		return 2;
	}
	if (gamemode_other_active || g_hash_table_size(registered_pids) > 0) {
		return 1;
	}
	return 0;
}

// An Inhibit whose method reply is held back (--slow-inhibit-reply).
typedef struct {
	GDBusMethodInvocation *invocation;
	gchar *handle;
	gchar *sender;
} LateInhibit;

// Replies to a held Inhibit after the client stopped waiting, then grants it
// as a portal that got there in the end would.
static gboolean reply_late_inhibit(gpointer data) {
	LateInhibit *late = data;
	printf("fake-portal: late Inhibit reply on %s\n", late->handle);
	fflush(stdout);
	GError *error = NULL;
	if (!export_request(bus, late->handle, &error)) {
		g_printerr("fake-portal: could not export %s: %s\n", late->handle, error->message);
		g_clear_error(&error);
	}
	g_dbus_method_invocation_return_value(late->invocation, g_variant_new("(o)", late->handle));
	schedule_response(late->sender, late->handle, 0, FALSE, TRUE);
	g_free(late->sender);
	g_free(late);
	return G_SOURCE_REMOVE;
}

typedef struct {
	GDBusMethodInvocation *invocation;
	gint32 pid;
} LateRegistration;

// Registers a pid whose RegisterGame reply was held, after the client gave up
// on it, and replies as a portal that got there in the end would.
static gboolean register_late(gpointer data) {
	LateRegistration *late = data;
	const gboolean added = g_hash_table_add(registered_pids, GINT_TO_POINTER(late->pid));
	printf("fake-portal: late RegisterGame for %d\n", late->pid);
	fflush(stdout);
	g_dbus_method_invocation_return_value(late->invocation, g_variant_new("(i)", added ? 0 : -1));
	g_free(late);
	return G_SOURCE_REMOVE;
}

// --never-respond "late-grant", and "export-late": the Request object appears
// only now, and the inhibition is granted at once.
static gboolean grant_late(gpointer data) {
	PendingResponse *pending = data;
	GError *error = NULL;
	if (!export_request(bus, pending->handle, &error)) {
		g_printerr("fake-portal: could not export %s: %s\n", pending->handle, error->message);
		g_clear_error(&error);
	}
	printf("fake-portal: late grant on %s\n", pending->handle);
	fflush(stdout);
	return emit_response(pending);
}

// Tells the client which request it closed, through the one signal it
// forwards verbatim.
static void report_request_closed(const gchar *sender, const gchar *path) {
	GVariantBuilder parameters;
	g_variant_builder_init(&parameters, G_VARIANT_TYPE("av"));
	g_variant_builder_add(&parameters, "v", g_variant_new_string(path));
	g_dbus_connection_emit_signal(bus, sender, PORTAL_PATH, "org.freedesktop.portal.Notification",
			"ActionInvoked",
			g_variant_new("(ss@av)", "fixture-request-closed", "closed", g_variant_builder_end(&parameters)),
			NULL);
}

static void handle_method_call(GDBusConnection *connection, const gchar *sender,
		const gchar *object_path, const gchar *interface_name, const gchar *method_name,
		GVariant *parameters, GDBusMethodInvocation *invocation, gpointer user_data) {
	(void)connection;
	(void)user_data;

	printf("fake-portal: %s.%s from %s\n", interface_name, method_name, sender);
	fflush(stdout);

	if (g_strcmp0(interface_name, "org.freedesktop.portal.GameMode") == 0) {
		gint32 pid = 0;
		g_variant_get(parameters, "(i)", &pid);
		if (g_strcmp0(method_name, "QueryStatus") == 0) {
			g_dbus_method_invocation_return_value(invocation,
					g_variant_new("(i)", game_mode_status_for(pid)));
		} else if (g_strcmp0(method_name, "RegisterGame") == 0) {
			// The real portal rejects a second registration of a pid the daemon
			// already knows, with -1. A set that answered 0 both times hid that.
			if (g_hash_table_contains(registered_pids, GINT_TO_POINTER(pid))) {
				g_dbus_method_invocation_return_value(invocation, g_variant_new("(i)", -1));
			} else if (slow_gamemode_reply_ms > 0) {
				LateRegistration *late = g_new0(LateRegistration, 1);
				late->invocation = invocation;
				late->pid = pid;
				g_timeout_add(slow_gamemode_reply_ms, register_late, late);
			} else {
				g_hash_table_add(registered_pids, GINT_TO_POINTER(pid));
				g_dbus_method_invocation_return_value(invocation, g_variant_new("(i)", 0));
				if (gamemode_daemon_restart && !gamemode_daemon_restarted) {
					gamemode_daemon_restarted = TRUE;
					g_timeout_add(100, restart_gamemode_daemon, NULL);
				}
			}
		} else if (g_strcmp0(method_name, "UnregisterGame") == 0) {
			const gboolean was_registered = g_hash_table_remove(registered_pids, GINT_TO_POINTER(pid));
			g_dbus_method_invocation_return_value(invocation,
					g_variant_new("(i)", was_registered ? 0 : -1));
		} else {
			g_dbus_method_invocation_return_error(invocation, G_DBUS_ERROR,
					G_DBUS_ERROR_UNKNOWN_METHOD, "Unknown method %s", method_name);
		}
		return;
	}

	if (g_strcmp0(interface_name, "org.freedesktop.portal.Inhibit") == 0 &&
			g_strcmp0(method_name, "Inhibit") == 0) {
		GVariant *options = g_variant_get_child_value(parameters, 2);
		gchar *predicted = request_path_for(sender, options);
		// A held reply keeps the predicted path: a client that gave up on the
		// reply never learns any other.
		gchar *handle = slow_inhibit_reply_ms > 0 ? g_strdup(predicted) : g_strconcat(predicted, "_actual", NULL);
		g_free(predicted);
		// The reason "smoke-other" ends the request with response 2 and a
		// results payload of every common kind, as a portal that gave up would.
		const gchar *reason = NULL;
		const gboolean other = g_variant_lookup(options, "reason", "&s", &reason) &&
				g_strcmp0(reason, "smoke-other") == 0;
		g_variant_unref(options);
		const gboolean late_grant = never_respond && g_strcmp0(reason, "late-grant") == 0;
		const gboolean grant_after_close = never_respond && g_strcmp0(reason, "grant-after-close") == 0;
		const gboolean export_late = g_strcmp0(reason, "export-late") == 0;
		if (late_grant || export_late) {
			// Replies with a handle whose object does not exist yet, like a
			// portal still handling the call in a thread.
			g_dbus_method_invocation_return_value(invocation, g_variant_new("(o)", handle));
			PendingResponse *pending = g_new0(PendingResponse, 1);
			pending->handle = handle;
			pending->sender = g_strdup(sender);
			pending->is_inhibit = TRUE;
			g_timeout_add_full(G_PRIORITY_DEFAULT, late_grant ? LATE_GRANT_MS : EXPORT_LATE_MS, grant_late,
					pending, pending_response_free);
			return;
		}
		if (slow_inhibit_reply_ms > 0) {
			// Exported only when the reply goes out; see reply_late_inhibit().
			LateInhibit *late = g_new0(LateInhibit, 1);
			late->invocation = invocation;
			late->handle = handle;
			late->sender = g_strdup(sender);
			g_timeout_add(slow_inhibit_reply_ms, reply_late_inhibit, late);
			return;
		}
		GError *error = NULL;
		if (!export_request(connection, handle, &error)) {
			g_dbus_method_invocation_return_gerror(invocation, error);
			g_clear_error(&error);
			g_free(handle);
			return;
		}
		g_dbus_method_invocation_return_value(invocation, g_variant_new("(o)", handle));
		if (orphan_backend && !other) {
			GError *impl_error = NULL;
			if (!export_impl_request(connection, handle, &impl_error)) {
				g_printerr("fake-portal: could not export backend request %s: %s\n", handle,
						impl_error->message);
				g_clear_error(&impl_error);
			}
		}
		if (grant_after_close) {
			// Its Response is sent from the Close handler.
			g_hash_table_add(grant_after_close_requests, handle);
			return;
		}
		if (never_respond) {
			printf("fake-portal: never answering %s\n", handle);
			fflush(stdout);
			g_free(handle);
			return;
		}
		schedule_response(sender, handle, other ? 2 : 0, other, TRUE);
		return;
	}

	if (g_strcmp0(interface_name, "org.freedesktop.portal.Inhibit") == 0 &&
			g_strcmp0(method_name, "CreateMonitor") == 0) {
		GVariant *options = g_variant_get_child_value(parameters, 1);
		gchar *handle = request_path_for(sender, options);
		gchar *session = session_path_for(sender, options);
		g_variant_unref(options);
		const gchar *window = NULL;
		g_variant_get_child(parameters, 0, "&s", &window);
		if (never_respond) {
			GError *error = NULL;
			g_free(session);
			if (!export_request(connection, handle, &error)) {
				g_dbus_method_invocation_return_gerror(invocation, error);
				g_clear_error(&error);
				g_free(handle);
				return;
			}
			printf("fake-portal: never answering %s\n", handle);
			fflush(stdout);
			g_dbus_method_invocation_return_value(invocation, g_variant_new("(o)", handle));
			g_free(handle);
			return;
		}
		if (g_strcmp0(window, "smoke-refuse") == 0) {
			// The portal is up, but its backend could not start a monitor: the
			// request ends with response 2 and no session exists.
			g_free(session);
			g_dbus_method_invocation_return_value(invocation, g_variant_new("(o)", handle));
			schedule_response(sender, handle, 2, FALSE, FALSE);
			return;
		}
		GError *error = NULL;
		g_dbus_connection_register_object(connection, session,
				g_dbus_node_info_lookup_interface(introspection, "org.freedesktop.portal.Session"),
				&VTABLE, NULL, NULL, &error);
		if (error != NULL) {
			g_dbus_method_invocation_return_gerror(invocation, error);
			g_clear_error(&error);
			g_free(handle);
			g_free(session);
			return;
		}
		g_free(monitor_session);
		g_free(monitor_sender);
		monitor_session = g_strdup(session);
		monitor_sender = g_strdup(sender);
		g_dbus_method_invocation_return_value(invocation, g_variant_new("(o)", handle));
		if (response_delay_ms == 0) {
			// Ahead of the Response that names the session: the client has to
			// hold it until then.
			emit_running(NULL);
		} else {
			g_timeout_add(response_delay_ms + 20, emit_running, NULL);
		}
		PendingResponse *pending = g_new0(PendingResponse, 1);
		pending->handle = handle;
		pending->sender = g_strdup(sender);
		pending->response = 0;
		pending->session = session;
		g_timeout_add_full(G_PRIORITY_DEFAULT, response_delay_ms, emit_response, pending,
				pending_response_free);
		g_timeout_add(response_delay_ms + 150, emit_query_end, NULL);
		return;
	}

	if (g_strcmp0(interface_name, "org.freedesktop.portal.Inhibit") == 0 &&
			g_strcmp0(method_name, "QueryEndResponse") == 0) {
		const gchar *session = NULL;
		g_variant_get(parameters, "(&o)", &session);
		if (g_strcmp0(session, monitor_session) != 0 || g_strcmp0(sender, monitor_sender) != 0) {
			g_dbus_method_invocation_return_error(invocation, G_DBUS_ERROR, G_DBUS_ERROR_INVALID_ARGS,
					"QueryEndResponse for unknown session %s", session);
			return;
		}
		printf("fake-portal: QueryEndResponse for %s\n", session);
		fflush(stdout);
		g_dbus_method_invocation_return_value(invocation, NULL);
		// Acknowledged, so the session proceeds. The client sees ENDING only
		// if its acknowledgement named the right session.
		emit_state_changed(TRUE, 3);
		return;
	}

	if (g_strcmp0(interface_name, "org.freedesktop.portal.Session") == 0 &&
			g_strcmp0(method_name, "Close") == 0) {
		printf("fake-portal: Session.Close on %s\n", object_path);
		fflush(stdout);
		if (g_strcmp0(object_path, monitor_session) == 0) {
			g_clear_pointer(&monitor_session, g_free);
			g_clear_pointer(&monitor_sender, g_free);
		}
		g_dbus_method_invocation_return_value(invocation, NULL);
		return;
	}

	if (g_strcmp0(interface_name, "org.freedesktop.portal.Request") == 0 &&
			g_strcmp0(method_name, "Close") == 0) {
		printf("fake-portal: Request.Close on %s\n", object_path);
		fflush(stdout);
		gchar *path = g_strdup(object_path);
		gpointer id = NULL;
		g_hash_table_add(closed_requests, g_strdup(path));
		g_hash_table_remove(held_inhibitions, path);
		unregister_impl_request(connection, path);
		g_dbus_method_invocation_return_value(invocation, NULL);
		if (reports_closes()) {
			report_request_closed(sender, path);
		}
		if (g_hash_table_lookup_extended(request_objects, path, NULL, &id)) {
			g_dbus_connection_unregister_object(connection, GPOINTER_TO_UINT(id));
			g_hash_table_remove(request_objects, path);
		}
		if (g_hash_table_contains(grant_after_close_requests, path)) {
			// The rule-breaking Response, after the close was accepted.
			PendingResponse *pending = g_new0(PendingResponse, 1);
			pending->handle = g_strdup(path);
			pending->sender = g_strdup(sender);
			pending->is_inhibit = TRUE;
			pending->after_close = TRUE;
			g_timeout_add_full(G_PRIORITY_DEFAULT, 300, emit_response, pending, pending_response_free);
		}
		g_free(path);
		return;
	}

	if (g_strcmp0(interface_name, "org.freedesktop.impl.portal.Request") == 0 &&
			g_strcmp0(method_name, "Close") == 0) {
		// The frontend is gone. This is the call that releases the inhibitor.
		printf("fake-portal: impl Request.Close on %s\n", object_path);
		fflush(stdout);
		g_hash_table_add(closed_requests, g_strdup(object_path));
		g_hash_table_remove(held_inhibitions, object_path);
		unregister_impl_request(connection, object_path);
		g_dbus_method_invocation_return_value(invocation, NULL);
		return;
	}

	if (g_strcmp0(interface_name, "org.freedesktop.portal.OpenURI") == 0) {
		if (g_strcmp0(method_name, "OpenURI") == 0) {
			GVariant *options = g_variant_get_child_value(parameters, 2);
			gchar *handle = request_path_for(sender, options);
			g_variant_unref(options);
			g_dbus_method_invocation_return_value(invocation, g_variant_new("(o)", handle));
			const gchar *uri = NULL;
			g_variant_get_child(parameters, 1, "&s", &uri);
			if (g_strcmp0(uri, HOSTILE_URI) == 0) {
				HostileRequest *hostile = g_new0(HostileRequest, 1);
				hostile->sender = g_strdup(sender);
				hostile->handle = handle;
				g_timeout_add_full(G_PRIORITY_DEFAULT, response_delay_ms, emit_hostile_responses,
						hostile, hostile_request_free);
				return;
			}
			if (orphan_backend) {
				// The request stays unanswered. Dropping the frontend name is
				// the restart: the backend objects stay exported.
				g_free(handle);
				g_timeout_add(100, drop_portal_name, NULL);
				return;
			}
			if (exit_after_open_uri) {
				// Leave the request pending forever: the reply goes out, the
				// Response never does. The delay lets the reply be flushed.
				g_free(handle);
				g_timeout_add(100, quit_loop, NULL);
				return;
			}
			if (never_respond) {
				// Waits on a user who never answers. The object exists, so
				// the client can still close it.
				GError *error = NULL;
				if (!export_request(connection, handle, &error)) {
					g_printerr("fake-portal: could not export %s: %s\n", handle, error->message);
					g_clear_error(&error);
				}
				printf("fake-portal: never answering %s\n", handle);
				fflush(stdout);
				g_free(handle);
				return;
			}
			// Reported as cancelled so the test can tell a real response code
			// apart from a locally synthesised one.
			schedule_response(sender, handle, 1, FALSE, FALSE);
			return;
		}
		if (g_strcmp0(method_name, "SchemeSupported") == 0) {
			const gchar *scheme = NULL;
			g_variant_get_child(parameters, 0, "&s", &scheme);
			const gboolean supported = g_strcmp0(scheme, "https") == 0;
			g_dbus_method_invocation_return_value(invocation, g_variant_new("(b)", supported));
			return;
		}
	}

	if (g_strcmp0(interface_name, "org.freedesktop.portal.Notification") == 0) {
		if (g_strcmp0(method_name, "AddNotification") == 0) {
			const gchar *id = NULL;
			GVariant *notification = NULL;
			g_variant_get(parameters, "(&s@a{sv})", &id, &notification);
			gchar *action = NULL;
			gchar *reason = notification_rejection(notification, id, &action);
			g_variant_unref(notification);
			if (reason != NULL) {
				g_printerr("fake-portal: notification %s rejected: %s\n", id, reason);
				g_dbus_method_invocation_return_error(invocation, G_DBUS_ERROR, G_DBUS_ERROR_INVALID_ARGS,
						"notification payload rejected: %s", reason);
				g_free(reason);
				g_free(action);
				return;
			}
			printf("fake-portal: notification %s default-action=%s\n", id,
					action != NULL ? action : "(none)");
			fflush(stdout);
			g_dbus_method_invocation_return_value(invocation, NULL);
			if (g_strcmp0(id, "fixture-held-inhibitions") == 0) {
				GVariantBuilder held;
				g_variant_builder_init(&held, G_VARIANT_TYPE("av"));
				g_variant_builder_add(&held, "v", g_variant_new_int32((gint32)g_hash_table_size(held_inhibitions)));
				g_dbus_connection_emit_signal(bus, sender, PORTAL_PATH, "org.freedesktop.portal.Notification",
						"ActionInvoked", g_variant_new("(ss@av)", id, "held", g_variant_builder_end(&held)), NULL);
				g_free(action);
				return;
			}
			ScheduledAction *scheduled = g_new0(ScheduledAction, 1);
			scheduled->id = g_strdup(id);
			scheduled->action = action;
			g_timeout_add_full(G_PRIORITY_DEFAULT, 50, emit_action_invoked, scheduled, scheduled_action_free);
			return;
		}
		if (g_strcmp0(method_name, "RemoveNotification") == 0) {
			g_dbus_method_invocation_return_value(invocation, NULL);
			return;
		}
	}

	g_dbus_method_invocation_return_error(invocation, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_METHOD,
			"Unknown method %s.%s", interface_name, method_name);
}

static GVariant *handle_get_property(GDBusConnection *connection, const gchar *sender,
		const gchar *object_path, const gchar *interface_name, const gchar *property_name,
		GError **error, gpointer user_data) {
	(void)sender;
	(void)object_path;
	(void)user_data;

	if (first_get_delay_ms > 0) {
		// Blocking is the point: a portal that is still starting answers
		// nothing, not just this one read.
		printf("fake-portal: stalling %u ms before the first property read\n", first_get_delay_ms);
		fflush(stdout);
		g_usleep((gulong)first_get_delay_ms * 1000);
		first_get_delay_ms = 0;
	}

	if (g_strcmp0(property_name, "power-saver-enabled") == 0) {
		if (slow_start) {
			power_saver_gets++;
			if (power_saver_gets == 2) {
				// The follow-up read after the startup timeout. The signal is
				// newer than this reply; a client that applies the reply keeps
				// the old mode.
				power_saver_enabled = FALSE;
				GVariantBuilder changed;
				g_variant_builder_init(&changed, G_VARIANT_TYPE("a{sv}"));
				g_variant_builder_add(&changed, "{sv}", "power-saver-enabled",
						g_variant_new_boolean(FALSE));
				g_dbus_connection_emit_signal(connection, NULL, PORTAL_PATH,
						"org.freedesktop.DBus.Properties", "PropertiesChanged",
						g_variant_new("(s@a{sv}@as)",
								"org.freedesktop.portal.PowerProfileMonitor",
								g_variant_builder_end(&changed), g_variant_new_strv(NULL, 0)),
						NULL);
				return g_variant_new_boolean(TRUE);
			}
		}
		if (stale_power_get) {
			if (!lied_about_power) {
				lied_about_power = TRUE;
				GVariantBuilder changed;
				g_variant_builder_init(&changed, G_VARIANT_TYPE("a{sv}"));
				g_variant_builder_add(&changed, "{sv}", "power-saver-enabled",
						g_variant_new_boolean(TRUE));
				g_dbus_connection_emit_signal(connection, NULL, PORTAL_PATH,
						"org.freedesktop.DBus.Properties", "PropertiesChanged",
						g_variant_new("(s@a{sv}@as)",
								"org.freedesktop.portal.PowerProfileMonitor",
								g_variant_builder_end(&changed), g_variant_new_strv(NULL, 0)),
						NULL);
			}
			// The opposite of the signal, on every read. Applying it clobbers
			// the value the signal just reported.
			return g_variant_new_boolean(FALSE);
		}
		return g_variant_new_boolean(power_saver_enabled);
	}
	if (g_strcmp0(property_name, "version") == 0) {
		if (g_strcmp0(interface_name, "org.freedesktop.portal.OpenURI") == 0) {
			return g_variant_new_uint32(5);
		}
		if (g_strcmp0(interface_name, "org.freedesktop.portal.Inhibit") == 0) {
			return g_variant_new_uint32(3);
		}
		if (g_strcmp0(interface_name, "org.freedesktop.portal.Notification") == 0) {
			return g_variant_new_uint32(2);
		}
		return g_variant_new_uint32(1);
	}

	g_set_error(error, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_PROPERTY, "Unknown property %s",
			property_name);
	return NULL;
}

static const GDBusInterfaceVTable VTABLE = {
	handle_method_call,
	handle_get_property,
	NULL,
	{ NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL }
};

static void on_bus_acquired(GDBusConnection *connection, const gchar *name, gpointer user_data) {
	(void)name;
	(void)user_data;
	bus = connection;

	for (guint i = 0; introspection->interfaces[i] != NULL; i++) {
		if (g_strcmp0(introspection->interfaces[i]->name, "org.freedesktop.portal.Request") == 0 ||
				g_strcmp0(introspection->interfaces[i]->name, "org.freedesktop.portal.Session") == 0 ||
				g_strcmp0(introspection->interfaces[i]->name, "org.freedesktop.impl.portal.Request") == 0) {
			continue;
		}
		GError *error = NULL;
		g_dbus_connection_register_object(connection, PORTAL_PATH, introspection->interfaces[i],
				&VTABLE, NULL, NULL, &error);
		if (error != NULL) {
			g_printerr("fake-portal: could not register %s: %s\n",
					introspection->interfaces[i]->name, error->message);
			g_error_free(error);
			g_main_loop_quit(loop);
			return;
		}
	}

	if (!stale_power_get && !slow_start) {
		g_timeout_add(300, toggle_power_saver, NULL);
	}
	if (gamemode_daemon_restart) {
		own_gamemode_daemon_name();
	}
	if (orphan_backend) {
		// The name-owning connection is closed when that name is released.
		// Keep a ref so the backend objects survive the drop, and own the
		// backend names on it. The decoy is a second connection with the
		// same well-known-name shape and no objects, so Close there fails.
		g_object_ref(bus);
		GError *error = NULL;
		decoy_connection = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, &error);
		if (decoy_connection == NULL) {
			g_printerr("fake-portal: decoy connection: %s\n", error->message);
			g_clear_error(&error);
		}
		impl_owner_id = g_bus_own_name_on_connection(bus, IMPL_BUS_NAME,
				G_BUS_NAME_OWNER_FLAGS_NONE, on_backend_name_acquired, on_backend_name_lost,
				NULL, NULL);
		if (decoy_connection != NULL) {
			decoy_owner_id = g_bus_own_name_on_connection(decoy_connection, DECOY_BUS_NAME,
					G_BUS_NAME_OWNER_FLAGS_NONE, on_backend_name_acquired, on_backend_name_lost,
					NULL, NULL);
		}
	}
}

static void on_name_acquired(GDBusConnection *connection, const gchar *name, gpointer user_data) {
	(void)connection;
	(void)user_data;
	// The harness waits for this line before starting the client under test.
	printf("fake-portal: ready as %s\n", name);
	fflush(stdout);
}

static void on_name_lost(GDBusConnection *connection, const gchar *name, gpointer user_data) {
	(void)connection;
	(void)user_data;
	if (ignore_portal_name_loss) {
		printf("fake-portal: portal name dropped\n");
		fflush(stdout);
		return;
	}
	g_printerr("fake-portal: lost %s\n", name);
	g_main_loop_quit(loop);
}

// Listens on `path` and never reads or writes, so a client's authentication
// handshake waits forever. Connections queue in the listen backlog unaccepted.
static int run_wedged_bus(const char *path) {
	int fd = socket(AF_UNIX, SOCK_STREAM, 0);
	if (fd < 0) {
		perror("fake-portal: socket");
		return 1;
	}
	struct sockaddr_un address;
	memset(&address, 0, sizeof(address));
	address.sun_family = AF_UNIX;
	if (strlen(path) >= sizeof(address.sun_path)) {
		g_printerr("fake-portal: socket path too long: %s\n", path);
		close(fd);
		return 1;
	}
	g_strlcpy(address.sun_path, path, sizeof(address.sun_path));
	unlink(path);
	if (bind(fd, (struct sockaddr *)&address, sizeof(address)) != 0 || listen(fd, 16) != 0) {
		perror("fake-portal: bind/listen");
		close(fd);
		return 1;
	}
	printf("fake-portal: ready as a wedged bus on %s\n", path);
	fflush(stdout);
	for (;;) {
		pause();
	}
}

static gboolean parse_uint(const char *text, guint *r_value) {
	guint64 value = 0;
	if (!g_ascii_string_to_unsigned(text, 10, 0, G_MAXUINT, &value, NULL)) {
		return FALSE;
	}
	*r_value = (guint)value;
	return TRUE;
}

int main(int argc, char **argv) {
	for (int i = 1; i < argc; i++) {
		const char *option = argv[i];
		const char *value = i + 1 < argc ? argv[i + 1] : NULL;
		if (g_strcmp0(option, "--response-delay") == 0 && value != NULL && parse_uint(value, &response_delay_ms)) {
			i++;
		} else if (g_strcmp0(option, "--slow-inhibit-reply") == 0 && value != NULL && parse_uint(value, &slow_inhibit_reply_ms)) {
			i++;
		} else if (g_strcmp0(option, "--slow-gamemode-reply") == 0 && value != NULL && parse_uint(value, &slow_gamemode_reply_ms)) {
			i++;
		} else if (g_strcmp0(option, "--never-respond") == 0) {
			never_respond = TRUE;
		} else if (g_strcmp0(option, "--first-get-delay") == 0 && value != NULL && parse_uint(value, &first_get_delay_ms)) {
			slow_start = TRUE;
			i++;
		} else if (g_strcmp0(option, "--gamemode-other-active") == 0) {
			gamemode_other_active = TRUE;
		} else if (g_strcmp0(option, "--exit-after-open-uri") == 0) {
			exit_after_open_uri = TRUE;
		} else if (g_strcmp0(option, "--orphan-backend") == 0) {
			orphan_backend = TRUE;
		} else if (g_strcmp0(option, "--gamemode-daemon-restart") == 0) {
			gamemode_daemon_restart = TRUE;
		} else if (g_strcmp0(option, "--stale-power-get") == 0) {
			stale_power_get = TRUE;
		} else if (g_strcmp0(option, "--wedged-bus") == 0 && value != NULL) {
			return run_wedged_bus(value);
		} else {
			g_printerr("fake-portal: bad option %s\n", option);
			return 2;
		}
	}

	GError *error = NULL;
	introspection = g_dbus_node_info_new_for_xml(INTROSPECTION_XML, &error);
	if (introspection == NULL) {
		g_printerr("fake-portal: bad introspection XML: %s\n", error->message);
		g_error_free(error);
		return 1;
	}

	registered_pids = g_hash_table_new(g_direct_hash, g_direct_equal);
	request_objects = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, NULL);
	impl_request_objects = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, NULL);
	closed_requests = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, NULL);
	held_inhibitions = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, NULL);
	grant_after_close_requests = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, NULL);
	loop = g_main_loop_new(NULL, FALSE);
	owner_id = g_bus_own_name(G_BUS_TYPE_SESSION, "org.freedesktop.portal.Desktop",
			G_BUS_NAME_OWNER_FLAGS_NONE, on_bus_acquired, on_name_acquired, on_name_lost,
			NULL, NULL);

	g_main_loop_run(loop);

	if (gamemode_daemon_owner_id != 0) {
		g_bus_unown_name(gamemode_daemon_owner_id);
	}
	if (impl_owner_id != 0) {
		g_bus_unown_name(impl_owner_id);
	}
	if (decoy_owner_id != 0) {
		g_bus_unown_name(decoy_owner_id);
	}
	if (owner_id != 0) {
		g_bus_unown_name(owner_id);
	}
	if (decoy_connection != NULL) {
		g_object_unref(decoy_connection);
	}
	if (orphan_backend && bus != NULL) {
		g_object_unref(bus);
		bus = NULL;
	}
	g_main_loop_unref(loop);
	g_dbus_node_info_unref(introspection);
	g_hash_table_unref(registered_pids);
	g_hash_table_unref(request_objects);
	g_hash_table_unref(closed_requests);
	g_hash_table_unref(held_inhibitions);
	g_hash_table_unref(grant_after_close_requests);
	return 0;
}
