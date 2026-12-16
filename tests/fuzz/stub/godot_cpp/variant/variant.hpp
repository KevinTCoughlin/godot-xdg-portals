// SPDX-FileCopyrightText: 2026 Kevin Coughlin
//
// SPDX-License-Identifier: MIT

// A stand-in for the few godot-cpp value types src/gvariant_conv.cpp uses, so
// the converter can be fuzzed without a running engine. Only the operations
// that file calls exist. Values are owned (no copy-on-write), which is enough
// for ASan to see every read and write the converter makes.

#ifndef XDG_PORTALS_FUZZ_STUB_VARIANT_HPP
#define XDG_PORTALS_FUZZ_STUB_VARIANT_HPP

#include <cstdint>
#include <memory>
#include <string>
#include <utility>
#include <vector>

namespace godot {

class Variant;

class String {
public:
	String() = default;
	static String utf8(const char *p_utf8) {
		String result;
		if (p_utf8 != nullptr) {
			result.data = p_utf8;
		}
		return result;
	}
	bool operator==(const String &p_other) const { return data == p_other.data; }
	std::string data;
};

class PackedByteArray {
public:
	void resize(int64_t p_size) { bytes.resize(static_cast<std::size_t>(p_size)); }
	uint8_t *ptrw() { return bytes.data(); }
	std::vector<uint8_t> bytes;
};

class Array {
public:
	void push_back(const Variant &p_value);
	std::vector<std::shared_ptr<Variant>> items;
};

class Dictionary {
public:
	Variant &operator[](const Variant &p_key);
	std::vector<std::pair<std::shared_ptr<Variant>, std::shared_ptr<Variant>>> entries;
};

class Variant {
public:
	enum Type : std::uint8_t {
		NIL,
		BOOL,
		INT,
		FLOAT,
		STRING,
		DICTIONARY,
		ARRAY,
		PACKED_BYTE_ARRAY,
	};

	Variant() = default;
	explicit Variant(bool p_value) : type(BOOL), b(p_value) {}
	explicit Variant(int64_t p_value) : type(INT), i(p_value) {}
	explicit Variant(double p_value) : type(FLOAT), f(p_value) {}
	explicit Variant(const String &p_value) : type(STRING), s(p_value) {}
	explicit Variant(const Dictionary &p_value) : type(DICTIONARY), d(p_value) {}
	explicit Variant(const Array &p_value) : type(ARRAY), a(p_value) {}
	explicit Variant(const PackedByteArray &p_value) : type(PACKED_BYTE_ARRAY), bytes(p_value) {}

	Type get_type() const { return type; }
	bool operator==(const Variant &p_other) const;

	Type type = NIL;
	bool b = false;
	int64_t i = 0;
	double f = 0.0;
	String s;
	Dictionary d;
	Array a;
	PackedByteArray bytes;
};

inline void Array::push_back(const Variant &p_value) {
	items.push_back(std::make_shared<Variant>(p_value));
}

inline Variant &Dictionary::operator[](const Variant &p_key) {
	for (auto &entry : entries) {
		if (*entry.first == p_key) {
			return *entry.second;
		}
	}
	entries.emplace_back(std::make_shared<Variant>(p_key), std::make_shared<Variant>());
	return *entries.back().second;
}

// Keys are basic values; containers never compare equal here.
inline bool Variant::operator==(const Variant &p_other) const {
	if (type != p_other.type) {
		return false;
	}
	switch (type) {
		case NIL:
			return true;
		case BOOL:
			return b == p_other.b;
		case INT:
			return i == p_other.i;
		case FLOAT:
			return f == p_other.f;
		case STRING:
			return s == p_other.s;
		default:
			return false;
	}
}

} // namespace godot

#endif // XDG_PORTALS_FUZZ_STUB_VARIANT_HPP
