// SPDX-FileCopyrightText: 2026 Kevin Coughlin
//
// SPDX-License-Identifier: MIT

// Writes seed inputs for the two fuzz targets into the directories given:
// real portal signals serialized as D-Bus messages, and the same bodies as
// type string + NUL + serialized value. Run by scripts/run_fuzz.sh.

#include <gio/gio.h>

#include <string.h>

static void write_file(const char *p_dir, const char *p_name, const void *p_data, gsize p_size) {
	gchar *path = g_build_filename(p_dir, p_name, NULL);
	GError *error = NULL;
	if (!g_file_set_contents(path, p_data, (gssize)p_size, &error)) {
		g_printerr("%s: %s\n", path, error->message);
		g_clear_error(&error);
	}
	g_free(path);
}

static void seed(const char *p_message_dir, const char *p_value_dir, const char *p_name, const char *p_path,
		const char *p_interface, const char *p_member, GVariant *p_body) {
	g_variant_ref_sink(p_body);
	GDBusMessage *message = g_dbus_message_new_signal(p_path, p_interface, p_member);
	g_dbus_message_set_sender(message, ":1.42");
	g_dbus_message_set_body(message, p_body);
	gsize size = 0;
	GError *error = NULL;
	guchar *blob = g_dbus_message_to_blob(message, &size, G_DBUS_CAPABILITY_FLAGS_NONE, &error);
	if (blob == NULL) {
		g_printerr("%s: %s\n", p_name, error->message);
		g_clear_error(&error);
	} else {
		write_file(p_message_dir, p_name, blob, size);
		g_free(blob);
	}
	g_object_unref(message);

	const gchar *type = g_variant_get_type_string(p_body);
	GByteArray *value = g_byte_array_new();
	g_byte_array_append(value, (const guint8 *)type, (guint)strlen(type) + 1);
	g_byte_array_append(value, g_variant_get_data(p_body), (guint)g_variant_get_size(p_body));
	write_file(p_value_dir, p_name, value->data, value->len);
	g_byte_array_unref(value);
	g_variant_unref(p_body);
}

int main(int argc, char **argv) {
	if (argc != 3) {
		g_printerr("usage: %s MESSAGE_DIR VALUE_DIR\n", argv[0]);
		return 2;
	}
	const char *request = "/org/freedesktop/portal/desktop/request/1_42/godot_xdg_1_7";
	const char *portal = "/org/freedesktop/portal/desktop";

	GVariantBuilder results;
	g_variant_builder_init(&results, G_VARIANT_TYPE("a{sv}"));
	g_variant_builder_add(&results, "{sv}", "session_handle",
			g_variant_new_string("/org/freedesktop/portal/desktop/session/1_42/s"));
	g_variant_builder_add(&results, "{sv}", "uris", g_variant_new_strv((const gchar *[]){ "file:///a%20b", NULL }, -1));
	g_variant_builder_add(&results, "{sv}", "choices", g_variant_new_parsed("[('k', 'v')]"));
	g_variant_builder_add(&results, "{sv}", "bytes", g_variant_new_bytestring("\xff\xfe"));
	g_variant_builder_add(&results, "{sv}", "nested", g_variant_new_variant(g_variant_new_variant(g_variant_new_uint64(G_MAXUINT64))));
	seed(argv[1], argv[2], "response", request, "org.freedesktop.portal.Request", "Response",
			g_variant_new("(u@a{sv})", 0u, g_variant_builder_end(&results)));

	seed(argv[1], argv[2], "state-changed", portal, "org.freedesktop.portal.Inhibit", "StateChanged",
			g_variant_new_parsed("(objectpath '/org/freedesktop/portal/desktop/session/1_42/s', "
								 "{'screensaver-active': <true>, 'session-state': <uint32 2>})"));
	seed(argv[1], argv[2], "action-invoked", portal, "org.freedesktop.portal.Notification", "ActionInvoked",
			g_variant_new_parsed("('id', 'open', [<'slot'>, <byte 255>, <@a{us} {1: 'one'}>, <@ay []>, <(1, 2.5)>])"));
	seed(argv[1], argv[2], "properties-changed", portal, "org.freedesktop.DBus.Properties", "PropertiesChanged",
			g_variant_new_parsed("('org.freedesktop.portal.PowerProfileMonitor', "
								 "{'power-saver-enabled': <true>}, ['power-saver-enabled'])"));
	return 0;
}
