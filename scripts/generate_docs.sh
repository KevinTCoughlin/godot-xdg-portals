#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
#
# Regenerates doc_classes/*.xml from the loaded GDExtension with Godot 4.8.
# Existing descriptions are merged. Classes that this platform does not
# register (MacPowerMonitor on Linux, XdgPortalNative on macOS) are kept.
#
# Needs a built editor library and Godot 4.8 on PATH (or $GODOT).

set -euo pipefail
# Ignore an inherited CDPATH when resolving the repository root.
unset CDPATH

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

GODOT="${GODOT:-godot}"
DOC_DIR="$REPO_ROOT/doc_classes"

if ! command -v "$GODOT" >/dev/null 2>&1 && [[ ! -x "$GODOT" ]]; then
	echo "Godot not found. Set GODOT or put godot on PATH." >&2
	exit 2
fi

mkdir -p "$DOC_DIR"
backup="$(mktemp -d)"
trap 'rm -rf "$backup"' EXIT
cp -a "$DOC_DIR/." "$backup/"

"$GODOT" --headless --path "$REPO_ROOT" --import --quit >/dev/null
"$GODOT" --headless --editor --path "$REPO_ROOT" --doctool "$REPO_ROOT" --gdextension-docs --quit

# --gdextension-docs erases XML for classes that are not registered here.
for kept in "$backup"/*.xml; do
	[[ -f "$kept" ]] || continue
	name="$(basename "$kept")"
	if [[ ! -f "$DOC_DIR/$name" ]]; then
		cp "$kept" "$DOC_DIR/$name"
		echo "Kept $name; this platform did not dump it."
	fi
done

echo "Updated $DOC_DIR. Fill in any new descriptions, then run scripts/check_docs.sh."
