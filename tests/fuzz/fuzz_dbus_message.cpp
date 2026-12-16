// SPDX-FileCopyrightText: 2026 Kevin Coughlin
//
// SPDX-License-Identifier: MIT

// libFuzzer target: a D-Bus message off the wire, parsed by GDBus, whose body
// then takes the paths src/xdg_portal_native.cpp gives a signal's parameters:
// the Request::Response gate and its results dictionary, StateChanged's
// optional keys, ActionInvoked's parameters, and the generic conversion. The
// converter is compiled unchanged against the stub godot-cpp types in stub/.
// Build and run with scripts/run_fuzz.sh.

#include "gvariant_conv.h"

#include <gio/gio.h>

#include <cstddef>
#include <cstdint>

namespace {

void silence_glib(const gchar * /*p_domain*/, GLogLevelFlags /*p_level*/, const gchar * /*p_message*/,
		gpointer /*p_data*/) {}

// As on_request_response() reads it.
void response_path(GVariant *p_body) {
	if (!g_variant_is_of_type(p_body, G_VARIANT_TYPE("(ua{sv})"))) {
		return;
	}
	guint32 response = 0;
	GVariant *results = nullptr;
	g_variant_get(p_body, "(u@a{sv})", &response, &results);
	(void)xdg_portals::gvariant_dict_to_dictionary(results);
	g_variant_unref(results);
}

// As on_inhibit_state_changed() reads it.
void state_changed_path(GVariant *p_body) {
	if (!g_variant_is_of_type(p_body, G_VARIANT_TYPE("(oa{sv})"))) {
		return;
	}
	const gchar *session = nullptr;
	GVariant *state = nullptr;
	g_variant_get(p_body, "(&o@a{sv})", &session, &state);
	gboolean active = FALSE;
	(void)g_variant_lookup(state, "screensaver-active", "b", &active);
	guint32 session_state = 0;
	(void)g_variant_lookup(state, "session-state", "u", &session_state);
	g_variant_unref(state);
}

// As on_action_invoked() reads it.
void action_invoked_path(GVariant *p_body) {
	if (!g_variant_is_of_type(p_body, G_VARIANT_TYPE("(ssav)"))) {
		return;
	}
	const gchar *id = nullptr;
	const gchar *action = nullptr;
	GVariant *parameters = nullptr;
	g_variant_get(p_body, "(&s&s@av)", &id, &action, &parameters);
	(void)xdg_portals::gvariant_to_variant(parameters);
	g_variant_unref(parameters);
}

// As on_properties_changed() reads it.
void properties_changed_path(GVariant *p_body) {
	if (!g_variant_is_of_type(p_body, G_VARIANT_TYPE("(sa{sv}as)"))) {
		return;
	}
	const gchar *interface_name = nullptr;
	GVariant *changed = nullptr;
	GVariant *invalidated = nullptr;
	g_variant_get(p_body, "(&s@a{sv}@as)", &interface_name, &changed, &invalidated);
	GVariant *value = g_variant_lookup_value(changed, "power-saver-enabled", G_VARIANT_TYPE_BOOLEAN);
	if (value != nullptr) {
		(void)g_variant_get_boolean(value);
		g_variant_unref(value);
	}
	const gsize count = g_variant_n_children(invalidated);
	for (gsize i = 0; i < count; i++) {
		const gchar *name = nullptr;
		g_variant_get_child(invalidated, i, "&s", &name);
	}
	g_variant_unref(changed);
	g_variant_unref(invalidated);
}

} // namespace

extern "C" int LLVMFuzzerTestOneInput(const uint8_t *p_data, std::size_t p_size) {
	static const bool quiet = [] {
		g_log_set_default_handler(&silence_glib, nullptr);
		return true;
	}();
	(void)quiet;

	GError *error = nullptr;
	// GDBus takes a non-const buffer but does not write to it.
	GDBusMessage *message = g_dbus_message_new_from_blob(const_cast<guchar *>(p_data), p_size,
			G_DBUS_CAPABILITY_FLAGS_NONE, &error);
	if (message == nullptr) {
		g_clear_error(&error);
		return 0;
	}
	GVariant *body = g_dbus_message_get_body(message);
	if (body != nullptr) {
		response_path(body);
		state_changed_path(body);
		action_invoked_path(body);
		properties_changed_path(body);
		(void)xdg_portals::gvariant_to_variant(body);
	}
	g_object_unref(message);
	return 0;
}
