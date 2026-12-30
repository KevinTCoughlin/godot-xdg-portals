#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
#
# Regression checks for argument validation in scripts/build.sh,
# scripts/run_fuzz.sh and scripts/run_native_smoke.sh.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

expect_exit_2() {
	local expected="$1"
	shift
	local output="" status=0
	output="$("$@" 2>&1)" || status=$?
	if [[ "$status" -ne 2 || "$output" != *"$expected"* ]]; then
		printf 'Expected exit 2 containing %q for:' "$expected" >&2
		printf ' %q' "$@" >&2
		printf '\nGot exit %s, output: %q\n' "$status" "$output" >&2
		exit 1
	fi
}

# Reject empty option values before invoking cmake or pkg-config.
for flag in -t --target -j --jobs --godot-cpp --build-dir; do
	expect_exit_2 "$flag requires a value." bash "$REPO_ROOT/scripts/build.sh" "$flag" ""
done

for flag in --time --jobs; do
	expect_exit_2 "$flag requires a value." bash "$REPO_ROOT/scripts/run_fuzz.sh" "$flag" ""
done

# Reject multi-word target/mode strings that match space-joined lists.
expect_exit_2 "Unknown target 'fuzz_gvariant fuzz_dbus_message'." \
	bash "$REPO_ROOT/scripts/run_fuzz.sh" "fuzz_gvariant fuzz_dbus_message"

expect_exit_2 "--mode takes one of:" \
	bash "$REPO_ROOT/scripts/run_native_smoke.sh" --mode "default immediate"

echo "script arg validation ok"
