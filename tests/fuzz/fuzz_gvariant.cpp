// SPDX-FileCopyrightText: 2026 Kevin Coughlin
//
// SPDX-License-Identifier: MIT

// libFuzzer target: src/gvariant_conv.cpp on GVariants built from untrusted
// serialized data, of any type. The input is a type string, a NUL, then the
// serialized value. The converter is compiled unchanged against the stub
// godot-cpp types in stub/. Build and run with scripts/run_fuzz.sh.

#include "gvariant_conv.h"

#include <glib.h>

#include <cstddef>
#include <cstdint>
#include <cstring>

namespace {

// Deeper types are legal GVariant but cannot arrive over D-Bus, whose
// signatures stop at 64 nested containers; the converter recurses once per
// level, and that bound is what keeps its stack use small.
constexpr std::size_t MAX_TYPE_LENGTH = 64;

void silence_glib(const gchar * /*p_domain*/, GLogLevelFlags /*p_level*/, const gchar * /*p_message*/,
		gpointer /*p_data*/) {}

} // namespace

extern "C" int LLVMFuzzerTestOneInput(const uint8_t *p_data, std::size_t p_size) {
	static const bool quiet = [] {
		g_log_set_default_handler(&silence_glib, nullptr);
		return true;
	}();
	(void)quiet;

	const auto *end = static_cast<const uint8_t *>(memchr(p_data, '\0', p_size));
	if (end == nullptr) {
		return 0;
	}
	const std::size_t type_length = static_cast<std::size_t>(end - p_data);
	if (type_length == 0 || type_length > MAX_TYPE_LENGTH) {
		return 0;
	}
	const char *type_string = reinterpret_cast<const char *>(p_data);
	const char *type_end = nullptr;
	if (!g_variant_type_string_scan(type_string, nullptr, &type_end) || type_end != type_string + type_length) {
		return 0;
	}
	// Only a definite type can have a value; "?", "*" and "r" are patterns.
	if (!g_variant_type_is_definite(G_VARIANT_TYPE(type_string))) {
		return 0;
	}

	const uint8_t *value = end + 1;
	const std::size_t value_size = p_size - type_length - 1;
	// Copied so the serialized data is aligned the way GLib copies a received
	// message body, and so a read past it is caught.
	gpointer copy = g_memdup2(value, value_size);
	GVariant *variant = g_variant_new_from_data(G_VARIANT_TYPE(type_string), copy, value_size, FALSE,
			g_free, copy);
	g_variant_ref_sink(variant);

	(void)xdg_portals::gvariant_to_variant(variant);
	(void)xdg_portals::gvariant_dict_to_dictionary(variant);
	GVariant *normal = g_variant_get_normal_form(variant);
	(void)xdg_portals::gvariant_to_variant(normal);
	g_variant_unref(normal);
	g_variant_unref(variant);
	return 0;
}
