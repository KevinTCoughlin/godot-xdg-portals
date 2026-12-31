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
if [[ -n "${CMAKE_CALLED:-}" ]]; then
	touch "$CMAKE_CALLED"
fi
if [[ "$1" == -S && "$2" != "$(pwd)" ]]; then
	printf 'Expected CMake source directory %q, got %q\n' "$(pwd)" "$2" >&2
	exit 1
fi
SH
chmod +x "$fixture/bin/cmake"
(
	cd "$fixture/project"
	CDPATH=. PATH="$fixture/bin:$PATH" bash scripts/build.sh --jobs 2 >/dev/null
)

# Invalid job counts must be rejected before cleaning or configuring a build.
mkdir -p "$fixture/build"
touch "$fixture/build/keep"
(
	cd "$fixture/project"
	for jobs in 0 00 -1 1.5 many; do
		CMAKE_CALLED="$fixture/cmake-called" PATH="$fixture/bin:$PATH" \
			expect_exit_2 '--jobs must be a positive integer.' \
			bash scripts/build.sh --jobs "$jobs" --clean --build-dir "$fixture/build"
		if [[ ! -f "$fixture/build/keep" || -e "$fixture/cmake-called" ]]; then
			echo "build.sh cleaned or configured a build with an invalid job count." >&2
			exit 1
		fi
	done
)

# All other scripts that resolve REPO_ROOT via cd must also ignore CDPATH.
mkdir -p "$fixture/cdpath-trap/scripts"
cat >"$fixture/bin/godot" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
for arg in "$@"; do
	if [[ "$arg" == "--version" ]]; then
		echo "4.8.0.stable"
		exit 0
	fi
done
prev=""
for arg in "$@"; do
	if [[ "$prev" == "--path" ]]; then
		printf '%s\n' "$arg" >"$GODOT_PATH_LOG"
		exit 0
	fi
	prev="$arg"
done
SH
chmod +x "$fixture/bin/godot"
cat >"$fixture/bin/clang++" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod +x "$fixture/bin/clang++"
cat >"$fixture/bin/clang" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod +x "$fixture/bin/clang"
cat >"$fixture/bin/pkg-config" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$PWD" >"$PKG_LOG"
exit 1
SH
chmod +x "$fixture/bin/pkg-config"
cat >"$fixture/bin/dbus-run-session" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod +x "$fixture/bin/dbus-run-session"
cat >"$fixture/bin/cc" <<'SH'
#!/usr/bin/env bash
exit 1
SH
chmod +x "$fixture/bin/cc"
for script in \
	check.sh \
	check_docs.sh \
	generate_docs.sh \
	run_editor_reload.sh \
	run_fuzz.sh \
	run_native_smoke.sh \
	run_tests.sh; do
	cp "$REPO_ROOT/scripts/$script" "$fixture/project/scripts/$script"
	chmod +x "$fixture/project/scripts/$script"
done
mkdir -p "$fixture/project/doc_classes" "$fixture/project/addons/xdg_portals/bin"
printf '[configuration]\nreloadable = false\n' >"$fixture/project/addons/xdg_portals/xdg_portals.gdextension"
touch "$fixture/project/addons/xdg_portals/bin/libxdg_portals.macos.editor.dylib"
touch "$fixture/project/addons/xdg_portals/bin/libxdg_portals.linux.editor.x86_64.so"

assert_clean_repo_path() {
	local label="$1" got="$2" expected="$3"
	if [[ "$got" != "$expected" ]]; then
		printf 'FAIL: %s resolved path %q, expected %q\n' "$label" "$got" "$expected" >&2
		exit 1
	fi
}

export GODOT_PATH_LOG="$fixture/godot-path.log"
export PKG_LOG="$fixture/pkg.log"
cdpath_value=".:$fixture/cdpath-trap"

(
	cd "$fixture/project"
	expected="$(pwd)"
	# run_tests.sh
	: >"$GODOT_PATH_LOG"
	CDPATH="$cdpath_value" GODOT="$fixture/bin/godot" bash scripts/run_tests.sh >/dev/null
	assert_clean_repo_path "run_tests.sh" "$(cat "$GODOT_PATH_LOG")" "$expected"

	# check_docs.sh
	: >"$GODOT_PATH_LOG"
	CDPATH="$cdpath_value" GODOT="$fixture/bin/godot" bash scripts/check_docs.sh >/dev/null 2>&1 || true
	assert_clean_repo_path "check_docs.sh" "$(cat "$GODOT_PATH_LOG")" "$expected"

	# generate_docs.sh
	: >"$GODOT_PATH_LOG"
	CDPATH="$cdpath_value" GODOT="$fixture/bin/godot" bash scripts/generate_docs.sh >/dev/null 2>&1 || true
	assert_clean_repo_path "generate_docs.sh" "$(cat "$GODOT_PATH_LOG")" "$expected"

	# run_editor_reload.sh
	: >"$GODOT_PATH_LOG"
	CDPATH="$cdpath_value" GODOT="$fixture/bin/godot" bash scripts/run_editor_reload.sh >/dev/null 2>&1 || true
	assert_clean_repo_path "run_editor_reload.sh" "$(cat "$GODOT_PATH_LOG")" "$expected"

	# run_native_smoke.sh
	: >"$GODOT_PATH_LOG"
	CDPATH="$cdpath_value" PATH="$fixture/bin:$PATH" GODOT="$fixture/bin/godot" \
		bash scripts/run_native_smoke.sh >/dev/null 2>&1 || true
	if [[ -s "$GODOT_PATH_LOG" ]]; then
		assert_clean_repo_path "run_native_smoke.sh" "$(cat "$GODOT_PATH_LOG")" "$expected"
	fi
	# Also verify directly that REPO_ROOT does not pick up CDPATH stdout or trap dir.
	set +e
	smoke_out="$(CDPATH="$cdpath_value" PATH="$fixture/bin:$PATH" GODOT="$fixture/bin/godot" \
		bash scripts/run_native_smoke.sh --mode default 2>&1)"
	set -e
	if [[ "$smoke_out" == *"$fixture/cdpath-trap"* ]]; then
		printf 'FAIL: run_native_smoke.sh resolved via CDPATH trap: %s\n' "$smoke_out" >&2
		exit 1
	fi
	# Ensure run_native_smoke.sh created workdir and reached fake portal compile (not missing file from doubled path).
	if [[ "$smoke_out" != *"Building the fake portal fixture"* ]]; then
		printf 'FAIL: run_native_smoke.sh failed before compiling fixture: %s\n' "$smoke_out" >&2
		exit 1
	fi

	# run_fuzz.sh
	rm -rf "$fixture/cdpath-trap/build-fuzz" "$expected/build-fuzz"
	set +e
	fuzz_out="$(CDPATH="$cdpath_value" PATH="$fixture/bin:$PATH" bash scripts/run_fuzz.sh --time 1 fuzz_gvariant 2>&1)"
	set -e
	if [[ -d "$fixture/cdpath-trap/build-fuzz" ]]; then
		echo "FAIL: run_fuzz.sh created build-fuzz inside CDPATH trap" >&2
		exit 1
	fi
	if [[ ! -d "$expected/build-fuzz" ]]; then
		printf 'FAIL: run_fuzz.sh did not create build-fuzz in repo root: %s\n' "$fuzz_out" >&2
		exit 1
	fi

	# check.sh
	set +e
	check_out="$(CDPATH="$cdpath_value" bash scripts/check.sh -h 2>&1)"
	check_status=$?
	set -e
	if [[ "$check_status" -ne 0 || "$check_out" == *"$fixture/cdpath-trap"* ]]; then
		printf 'FAIL: check.sh -h failed under CDPATH (status %s): %s\n' "$check_status" "$check_out" >&2
		exit 1
	fi
	# Verify check.sh actually cd's into $expected (not trap dir) for a subcommand.
	printf '%s\n' 'echo "wrong-cwd"' >"$fixture/cdpath-trap/scripts/check_docs.sh"
	set +e
	check_bad="$(CDPATH="$cdpath_value" bash scripts/check.sh gdscript 2>&1)"
	set -e
	if [[ "$check_bad" == *"$fixture/cdpath-trap"* ]]; then
		printf 'FAIL: check.sh resolved via CDPATH trap: %s\n' "$check_bad" >&2
		exit 1
	fi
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

# A job that fails before libFuzzer prints a progress line must still be
# reported, and must not stop the remaining targets.
mkdir -p "$fixture/fuzz/bin" "$fixture/fuzz/project/scripts"
cp "$REPO_ROOT/scripts/run_fuzz.sh" "$fixture/fuzz/project/scripts/"
cat >"$fixture/fuzz/bin/cxx" <<'SH'
#!/usr/bin/env bash
while [[ "$1" != -o ]]; do shift; done
cat >"$2" <<'TARGET'
#!/usr/bin/env bash
for arg in "$@"; do
	[[ "$arg" == -artifact_prefix=* ]] && touch "${arg#*=}crash-fixture"
done
echo "==1== ERROR: fixture failure" >fuzz-0.log
exit 1
TARGET
chmod +x "$2"
SH
cat >"$fixture/fuzz/bin/cc" <<'SH'
#!/usr/bin/env bash
while [[ "$1" != -o ]]; do shift; done
printf '#!/bin/sh\n' >"$2"
chmod +x "$2"
SH
printf '#!/bin/sh\n' >"$fixture/fuzz/bin/pkg-config"
chmod +x "$fixture/fuzz/bin/cxx" "$fixture/fuzz/bin/cc" "$fixture/fuzz/bin/pkg-config"
status=0
fuzz_out="$(CC="$fixture/fuzz/bin/cc" CXX="$fixture/fuzz/bin/cxx" PATH="$fixture/fuzz/bin:$PATH" \
	bash "$fixture/fuzz/project/scripts/run_fuzz.sh" --time 1 2>&1)" || status=$?
for target in fuzz_gvariant fuzz_dbus_message; do
	if [[ "$status" -ne 1 || "$fuzz_out" != *"$target: findings in"* ]]; then
		printf 'run_fuzz.sh did not report the failure of %s (exit %s): %s\n' "$target" "$status" "$fuzz_out" >&2
		exit 1
	fi
done

echo "script arg validation ok"
