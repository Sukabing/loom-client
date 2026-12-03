#!/usr/bin/env bash
set -euo pipefail

source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
parent="$HOME/.local/opt"
target="$parent/loom-client"
menu_dir="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
desktop="$menu_dir/dev.loom.chat.desktop"
marker='.loom-client-install'
lock="$parent/.loom-client-install.lock"
stage=
previous=
desktop_stage=

fail() {
  printf 'Loom: %s\n' "$*" >&2
  exit 1
}

owns_folder() {
  [[ "${1%/*}" == "$parent" && -d "$1" && ! -L "$1" && -f "$1/$marker" ]]
}

remove_owned() {
  owns_folder "$1" || fail "Unknown installation directory: $1"
  rm -rf -- "$1"
}

owns_desktop() {
  [[ -f "$desktop" && ! -L "$desktop" ]] &&
    grep -qx 'X-Loom-Installer=true' "$desktop"
}

assert_closed() {
  local executable
  [[ -x "$target/loom" && -d /proc ]] || return 0
  for executable in /proc/[0-9]*/exe; do
    if [[ "$(readlink -- "$executable" 2>/dev/null || true)" == "$target/loom" ]]; then
      fail 'Quit Loom from the system tray, then run this script again.'
    fi
  done
}

cleanup() {
  local code=$?
  if [[ -n "$desktop_stage" ]]; then rm -f -- "$desktop_stage"; fi
  if [[ -n "$stage" && -d "$stage" ]]; then remove_owned "$stage"; fi
  rmdir -- "$lock"
  return "$code"
}

main() {
  [[ $(id -u) != 0 ]] || fail 'Run this script as your regular desktop user.'
  [[ "$HOME" == /* && "$menu_dir" == /* ]] || fail 'An absolute HOME and XDG data directory are required.'
  case "${1:-}" in
    ''|--uninstall) ;;
    *) fail 'Supported argument: --uninstall' ;;
  esac

  mkdir -p -- "$parent"
  parent=$(cd -- "$parent" && pwd -P)
  target="$parent/loom-client"
  lock="$parent/.loom-client-install.lock"
  mkdir -- "$lock" 2>/dev/null || fail 'Another Loom installation or removal is in progress.'
  trap cleanup EXIT

  if [[ -e "$target" || -L "$target" ]]; then
    owns_folder "$target" || fail "This folder is not managed by the Loom installer: $target"
    assert_closed
  fi

  if [[ "${1:-}" == --uninstall ]]; then
    cd -- "$parent"
    if owns_folder "$target"; then remove_owned "$target"; fi
    if owns_desktop; then rm -f -- "$desktop"; fi
    printf 'Loom was uninstalled. Your chat data and settings were kept.\n'
    return
  fi
  [[ "$source_dir" != "$target" ]] || fail 'Use install.sh from a freshly extracted release.'
  for item in loom lib data install.sh uninstall.sh setup.sh loom.png; do
    [[ -e "$source_dir/$item" ]] || fail "Missing $item. Extract the entire Linux release archive."
  done
  [[ -x "$source_dir/loom" && -f "$source_dir/data/icudtl.dat" && -f "$source_dir/lib/libapp.so" ]] ||
    fail 'The Linux release bundle is incomplete.'
  if [[ -e "$desktop" || -L "$desktop" ]]; then
    owns_desktop || fail "The application menu entry is already in use: $desktop"
  fi

  stage=$(mktemp -d "$parent/.loom-client-new.XXXXXXXX")
  touch -- "$stage/$marker"
  cp -a -- "$source_dir/loom" "$source_dir/lib" "$source_dir/data" "$source_dir/loom.png" \
    "$source_dir/install.sh" "$source_dir/uninstall.sh" "$source_dir/setup.sh" "$stage/"
  mkdir -p -- "$menu_dir"
  desktop_stage=$(mktemp "$menu_dir/.loom-client-desktop.XXXXXXXX")
  # The Desktop Entry format has one escaping layer before Exec handles quoting.
  local launch icon
  launch=$(printf '%s' "$target/loom" | sed 's/\\/\\\\\\\\/g; s/["`$]/\\\\&/g; s/%/%%/g')
  icon=$(printf '%s' "$target/loom.png" | sed 's/\\/\\\\/g')
  cat > "$desktop_stage" <<EOF
[Desktop Entry]
Type=Application
Name=Loom
Exec="$launch"
Icon=$icon
Terminal=false
Categories=Network;InstantMessaging;
X-Loom-Installer=true
EOF
  chmod 644 -- "$desktop_stage"

  if [[ -d "$target" ]]; then
    previous=$(mktemp -d "$parent/.loom-client-old.XXXXXXXX")
    rmdir -- "$previous"
    mv -- "$target" "$previous"
  fi
  if ! mv -- "$stage" "$target"; then
    if [[ -n "$previous" ]]; then mv -- "$previous" "$target"; fi
    fail 'Installation failed.'
  fi
  stage=
  if ! mv -f -- "$desktop_stage" "$desktop"; then
    remove_owned "$target"
    if [[ -n "$previous" ]]; then mv -- "$previous" "$target"; fi
    fail 'Could not install the application menu entry.'
  fi
  desktop_stage=
  if [[ -n "$previous" ]]; then remove_owned "$previous"; fi
  printf 'Loom is ready. Open Loom from your application menu.\n'
}

main "$@"
