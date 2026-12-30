# Contributing

Thanks for considering a contribution to `godot-xdg-portals`.

## Before you start

For anything larger than a bug fix, open an issue first. The API is deliberately
small — see [`docs/roadmap.md`](docs/roadmap.md) for what is planned and what is
explicitly out of scope. A patch that adds a general D-Bus bridge, or a portal
interface listed as out of scope, will be declined however good the code is.

## Developer Certificate of Origin

Contributions are accepted under the [DCO](DCO.txt), not a CLA. Sign off every
commit:

```bash
git commit -s
```

which appends `Signed-off-by: Your Name <you@example.com>`. By signing off you
certify the DCO's terms. Commits without a sign-off cannot be merged.

## Setting up

```bash
git clone https://github.com/KevinTCoughlin/godot-xdg-portals.git
cd godot-xdg-portals

# Debian/Ubuntu; adjust for your distribution.
sudo apt-get install build-essential cmake pkg-config libglib2.0-dev dbus

./scripts/build.sh --target editor        # for running from the Godot editor
./scripts/build.sh --target template_release
```

Open the repository root as a Godot 4.4+ project: it is both the demo project and
the test bed.

For Zed, VS Code and an optional per-clone Delta pager setup, see
[`docs/development-editors.md`](docs/development-editors.md).

## Before you open a pull request

Run all of it. CI runs the same things, and a red CI costs a review round.

```bash
./scripts/check.sh check                  # all of the below, in order
```

which is:

```bash
./scripts/build.sh --target editor --werror
./scripts/check.sh lint                   # formatting, linters, REUSE
./scripts/check_docs.sh                   # doc_classes matches Godot 4.8 doctool
./scripts/run_tests.sh                    # mock-backed suite, no bus needed
./scripts/run_native_smoke.sh             # native backend vs. the fake portal
```

If you change a bound method or signal, regenerate the class reference with
Godot 4.8 and fill in the new descriptions:

```bash
./scripts/generate_docs.sh
```

That wraps `godot --headless --editor --path . --doctool . --gdextension-docs`
and keeps `MacPowerMonitor.xml` when you generate on Linux.


If you touched `src/`, also run the smoke test under the sanitizers, as CI does
(see [`docs/native-testing.md`](docs/native-testing.md)):

```bash
./scripts/build.sh --target editor --sanitize
./scripts/run_native_smoke.sh --sanitize
./scripts/build.sh --target editor        # restore the normal library
```

## Formatting and static analysis

`scripts/check.sh` runs every tool through `uvx` at a version pinned in the
script, so local results match CI exactly. The only prerequisite is
[uv](https://docs.astral.sh/uv/).

| Command | What it does |
| --- | --- |
| `scripts/check.sh format` | Rewrites C/C++ with clang-format and GDScript with gdformat. |
| `scripts/check.sh lint` | Checks formatting (clang-format, gdformat), then runs gdlint, `bash -n`, shellcheck, `reuse lint` and clang-tidy. |
| `scripts/check.sh check` | Builds the editor target with `-Werror`, lints, and runs both test suites. |

Single steps are also available: `clang-format`, `clang-tidy`, `gdscript`,
`shell` and `reuse`.

- **clang-format** follows `.clang-format`, which encodes the Godot engine's
  layout. `mac_power_monitor.mm` is not formatted.
- **clang-tidy** reads `.clang-tidy` and needs the
  `build-editor/compile_commands.json` that `scripts/build.sh --target editor`
  exports. It is Linux-only. Each disabled check is listed in `.clang-tidy`
  with its reason; fix a finding, or add a `NOLINT(check)` with a reason at
  the one site, rather than disabling a check.
- **Compiler warnings**: the extension builds with `-Wall -Wextra -Wpedantic`
  plus `-Wshadow`, `-Wconversion`, `-Wold-style-cast` and others (see
  `CMakeLists.txt`). `--werror` (CMake `XDG_PORTALS_WERROR`) makes them errors.
  It defaults to off so a newer compiler cannot break a source build; CI
  turns it on.
- **gdlint** reads `gdlintrc`; its deviations from the gdtoolkit defaults are
  explained there.
- **shellcheck** covers `scripts/*.sh`.

The commits that first applied clang-format and gdformat are listed in
`.git-blame-ignore-revs`. To have `git blame` skip them locally:

```bash
git config blame.ignoreRevsFile .git-blame-ignore-revs
```

If your change touches the native backend and you have a graphical Linux
session, also work through the relevant rows of the desktop checklist in
[`docs/native-testing.md`](docs/native-testing.md), and say in the pull request
which rows you ran and on which desktop. **Do not claim a desktop check passed if
you did not run it** — "not tested on hardware" is a perfectly good pull request
note, and a false one is worse than none.

## Godot versions in CI

4.8-stable is the production engine. 4.4.1 stays in the required lane because
the native library is built against that godot-cpp tag and must still load
there. 4.7.2, the previous production engine, is required on the same jobs: the
mock suite, the native smoke test and the sanitizer smoke. Godot 4.9-dev1 is a
separate workflow, **Godot 4.9 trial**. Start it from the Actions tab. It does
not run on a pull request. A failure in that workflow does not fail the
required checks, and it is not a promise of 4.9 support. The trial also opens
the headless editor, reloads the GDExtension, and quits, which is the
early-init path from godotengine/godot#125122.

## House rules

- **Honest returns.** Unknown state is `null` or `-1`; a failed operation is
  `false` or an empty handle. Never report an unavailable operation as
  successful, and never substitute a plausible guess for an unknown value.
- **Keep the API small, typed and mockable.** Every new facade method needs
  a `DesktopServicesBackend` method, a mock implementation, and tests. Anything
  reachable from game code must be exercisable without a bus.
- **No new capability without a version gate.** Optional portal members are
  adopted behind an interface-version check, as `SchemeSupported` is gated on
  `OpenURI` version 5.
- **No shelling out.** GLib/GIO only. No `dbus-send`, `gdbus`, `busctl`, or
  desktop-specific command-line helpers.
- **Bounded blocking.** Only non-interactive calls may be synchronous, and they
  must carry a timeout. Anything that can show UI returns a request handle.
- **Threading.** Read the threading section of
  [`docs/architecture.md`](docs/architecture.md) before touching `src/`. GLib
  calls that capture the thread-default context must go through
  `run_on_worker()`; getting this wrong fails silently rather than loudly.
- **No stubs, no unexplained TODOs.** If something is deliberately unimplemented,
  say so in `docs/roadmap.md` with the reason.
- **No build artefacts in commits.** No `.godot/`, no `build*/`, no `.so`.

## Style

- **GDScript**: tabs, static types everywhere, `##` doc comments on public
  members, `_leading_underscore` for private members.
- **C++**: C++17, tabs, `p_` prefix on parameters and `r_` on out-parameters
  (Godot's convention), 4-space-equivalent indentation. Comments explain *why*,
  not *what*.
- **Licensing**: every new file needs an SPDX header — a copyright line and an
  MIT license identifier, matching the headers in existing files — or an entry
  in `REUSE.toml` if the format cannot carry comments. `reuse lint` must pass.

## Reporting bugs

Use the issue templates. For a native-backend bug, include your distribution,
desktop environment, `xdg-desktop-portal --version`, whether you are in a
Flatpak, and the output of the failing run with `XDG_PORTALS_DEBUG=1` set.

## Security

Do not open a public issue for a security problem — see
[`SECURITY.md`](SECURITY.md).
