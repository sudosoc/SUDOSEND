#!/usr/bin/env bash
# Run SUDOSEND from a source checkout — Linux, macOS, or a connected Android
# phone. First run sets the project up if that has not happened yet.
#
#   ./run.sh                  the app, on this computer
#   ./run.sh android          the app, on a connected phone or emulator
#   ./run.sh cli -- --help    the command-line client
#   ./run.sh --release        a release build instead of debug
#
# For a one-time setup only, use ./setup.sh. To install a built release, use
# packaging/linux/install.sh or the one-line installer in the README.

set -euo pipefail
cd "$(dirname "$0")"

B="$(printf '\033[1m')"; G="$(printf '\033[32m')"; Y="$(printf '\033[33m')"
R="$(printf '\033[31m')"; N="$(printf '\033[0m')"
say()  { printf '%s▸%s %s\n' "$B" "$N" "$1"; }
die()  { printf '%s✖%s %s\n' "$R" "$N" "$1" >&2; exit 1; }
warn() { printf '%s!%s %s\n' "$Y" "$N" "$1" >&2; }

target="desktop"
mode="--debug"
passthrough=()

while [ $# -gt 0 ]; do
  case "$1" in
    android|phone)   target="android" ;;
    cli)             target="cli" ;;
    desktop|linux|macos) target="desktop" ;;
    --release)       mode="--release" ;;
    --profile)       mode="--profile" ;;
    -h|--help)       sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    --)              shift; passthrough=("$@"); break ;;
    *)               die "Unknown argument '$1' (try --help)" ;;
  esac
  shift
done

command -v flutter >/dev/null 2>&1 || die "Flutter is not on PATH. Install it from https://docs.flutter.dev/get-started/install"

# The native folders are generated, not committed, so a fresh checkout needs
# bootstrapping once before anything can run.
case "$(uname -s)" in
  Darwin) native_dir="macos" ;;
  *)      native_dir="linux" ;;
esac
if [ ! -d "$native_dir" ] || [ ! -d android ]; then
  say "First run — setting the project up (this takes a minute)…"
  ./tool/bootstrap.sh
fi

case "$target" in
  cli)
    say "Starting the CLI…"
    cd packages/wraith_core
    exec dart run bin/sudosend.dart ${passthrough[@]+"${passthrough[@]}"}
    ;;

  android)
    command -v adb >/dev/null 2>&1 || warn "adb is not on PATH; relying on Flutter's own device discovery."
    device="$(flutter devices --machine 2>/dev/null \
      | grep -o '"id"[[:space:]]*:[[:space:]]*"[^"]*"[^}]*"targetPlatform"[[:space:]]*:[[:space:]]*"android[^"]*"' \
      | head -n1 | sed 's/.*"id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/' || true)"
    [ -n "$device" ] || die "No Android device found. Connect a phone with USB debugging on, or start an emulator, then check 'flutter devices'."
    say "Running on $device…"
    exec flutter run "$mode" -d "$device" ${passthrough[@]+"${passthrough[@]}"}
    ;;

  desktop)
    if [ "$native_dir" = "macos" ]; then
      say "Running on macOS…"
      exec flutter run "$mode" -d macos ${passthrough[@]+"${passthrough[@]}"}
    fi
    # A Linux desktop build needs GTK and its headers; say so plainly rather
    # than letting CMake fail with a wall of output.
    if ! pkg-config --exists gtk+-3.0 2>/dev/null; then
      die "GTK 3 development files are missing. On Debian/Ubuntu/Kali: sudo apt install libgtk-3-dev ninja-build cmake clang pkg-config"
    fi
    say "Running on Linux…"
    exec flutter run "$mode" -d linux ${passthrough[@]+"${passthrough[@]}"}
    ;;
esac
