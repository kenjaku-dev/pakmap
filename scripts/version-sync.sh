#!/usr/bin/env bash
# Version single-source check/fix. Multiple files carry a version; only
# `zig/build.zig.zon` is the single source of truth.
#
#   zig/build.zig.zon                   .version = "..."   <- single source
#     zig/src/version.zig               pakmap_version / user_agent
#     gui/src/lib/mockIpc.ts            app_version: "..."
#     install.sh                        PAKMAP_VERSION="..."
#     pakmap-landing/src/lib/version.ts export const PAKMAP_VERSION = "...";
#     packaging/aur/*/PKGBUILD          pkgver=...
#
#   scripts/version-sync.sh        check mode: exit 0 = every copy matches,
#                                  exit 1 = mismatch list on stderr
#   scripts/version-sync.sh --fix  rewrite the follower copies in place
#
# Release flow: bump zig/build.zig.zon, run --fix, and commit ALL copies in the
# SAME commit, then run the publish guard.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

die() { printf 'version-sync: %s\n' "$*" >&2; exit 1; }

zon_version() {
  sed -n 's/^[[:space:]]*\.version = "\(.*\)",$/\1/p' "$ROOT/zig/build.zig.zon" | head -n 1
}

pin_of() {
  sed -n 's/^PAKMAP_VERSION="\(.*\)"$/\1/p' "$ROOT/install.sh" | head -n 1
}
landing_of() {
  sed -n 's/^export const PAKMAP_VERSION = "\(.*\)";$/\1/p' \
    "$ROOT/pakmap-landing/src/lib/version.ts"
}
mock_ipc_of() {
  sed -n 's/^[[:space:]]*app_version: "\(.*\)",$/\1/p' \
    "$ROOT/gui/src/lib/mockIpc.ts" | head -n 1
}
pkgbuild_of() {
  sed -n 's/^pkgver=\(.*\)$/\1/p' "$1" | head -n 1
}

FIX=0
case "${1:-}" in
  "") ;;
  --fix) FIX=1 ;;
  -h | --help) sed -n '2,17p' "$0"; exit 0 ;;
  *) die "unknown argument: $1 (use --fix, --help, or nothing)" ;;
esac

VER="$(zon_version)"
[[ -n $VER ]] || die "could not read .version from zig/build.zig.zon"

fail=0

# zig/src/version.zig
if [[ -f "$ROOT/zig/src/version.zig" ]]; then
  current="$(sed -n 's/^pub const pakmap_version: \[\]const u8 = "\(.*\)";$/\1/p' "$ROOT/zig/src/version.zig" | head -n 1)"
  if [[ -n $current && $current != "$VER" ]]; then
    if [[ $FIX -eq 1 ]]; then
      sed -i "s|^pub const pakmap_version: \[\]const u8 = \".*\";|pub const pakmap_version: []const u8 = \"$VER\";|" "$ROOT/zig/src/version.zig"
      sed -i "s|^pub const user_agent: \[\]const u8 = \"pakmap/.*\";|pub const user_agent: []const u8 = \"pakmap/$VER\";|" "$ROOT/zig/src/version.zig"
      echo "fixed zig/src/version.zig -> $VER"
    else
      printf 'MISMATCH zig/src/version.zig: %s (zig/build.zig.zon: %s)\n' "'$current'" "$VER" >&2
      fail=1
    fi
  fi
fi

# gui/src/lib/mockIpc.ts mock app_version
if [[ -f "$ROOT/gui/src/lib/mockIpc.ts" ]]; then
  current="$(mock_ipc_of)"
  if [[ -n $current ]]; then
    if [[ $current != "$VER" ]]; then
      if [[ $FIX -eq 1 ]]; then
        sed -i "s/^\([[:space:]]*app_version: \"\)[^\"]*\",/\1$VER\",/" "$ROOT/gui/src/lib/mockIpc.ts"
        echo "fixed gui/src/lib/mockIpc.ts app_version -> $VER"
      else
        printf 'MISMATCH gui/src/lib/mockIpc.ts app_version: %s (zig/build.zig.zon: %s)\n' \
          "'$current'" "$VER" >&2
        fail=1
      fi
    fi
  else
    echo "gui/src/lib/mockIpc.ts: app_version line not found" >&2
    fail=1
  fi
fi

# install.sh pin
if [[ -f "$ROOT/install.sh" ]]; then
  if grep -q '^PAKMAP_VERSION="' "$ROOT/install.sh"; then
    current="$(pin_of)"
    if [[ $current != "$VER" ]]; then
      if [[ $FIX -eq 1 ]]; then
        sed -i "s/^PAKMAP_VERSION=\"[^\"]*\"/PAKMAP_VERSION=\"$VER\"/" "$ROOT/install.sh"
        echo "fixed install.sh PAKMAP_VERSION -> $VER"
      else
        printf 'MISMATCH install.sh PAKMAP_VERSION: %s (zig/build.zig.zon: %s)\n' \
          "'$current'" "$VER" >&2
        fail=1
      fi
    fi
  else
    echo "install.sh: PAKMAP_VERSION pin line not found" >&2
    fail=1
  fi
fi

# landing version constant
if [[ -f "$ROOT/pakmap-landing/src/lib/version.ts" ]]; then
  if grep -q '^export const PAKMAP_VERSION' "$ROOT/pakmap-landing/src/lib/version.ts"; then
    current="$(landing_of)"
    if [[ $current != "$VER" ]]; then
      if [[ $FIX -eq 1 ]]; then
        sed -i \
          "s|^export const PAKMAP_VERSION = \".*\";|export const PAKMAP_VERSION = \"$VER\";|" \
          "$ROOT/pakmap-landing/src/lib/version.ts"
        echo "fixed pakmap-landing/src/lib/version.ts -> $VER"
      else
        printf 'MISMATCH pakmap-landing version.ts: %s (zig/build.zig.zon: %s)\n' \
          "'$current'" "$VER" >&2
        fail=1
      fi
    fi
  else
    echo "pakmap-landing/src/lib/version.ts: PAKMAP_VERSION line not found" >&2
    fail=1
  fi
fi

# AUR PKGBUILD templates
shopt -s nullglob
for kb in "$ROOT"/packaging/aur/*/PKGBUILD; do
  if grep -q '^pkgver=' "$kb"; then
    current="$(pkgbuild_of "$kb")"
    if [[ $current != "$VER" ]]; then
      if [[ $FIX -eq 1 ]]; then
        sed -i "s/^pkgver=.*/pkgver=$VER/" "$kb"
        echo "fixed $kb pkgver -> $VER"
      else
        printf 'MISMATCH %s pkgver: %s (zig/build.zig.zon: %s)\n' \
          "${kb#"$ROOT"/}" "'$current'" "$VER" >&2
        fail=1
      fi
    fi
  else
    echo "$kb: pkgver line not found" >&2
    fail=1
  fi
done
shopt -u nullglob

if [[ $fail -eq 1 ]]; then
  exit 1
fi
if [[ $FIX -eq 1 ]]; then
  echo "all version copies now = $VER (commit in the SAME commit as the bump)"
fi
