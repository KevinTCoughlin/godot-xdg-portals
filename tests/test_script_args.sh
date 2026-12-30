#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
#
# Regression checks for build, fuzz, native smoke, and installer scripts.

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

fixture="$(mktemp -d)"
trap 'rm -rf "${fixture:-}"' EXIT
mkdir -p "$fixture/bin" "$fixture/project/scripts" "$fixture/project/addons/xdg_portals/bin"

# Resolving a relative script path must not capture extra output from CDPATH.
cp "$REPO_ROOT/scripts/build.sh" "$fixture/project/scripts/"
cat >"$fixture/bin/cmake" <<'SH'
#!/usr/bin/env bash
if [[ "$1" == -S && "$2" != "$(pwd)" ]]; then
	printf 'Expected CMake source directory %q, got %q\n' "$(pwd)" "$2" >&2
	exit 1
fi
SH
chmod +x "$fixture/bin/cmake"
(
	cd "$fixture/project"
	CDPATH=. PATH="$fixture/bin:$PATH" bash scripts/build.sh >/dev/null
)

# Reject malformed/traversal release tags before invoking curl.
cat >"$fixture/bin/curl" <<'SH'
#!/usr/bin/env bash
touch "$CURL_MARKER"
exit 99
SH
chmod +x "$fixture/bin/curl"
for bad_tag in "../../evil-rc1" "foo/bar-stable" "4.8-dev1?x=1"; do
	rm -f "$fixture/curl-called"
	CURL_MARKER="$fixture/curl-called" PATH="$fixture/bin:$PATH" \
		expect_exit_2 "Unsupported release tag '$bad_tag'." \
		bash "$REPO_ROOT/scripts/install_godot.sh" "$bad_tag" "$fixture/godot" x86_64
	if [[ -e "$fixture/curl-called" ]]; then
		echo "install_godot.sh invoked curl for invalid tag '$bad_tag'" >&2
		exit 1
	fi
done

# Ignore inherited Info-ZIP defaults when extracting the verified Godot archive.
python3 - "$fixture" <<'PY'
import hashlib
import sys
import zipfile
from pathlib import Path

root = Path(sys.argv[1])
archive = "Godot_v4.8-stable_linux.x86_64"
zip_path = root / f"{archive}.zip"
with zipfile.ZipFile(zip_path, "w") as zf:
    zf.writestr(archive, "#!/bin/sh\necho fake-godot\n")
digest = hashlib.sha512(zip_path.read_bytes()).hexdigest()
(root / "SHA512-SUMS.txt").write_text(f"{digest}  {archive}.zip\n", encoding="ascii")
PY
cat >"$fixture/bin/curl" <<EOF
#!/usr/bin/env bash
set -euo pipefail
out=""
url=""
while [[ \$# -gt 0 ]]; do
	case "\$1" in
		--output | -o) out="\$2"; shift 2 ;;
		*) url="\$1"; shift ;;
	esac
done
case "\$url" in
	*SHA512-SUMS.txt) cp "$fixture/SHA512-SUMS.txt" "\$out" ;;
	*Godot_v4.8-stable_linux.x86_64.zip) cp "$fixture/Godot_v4.8-stable_linux.x86_64.zip" "\$out" ;;
	*) echo "unexpected curl url: \$url" >&2; exit 22 ;;
esac
EOF
chmod +x "$fixture/bin/curl"
for pair in UNZIP=-Z UNZIPOPT=-l; do
	dest="$fixture/godot-${pair%%=*}"
	PATH="$fixture/bin:$PATH" env "$pair" \
		bash "$REPO_ROOT/scripts/install_godot.sh" 4.8 "$dest" x86_64 >/dev/null
	if [[ ! -x "$dest" ]]; then
		echo "install_godot.sh did not install executable when ${pair%%=*} was set" >&2
		exit 1
	fi
done

echo "script arg validation ok"
