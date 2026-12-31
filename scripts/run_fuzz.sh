#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
#
# Builds the libFuzzer targets in tests/fuzz and runs each for a while.
#
#   fuzz_gvariant       src/gvariant_conv.cpp on untrusted serialized
#                       GVariants of any type up to D-Bus nesting.
#   fuzz_dbus_message   D-Bus messages off the wire, parsed by GDBus, whose
#                       bodies take the signal-handler paths of
#                       src/xdg_portal_native.cpp and the converter.
#
# The converter is compiled unchanged against stand-in godot-cpp types
# (tests/fuzz/stub), so no engine is needed. Everything is built in
# build-fuzz/, with AddressSanitizer and UBSan, and the corpus grows in
# build-fuzz/corpus/<target>; delete that directory to start over.
#
# Usage: scripts/run_fuzz.sh [--time SECONDS] [--jobs N] [TARGET...]
#   --time   Seconds per target (default 180).
#   --jobs   Parallel fuzzing jobs per target (default 4).
#
# Requirements: clang with libFuzzer (CXX/CC override clang++/clang),
# pkg-config and the GLib/GIO development files.

set -euo pipefail
# Ignore an inherited CDPATH when resolving the repository root.
unset CDPATH

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$REPO_ROOT/build-fuzz"
ALL_TARGETS=(fuzz_gvariant fuzz_dbus_message)
SECONDS_PER_TARGET=180
JOBS=4
TARGETS=()
while [[ $# -gt 0 ]]; do
	case "$1" in
		--time|--jobs)
			if [[ $# -lt 2 || -z "$2" || "$2" == --* || "$2" == -h ]]; then
				printf '%s requires a value.\n' "$1" >&2
				exit 2
			fi
			case "$1" in
				--time) SECONDS_PER_TARGET="$2" ;;
				--jobs) JOBS="$2" ;;
			esac
			shift 2
			;;
		-h|--help) sed -n '6,24p' "${BASH_SOURCE[0]}" | cut -c3-; exit 0 ;;
		-*) echo "Unknown option: $1" >&2; exit 2 ;;
		*)
			valid_target=0
			for candidate in "${ALL_TARGETS[@]}"; do
				if [[ "$1" == "$candidate" ]]; then
					valid_target=1
					break
				fi
			done
			if [[ "$valid_target" -ne 1 ]]; then
				echo "Unknown target '$1'. Expected one of: ${ALL_TARGETS[*]}" >&2
				exit 2
			fi
			TARGETS+=("$1")
			shift
			;;
	esac
done
if [[ ${#TARGETS[@]} -eq 0 ]]; then
	TARGETS=("${ALL_TARGETS[@]}")
fi

CXX="${CXX:-clang++}"
CC="${CC:-clang}"
mkdir -p "$BUILD_DIR"

# shellcheck disable=SC2207  # pkg-config prints whitespace-separated flags.
GLIB_FLAGS=($(pkg-config --cflags --libs gio-2.0))
SANITIZERS="-fsanitize=fuzzer,address,undefined -fno-sanitize-recover=undefined"

echo "Building the seed generator…"
"$CC" -std=c11 -O1 -o "$BUILD_DIR/seed_corpus" "$REPO_ROOT/tests/fuzz/seed_corpus.c" "${GLIB_FLAGS[@]}"
mkdir -p "$BUILD_DIR/corpus/fuzz_dbus_message" "$BUILD_DIR/corpus/fuzz_gvariant"
"$BUILD_DIR/seed_corpus" "$BUILD_DIR/corpus/fuzz_dbus_message" "$BUILD_DIR/corpus/fuzz_gvariant"

status=0
for target in "${TARGETS[@]}"; do
	echo
	echo "==> $target: building"
	# shellcheck disable=SC2086  # SANITIZERS is several flags.
	"$CXX" -std=c++17 -g -O1 $SANITIZERS \
		-I "$REPO_ROOT/tests/fuzz/stub" -I "$REPO_ROOT/src" \
		-o "$BUILD_DIR/$target" \
		"$REPO_ROOT/tests/fuzz/$target.cpp" "$REPO_ROOT/src/gvariant_conv.cpp" "${GLIB_FLAGS[@]}"
	echo "==> $target: fuzzing for ${SECONDS_PER_TARGET}s with $JOBS jobs"
	# Independent jobs sharing one corpus; each writes fuzz-N.log in its own
	# directory. Any crash, leak, timeout or out-of-memory fails the run.
	rm -rf "$BUILD_DIR/$target-run"
	mkdir -p "$BUILD_DIR/$target-run"
	(
		cd "$BUILD_DIR/$target-run"
		"$BUILD_DIR/$target" -jobs="$JOBS" -workers="$JOBS" -max_total_time="$SECONDS_PER_TARGET" \
			-rss_limit_mb=2048 -max_len=65536 -artifact_prefix="$BUILD_DIR/$target-" \
			"$BUILD_DIR/corpus/$target"
	) > "$BUILD_DIR/$target.log" 2>&1 || status=1
	for log in "$BUILD_DIR/$target-run"/fuzz-*.log; do
		# A job that failed early has no progress line; that must not end the run.
		grep -h "^#[0-9]*.*\(pulse\|DONE\)" "$log" | tail -n 1 || true
	done
	if compgen -G "$BUILD_DIR/$target-crash-*" >/dev/null || compgen -G "$BUILD_DIR/$target-leak-*" >/dev/null \
		|| compgen -G "$BUILD_DIR/$target-timeout-*" >/dev/null || compgen -G "$BUILD_DIR/$target-oom-*" >/dev/null; then
		echo "$target: findings in $BUILD_DIR (see $target.log)"
		status=1
	fi
done
exit "$status"
