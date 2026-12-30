#!/usr/bin/env bash
# pakmap-update — self-update CLI for pakmap (and pakmap-gui when installed).
# Usage:
#   pakmap-update                  # update to the latest GitHub release
#   pakmap-update --check          # compare installed vs latest release; change nothing
#   pakmap-update --version v2.0.1 # install/pin a specific release tag
#   pakmap-update --gui            # also install/update pakmap-gui
#   pakmap-update --no-gui         # update CLI only, skip pakmap-gui
#   pakmap-update --user           # install under ~/.local (no sudo)
#   pakmap-update --prefix /usr    # install under a custom system prefix
#   pakmap-update --from-source    # rebuild native Zig CLI from this repo
#   pakmap-update --force          # reinstall even if already on the target version
#   pakmap-update --yes            # non-interactive mode
set -euo pipefail

REPO_SLUG="kenjaku-dev/pakmap"
USER_MODE=0
USER_EXPLICIT=0
PREFIX="/usr/local"
PREFIX_GIVEN=0
GUI_WANT=0
GUI_NO=0
CHECK_ONLY=0
FROM_SOURCE=0
FORCE=0
ASSUME_YES=0
TARGET_VERSION=""

log()  { printf '[pakmap-update] %s\n' "$*"; }
warn() { printf '[pakmap-update] WARNING: %s\n' "$*" >&2; }
die()  { printf '[pakmap-update] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  sed -n '2,13p' "$0"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) CHECK_ONLY=1; shift ;;
    --user) USER_MODE=1; USER_EXPLICIT=1; shift ;;
    --prefix)
      PREFIX="${2:-}"
      [[ -n "$PREFIX" ]] || die "--prefix needs a value"
      PREFIX_GIVEN=1
      shift 2
      ;;
    --prefix=*) PREFIX="${1#*=}"; PREFIX_GIVEN=1; shift ;;
    --version)
      TARGET_VERSION="${2:-}"
      [[ -n "$TARGET_VERSION" ]] || die "--version needs a value (e.g. v2.0.1)"
      shift 2
      ;;
    --version=*) TARGET_VERSION="${1#*=}"; shift ;;
    --gui) GUI_WANT=1; shift ;;
    --no-gui) GUI_NO=1; shift ;;
    --from-source) FROM_SOURCE=1; shift ;;
    --force) FORCE=1; shift ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) die "unknown flag: $1 (see --help)" ;;
  esac
done

if [[ $GUI_WANT -eq 1 && $GUI_NO -eq 1 ]]; then
  die "--gui and --no-gui are mutually exclusive"
fi
if [[ $USER_EXPLICIT -eq 1 && $PREFIX_GIVEN -eq 1 ]]; then
  die "--user cannot be combined with --prefix"
fi

# Resolve real script directory (works through symlinks in ~/.local/bin).
SOURCE_PATH="${BASH_SOURCE[0]}"
while [[ -L "$SOURCE_PATH" ]]; do
  LINK_DIR="$(cd -P "$(dirname "$SOURCE_PATH")" && pwd)"
  SOURCE_PATH="$(readlink "$SOURCE_PATH")"
  [[ "$SOURCE_PATH" != /* ]] && SOURCE_PATH="$LINK_DIR/$SOURCE_PATH"
done
SCRIPT_DIR="$(cd -P "$(dirname "$SOURCE_PATH")" && pwd)"
REPO_ROOT="$(cd -P "$SCRIPT_DIR/.." 2>/dev/null && pwd || true)"

# Auto-pick --user when user-level pakmap exists (avoids sudo and shadowed binaries).
if [[ $USER_EXPLICIT -eq 0 && $PREFIX_GIVEN -eq 0 ]]; then
  if [[ -x "$HOME/.local/bin/pakmap" || ! -w "/usr/local/bin" ]]; then
    USER_MODE=1
  fi
fi

if [[ $USER_MODE -eq 1 ]]; then
  PREFIX="$HOME/.local"
  SHARE_ROOT="$HOME/.local/share"
else
  SHARE_ROOT="$PREFIX/share"
fi
CLI_DEST="$PREFIX/bin/pakmap"
GUI_DEST="$PREFIX/bin/pakmap-gui"
ICONS_ROOT="$SHARE_ROOT/icons/hicolor"

GUI_HAVE=0
[[ -x "$GUI_DEST" ]] && GUI_HAVE=1
if [[ $GUI_NO -eq 1 ]]; then
  GUI_DO=0
elif [[ $GUI_WANT -eq 1 ]]; then
  GUI_DO=1
else
  GUI_DO=$GUI_HAVE
fi

installed_version() {
  local bin="$1" out
  [[ -x "$bin" ]] || { echo ""; return 0; }
  out="$("$bin" --version 2>/dev/null || true)"
  printf '%s\n' "$out" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true
}

# Print "lt", "eq", or "gt" comparing two dotted numeric versions (e.g. 2.3.0 vs 2.0.1).
semver_cmp() {
  awk -v a="$1" -v b="$2" 'BEGIN {
    sub(/^v/, "", a); sub(/^v/, "", b)
    sub(/[-+].*$/, "", a); sub(/[-+].*$/, "", b)
    na = split(a, ap, "."); nb = split(b, bp, ".")
    n = (na > nb ? na : nb)
    for (i = 1; i <= n; i++) {
      ai = (i <= na ? ap[i] + 0 : 0)
      bi = (i <= nb ? bp[i] + 0 : 0)
      if (ai < bi) { print "lt"; exit }
      if (ai > bi) { print "gt"; exit }
    }
    print "eq"
  }'
}

normalize_version() {
  printf '%s' "$1" | sed 's/^v//' | sed -n 's/^\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*[^/[:space:]]*\)$/\1/p'
}

# ---- source rebuild path (Zig native CLI) ----------------------------------
if [[ $FROM_SOURCE -eq 1 ]]; then
  [[ -f "$REPO_ROOT/zig/build.zig" ]] || die "--from-source requires running from a pakmap repo checkout"
  command -v zig >/dev/null 2>&1 || die "zig not found in PATH"
  src_ver="$(grep -m1 '^version = ' "$REPO_ROOT/Cargo.toml" 2>/dev/null | cut -d'"' -f2 || echo "unknown")"
  cur_ver="$(installed_version "$CLI_DEST")"
  if [[ $CHECK_ONLY -eq 1 ]]; then
    log "mode      : from-source ($REPO_ROOT/zig)"
    log "repo      : v$src_ver"
    log "installed : ${cur_ver:+v}${cur_ver:-none} ($CLI_DEST)"
    exit 0
  fi
  SUDO=""
  if [[ $USER_MODE -eq 0 && ! -w "$(dirname "$CLI_DEST")" ]]; then
    command -v sudo >/dev/null 2>&1 || die "$PREFIX/bin is not writable and sudo is missing"
    SUDO="sudo"
  fi
  log "building Zig CLI (ReleaseSmall, -Dcpu=baseline) ..."
  ( cd "$REPO_ROOT/zig" && zig build -Doptimize=ReleaseSmall -Dcpu=baseline )
  SRC_BIN="$REPO_ROOT/zig/zig-out/bin/pakmap-zig"
  [[ -f "$SRC_BIN" ]] || SRC_BIN="$REPO_ROOT/zig/zig-out/bin/pakmap"
  [[ -f "$SRC_BIN" ]] || die "expected build output zig/zig-out/bin/pakmap-zig missing"
  if [[ $SUDO == sudo ]]; then
    sudo install -Dm755 "$SRC_BIN" "$CLI_DEST"
  else
    install -Dm755 "$SRC_BIN" "$CLI_DEST"
  fi
  log "installed source build -> $CLI_DEST ($("$CLI_DEST" --version 2>/dev/null || echo ok))"
  if [[ $GUI_DO -eq 1 ]]; then
    if command -v pnpm >/dev/null 2>&1; then
      log "building React frontend + pure-zig-webui GUI (ReleaseSmall, -Dcpu=baseline) ..."
      ( cd "$REPO_ROOT/gui" && pnpm build )
      ( cd "$REPO_ROOT/zig" && zig build -Dgui=true -Doptimize=ReleaseSmall -Dcpu=baseline )
      GUI_BIN="$REPO_ROOT/zig/zig-out/bin/pakmap-gui"
      if [[ -f "$GUI_BIN" ]]; then
        if [[ $SUDO == sudo ]]; then
          sudo install -Dm755 "$GUI_BIN" "$GUI_DEST"
        else
          install -Dm755 "$GUI_BIN" "$GUI_DEST"
        fi
        log "installed source GUI -> $GUI_DEST ($("$GUI_DEST" --version 2>/dev/null || echo ok))"
      fi
    else
      log "NOTE: pnpm not found in PATH — skipped GUI rebuild (CLI updated)"
    fi
  fi
  exit 0
fi

# ---- GitHub Releases self-update path --------------------------------------
command -v tar       >/dev/null 2>&1 || die "tar missing"
command -v sha256sum >/dev/null 2>&1 || die "sha256sum missing"

FETCHER=""
if command -v curl >/dev/null 2>&1; then
  FETCHER="curl"
elif command -v wget >/dev/null 2>&1; then
  FETCHER="wget"
else
  die "curl or wget required"
fi

dl() {
  local url="$1" out="$2"
  if [[ $FETCHER == curl ]]; then
    curl -fsSL --proto '=https' --proto-redir '=https' \
      --connect-timeout 20 --max-time 600 "$url" -o "$out"
  else
    [[ $url == https://* ]] || die "refusing non-https URL: $url"
    wget -q --timeout=20 --tries=3 "$url" -O "$out"
  fi
}

latest_release() {
  local out=""
  if [[ $FETCHER == curl ]]; then
    out="$(curl -fsIL --proto '=https' --proto-redir '=https' \
      --connect-timeout 10 --max-time 30 -o /dev/null -w '%{url_effective}' \
      "https://github.com/$REPO_SLUG/releases/latest" 2>/dev/null || true)"
    printf '%s\n' "$out" | sed 's|.*/tag/||; s/^v//' || true
  else
    out="$(wget -q --max-redirect=0 --server-response --timeout=20 \
      "https://github.com/$REPO_SLUG/releases/latest" 2>&1 || true)"
    printf '%s\n' "$out" | grep -i '^[[:space:]]*[Ll]ocation:' | grep -o 'tag/.*' | cut -d/ -f2 | sed 's/^v//' || true
  fi
}

if [[ -n "$TARGET_VERSION" ]]; then
  VERSION="$(normalize_version "$TARGET_VERSION")"
  [[ -n "$VERSION" ]] || die "invalid version: $TARGET_VERSION"
else
  VERSION="$(normalize_version "$(latest_release)")"
  [[ -n "$VERSION" ]] || die "could not resolve latest release from GitHub (offline or unreachable)"
fi

CUR_CLI="$(installed_version "$CLI_DEST")"
VER_CMP=""
if [[ -n "$CUR_CLI" ]]; then
  VER_CMP="$(semver_cmp "$CUR_CLI" "$VERSION")"
fi

if [[ $CHECK_ONLY -eq 1 ]]; then
  log "installed CLI : ${CUR_CLI:+v}${CUR_CLI:-none} ($CLI_DEST)"
  log "target release: v$VERSION"
  log "installed GUI : $([[ $GUI_HAVE -eq 1 ]] && echo yes || echo no) ($GUI_DEST)"
  log "update GUI    : $([[ $GUI_DO -eq 1 ]] && echo yes || echo no)"
  if [[ "$VER_CMP" == "eq" ]]; then
    log "status        : up to date"
  elif [[ "$VER_CMP" == "gt" ]]; then
    log "status        : ahead of release (v$CUR_CLI > v$VERSION — release may still be publishing)"
  elif [[ -z "$CUR_CLI" ]]; then
    log "status        : not installed (run pakmap-update to install v$VERSION)"
  else
    log "status        : update available (v$CUR_CLI -> v$VERSION)"
  fi
  exit 0
fi

# Prevent silent downgrade when local/source build is newer than GitHub /releases/latest.
if [[ $FORCE -eq 0 && -z "$TARGET_VERSION" && "$VER_CMP" == "gt" ]]; then
  log "refusing downgrade: installed pakmap v$CUR_CLI is newer than latest GitHub release v$VERSION ($CLI_DEST)"
  log "if a new release is still building, wait for it to finish; or pass --force / --version v$VERSION"
  exit 0
fi

if [[ $FORCE -eq 0 && $GUI_WANT -eq 0 && "$VER_CMP" == "eq" && ( $GUI_DO -eq 0 || $GUI_HAVE -eq 1 ) ]]; then
  log "already up to date: pakmap v$VERSION ($CLI_DEST)"
  log "use --force to reinstall"
  exit 0
fi

SUDO=""
if [[ $USER_MODE -eq 0 ]]; then
  mkdir -p "$PREFIX/bin" 2>/dev/null || true
  if [[ ! -d "$PREFIX/bin" || ! -w "$PREFIX/bin" ]]; then
    command -v sudo >/dev/null 2>&1 || die "$PREFIX/bin is not writable and sudo is missing"
    SUDO="sudo"
    if [[ $ASSUME_YES -eq 0 ]] && ! sudo -n true 2>/dev/null; then
      log "sudo required to write under $PREFIX"
      sudo -v || die "sudo authentication failed (use --user for no-sudo update)"
    fi
  fi
fi

BASE_URL="https://github.com/$REPO_SLUG/releases/download/v$VERSION"
CLI_TARBALL="pakmap-$VERSION-x86_64-linux.tar.gz"
GUI_TARBALL="pakmap-gui-$VERSION-x86_64-linux.tar.gz"
TMPDL="$(mktemp -d "${TMPDIR:-/tmp}/pakmap-update.XXXXXX")"
trap 'rm -rf "$TMPDL"' EXIT

log "downloading $CLI_TARBALL (v$VERSION) ..."
dl "$BASE_URL/$CLI_TARBALL" "$TMPDL/$CLI_TARBALL" || die "download failed: $CLI_TARBALL"
if [[ $GUI_DO -eq 1 ]]; then
  log "downloading $GUI_TARBALL (v$VERSION) ..."
  dl "$BASE_URL/$GUI_TARBALL" "$TMPDL/$GUI_TARBALL" || die "download failed: $GUI_TARBALL"
fi

dl "$BASE_URL/SHASUMS256.txt" "$TMPDL/SHASUMS256.txt" || die "missing SHASUMS256.txt for v$VERSION"
[[ -s "$TMPDL/SHASUMS256.txt" ]] || die "empty SHASUMS256.txt for v$VERSION"
grep -q "  $CLI_TARBALL" "$TMPDL/SHASUMS256.txt" || die "SHASUMS256.txt lacks $CLI_TARBALL"
if [[ $GUI_DO -eq 1 ]]; then
  grep -q "  $GUI_TARBALL" "$TMPDL/SHASUMS256.txt" || die "SHASUMS256.txt lacks $GUI_TARBALL"
fi
( cd "$TMPDL" && sha256sum -c --ignore-missing SHASUMS256.txt ) || die "sha256 mismatch — aborting"
log "sha256 verified"

install_file() {
  local mode="$1" src="$2" dest="$3"
  if [[ $SUDO == sudo ]]; then
    sudo install "-Dm$mode" "$src" "$dest"
  else
    install "-Dm$mode" "$src" "$dest"
  fi
}

# ---- install CLI -----------------------------------------------------------
tar -xzf "$TMPDL/$CLI_TARBALL" -C "$TMPDL"
[[ -f "$TMPDL/pakmap" ]] || die "unexpected CLI tarball layout: missing pakmap"
install_file 755 "$TMPDL/pakmap" "$CLI_DEST"

for pair in \
  "pakmap.bash|$SHARE_ROOT/bash-completion/completions/pakmap" \
  "_pakmap|$SHARE_ROOT/zsh/site-functions/_pakmap" \
  "pakmap.fish|$SHARE_ROOT/fish/vendor_completions.d/pakmap.fish" \
  "pakmap.1|$SHARE_ROOT/man/man1/pakmap.1"
do
  src="${pair%%|*}"
  dest="${pair#*|}"
  [[ -f "$TMPDL/$src" ]] && install_file 644 "$TMPDL/$src" "$dest"
done

# ---- install GUI (when selected/present) -----------------------------------
if [[ $GUI_DO -eq 1 ]]; then
  mkdir -p "$TMPDL/gui"
  tar -xzf "$TMPDL/$GUI_TARBALL" -C "$TMPDL/gui"
  [[ -f "$TMPDL/gui/usr/bin/pakmap-gui" ]] || die "unexpected GUI tarball layout: missing usr/bin/pakmap-gui"
  DESKTOP_STAGE="$TMPDL/gui/usr/share/applications/pakmap-gui.desktop"
  if [[ -f "$DESKTOP_STAGE" ]]; then
    awk -v exec_path="$GUI_DEST" '
      /^Exec=/ { print "Exec=\"" exec_path "\""; next }
      { print }
    ' "$DESKTOP_STAGE" > "$DESKTOP_STAGE.new"
    mv "$DESKTOP_STAGE.new" "$DESKTOP_STAGE"
  fi
  while IFS= read -r -d '' f; do
    rel="${f#"$TMPDL/gui/usr/"}"
    case "$rel" in
      bin/*) install_file 755 "$f" "$PREFIX/$rel" ;;
      *)     install_file 644 "$f" "$PREFIX/$rel" ;;
    esac
  done < <(find "$TMPDL/gui/usr" -type f -print0)

  if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    $SUDO gtk-update-icon-cache -qtf "$ICONS_ROOT" 2>/dev/null || true
  fi
  if command -v update-desktop-database >/dev/null 2>&1; then
    $SUDO update-desktop-database -q "$SHARE_ROOT/applications" 2>/dev/null || true
  fi
fi

# ---- verify ----------------------------------------------------------------
NEW_VER="$("$CLI_DEST" --version 2>/dev/null || true)"
log "installed: ${NEW_VER:-unknown} -> $CLI_DEST"
if [[ "$NEW_VER" != *"$VERSION"* ]]; then
  warn "installed binary reports '$NEW_VER', expected v$VERSION"
fi
resolved="$(command -v pakmap 2>/dev/null || true)"
if [[ -n "$resolved" && "$resolved" != "$CLI_DEST" ]]; then
  warn "'pakmap' in PATH resolves to $resolved instead of $CLI_DEST"
fi
if [[ $GUI_DO -eq 1 ]]; then
  log "done (CLI + GUI)"
else
  log "done (CLI)"
fi
