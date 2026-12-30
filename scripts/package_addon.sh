#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
#
# Build a distributable zip of the addon.
#
#   scripts/package_addon.sh --layout asset-store --output dist
#   scripts/package_addon.sh --layout linux --arch x86_64 --output dist
#   scripts/package_addon.sh --self-test
#   scripts/package_addon.sh --check-export
#
# asset-store is the Godot Asset Library layout: the zip root is addons/, and
# the licence, readme, changelog and third-party notices sit inside the plugin
# folder. Every library named by xdg_portals.gdextension must already be in
# addons/xdg_portals/bin/.
#
# linux is one architecture, with the docs at the archive root. Same
# requirement for that architecture's three libraries.
#
# --revision TEXT is appended to the version in the filename
# (godot-xdg-portals-0.2.1-g<sha>-asset-store.zip). Release tags omit it.
# The version in the filename defaults to plugin.cfg. --version overrides it.
#
# The zip bytes depend only on the file contents and SOURCE_DATE_EPOCH
# (the commit time, unless you set it). Timestamps outside the ZIP range are
# clamped. Native libraries are not bit-identical across compilers; given the
# same inputs, the archive is.

set -euo pipefail

# Resolve relative paths from the working directory, not the caller's search path.
unset CDPATH
# Ignore Info-ZIP defaults from the caller when inspecting written archives.
unset UNZIP UNZIPOPT ZIPINFO ZIPINFOOPT
# Keep trailing newlines in the checkout path through command substitution.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && printf '%s/' "$PWD")"
REPO_ROOT="${REPO_ROOT%/}"
export TZ=UTC

usage() {
	sed -n '5,28p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

plugin_version() {
	local version
	version="$(awk '
		/^[[:space:]]*\[/ {
			plugin = /^[[:space:]]*\[plugin\][[:space:]]*(;.*)?$/
			next
		}
		plugin && /^[[:space:]]*version[[:space:]]*=[[:space:]]*"[0-9][0-9.]*"[[:space:]]*(;.*)?$/ {
			split($0, parts, /"/)
			print parts[2]
		}
	' "$REPO_ROOT/addons/xdg_portals/plugin.cfg")"
	if [[ -z "$version" ]]; then
		echo "Could not read version= from addons/xdg_portals/plugin.cfg." >&2
		exit 1
	fi
	printf '%s\n' "$version"
}

# Print res:// library paths, one per line, unique.
gdextension_libraries() {
	awk '
		/^[[:space:]]*(;.*)?$/ { next }
		/^[[:space:]]*\[/ {
			libraries = /^[[:space:]]*\[libraries\][[:space:]]*(;.*)?$/
			next
		}
		libraries {
			if ($0 !~ /^[[:space:]]*[^;=[:space:]]+[[:space:]]*=[[:space:]]*"res:\/\/addons\/xdg_portals\/[^"]+"[[:space:]]*(;.*)?$/) {
				invalid = 1
				exit 1
			}
			split($0, parts, /"/)
			path = parts[2]
			if (path ~ /(^|\/)\.\.(\/|$)/ || path ~ /\/$/) {
				invalid = 1
				exit 1
			}
			print path
			count++
		}
		END {
			if (invalid || count == 0) {
				exit 1
			}
		}
	' "$REPO_ROOT/addons/xdg_portals/xdg_portals.gdextension" | sort -u
}

write_deterministic_zip() {
	local root="$1"
	local destination="$2"
	local epoch="$3"
	python3 - "$root" "$destination" "$epoch" <<'PY'
import calendar
import sys
import time
import zipfile
from pathlib import Path

root = Path(sys.argv[1])
destination = Path(sys.argv[2])
epoch = int(sys.argv[3])
# ZIP stores DOS timestamps: 1980–2107, in two-second increments.
earliest = calendar.timegm((1980, 1, 1, 0, 0, 0))
latest = calendar.timegm((2107, 12, 31, 23, 59, 58))
stamp = time.gmtime(max(earliest, min(epoch, latest)))[:6]
files = []
for path in root.rglob("*"):
    if path.is_symlink():
        raise SystemExit(f"Refusing to package symlink: {path.relative_to(root).as_posix()}")
    if not path.is_file():
        continue
    rel = path.relative_to(root).as_posix()
    files.append((rel, path))
files.sort()
destination.parent.mkdir(parents=True, exist_ok=True)
with zipfile.ZipFile(destination, "w") as archive:
    for rel, path in files:
        info = zipfile.ZipInfo(filename=rel, date_time=stamp)
        mode = 0o755 if rel.endswith((".so", ".dylib")) else 0o644
        info.external_attr = (mode & 0xFFFF) << 16
        info.create_system = 3
        info.compress_type = zipfile.ZIP_DEFLATED
        archive.writestr(info, path.read_bytes(), compresslevel=9)
PY
}

copy_docs_into_plugin() {
	local plugin_dir="$1"
	cp "$REPO_ROOT/README.md" "$plugin_dir/README.md"
	cp "$REPO_ROOT/LICENSE" "$plugin_dir/LICENSE"
	cp "$REPO_ROOT/CHANGELOG.md" "$plugin_dir/CHANGELOG.md"
	cp "$REPO_ROOT/THIRD_PARTY_NOTICES.md" "$plugin_dir/THIRD_PARTY_NOTICES.md"
}

# Drop editor noise. Keep bin/.gdignore: Godot must not import the libraries.
strip_hidden() {
	local root="$1"
	# -prune so a removed directory is not visited again.
	find "$root" -mindepth 1 -name '.*' ! -name '.gdignore' -prune -exec rm -rf {} +
}

require_file() {
	local path="$1"
	if [[ ! -f "$path" ]]; then
		echo "Missing ${path}" >&2
		exit 1
	fi
}

package_asset_store() {
	local output_dir="$1"
	local version="$2"
	local revision="$3"
	local epoch="$4"
	local name="godot-xdg-portals-${version}"
	local stage plugin rel dest libraries
	if ! libraries="$(gdextension_libraries)"; then
		echo "Could not read native library paths from addons/xdg_portals/xdg_portals.gdextension." >&2
		exit 1
	fi
	if [[ -n "$revision" ]]; then
		name="${name}-${revision}"
	fi
	name="${name}-asset-store"
	stage="$(mktemp -d)"
	_CLEANUP_TMPDIR="$stage"
	trap 'rm -rf "${_CLEANUP_TMPDIR:-}"' EXIT
	mkdir -p "${stage}/addons"
	cp -a "$REPO_ROOT/addons/xdg_portals" "${stage}/addons/"
	plugin="${stage}/addons/xdg_portals"
	copy_docs_into_plugin "$plugin"
	strip_hidden "$stage"
	while IFS= read -r rel; do
		require_file "${stage}/${rel#res://}"
	done <<<"$libraries"
	require_file "${plugin}/plugin.cfg"
	require_file "${plugin}/LICENSE"
	require_file "${plugin}/README.md"
	dest="${output_dir}/${name}.zip"
	mkdir -p "$output_dir"
	write_deterministic_zip "$stage" "$dest" "$epoch"
	rm -rf "$stage"
	_CLEANUP_TMPDIR=""
	trap - EXIT
	(
		cd "$output_dir"
		sha256sum "${name}.zip" > "${name}.zip.sha256"
	)
	unzip -l "$dest"
	echo "Wrote ${dest}"
}

package_linux() {
	local output_dir="$1"
	local version="$2"
	local revision="$3"
	local arch="$4"
	local epoch="$5"
	local name="godot-xdg-portals-${version}"
	local stage root plugin bin dest other
	if [[ -n "$revision" ]]; then
		name="${name}-${revision}"
	fi
	name="${name}-linux-${arch}"
	stage="$(mktemp -d)"
	_CLEANUP_TMPDIR="$stage"
	trap 'rm -rf "${_CLEANUP_TMPDIR:-}"' EXIT
	root="${stage}/${name}"
	mkdir -p "${root}/addons"
	cp -a "$REPO_ROOT/addons/xdg_portals" "${root}/addons/"
	plugin="${root}/addons/xdg_portals"
	bin="${plugin}/bin"
	cp "$REPO_ROOT/README.md" "$REPO_ROOT/LICENSE" \
		"$REPO_ROOT/THIRD_PARTY_NOTICES.md" "$REPO_ROOT/CHANGELOG.md" "$root/"
	if [[ "$arch" == "x86_64" ]]; then
		other="arm64"
	else
		other="x86_64"
	fi
	find "$bin" -type f \( -name '*.dylib' -o -name "*.${other}.so" \) -delete
	require_file "${bin}/libxdg_portals.linux.template_release.${arch}.so"
	require_file "${bin}/libxdg_portals.linux.template_debug.${arch}.so"
	require_file "${bin}/libxdg_portals.linux.editor.${arch}.so"
	require_file "${plugin}/plugin.cfg"
	require_file "${plugin}/xdg_portals.gdextension"
	require_file "${plugin}/desktop_services.gd"
	require_file "${root}/LICENSE"
	strip_hidden "$stage"
	dest="${output_dir}/${name}.zip"
	mkdir -p "$output_dir"
	write_deterministic_zip "$stage" "$dest" "$epoch"
	rm -rf "$stage"
	_CLEANUP_TMPDIR=""
	trap - EXIT
	(
		cd "$output_dir"
		sha256sum "${name}.zip" > "${name}.zip.sha256"
	)
	unzip -l "$dest"
	echo "Wrote ${dest}"
}

self_test() {
	local work first second third epoch option trailing output status fixture addon library manifest variant err_output pair
	local -a args
	for option in --layout --output --arch --version --revision; do
		for trailing in '' --help -h; do
			args=("$option")
			if [[ -n "$trailing" ]]; then
				args+=("$trailing")
			fi
			status=0
			output="$(bash "${BASH_SOURCE[0]}" "${args[@]}" 2>&1)" || status=$?
			if [[ "$status" != 2 || "$output" != "$option requires a value." ]]; then
				printf 'Expected a missing-value error for %s (got exit %s, output: %s)\n' \
					"${args[*]}" "$status" "$output" >&2
				exit 1
			fi
		done
	done
	work="$(mktemp -d)"
	_CLEANUP_TMPDIR="$work"
	trap 'rm -rf "${_CLEANUP_TMPDIR:-}"' EXIT
	# Exercise packaging from a checkout whose directory name ends in a newline.
	fixture="${work}/fixture"$'\n'
	addon="${fixture}/addons/xdg_portals"
	mkdir -p "${fixture}/scripts" "${addon}/bin" "${work}/elsewhere/dist"
	cp "${BASH_SOURCE[0]}" "${fixture}/scripts/package_addon.sh"
	cp "$REPO_ROOT/"{README.md,LICENSE,CHANGELOG.md,THIRD_PARTY_NOTICES.md} "$fixture/"
	cp "$REPO_ROOT/addons/xdg_portals/"xdg_portals.gdextension "$addon/"
	# Only [plugin] supplies the addon version, even when another section has a version key.
	# Keep coverage for whitespace and trailing semicolon comments in plugin.cfg.
	printf '[metadata]\nversion="9.8.7"\n[plugin]\nversion = "1.2.3" ; fixture version\n[compatibility]\nversion="4.5.6"\n' > "${addon}/plugin.cfg"
	while IFS= read -r library; do
		touch "${fixture}/${library#res://}"
	done < <(gdextension_libraries)
	# An inherited CDPATH must not redirect a relative --output argument.
	if ! (
		cd "$fixture" &&
			CDPATH="${work}/elsewhere" SOURCE_DATE_EPOCH=1700000000 \
				bash scripts/package_addon.sh --layout asset-store --output dist >/dev/null &&
			cd dist && sha256sum --check godot-xdg-portals-1.2.3-asset-store.zip.sha256
	); then
		echo "Expected a package in the relative output directory using the plugin.cfg version." >&2
		exit 1
	fi
	# Ignore Info-ZIP defaults from the caller when listing the finished archive.
	for pair in UNZIP=-Z UNZIPOPT=-Z ZIPINFO=-q ZIPINFOOPT=-q; do
		if ! (
			cd "$fixture" &&
				env "$pair" SOURCE_DATE_EPOCH=1700000000 \
					bash scripts/package_addon.sh --layout asset-store --output "${work}/unzip-${pair%%=*}" >/dev/null
		); then
			echo "Packaging failed when ${pair%%=*} was set." >&2
			exit 1
		fi
	done
	# An explicit empty override must not fall back to plugin.cfg.
	output="${work}/empty-version"
	status=0
	err_output="$(SOURCE_DATE_EPOCH=1700000000 bash "${fixture}/scripts/package_addon.sh" \
		--layout asset-store --version '' --output "$output" 2>&1)" || status=$?
	if [[ "$status" != 2 || "$err_output" != "Version '' is not MAJOR.MINOR.PATCH." || -e "$output" ]]; then
		printf 'Expected an empty version override to fail without writing output (got exit %s, output: %s)\n' \
			"$status" "$err_output" >&2
		exit 1
	fi
	# Reject a missing or unsupported Linux architecture before creating output.
	output="${work}/invalid-arch"
	for variant in missing riscv64; do
		args=(--layout linux --output "$output")
		if [[ "$variant" != missing ]]; then
			args+=(--arch "$variant")
		fi
		status=0
		err_output="$(SOURCE_DATE_EPOCH=1700000000 bash "${fixture}/scripts/package_addon.sh" \
			"${args[@]}" 2>&1)" || status=$?
		if [[ "$status" != 2 || "$err_output" != '--arch must be x86_64 or arm64 for the linux layout.' || -e "$output" ]]; then
			printf 'Expected %s Linux architecture to fail before creating output (got exit %s, output: %s)\n' \
				"$variant" "$status" "$err_output" >&2
			exit 1
		fi
	done
	# A relative output named '-' is a directory, not Bash's previous-directory shortcut.
	if ! (
		cd "$fixture" &&
			OLDPWD="${work}/elsewhere" SOURCE_DATE_EPOCH=1700000000 \
				bash scripts/package_addon.sh --layout asset-store --version 2.3.4 --output - >/dev/null &&
			cd ./- && sha256sum --check godot-xdg-portals-2.3.4-asset-store.zip.sha256
	); then
		echo "A relative --output named '-' must be treated as a directory." >&2
		exit 1
	fi
	# Command substitution must preserve a trailing newline in the output path.
	output="${work}/dist"$'\n'
	if ! (
		SOURCE_DATE_EPOCH=1700000000 bash "${fixture}/scripts/package_addon.sh" \
			--layout asset-store --output "$output" >/dev/null &&
			cd "$output" && sha256sum --check godot-xdg-portals-1.2.3-asset-store.zip.sha256
	); then
		echo "Expected the package in the directory ending in a newline." >&2
		exit 1
	fi
	# Resolve '..' after a symlink the same way mkdir and other filesystem operations do.
	mkdir -p "${work}/elsewhere/child" "${fixture}/through-link"
	ln -s "${work}/elsewhere/child" "${fixture}/output-link"
	if ! (
		cd "$fixture" &&
			SOURCE_DATE_EPOCH=1700000000 bash scripts/package_addon.sh \
				--layout asset-store --output output-link/../through-link >/dev/null &&
			cd -P output-link/../through-link &&
			sha256sum --check godot-xdg-portals-1.2.3-asset-store.zip.sha256
	) || [[ -e "${fixture}/through-link/godot-xdg-portals-1.2.3-asset-store.zip" ]]; then
		echo "Expected the package only in the physical parent of the output symlink target." >&2
		exit 1
	fi
	# An Asset Store archive needs a manifest that lists native libraries.
	manifest="${addon}/xdg_portals.gdextension"
	rm "$manifest"
	for variant in missing empty commented wrong_section outside_path traversal; do
		if [[ "$variant" == traversal ]]; then
			printf '[libraries]\nlinux.editor.x86_64 = "res://addons/xdg_portals/bin/../plugin.cfg"\n' > "$manifest"
		fi
		if [[ "$variant" == outside_path ]]; then
			printf '[libraries]\nlinux.editor.x86_64 = "res://addons/xdg_portals/bin/libxdg_portals.linux.editor.x86_64.so"\nmacos.extra = "res://outside/libxdg_portals.dylib"\n' > "$manifest"
		fi
		if [[ "$variant" == wrong_section ]]; then
			sed 's/^\[libraries\]$/[other]/' "$REPO_ROOT/addons/xdg_portals/xdg_portals.gdextension" > "$manifest"
		fi
		if [[ "$variant" == commented ]]; then
			sed '/res:\/\//s/^/; /' "$REPO_ROOT/addons/xdg_portals/xdg_portals.gdextension" > "$manifest"
		fi
		if [[ "$variant" == empty ]]; then
			printf '[configuration]\n' > "$manifest"
		fi
		output="${work}/invalid-${variant}"
		status=0
		err_output="$(SOURCE_DATE_EPOCH=1700000000 bash "${fixture}/scripts/package_addon.sh" \
			--layout asset-store --version 1.2.3 --output "$output" 2>&1)" || status=$?
		if [[ "$status" -eq 0 ]]; then
			echo "Asset Store packaging unexpectedly succeeded with a ${variant} library manifest." >&2
			exit 1
		fi
		if [[ "$err_output" != *"Could not read native library paths from addons/xdg_portals/xdg_portals.gdextension."* ]]; then
			printf 'Expected a manifest error for %s (got: %s)\n' "$variant" "$err_output" >&2
			exit 1
		fi
		if [[ -e "${output}/godot-xdg-portals-1.2.3-asset-store.zip" ]]; then
			echo "Asset Store packaging wrote an archive with a ${variant} library manifest." >&2
			exit 1
		fi
	done
	# Packaging must refuse symlinks rather than dereferencing files outside the addon tree.
	cp "$REPO_ROOT/addons/xdg_portals/xdg_portals.gdextension" "$manifest"
	ln -s "${work}/elsewhere/dist" "${addon}/bin/outside-dir-link"
	output="${work}/symlink-dir"
	status=0
	err_output="$(SOURCE_DATE_EPOCH=1700000000 bash "${fixture}/scripts/package_addon.sh" \
		--layout asset-store --version 1.2.3 --output "$output" 2>&1)" || status=$?
	rm "${addon}/bin/outside-dir-link"
	if [[ "$status" -eq 0 || "$err_output" != *"Refusing to package symlink:"* || -e "${output}/godot-xdg-portals-1.2.3-asset-store.zip" ]]; then
		printf 'Expected directory symlink packaging to fail without writing output (got exit %s, output: %s)\n' \
			"$status" "$err_output" >&2
		exit 1
	fi
	printf 'secret\n' > "${work}/outside-secret.txt"
	ln -s "${work}/outside-secret.txt" "${addon}/bin/outside-file-link.so"
	output="${work}/symlink-file"
	status=0
	err_output="$(SOURCE_DATE_EPOCH=1700000000 bash "${fixture}/scripts/package_addon.sh" \
		--layout asset-store --version 1.2.3 --output "$output" 2>&1)" || status=$?
	rm "${addon}/bin/outside-file-link.so"
	if [[ "$status" -eq 0 || "$err_output" != *"Refusing to package symlink:"* || -e "${output}/godot-xdg-portals-1.2.3-asset-store.zip" ]]; then
		printf 'Expected file symlink packaging to fail without writing output (got exit %s, output: %s)\n' \
			"$status" "$err_output" >&2
		exit 1
	fi
	mkdir -p "${work}/tree/bin" "${work}/out"
	printf 'hello\n' > "${work}/tree/bin/readme.txt"
	printf 'ignore\n' > "${work}/tree/bin/.gdignore"
	printf 'elf\n' > "${work}/tree/bin/libxdg_portals.linux.editor.x86_64.so"
	epoch=1700000000
	first="${work}/out/one.zip"
	second="${work}/out/two.zip"
	third="${work}/out/three.zip"
	write_deterministic_zip "${work}/tree" "$first" "$epoch"
	write_deterministic_zip "${work}/tree" "$second" "$epoch"
	cmp "$first" "$second"
	# DOS timestamps inside zip use a 2-second resolution.
	write_deterministic_zip "${work}/tree" "$third" "$((epoch + 2))"
	if cmp -s "$first" "$third"; then
		echo "A different SOURCE_DATE_EPOCH produced the same zip." >&2
		exit 1
	fi
	write_deterministic_zip "${work}/tree" "$second" 0
	write_deterministic_zip "${work}/tree" "$third" 4354819200 # 2108-01-01 UTC
	python3 - "$first" "$second" "$third" <<'PY'
import sys
import zipfile

stamps = [(2023, 11, 14, 22, 13, 20), (1980, 1, 1, 0, 0, 0), (2107, 12, 31, 23, 59, 58)]
for path, stamp in zip(sys.argv[1:], stamps):
    with zipfile.ZipFile(path) as archive:
        if set(archive.namelist()) != {
            "bin/.gdignore",
            "bin/readme.txt",
            "bin/libxdg_portals.linux.editor.x86_64.so",
        }:
            raise SystemExit(f"unexpected archive entries: {archive.namelist()}")
        for info in archive.infolist():
            if info.date_time != stamp:
                raise SystemExit(f"unexpected timestamp on {info.filename}: {info.date_time}")
            mode = (info.external_attr >> 16) & 0xFFFF
            expected = 0o755 if info.filename.endswith(".so") else 0o644
            if mode != expected:
                raise SystemExit(f"{info.filename} mode is {oct(mode)}")
PY
	rm -rf "$work"
	_CLEANUP_TMPDIR=""
	trap - EXIT
	echo "package_addon self-test ok"
}

check_export() {
	local list path pattern
	list="$(git -C "$REPO_ROOT" archive --format=tar HEAD | tar -t)"
	for path in \
		addons/xdg_portals/plugin.cfg \
		addons/xdg_portals/plugin.gd \
		addons/xdg_portals/desktop_services.gd \
		addons/xdg_portals/LICENSE \
		addons/xdg_portals/README.md \
		addons/xdg_portals/icon.svg \
		addons/xdg_portals/bin/.gdignore; do
		if ! grep -qx "$path" <<<"$list"; then
			echo "git archive is missing ${path}" >&2
			exit 1
		fi
	done
	for pattern in \
		'^src/' '^tests/' '^demo/' '^docs/' '^scripts/' '^\.github/' \
		'^project.godot$' '^CMakeLists.txt$' '^README.md$'; do
		if grep -Eq "$pattern" <<<"$list"; then
			echo "git archive should not contain a path matching ${pattern}" >&2
			exit 1
		fi
	done
	echo "git archive export-ignore ok"
}

layout=""
output_dir=""
arch=""
version=""
version_override=false
revision=""

while [[ $# -gt 0 ]]; do
	case "$1" in
		--layout | --output | --arch | --version | --revision)
			if [[ $# -lt 2 || "$2" == --* || "$2" == -h ]]; then
				printf '%s requires a value.\n' "$1" >&2
				exit 2
			fi
			case "$1" in
				--layout) layout="$2" ;;
				--output) output_dir="$2" ;;
				--arch) arch="$2" ;;
				--version) version="$2"; version_override=true ;;
				--revision) revision="$2" ;;
			esac
			shift 2
			;;
		--self-test)
			self_test
			exit 0
			;;
		--check-export)
			check_export
			exit 0
			;;
		-h | --help | help)
			usage
			exit 0
			;;
		*)
			echo "Unknown argument: $1" >&2
			usage >&2
			exit 2
			;;
	esac
done

if [[ "$layout" != "asset-store" && "$layout" != "linux" ]]; then
	echo "--layout must be asset-store or linux." >&2
	exit 2
fi
if [[ -z "$output_dir" ]]; then
	echo "--output is required." >&2
	exit 2
fi
if [[ "$layout" == linux && "$arch" != x86_64 && "$arch" != arm64 ]]; then
	echo "--arch must be x86_64 or arm64 for the linux layout." >&2
	exit 2
fi
if [[ "$version_override" == false ]]; then
	version="$(plugin_version)"
fi
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
	echo "Version '${version}' is not MAJOR.MINOR.PATCH." >&2
	exit 2
fi
if [[ -n "$revision" && ! "$revision" =~ ^[A-Za-z0-9._-]+$ ]]; then
	echo "Revision '${revision}' has characters that cannot go in a filename." >&2
	exit 2
fi

if [[ -z "${SOURCE_DATE_EPOCH:-}" ]]; then
	SOURCE_DATE_EPOCH="$(git -C "$REPO_ROOT" log -1 --format=%ct)"
fi
if [[ ! "$SOURCE_DATE_EPOCH" =~ ^[0-9]+$ ]]; then
	echo "SOURCE_DATE_EPOCH must be seconds since the epoch." >&2
	exit 2
fi
export SOURCE_DATE_EPOCH

# Prefix relative paths so neither mkdir nor cd interprets them as options or '-'.
if [[ "$output_dir" != /* ]]; then
	output_dir="./${output_dir}"
fi
# Resolve symlinks like mkdir does, and preserve trailing newlines in the path.
output_dir="$(mkdir -p "$output_dir" && cd -P "$output_dir" && printf '%s/' "$PWD")"
output_dir="${output_dir%/}"

case "$layout" in
	asset-store)
		package_asset_store "$output_dir" "$version" "$revision" "$SOURCE_DATE_EPOCH"
		;;
	linux)
		package_linux "$output_dir" "$version" "$revision" "$arch" "$SOURCE_DATE_EPOCH"
		;;
esac
