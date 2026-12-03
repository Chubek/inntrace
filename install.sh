#!/bin/sh
# Build and install InnTRACE into a local prefix.
#
# This is the developer/local installer.  For a managed Linux deployment with
# SysV init or systemd, use bin/deploy.sh instead.  The collector itself needs
# Linux, /dev/shm mounted as tmpfs, Ruby 3.1+, and the SQLite CLI.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PREFIX=${PREFIX:-${HOME:-/usr/local}/.local}
BUILD_DIR=${BUILD_DIR:-"$ROOT/build"}
BROWSER=1
BUILD_BROWSER=0
FUZZERS=0
APPLICATION=1
TEX82=1
VENV=0

usage() {
    cat <<EOF
Usage: sh install.sh [options]

Options:
  --prefix DIR       Install prefix (default: \$HOME/.local, or PREFIX)
  --build-dir DIR    CMake build directory (default: ./build)
  --no-browser       Do not install third_party/browser
  --build-browser    Build Lightpanda before installing it (needs Zig, Rust,
                     make, curl, and network access for the V8 archive)
  --fuzzers          Build the libFuzzer harnesses (needs Clang and Ruby headers)
  --no-app           Do not install the Ruby/Python application tree
  --no-tex82         Do not build the bundled TeX82 report engine
  --venv             Create share/inntrace/.venv and install requirements-mcp.txt
  -h, --help         Show this help

Environment:
  PREFIX, BUILD_DIR, CC

The install is relocatable only by re-running this script: the generated
<prefix>/bin/inntrace launcher contains the absolute application path.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --prefix)
            [ $# -ge 2 ] || { echo "install.sh: --prefix needs a value" >&2; exit 2; }
            PREFIX=$2
            shift 2
            ;;
        --prefix=*)
            PREFIX=${1#*=}
            shift
            ;;
        --build-dir)
            [ $# -ge 2 ] || { echo "install.sh: --build-dir needs a value" >&2; exit 2; }
            BUILD_DIR=$2
            shift 2
            ;;
        --build-dir=*)
            BUILD_DIR=${1#*=}
            shift
            ;;
        --no-browser)
            BROWSER=0
            shift
            ;;
        --build-browser)
            BROWSER=1
            BUILD_BROWSER=1
            shift
            ;;
        --fuzzers)
            FUZZERS=1
            shift
            ;;
        --no-app)
            APPLICATION=0
            shift
            ;;
        --no-tex82)
            TEX82=0
            shift
            ;;
        --venv)
            VENV=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "install.sh: unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

if [ "$VENV" = 1 ] && [ "$APPLICATION" = 0 ]; then
    echo "install.sh: --venv needs the application tree; remove --no-app" >&2
    exit 2
fi
if [ "$BUILD_BROWSER" = 1 ] && [ "$BROWSER" = 0 ]; then
    echo "install.sh: --build-browser conflicts with --no-browser" >&2
    exit 2
fi

case "$PREFIX" in
    /*) ;;
    *) PREFIX=$(pwd)/$PREFIX ;;
esac
case "$BUILD_DIR" in
    /*) ;;
    *) BUILD_DIR=$(pwd)/$BUILD_DIR ;;
esac

for command in cmake; do
    if ! command -v "$command" >/dev/null 2>&1; then
        echo "install.sh: $command is required" >&2
        exit 1
    fi
done

if [ "$APPLICATION" = 1 ]; then
    if ! command -v ruby >/dev/null 2>&1; then
        echo "install.sh: ruby is required to install the application" >&2
        exit 1
    fi
fi

if [ "$FUZZERS" = 1 ]; then
    if ! command -v clang >/dev/null 2>&1; then
        echo "install.sh: --fuzzers needs clang with libFuzzer" >&2
        exit 1
    fi
    CC=${CC:-clang}
    export CC
fi

if [ "$BROWSER" = 1 ]; then
    browser_dir=$ROOT/third_party/browser
    if [ ! -f "$browser_dir/README.md" ]; then
        if command -v git >/dev/null 2>&1 &&
           git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
            echo "install.sh: initializing third_party/browser submodule"
            git -C "$ROOT" submodule update --init --depth 1 third_party/browser
        else
            echo "install.sh: third_party/browser is missing" >&2
            echo "  run: git submodule update --init third_party/browser" >&2
            echo "  or:  sh install.sh --no-browser" >&2
            exit 1
        fi
    fi
fi

if [ "$BUILD_BROWSER" = 1 ]; then
    for command in cc make pkg-config zig curl cargo; do
        if ! command -v "$command" >/dev/null 2>&1; then
            echo "install.sh: --build-browser needs $command" >&2
            exit 1
        fi
    done
    echo "install.sh: building Lightpanda (this downloads a V8 archive and may take several minutes)"
    make -C "$browser_dir" download-v8
    make -C "$browser_dir" build
    if [ ! -x "$browser_dir/zig-out/bin/lightpanda" ]; then
        echo "install.sh: Lightpanda build did not produce zig-out/bin/lightpanda" >&2
        exit 1
    fi
fi

set -- -S "$ROOT" -B "$BUILD_DIR" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" \
    -DINNTRACE_BUILD_TEX82="$([ "$TEX82" = 1 ] && echo ON || echo OFF)" \
    -DINNTRACE_BUILD_FUZZERS="$([ "$FUZZERS" = 1 ] && echo ON || echo OFF)" \
    -DINNTRACE_INSTALL_APPLICATION="$([ "$APPLICATION" = 1 ] && echo ON || echo OFF)" \
    -DINNTRACE_INSTALL_BROWSER="$([ "$BROWSER" = 1 ] && echo ON || echo OFF)"

cmake "$@"
cmake --build "$BUILD_DIR" --parallel
cmake --install "$BUILD_DIR"

app_root=$PREFIX/share/inntrace
if [ "$APPLICATION" = 1 ] && [ "$VENV" = 1 ]; then
    if ! command -v python3 >/dev/null 2>&1; then
        echo "install.sh: --venv needs python3 with the venv module" >&2
        exit 1
    fi
    echo "install.sh: creating $app_root/.venv"
    python3 -m venv "$app_root/.venv"
    "$app_root/.venv/bin/python" -m pip --disable-pip-version-check install \
        --quiet -r "$app_root/bin/requirements-mcp.txt"
fi

echo
echo "InnTRACE installed under $PREFIX"
if [ "$APPLICATION" = 1 ]; then
    echo "  command:      $PREFIX/bin/inntrace"
    echo "  application:  $app_root"
    if [ "$TEX82" = 1 ]; then
        echo "  tex82:        $app_root/bin/tex82"
    fi
    if [ "$VENV" = 1 ]; then
        echo "  Python venv:  $app_root/.venv"
    fi
fi
if [ "$FUZZERS" = 1 ]; then
    echo "  fuzzers:      $BUILD_DIR/fuzz/bin"
fi
if [ "$BROWSER" = 1 ]; then
    echo "  browser:      $app_root/third_party/browser"
    if [ -x "$app_root/third_party/browser/zig-out/bin/lightpanda" ]; then
        echo "  lightpanda:   $app_root/third_party/browser/zig-out/bin/lightpanda"
    else
        echo "  lightpanda:   not built (run make -C $app_root/third_party/browser download-v8"
        echo "                then make -C $app_root/third_party/browser build)"
    fi
fi
echo
echo "The collector requires Linux with /dev/shm mounted as tmpfs."
echo "For a managed deployment, use bin/deploy.sh; see docs/deployment.md."
