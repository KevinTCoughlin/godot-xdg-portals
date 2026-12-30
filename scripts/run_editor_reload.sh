#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
#
# Headless editor open / reload / quit check for the xdg_portals GDExtension.
#
# Godot PR #125122 (godot-cpp #2084) stopped skipping CORE initialisation when
# an extension is loaded after the engine has already passed that level. A
# reloaded image that never received CORE did not release its engine-singleton
# bindings, and the editor crashed at quit. This script:
#
#   1. opens the project in the headless editor and quits, with the shipped
#      reloadable = false descriptor;
#   2. marks the extension reloadable for this process only, opens the editor,
#      reloads the extension, and quits;
#   3. restores the descriptor.
#
# A crash at quit is a non-zero Godot exit. Requires an editor-target build
# (scripts/build.sh --target editor) and Godot 4.4 or newer.

set -euo pipefail
# Ignore an inherited CDPATH when resolving the repository root.
unset CDPATH

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DESCRIPTOR="$REPO_ROOT/addons/xdg_portals/xdg_portals.gdextension"
DESCRIPTOR_BACKUP=""
PASS_TIMEOUT_SECONDS=90

GODOT_BIN="${GODOT:-}"
if [[ -z "$GODOT_BIN" ]]; then
	for candidate in godot godot4 Godot; do
		if command -v "$candidate" >/dev/null 2>&1; then
			GODOT_BIN="$candidate"
			break
		fi
	done
fi

if [[ -z "$GODOT_BIN" ]]; then
	echo "No Godot binary found. Set GODOT=/path/to/godot (4.4 or newer)." >&2
	exit 2
fi

LIBRARIES=("$REPO_ROOT"/addons/xdg_portals/bin/libxdg_portals.linux.editor.*.so)
if [[ ! -f "${LIBRARIES[0]}" ]]; then
	echo "Build the editor target first: ./scripts/build.sh --target editor" >&2
	exit 2
fi

if [[ ! -f "$DESCRIPTOR" ]]; then
	echo "Missing $DESCRIPTOR" >&2
	exit 2
fi

echo "Using Godot: $("$GODOT_BIN" --headless --version)"

# The editor needs the global class cache and .godot/extension_list.cfg.
"$GODOT_BIN" --headless --path "$REPO_ROOT" --import >/dev/null

echo
echo "==> headless editor open and quit"
timeout --kill-after=5 "$PASS_TIMEOUT_SECONDS" \
	"$GODOT_BIN" --headless --editor --path "$REPO_ROOT" --quit-after 8

restore_descriptor() {
	if [[ -n "$DESCRIPTOR_BACKUP" && -f "$DESCRIPTOR_BACKUP" ]]; then
		mv -f "$DESCRIPTOR_BACKUP" "$DESCRIPTOR"
		DESCRIPTOR_BACKUP=""
	fi
}
trap restore_descriptor EXIT

DESCRIPTOR_BACKUP="$(mktemp)"
cp "$DESCRIPTOR" "$DESCRIPTOR_BACKUP"

if ! grep -q '^reloadable = false$' "$DESCRIPTOR"; then
	echo "$DESCRIPTOR is not marked reloadable = false; refusing to rewrite it." >&2
	exit 2
fi
# Reload is an editor-only path, and Godot refuses it unless the descriptor
# opts in. The shipped addon stays reloadable = false.
sed -i 's/^reloadable = false$/reloadable = true/' "$DESCRIPTOR"

echo
echo "==> headless editor reload and quit"
timeout --kill-after=5 "$PASS_TIMEOUT_SECONDS" \
	"$GODOT_BIN" --headless --editor --path "$REPO_ROOT" \
	--script res://tests/editor_reload.gd

restore_descriptor
trap - EXIT

if ! grep -q '^reloadable = false$' "$DESCRIPTOR"; then
	echo "Failed to restore reloadable = false in $DESCRIPTOR." >&2
	exit 1
fi

echo
echo "editor reload: open, reload, and quit passed"
