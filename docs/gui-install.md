# Install the InnTRACE desktop GUI

The InnTRACE desktop client is a native Ruby application built with
[Glimmer DSL for LibUI](https://github.com/AndyObtiva/glimmer-dsl-libui) and
[libui-ng](https://github.com/libui-ng/libui-ng). It does **not** use Electron,
Qt, a browser, a web server, or a web view. The collector service itself remains
Linux-only; the GUI can run wherever LibUI has a native build and the collector
database is reachable.

See `docs/gui.md` for the user guide. Installation is optional: running
`./install.sh` without `--gui`, or `./Install.ps1` without `-Gui`, produces the
same headless installation as before.

## Pinned versions

| Component | Version | Notes |
| --- | --- | --- |
| `third_party/LibUI` | tag `v0.1.2` | commit `5659836fb88abcdbda8788abd40ba1eea9889d40` |
| `libui` gem | `0.1.2` | built from `third_party/LibUI`; includes a pinned native library |
| `glimmer-dsl-libui` | `0.13.1` | pins `libui = 0.1.2` exactly |
| `csv` | `3.3.7` or newer | Ruby 3.4 no longer bundles `csv` by default |

Do not use the main/0.3.x LibUI branch: its native API and gem version do not
match `glimmer-dsl-libui` 0.13.1. `install.sh` and `Install.ps1` verify that
`third_party/LibUI/lib/libui/version.rb` reports `0.1.2` and attempt to check out
the tag if the submodule is on another branch.

The `third_party/LibUI` git entry is recorded in `.gitmodules`:

```sh
git submodule update --init --depth 1 third_party/LibUI
git -C third_party/LibUI fetch --depth 1 origin refs/tags/v0.1.2:refs/tags/v0.1.2
git -C third_party/LibUI checkout --detach v0.1.2
```

## Reproducible local install (Linux and macOS)

```sh
./install.sh --gui --no-browser        # GUI + application, no Lightpanda source
./install.sh --gui                     # also installs the browser source tree
./install.sh --help                    # lists all options
```

`--gui` performs these steps after the normal CMake install:

1. Initializes `third_party/LibUI` if it is missing, and checks out tag
   `v0.1.2` when necessary.
2. Provisions the matching native library in `third_party/LibUI/vendor/`
   from the released `libui-0.1.2` gem (`libui.so`, `libui.dylib`, or
   `libui.dll`). The old v0.1.2 `rake vendor:kojix2:auto` task downloads from
   `nightly.link`, which is currently unavailable; do not depend on it.
3. Builds the local gem with `gem build libui.gemspec` and installs it with
   `gem install --local --user-install`.
4. Installs `glimmer-dsl-libui` 0.13.1 and `csv` for the invoking user.
5. Verifies that `require 'libui'` and `require 'glimmer-dsl-libui'` succeed.

The equivalent manual sequence, useful offline or for diagnosing an installer:

```sh
tmp=$(mktemp -d)
(cd "$tmp" && gem fetch libui -v 0.1.2 && gem unpack libui-0.1.2.gem)
# Copy only the native file for this platform into the local checkout:
cp "$tmp/libui-0.1.2/vendor/libui.so" third_party/LibUI/vendor/   # Linux
# cp .../libui.dylib ...                                          # macOS
# cp .../libui.dll ...                                            # Windows

(cd third_party/LibUI && gem build libui.gemspec --output "$tmp/libui-0.1.2.gem")
gem install --local "$tmp/libui-0.1.2.gem" --user-install --no-document
gem install --user-install --no-document glimmer-dsl-libui -v 0.13.1
gem install --user-install --no-document csv
ruby -e 'require "libui"; require "glimmer-dsl-libui"'
rm -rf "$tmp"
```

To test the local gem without changing the current Ruby environment, use a
temporary gem home:

```sh
GEM_HOME=/tmp/inntrace-gems GEM_PATH=/tmp/inntrace-gems:$(ruby -e 'print Gem.path.join(":")') \
  gem install --local /tmp/libui-0.1.2.gem --no-document
```

Gems are installed with `--user-install` by default, are non-interactive, and
do not require root. If the environment sets `INNTRACE_GUI_GLIMMER_VERSION`, that
version is used instead of the pinned 0.13.1 release.

## Windows

```powershell
.\Install.ps1 -Gui
.\Install.ps1 -Gui -NoBrowser -NoTex82
```

`-Gui` installs the same pinned LibUI 0.1.2 gem from `third_party/LibUI` and
`glimmer-dsl-libui` 0.13.1 through RubyGems. The local v0.1.2 gem includes
`vendor/libui.dll` for Windows; the Visual C++ Redistributable may be required
on older systems. `-Gui` cannot be combined with `-NoApp`.

Native Windows limitations are unchanged: the InnTRACE collector and managed
service need Linux, `/dev/shm`, `fork`, and `prctl`. Windows can run the desktop
GUI against a reachable database, but it cannot host the collector service. Use
WSL, a Linux VM, or a deployed Linux collector when collection is required.

## Headless behavior

- `lib/gui.rb` and every CLI command must work without Glimmer, LibUI, a display,
  or a window manager. GUI gems are loaded lazily only by `inntrace gui`.
- `InnTRACE::GUI.available?` returns `false` instead of raising when the gems or
  native library are unavailable.
- `./install.sh` without `--gui` does not initialize LibUI or install any GUI
  gems. Headless deployments, Docker images, and service installs remain
  unchanged.
- `inntrace gui` on a headless host prints an actionable dependency message and
  exits 1; it does not print a Ruby stack trace for the ordinary missing-gem
  case.

## Installed paths and the launcher

A normal local install places:

| Path | Contents |
| --- | --- |
| `<prefix>/bin/inntrace` | launcher generated by CMake; runs the installed application with the host Ruby |
| `<prefix>/share/inntrace/lib/gui.rb`, `lib/gui/` | GUI entry point and view sources (when `INNTRACE_INSTALL_GUI=ON`) |
| `<prefix>/share/inntrace/bin/data/` | Bundled TeX82 format, Computer Modern metrics, and plain-TeX inputs for offline report export |
| `<prefix>/share/inntrace/docs/gui.md` | GUI user guide |
| `<prefix>/share/inntrace/docs/gui-install.md` | this document |

The launcher uses the invoking Ruby's normal `GEM_PATH`, which normally includes
the user gem directory. Confirm with:

```sh
gem env user_gemhome
ruby -e 'puts Gem.path'
```

If the user gem directory is not on `GEM_PATH` (some distro Ruby builds), add it
before running the launcher:

```sh
export GEM_PATH="$(gem env user_gemhome):${GEM_PATH:-$(gem env gempath)}"
```

No environment variable is required when RubyGems already resolves the gems.
The launcher deliberately contains no private gem path, so re-running the
installer after moving the prefix remains the supported relocation method.

## CMake option

```sh
cmake -S . -B build -DINNTRACE_INSTALL_GUI=ON -DCMAKE_INSTALL_PREFIX="$HOME/.local"
cmake --build build --parallel
cmake --install build
```

`INNTRACE_INSTALL_GUI` defaults to `OFF`. When `ON` it installs `lib/gui.rb` and
`lib/gui/` into the application tree and verifies that `third_party/LibUI` is
the `v0.1.2` tag. The Ruby gem installation is performed by `install.sh --gui`
or `Install.ps1 -Gui`; a direct `cmake --install` only copies the GUI sources.
Do not combine `INNTRACE_INSTALL_GUI=ON` with
`INNTRACE_INSTALL_APPLICATION=OFF`.

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| `third_party/LibUI must be tag v0.1.2` | `git -C third_party/LibUI checkout --detach v0.1.2` |
| `cannot load such file -- libui` | Re-run `./install.sh --gui`; check `gem list libui`; verify `vendor/libui.so` exists in the local checkout |
| `libui` loads but the window does not open | Check `DISPLAY`/Wayland socket, X11/Wayland runtime libraries, and `InnTRACE::GUI.available?` |
| `glimmer-dsl-libui` cannot activate `libui` | Confirm `libui` is exactly 0.1.2; remove any stray 0.3.x installation |
| `cannot load such file -- csv` | `gem install --user-install csv` (required by some Ruby 3.4 installations) |
| Nightly download 404 | Do not run the v0.1.2 `vendor:auto` task; use the `gem fetch libui -v 0.1.2` fallback documented above |
| Gems installed but launcher cannot find them | Add `$(gem env user_gemhome)` to `GEM_PATH` as shown above |
| Linux ARM64 or Apple silicon fails to load the native library | The released 0.1.2 gem ships x86_64 libraries; build libui-ng locally and point `LIBUIDIR` at the directory containing `libui.so`/`libui.dylib` |

## Security and permissions

- Configuration writes are validated with the existing
  `ruby inntrace.rb validate` / `competitors-validate` commands before replacing
  a file. Invalid JSON/TOML is never written.
- Writes use a temporary file in the same directory, `fsync`, and `File.rename`;
  existing file modes are preserved and new files default to `0600`. Symlinks
  and multiply-linked files are refused.
- Timestamped backups go to `$XDG_STATE_HOME/inntrace/backups` (default
  `~/.local/state/inntrace/backups`), not into the repository.
- Credential-shaped keys (token, key, secret, password, auth, credential) are
  masked in the GUI and are not written from environment values. Use
  environment variables or `api_key_file` for secrets.
- `INNTRACE_*` environment variables take precedence over TOML and JSON values;
  the GUI displays precedence warnings and never copies environment values into
  configuration files.
- GUI gems are installed for the invoking user with `--user-install`; installer
  steps are non-interactive and do not require Electron, Qt, or a browser.
