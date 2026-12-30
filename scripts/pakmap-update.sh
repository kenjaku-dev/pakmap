#!/usr/bin/env bash
# pakmap-update — self-updater for pakmap (CLI + TUI + Desktop GUI).
# Updates BOTH `pakmap` (CLI + TUI) and `pakmap-gui` (Desktop GUI) by default.
# Usage:
#   pakmap-update                  # update CLI+TUI and GUI to latest GitHub release
#   pakmap-update --check          # compare installed CLI/GUI vs latest release; change nothing
#   pakmap-update --version v2.3.0 # install/pin a specific release tag
#   pakmap-update --gui            # include pakmap-gui (enabled by default)
#   pakmap-update --no-gui         # update CLI+TUI only, skip pakmap-gui
#   pakmap-update --user           # install under ~/.local (no sudo)
#   pakmap-update --prefix /usr    # install under a custom system prefix
#   pakmap-update --from-source    # rebuild & install native Zig CLI+TUI and GUI from this repo
#   pakmap-update --force          # reinstall even if already on the target version
#   pakmap-update --yes            # non-interactive mode
set -euo pipefail

# Ensure user-local tools (e.g. pnpm, zig) are discoverable even in minimal/non-login shells.
if [[ -d "$HOME/.local/bin" && ":$PATH:" != *":$HOME/.local/bin:"* ]]; then
  export PATH="$HOME/.local/bin:$PATH"
fi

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
  awk 'NR==1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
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
      [[ -n "$TARGET_VERSION" ]] || die "--version needs a value (e.g. v2.3.0)"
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

# Auto-pick --user when user-level pakmap/pakmap-gui exists or /usr/local/bin isn't writable.
if [[ $USER_EXPLICIT -eq 0 && $PREFIX_GIVEN -eq 0 ]]; then
  if [[ -x "$HOME/.local/bin/pakmap" || -x "$HOME/.local/bin/pakmap-gui" || ! -w "/usr/local/bin" ]]; then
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
else
  # Update BOTH CLI+TUI and Desktop GUI by default unless --no-gui is passed.
  GUI_DO=1
fi

probe_version_line() {
  local bin="$1"
  [[ -x "$bin" ]] || return 0
  if command -v timeout >/dev/null 2>&1; then
    DISPLAY="" WAYLAND_DISPLAY="" timeout 2s "$bin" --version 2>/dev/null || true
  else
    DISPLAY="" WAYLAND_DISPLAY="" "$bin" --version 2>/dev/null || true
  fi
}

installed_version() {
  local bin="$1" out
  out="$(probe_version_line "$bin")"
  printf '%s\n' "$out" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true
}

installed_gui_version() {
  local bin="$1" ver="" metainfo="$SHARE_ROOT/metainfo/pakmap-gui.metainfo.xml"
  [[ -x "$bin" ]] || { echo ""; return 0; }
  ver="$(installed_version "$bin")"
  if [[ -z "$ver" && -f "$metainfo" ]]; then
    # Legacy Tauri pakmap-gui (<= v2.3.0) lacks --version; read version from installed metainfo.
    ver="$(grep -oE '/pakmap/v[0-9]+\.[0-9]+\.[0-9]+/' "$metainfo" 2>/dev/null | head -n 1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' || true)"
  fi
  printf '%s\n' "$ver"
}

format_gui_status() {
  local have="$1" ver="$2"
  if [[ -n "$ver" ]]; then
    printf 'v%s' "$ver"
  elif [[ $have -eq 1 ]]; then
    printf 'installed (legacy)'
  else
    printf 'none'
  fi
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

SUDO=""
ensure_write_access() {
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
}

install_file() {
  local mode="$1" src="$2" dest="$3"
  if [[ $SUDO == sudo ]]; then
    sudo install "-Dm$mode" "$src" "$dest"
  else
    install "-Dm$mode" "$src" "$dest"
  fi
}

install_desktop_file() {
  local src="$1" dest="$2" tmp
  tmp="$(mktemp "${TMPDIR:-/tmp}/pakmap-desktop.XXXXXX")"
  awk -v exec_path="$GUI_DEST" '
    /^Exec=/ { print "Exec=\"" exec_path "\""; next }
    { print }
  ' "$src" > "$tmp"
  install_file 644 "$tmp" "$dest"
  rm -f "$tmp"
}

refresh_desktop_caches() {
  if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    $SUDO gtk-update-icon-cache -qtf "$ICONS_ROOT" 2>/dev/null || true
  fi
  if command -v update-desktop-database >/dev/null 2>&1; then
    $SUDO update-desktop-database -q "$SHARE_ROOT/applications" 2>/dev/null || true
  fi
}

check_path_shadow() {
  local name="$1" expected="$2" resolved
  resolved="$(command -v "$name" 2>/dev/null || true)"
  if [[ -n "$resolved" && "$resolved" != "$expected" ]]; then
    warn "'$name' in PATH resolves to $resolved instead of $expected"
  fi
}

CUR_CLI="$(installed_version "$CLI_DEST")"
CUR_GUI="$(installed_gui_version "$GUI_DEST")"

# ---- source rebuild path (Zig native CLI+TUI + pure-zig-webui GUI) ---------
if [[ $FROM_SOURCE -eq 1 ]]; then
  [[ -f "$REPO_ROOT/zig/build.zig" ]] || die "--from-source requires running from a pakmap repo checkout"
  command -v zig >/dev/null 2>&1 || die "zig not found in PATH"
  src_ver="$(sed -n 's/^[[:space:]]*\.version = "\(.*\)",$/\1/p' "$REPO_ROOT/zig/build.zig.zon" 2>/dev/null | head -n 1 || true)"
  src_ver="${src_ver:-unknown}"

  if [[ $CHECK_ONLY -eq 1 ]]; then
    log "mode         : from-source ($REPO_ROOT/zig)"
    log "repo version : v$src_ver"
    log "installed CLI: ${CUR_CLI:+v}${CUR_CLI:-none} ($CLI_DEST)"
    log "installed GUI: $(format_gui_status "$GUI_HAVE" "$CUR_GUI") ($GUI_DEST)"
    log "update GUI   : $([[ $GUI_DO -eq 1 ]] && echo yes || echo no)"
    exit 0
  fi

  if [[ $GUI_DO -eq 1 ]]; then
    command -v pnpm >/dev/null 2>&1 || die "pnpm not found in PATH (needed for GUI build; pass --no-gui for CLI+TUI only)"
  fi

  ensure_write_access

  if [[ $GUI_DO -eq 1 ]]; then
    if [[ ! -d "$REPO_ROOT/gui/node_modules" ]]; then
      log "installing GUI frontend dependencies (pnpm install --frozen-lockfile) ..."
      ( cd "$REPO_ROOT/gui" && pnpm install --frozen-lockfile )
    fi
    log "building React GUI frontend (pnpm build) ..."
    ( cd "$REPO_ROOT/gui" && pnpm build )
    log "building native Zig CLI+TUI and WebKit2GTK 4.1 GUI (ReleaseSmall, -Dcpu=baseline) ..."
    rm -rf "$REPO_ROOT/zig/.zig-cache/h"
    ( cd "$REPO_ROOT/zig" && zig build -Dgui=true -Doptimize=ReleaseSmall -Dcpu=baseline )
  else
    log "building native Zig CLI+TUI (ReleaseSmall, -Dcpu=baseline) ..."
    ( cd "$REPO_ROOT/zig" && zig build -Doptimize=ReleaseSmall -Dcpu=baseline )
  fi

  SRC_BIN="$REPO_ROOT/zig/zig-out/bin/pakmap-zig"
  [[ -f "$SRC_BIN" ]] || SRC_BIN="$REPO_ROOT/zig/zig-out/bin/pakmap"
  [[ -f "$SRC_BIN" ]] || die "expected build output zig/zig-out/bin/pakmap-zig missing"
  install_file 755 "$SRC_BIN" "$CLI_DEST"

  # Generate & install shell completions and man page from the freshly built CLI.
  TMPGEN="$(mktemp -d "${TMPDIR:-/tmp}/pakmap-gen.XXXXXX")"
  trap 'rm -rf "$TMPGEN"' EXIT
  if "$CLI_DEST" --generate-completions bash > "$TMPGEN/pakmap.bash" 2>/dev/null; then
    install_file 644 "$TMPGEN/pakmap.bash" "$SHARE_ROOT/bash-completion/completions/pakmap"
  fi
  if "$CLI_DEST" --generate-completions zsh > "$TMPGEN/_pakmap" 2>/dev/null; then
    install_file 644 "$TMPGEN/_pakmap" "$SHARE_ROOT/zsh/site-functions/_pakmap"
  fi
  if "$CLI_DEST" --generate-completions fish > "$TMPGEN/pakmap.fish" 2>/dev/null; then
    install_file 644 "$TMPGEN/pakmap.fish" "$SHARE_ROOT/fish/vendor_completions.d/pakmap.fish"
  fi
  if "$CLI_DEST" --generate-man > "$TMPGEN/pakmap.1" 2>/dev/null; then
    install_file 644 "$TMPGEN/pakmap.1" "$SHARE_ROOT/man/man1/pakmap.1"
  fi
  log "installed CLI+TUI -> $CLI_DEST ($("$CLI_DEST" --version 2>/dev/null || echo ok))"

  if [[ $GUI_DO -eq 1 ]]; then
    GUI_BIN="$REPO_ROOT/zig/zig-out/bin/pakmap-gui"
    [[ -f "$GUI_BIN" ]] || die "expected build output zig/zig-out/bin/pakmap-gui missing"
    install_file 755 "$GUI_BIN" "$GUI_DEST"

    # Install desktop entry, AppStream metadata, screenshots, and hicolor icons.
    if [[ -f "$REPO_ROOT/gui/desktop/pakmap-gui.desktop" ]]; then
      install_desktop_file "$REPO_ROOT/gui/desktop/pakmap-gui.desktop" "$SHARE_ROOT/applications/pakmap-gui.desktop"
    fi
    if [[ -f "$REPO_ROOT/gui/desktop/pakmap-gui.metainfo.xml" ]]; then
      install_file 644 "$REPO_ROOT/gui/desktop/pakmap-gui.metainfo.xml" "$SHARE_ROOT/metainfo/pakmap-gui.metainfo.xml"
    fi
    for shot in pakmap-search.png pakmap-updates.png; do
      if [[ -f "$REPO_ROOT/gui/desktop/screenshots/$shot" ]]; then
        install_file 644 "$REPO_ROOT/gui/desktop/screenshots/$shot" "$SHARE_ROOT/doc/pakmap-gui/screenshots/$shot"
      fi
    done
    [[ -f "$REPO_ROOT/gui/desktop/icons/32x32.png" ]]      && install_file 644 "$REPO_ROOT/gui/desktop/icons/32x32.png"      "$ICONS_ROOT/32x32/apps/pakmap-gui.png"
    [[ -f "$REPO_ROOT/gui/desktop/icons/128x128.png" ]]    && install_file 644 "$REPO_ROOT/gui/desktop/icons/128x128.png"    "$ICONS_ROOT/128x128/apps/pakmap-gui.png"
    [[ -f "$REPO_ROOT/gui/desktop/icons/128x128@2x.png" ]] && install_file 644 "$REPO_ROOT/gui/desktop/icons/128x128@2x.png" "$ICONS_ROOT/256x256/apps/pakmap-gui.png"
    refresh_desktop_caches
    log "installed GUI     -> $GUI_DEST ($(probe_version_line "$GUI_DEST" | head -n 1 || echo ok))"
  fi

  check_path_shadow pakmap "$CLI_DEST"
  [[ $GUI_DO -eq 1 ]] && check_path_shadow pakmap-gui "$GUI_DEST"

  if [[ $GUI_DO -eq 1 ]]; then
    log "done (CLI + TUI + GUI from source)"
  else
    log "done (CLI + TUI from source)"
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

CLI_CMP=""
if [[ -n "$CUR_CLI" ]]; then
  CLI_CMP="$(semver_cmp "$CUR_CLI" "$VERSION")"
fi
GUI_CMP=""
if [[ -n "$CUR_GUI" ]]; then
  GUI_CMP="$(semver_cmp "$CUR_GUI" "$VERSION")"
fi

# Determine which components need updating (CLI+TUI and/or GUI).
NEED_CLI=1
CLI_AHEAD=0
if [[ $FORCE -eq 0 && "$CLI_CMP" == "eq" ]]; then
  NEED_CLI=0
elif [[ $FORCE -eq 0 && -z "$TARGET_VERSION" && "$CLI_CMP" == "gt" ]]; then
  NEED_CLI=0
  CLI_AHEAD=1
fi

NEED_GUI=0
GUI_AHEAD=0
if [[ $GUI_DO -eq 1 ]]; then
  if [[ $FORCE -eq 1 ]]; then
    NEED_GUI=1
  elif [[ "$GUI_CMP" == "eq" ]]; then
    NEED_GUI=0
  elif [[ -z "$TARGET_VERSION" && "$GUI_CMP" == "gt" ]]; then
    NEED_GUI=0
    GUI_AHEAD=1
  else
    # Missing, older, or legacy GUI without --version support -> update/install.
    NEED_GUI=1
  fi
fi

if [[ $CHECK_ONLY -eq 1 ]]; then
  log "installed CLI : ${CUR_CLI:+v}${CUR_CLI:-none} ($CLI_DEST)"
  log "installed GUI : $(format_gui_status "$GUI_HAVE" "$CUR_GUI") ($GUI_DEST)"
  log "target release: v$VERSION"
  log "update GUI    : $([[ $GUI_DO -eq 1 ]] && echo yes || echo no)"
  if [[ $NEED_CLI -eq 0 && $NEED_GUI -eq 0 ]]; then
    if [[ $CLI_AHEAD -eq 1 || $GUI_AHEAD -eq 1 ]]; then
      log "status        : ahead of release (installed > v$VERSION — release may still be publishing)"
    else
      log "status        : up to date"
    fi
  elif [[ -z "$CUR_CLI" && ( $GUI_DO -eq 0 || $GUI_HAVE -eq 0 ) ]]; then
    log "status        : not installed (run pakmap-update to install v$VERSION)"
  else
    parts=()
    [[ $NEED_CLI -eq 1 ]] && parts+=("CLI+TUI")
    [[ $NEED_GUI -eq 1 ]] && parts+=("GUI")
    log "status        : update available for ${parts[*]} (-> v$VERSION)"
  fi
  exit 0
fi

if [[ $NEED_CLI -eq 0 && $NEED_GUI -eq 0 ]]; then
  if [[ $CLI_AHEAD -eq 1 || $GUI_AHEAD -eq 1 ]]; then
    log "refusing downgrade: installed binaries are newer than latest GitHub release v$VERSION"
    log "if a new release is still building, wait for it to finish; or pass --force / --version v$VERSION"
  elif [[ $GUI_DO -eq 1 ]]; then
    log "already up to date: pakmap v$VERSION + pakmap-gui v$VERSION"
    log "use --force to reinstall"
  else
    log "already up to date: pakmap v$VERSION ($CLI_DEST)"
    log "use --force to reinstall"
  fi
  exit 0
fi

if [[ $CLI_AHEAD -eq 1 ]]; then
  log "keeping newer CLI+TUI v$CUR_CLI (skipping downgrade to v$VERSION; updating GUI only)"
fi
if [[ $GUI_AHEAD -eq 1 ]]; then
  log "keeping newer GUI v$CUR_GUI (skipping downgrade to v$VERSION; updating CLI+TUI only)"
fi

ensure_write_access

BASE_URL="https://github.com/$REPO_SLUG/releases/download/v$VERSION"
CLI_TARBALL="pakmap-$VERSION-x86_64-linux.tar.gz"
GUI_TARBALL="pakmap-gui-$VERSION-x86_64-linux.tar.gz"
TMPDL="$(mktemp -d "${TMPDIR:-/tmp}/pakmap-update.XXXXXX")"
trap 'rm -rf "$TMPDL"' EXIT

dl "$BASE_URL/SHASUMS256.txt" "$TMPDL/SHASUMS256.txt" || die "missing SHASUMS256.txt for v$VERSION"
[[ -s "$TMPDL/SHASUMS256.txt" ]] || die "empty SHASUMS256.txt for v$VERSION"

: > "$TMPDL/SHASUMS256.expected"

if [[ $NEED_CLI -eq 1 ]]; then
  grep "  $CLI_TARBALL\$" "$TMPDL/SHASUMS256.txt" >> "$TMPDL/SHASUMS256.expected" \
    || die "SHASUMS256.txt lacks $CLI_TARBALL"
  log "downloading $CLI_TARBALL (v$VERSION) ..."
  dl "$BASE_URL/$CLI_TARBALL" "$TMPDL/$CLI_TARBALL" || die "download failed: $CLI_TARBALL"
fi

if [[ $NEED_GUI -eq 1 ]]; then
  if grep "  $GUI_TARBALL\$" "$TMPDL/SHASUMS256.txt" >> "$TMPDL/SHASUMS256.expected"; then
    log "downloading $GUI_TARBALL (v$VERSION) ..."
    dl "$BASE_URL/$GUI_TARBALL" "$TMPDL/$GUI_TARBALL" || die "download failed: $GUI_TARBALL"
  elif [[ $GUI_WANT -eq 1 ]]; then
    die "SHASUMS256.txt lacks $GUI_TARBALL (release v$VERSION has no GUI bundle)"
  else
    warn "release v$VERSION has no $GUI_TARBALL — skipping GUI"
    NEED_GUI=0
  fi
fi

[[ -s "$TMPDL/SHASUMS256.expected" ]] || die "nothing to install for v$VERSION"
( cd "$TMPDL" && sha256sum -c SHASUMS256.expected ) || die "sha256 mismatch — aborting"
log "sha256 verified"

# ---- install CLI + TUI -----------------------------------------------------
if [[ $NEED_CLI -eq 1 ]]; then
  mkdir -p "$TMPDL/cli"
  tar -xzf "$TMPDL/$CLI_TARBALL" -C "$TMPDL/cli"
  [[ -f "$TMPDL/cli/pakmap" ]] || die "unexpected CLI tarball layout: missing pakmap"
  install_file 755 "$TMPDL/cli/pakmap" "$CLI_DEST"

  for pair in \
    "pakmap.bash|$SHARE_ROOT/bash-completion/completions/pakmap" \
    "_pakmap|$SHARE_ROOT/zsh/site-functions/_pakmap" \
    "pakmap.fish|$SHARE_ROOT/fish/vendor_completions.d/pakmap.fish" \
    "pakmap.1|$SHARE_ROOT/man/man1/pakmap.1"
  do
    src="${pair%%|*}"
    dest="${pair#*|}"
    [[ -f "$TMPDL/cli/$src" ]] && install_file 644 "$TMPDL/cli/$src" "$dest"
  done
fi

# ---- install GUI -----------------------------------------------------------
if [[ $NEED_GUI -eq 1 ]]; then
  mkdir -p "$TMPDL/gui"
  tar -xzf "$TMPDL/$GUI_TARBALL" -C "$TMPDL/gui"
  [[ -f "$TMPDL/gui/usr/bin/pakmap-gui" ]] || die "unexpected GUI tarball layout: missing usr/bin/pakmap-gui"
  while IFS= read -r -d '' f; do
    rel="${f#"$TMPDL/gui/usr/"}"
    case "$rel" in
      bin/*)
        install_file 755 "$f" "$PREFIX/$rel"
        ;;
      share/applications/pakmap-gui.desktop)
        install_desktop_file "$f" "$SHARE_ROOT/applications/pakmap-gui.desktop"
        ;;
      *)
        install_file 644 "$f" "$PREFIX/$rel"
        ;;
    esac
  done < <(find "$TMPDL/gui/usr" -type f -print0)

  refresh_desktop_caches
fi

# ---- verify ----------------------------------------------------------------
if [[ $NEED_CLI -eq 1 ]]; then
  NEW_CLI_VER="$(probe_version_line "$CLI_DEST" | head -n 1)"
  log "installed CLI+TUI: ${NEW_CLI_VER:-unknown} -> $CLI_DEST"
  if [[ "$NEW_CLI_VER" != *"$VERSION"* ]]; then
    warn "installed CLI binary reports '$NEW_CLI_VER', expected v$VERSION"
  fi
fi
if [[ $NEED_GUI -eq 1 ]]; then
  NEW_GUI_LINE="$(probe_version_line "$GUI_DEST" | head -n 1)"
  NEW_GUI_VER="$(installed_gui_version "$GUI_DEST")"
  NEW_GUI_LABEL="${NEW_GUI_LINE:-}"
  [[ -z "$NEW_GUI_LABEL" && -n "$NEW_GUI_VER" ]] && NEW_GUI_LABEL="pakmap-gui $NEW_GUI_VER"
  log "installed GUI    : ${NEW_GUI_LABEL:-installed} -> $GUI_DEST"
  if [[ -n "$NEW_GUI_VER" && "$NEW_GUI_VER" != *"$VERSION"* ]]; then
    warn "installed GUI binary reports 'v$NEW_GUI_VER', expected v$VERSION"
  fi
fi

check_path_shadow pakmap "$CLI_DEST"
[[ $GUI_DO -eq 1 ]] && check_path_shadow pakmap-gui "$GUI_DEST"

if [[ $NEED_CLI -eq 1 && $NEED_GUI -eq 1 ]]; then
  log "done (CLI + TUI + GUI)"
elif [[ $NEED_GUI -eq 1 ]]; then
  log "done (GUI)"
else
  log "done (CLI + TUI)"
fi
