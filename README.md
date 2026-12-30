<div align="center">

<img src="docs/img/pakmap-banner.png" alt="pakmap — Native Zig Package Explorer for Arch Linux" width="900" />

<br />
<br />

<img src="docs/img/pakmap-logo.svg" alt="pakmap logo" width="68" height="68" />

# pakmap

**One fast, native Zig package explorer for Arch Linux — Official Repos (`libalpm`), AUR (`RPC v5`), Flatpak, and AppImage.**

*Scriptable CLI &nbsp;·&nbsp; `libvaxis` TUI &nbsp;·&nbsp; Headless `--rpc` &nbsp;·&nbsp; `pure-zig-webui` Desktop GUI — all in **~1.8 MB** binaries.*

<br />

[![CI](https://github.com/kenjaku-dev/pakmap/actions/workflows/ci.yml/badge.svg)](https://github.com/kenjaku-dev/pakmap/actions/workflows/ci.yml)
[![Release](https://github.com/kenjaku-dev/pakmap/actions/workflows/release.yml/badge.svg)](https://github.com/kenjaku-dev/pakmap/releases)
[![Website](https://img.shields.io/badge/Website-Landing%20%26%20Docs-4ade80?style=flat)](https://kenjaku-dev.github.io/pakmap/)
[![Benchmarks](https://img.shields.io/badge/Benchmarks-Report-38bdf8?style=flat)](https://kenjaku-dev.github.io/pakmap/benchmark.html)
[![License: MIT](https://img.shields.io/badge/License-MIT-7aa2f7.svg)](LICENSE)
![Arch Linux](https://img.shields.io/badge/Arch%20Linux-pacman%205.1%2B-1793d1?logo=archlinux&logoColor=white)
![Zig](https://img.shields.io/badge/Zig-0.17.1-f7a41d?logo=zig&logoColor=white)

<p>
  <a href="#highlights">Highlights</a> &nbsp;•&nbsp;
  <a href="#preview">Preview</a> &nbsp;•&nbsp;
  <a href="#installation">Install</a> &nbsp;•&nbsp;
  <a href="#usage">Usage</a> &nbsp;•&nbsp;
  <a href="#tui-keybindings">TUI</a> &nbsp;•&nbsp;
  <a href="#desktop-gui">Desktop GUI</a> &nbsp;•&nbsp;
  <a href="#configuration">Config</a> &nbsp;•&nbsp;
  <a href="#project-layout">Layout</a>
</p>

</div>

---

## Highlights

Built 100% natively in **Zig `0.17.1`** (linking directly to system `libalpm` and `libpcre2-8`), **pakmap** unifies every Arch Linux package source behind a single ultra-fast parallel engine and a shared 79-key configuration catalog:

| Surface | Key Capabilities | Binary Size | Entry Point |
|---|---|---:|---|
| **CLI & `--rpc`** | Parallel search across Official Repos, AUR (`RPC v5`), and Flatpak; `--sort`, `--by`, `--regex`, `--installed-only`, `--json`, and NDJSON `--rpc` | `~1.8 MB` | `pakmap <query>` |
| **Terminal UI (`libvaxis`)** | Truecolor `libvaxis` TUI with **5 WCAG AA themes** (`Ctrl+T`), Kitty keyboard protocol, OSC 8 URLs, OSC 52 clipboard (`y`), Split Inspector, Command Palette (`Ctrl+P`), and Settings Studio (`S`) | *(same binary)* | `pakmap` / `pakmap --tui` |
| **Desktop GUI (`pure-zig-webui`)** | Native Zig desktop host + React 19 / Tailwind 4 UI embedded inside the binary; collapsible Navigation Rail with live Updates badge, **5 synced themes**, resizable Split Detail Pane with clickable dependencies, virtualized 60–120fps lists, PKGBUILD viewer, direct AUR updates, and `pkexec` escalation | `~1.8 MB` | `pakmap-gui` |
| **AppImage Manager** | HTTPS download with mandatory SHA-256 verification, static `unsquashfs` metadata extraction (never executes untrusted binaries), and exact receipt-tracked removal | *(built-in)* | `pakmap appimage …` |
| **Self-Updater** | Updates **both** `pakmap` (CLI + TUI + completions + man page) and `pakmap-gui` (GUI + `.desktop` + icons) from GitHub Releases or local source with SHA-256 verification & downgrade protection | *(script)* | `pakmap-update` |

---

## Preview

<table>
  <tr>
    <td width="50%" align="center">
      <strong>Desktop GUI (<code>pure-zig-webui</code>)</strong><br /><br />
      <img src="gui/desktop/screenshots/pakmap-search.png" alt="pakmap Desktop GUI — Search workspace" />
    </td>
    <td width="50%" align="center">
      <strong>Terminal UI (<code>libvaxis</code>)</strong><br /><br />
      <img src="docs/img/tui-search-keepassxc.png" alt="pakmap TUI — searching keepassxc across repos and AUR" />
    </td>
  </tr>
</table>

<details>
<summary>More previews: Desktop Updates workspace</summary>

<p align="center">
  <img src="gui/desktop/screenshots/pakmap-updates.png" alt="pakmap Desktop GUI — Updates workspace" width="800" />
</p>

</details>

---

## Installation

### 1. Prebuilt Releases (`install.sh` / `pakmap-update`)

[`install.sh`](install.sh) installs prebuilt `x86_64` releases and verifies every download against `SHASUMS256.txt`:

```bash
git clone https://github.com/kenjaku-dev/pakmap.git && cd pakmap
./install.sh --gui        # install both CLI+TUI and Desktop GUI
./install.sh --user --gui # no sudo: installs under ~/.local/bin and ~/.local/share
./install.sh --latest     # fetch the newest GitHub release
./install.sh --check      # compare pinned vs installed vs latest versions
```

Once installed, keep **both** CLI+TUI and Desktop GUI up to date with one command:

```bash
pakmap-update                # update CLI+TUI + Desktop GUI from latest GitHub release
pakmap-update --from-source  # rebuild & install CLI+TUI + Desktop GUI from this checkout
pakmap-update --check        # check installed CLI & GUI versions vs latest release
pakmap-update --no-gui       # update CLI+TUI only
```

### 2. Build From Source (`Makefile` / `zig`)

```bash
# CLI + libvaxis TUI + --rpc (~1.8 MB) + bash/zsh/fish completions & man page
make release
sudo make install

# Desktop GUI (React/Vite embedded in pure-zig-webui, ~1.8 MB) + .desktop & icons
env PATH="$HOME/.local/bin:$PATH" make gui-release
sudo make install-gui
```

### 3. AUR PKGBUILDs & Dependencies

Arch packaging templates live in [`packaging/aur/pakmap/`](packaging/aur/pakmap/) and [`packaging/aur/pakmap-gui/`](packaging/aur/pakmap-gui/).

| Target | Runtime Dependencies | Build Dependencies | Optional |
|---|---|---|---|
| **CLI / TUI (`pakmap`)** | `pacman >= 5.1` (`libalpm`), `pcre2`, `pacman-contrib` (`paccache`), `git` | `zig >= 0.17.1`, `pkgconf` | `flatpak`, `squashfs-tools` (`unsquashfs`) |
| **Desktop GUI (`pakmap-gui`)** | Above + `polkit` (`pkexec`) + Chromium/Firefox browser engine | `zig >= 0.17.1`, `nodejs`, `pnpm` | `flatpak`, `xdg-utils` |

---

## Usage

### Search & Inspection (CLI)

```bash
pakmap firefox                         # parallel search across official repos + AUR + Flatpak
pakmap neovim --source aur --sort votes --limit 20
pakmap wayland --by depends --regex    # PCRE2 regex search over AUR depends field
pakmap ripgrep --installed-only --json # machine-readable JSON for installed packages
pakmap --info keepassxc --json         # inspect full metadata & dependency graph
```

### Maintenance & AppImage (CLI)

```bash
pakmap --updates                       # pending updates across official repos & AUR
pakmap --orphans                       # orphaned dependency packages
pakmap --stats                         # explicit/dep counts, orphans, cache footprint
pakmap --refresh                       # refresh pacman sync DBs
pakmap --upgrade                       # system upgrade (with Arch news guard)
pakmap --clean --keep 2 --dry-run      # preview reclaimable package cache space
pakmap --remove <pkg>                  # uninstall repo/AUR package or Flatpak app-ID
pakmap --readonly firefox              # read-only browse mode (blocks mutations)

# AppImage desktop integration (static unsquashfs inspection, SHA-256 verified)
pakmap appimage install https://example.org/App.AppImage --sha256 <hex>
pakmap appimage integrate ~/Downloads/App.AppImage
pakmap appimage list
pakmap appimage remove <app-id>
```

---

## TUI Keybindings

Launch the terminal workspace with `pakmap` or `pakmap --tui`.

| Context | Key | Action |
|---|---|---|
| **Global** | `Tab` / `BackTab` | Cycle tabs: **Search** → **Installed** → **Updates** |
| | `/` / `Esc` | Focus search bar / toggle Search ↔ Results focus |
| | `Ctrl+P` | Open Command Palette (fuzzy search any action) |
| | `Ctrl+T` | Cycle **5 WCAG AA themes** (`Tokyo Night`, `Catppuccin Mocha`, `Nord`, `Gruvbox Dark`, `High Contrast`) |
| | `S` / `L` / `H` | Open **Settings Studio** (79 keys) / **Operation Log** / **Query History** |
| | `F5` / `Ctrl+R` | Refresh pacman sync databases (`sudo pacman -Sy`) |
| | `?` / `q` | Help modal / quit |
| **Search & Actions** | `Enter` / `i` | Install/remove/upgrade selected package / inspect details |
| | `F` / `T` | Live CJK-safe filter / cycle 5-way sort order |
| | `↑↓` / `j` `k` / `y` | Navigate rows / copy package name via OSC 52 |

---

## Desktop GUI

`pakmap-gui` embeds the Vite/React frontend directly inside a **~1.8 MB** `pure-zig-webui` native binary with a persistent warm browser profile (`~/.cache/pakmap/webui-profile`), inline boot-snapshot hydration, parallel Zig search/update workers, LRU/TTL backend caching, and client SWR tab switching:

- **Collapsible Navigation Rail:** Switch workspaces with `1` (**Search**), `2` (**Updates**, with live pending badge), `3` (**News**), `4` (**AppImages**).
- **5 Synced WCAG 2.2 AA Themes:** Light/Dark/System toggle plus `Ctrl+T` / `Ctrl+K` dark palettes (`Tokyo Night`, `Catppuccin Mocha`, `Nord`, `High Contrast`, `Crisp Light`).
- **Power-User Workflows:** Resizable split **Detail Pane** with clickable dependencies, syntax-highlighted AUR `PKGBUILD` preview, direct per-row **Build & update** for AUR updates, recent searches, `Ctrl+K` Command Palette, `s` Settings screen, and `pkexec` escalation.

---

## Configuration

Every pakmap surface shares **one layered 79-key TOML settings engine** (`zig/src/settings/`):

**Resolution priority:** Built-in Defaults → User (`~/.config/pakmap/config.toml`) → Project (`./pakmap.toml`) → `--config <PATH>`.

```bash
pakmap config list                     # all 79 keys + 5 env knobs with origin & apply mode
pakmap config get search.limit         # print effective resolved value
pakmap config set tui.preview_pane false
pakmap config unset tui.preview_pane   # revert back to default
pakmap config validate                 # check for unknown keys or invalid types
pakmap config docs                     # print full documented config.toml
```

Full reference across all **79 keys**: [`docs/settings.md`](docs/settings.md).

---

## Verification

```bash
bash scripts/version-sync.sh
appstreamcli validate --no-net --override cid-desktopapp-is-not-rdns=info gui/desktop/pakmap-gui.metainfo.xml
desktop-file-validate gui/desktop/pakmap-gui.desktop
(cd zig && zig fmt --check . && PAKMAP_SKIP_LIVE=1 zig build test --summary all && zig build && PAKMAP_SKIP_LIVE=1 python3 tests/parity/phase7_rpc.py)
(export PATH="$HOME/.local/bin:$PATH" && cd gui && pnpm typecheck && pnpm lint && pnpm test && pnpm build && pnpm exec playwright test)
(cd zig && zig build -Dgui=true -Doptimize=ReleaseSmall -Dcpu=baseline)
```

---

## Project Layout

```text
pakmap/
├── zig/                        # 100% Native Zig 0.17.1 core (CLI + libvaxis TUI + --rpc + GUI host)
│   ├── build.zig               # libalpm + libpcre2-8 translate-C + embedded gui/dist/ asset builder
│   ├── build.zig.zon           # Single source of truth for version + libvaxis & pure-zig-webui deps
│   ├── src/
│   │   ├── search/             # Parallel official repo (libalpm) & AUR (RPC v5) search
│   │   ├── sources/            # Flatpak adapter & memoized queries
│   │   ├── install/            # Repo, AUR, remove, refresh, upgrade, cache cleanup
│   │   ├── settings/           # 79-key catalog, layered resolver & atomic comment-preserving writer
│   │   ├── appimage/           # HTTPS + SHA-256 download, unsquashfs extract & desktop integration
│   │   ├── safety/             # Path, name, URL, FS & text validation boundaries
│   │   ├── tui/                # libvaxis TUI, 5 WCAG AA themes, Split Inspector & Settings Studio
│   │   └── gui/                # pure-zig-webui host, 23-command service, LRU/TTL cache & op streaming
│   └── tests/parity/           # 23-command RPC contract suite
├── gui/                        # React 19 + TypeScript + Vite 7 + Tailwind 4 desktop frontend
│   ├── src/                    # Virtualized StagedResults, SWR cache, 5 themes & zigGateway
│   ├── desktop/                # .desktop launcher, AppStream metadata, hicolor icons & screenshots
│   └── e2e/                    # 64 Playwright E2E specs + axe WCAG 2.1 AA audits
├── pakmap-landing/             # Next.js static site & interactive benchmark report
├── packaging/aur/              # Arch AUR PKGBUILDs for pakmap & pakmap-gui
├── scripts/                    # pakmap-update.sh, version-sync.sh, aur-publish-guard.sh
└── docs/                       # settings.md, release-workflow.md, SECURITY.md, context.md & brand assets
```

---

## Documentation & License

- [`docs/settings.md`](docs/settings.md) — Complete reference for all 79 settings keys and environment variables
- [`docs/release-workflow.md`](docs/release-workflow.md) — Versioning (SemVer), version sync, and release playbook
- [`docs/SECURITY.md`](docs/SECURITY.md) — Execution boundaries, trust model, and security policy
- [`docs/context.md`](docs/context.md) — Chronological engineering log of completed milestones

Licensed under the [MIT License](LICENSE).
