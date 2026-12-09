<div align="center">

<img src="docs/img/pakmap-banner.jpg" alt="pakmap — Arch Linux Package Explorer" width="840" />

<br />
<br />

# pakmap

**One fast package explorer for Arch Linux — Official Repos (`libalpm`), AUR (`RPC v5`), Flatpak, and AppImage.**

*Scriptable CLI &nbsp;·&nbsp; Keyboard-First TUI (`ratatui`) &nbsp;·&nbsp; Native Desktop GUI (`Tauri 2`)*

<br />

[![CI](https://github.com/kenjaku-dev/pakmap/actions/workflows/ci.yml/badge.svg)](https://github.com/kenjaku-dev/pakmap/actions/workflows/ci.yml)
[![Release](https://github.com/kenjaku-dev/pakmap/actions/workflows/release.yml/badge.svg)](https://github.com/kenjaku-dev/pakmap/releases)
[![Website](https://img.shields.io/badge/Website-Landing%20%26%20Docs-22c55e?style=flat)](https://kenjaku-dev.github.io/pakmap/)
[![Benchmarks](https://img.shields.io/badge/Benchmarks-Report-38bdf8?style=flat)](https://kenjaku-dev.github.io/pakmap/benchmark.html)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
![Arch Linux](https://img.shields.io/badge/Arch%20Linux-pacman%205.1%2B-1793d1?logo=archlinux&logoColor=white)
![Rust](https://img.shields.io/badge/Rust-1.90%2B-orange?logo=rust&logoColor=white)

<p>
  <a href="#preview">Preview</a> &nbsp;•&nbsp;
  <a href="#installation">Install</a> &nbsp;•&nbsp;
  <a href="#usage">Usage</a> &nbsp;•&nbsp;
  <a href="#tui-keybindings">Keybindings</a> &nbsp;•&nbsp;
  <a href="#desktop-gui">Desktop GUI</a> &nbsp;•&nbsp;
  <a href="#appimage-integration">AppImage</a> &nbsp;•&nbsp;
  <a href="#configuration">Config</a> &nbsp;•&nbsp;
  <a href="#documentation">Docs</a>
</p>

</div>

---

**pakmap** brings official pacman repositories (directly via `libalpm`), the AUR (`RPC v5`), Flatpak, and local AppImages into a single fast Rust toolset—usable as a scriptable CLI with JSON output, an interactive terminal UI, or a lightweight Tauri 2 desktop application.

## Why pakmap

| Surface | Key Capabilities | Entry Point |
|---|---|---|
| **Unified Search & CLI** | Concurrent queries across Official Repos, AUR, and Flatpak; `--sort` (`relevance`, `name`, `votes`, `popularity`, `version`), `--by`, `--regex`, `--installed-only`, and machine-readable `--json` | `pakmap <query>` |
| **Interactive TUI** | 3-tab terminal workspace (**Search**, **Installed**, **Updates**), live CJK-safe filter (`F`), 5-way sort cycle (`T`), command palette (`Ctrl+P`), op log (`L`), history (`H`), OSC 52 copy (`y`), in-app settings (`S`) | `pakmap` / `pakmap --tui` |
| **Desktop GUI** | Native Tauri 2 companion (`~10.4 MB` release binary), 4 tabs (**Search**, **Installed**, **Updates**, **News**), `Ctrl+K` palette, PKGBUILD viewer with syntax highlighting, `pkexec` escalation, system tray | `pakmap-gui` |
| **AppImage Manager** | HTTPS download with SHA-256 verification, static `unsquashfs` inspection & desktop integration (never executes untrusted binaries), clean receipt-tracked removal | `pakmap appimage …` |
| **Unified Settings & Safety** | One layered TOML engine (**79 keys** + **5 env knobs**) across CLI/TUI/GUI, atomic comment-preserving writes, `--readonly` mode, Arch news guard before upgrades, dry-run cache cleanup | `pakmap config …` |

---

## Preview

<table>
  <tr>
    <td width="50%" align="center">
      <strong>Desktop GUI (Tauri 2 companion)</strong><br /><br />
      <img src="gui/desktop/screenshots/pakmap-search.png" alt="pakmap Desktop GUI — Search workspace" />
    </td>
    <td width="50%" align="center">
      <strong>Terminal UI (ratatui)</strong><br /><br />
      <img src="docs/img/tui-search-keepassxc.png" alt="pakmap TUI — searching keepassxc across repos and AUR" />
    </td>
  </tr>
</table>

<details>
<summary>More previews: Desktop Updates workspace &amp; text-only TUI layout</summary>

<p align="center">
  <img src="gui/desktop/screenshots/pakmap-updates.png" alt="pakmap Desktop GUI — Updates workspace" width="760" />
</p>

```text
  Search (install)  │  Installed (remove)  │  Updates
╭ Search ──────────────────────────────────────────────────────────────────────╮
│ keepassxc                                                                    │
╰──────────────────────────────────────────────────────────────────────────────╯
╭ Results ─────────────────────────────────────────────────────────────────────╮
│ ▸ [extra] keepassxc       2.7.10-1  Cross-platform password manager  [inst]  │
│   [aur]   keepassxc-git   2.7.x-1   KeePassXC git build (★ 42)               │
╰──────────────────────────────────────────────────────────────────────────────╯
Ready — 2 results
 Enter:install i:info S:settings F:filter Tab:remover ?:help q:quit
```

</details>

---

## Installation

### 1. Installer Script (Recommended — Prebuilt Releases)

[`install.sh`](install.sh) installs or cleanly upgrades prebuilt `x86_64` release artifacts and verifies downloads against the release `SHASUMS256.txt`:

```bash
git clone https://github.com/kenjaku-dev/pakmap.git && cd pakmap
./install.sh              # installs/updates CLI (+ GUI automatically if already installed)
./install.sh --gui        # install or update both CLI and Desktop GUI
./install.sh --user       # no sudo: installs into ~/.local/bin and ~/.local/share
./install.sh --latest     # fetch the newest GitHub release instead of pinned v0.13.1
./install.sh --check      # print pinned vs installed vs latest versions without modifying files
```

<details>
<summary>Additional <code>install.sh</code> flags</summary>

- `--no-gui` — install/update only the CLI even if `pakmap-gui` is present
- `--prefix <dir>` — custom system prefix (default `/usr/local`)
- `--no-sync` — skip the best-effort pacman sync DB refresh check
- `--yes` / `-y` — non-interactive confirmation for install steps

</details>

### 2. Desktop GUI Tarball (`v0.13.1`) or Source Build

Each GitHub release ships `pakmap-gui-0.13.1-x86_64-linux.tar.gz` containing the `usr/` install tree (`pakmap-gui` binary, `.desktop` file, AppStream metadata, screenshots, and `hicolor` PNG icons):

```bash
# Prebuilt GitHub release tarball (run as root or extract with sudo tar -C /)
tar xzf pakmap-gui-0.13.1-x86_64-linux.tar.gz -C /

# Or build and install from source (run make gui-release as your regular user first):
env PATH="$HOME/.local/bin:$PATH" make gui-release
sudo make install-gui
```

> [!IMPORTANT]
> Always build the release GUI via `make gui-release` (which passes `--features tauri/custom-protocol`). Compiling `pakmap-gui` in release mode without that feature embeds no `dist/` bundle and causes the webview to show `"Connection refused"`.

### 3. CLI From Source (`cargo` / `Makefile` / `update.sh`)

```bash
# Install CLI directly with Cargo (package target required since the workspace holds 2 binaries)
cargo install --git https://github.com/kenjaku-dev/pakmap --locked pakmap

# Or install CLI + bash/zsh/fish completions + man page from a local clone:
make install

# Existing source checkout fast-forward updater:
./update.sh               # rebuild CLI + sudo reinstall to /usr/local/bin
./update.sh --user        # rebuild + reinstall to ~/.cargo/bin (no sudo)
./update.sh --gui         # also rebuild + reinstall pakmap-gui
```

### 4. AUR PKGBUILDs & System Dependencies

Release-ready Arch packaging templates live in [`packaging/aur/pakmap/`](packaging/aur/pakmap/) and [`packaging/aur/pakmap-gui/`](packaging/aur/pakmap-gui/). Maintainers can run the release preflight check with `make aur-guard V=v0.13.1`.

| Target | Required Dependencies | Optional Dependencies |
|---|---|---|
| **CLI / TUI (`pakmap`)** | `pacman >= 5.1` (`libalpm`), `pacman-contrib` (`paccache`), `git`, `base-devel` (Rust `>= 1.90` to build) | `flatpak` (Flatpak search/ops), `squashfs-tools` (`unsquashfs` for `pakmap appimage`) |
| **Desktop GUI (`pakmap-gui`)** | Above + `webkit2gtk-4.1`, `gtk3`, `polkit` (`pkexec`) (`nodejs` + `pnpm` to build) | `libayatana-appindicator` (system tray; degrades cleanly if absent), `flatpak` |

---

## Usage

### Search & Inspection (CLI)

```bash
pakmap firefox                         # search official repos + AUR + Flatpak
pakmap neovim --source aur --sort votes --limit 20
pakmap wayland --by depends --regex    # regex search over AUR depends field
pakmap ripgrep --installed-only --json # machine-readable JSON for installed repo hits
pakmap --info keepassxc --json         # inspect exact package across repo / AUR / Flatpak
```

### Maintenance Shortcuts (CLI)

```bash
pakmap --updates                       # list pending updates across official repos & AUR
pakmap --orphans                       # list orphaned dependency packages
pakmap --stats                         # explicit vs dependency counts, orphans, cache stats
pakmap --refresh                       # refresh pacman sync DBs (prompts on TTY)
pakmap --upgrade                       # upgrade system (honors Arch news guard)
pakmap --clean --keep 2 --dry-run      # preview reclaimable package cache space
pakmap --remove <pkg>                  # uninstall repo/AUR package or Flatpak app-ID
pakmap --readonly firefox              # strict read-only browse mode (blocks mutations)
```

### Shell Completions & Man Page

```bash
pakmap --generate-completions bash > ~/.local/share/bash-completion/completions/pakmap
pakmap --generate-completions zsh  > ~/.local/share/zsh/site-functions/_pakmap
pakmap --generate-completions fish > ~/.config/fish/completions/pakmap.fish
pakmap --generate-man | sudo tee /usr/local/share/man/man1/pakmap.1 >/dev/null
```

Supports `bash`, `zsh`, `fish`, `elvish`, and `powershell`.

---

## TUI Keybindings

Launch the terminal workspace with `pakmap` (interactive TTY) or `pakmap --tui`.

| Context | Key | Action |
|---|---|---|
| **Global** | `Tab` / `BackTab` | Cycle tabs: **Search** → **Installed** → **Updates** |
| | `/` / `Esc` | Focus search bar / toggle Search ↔ Results focus |
| | `F5` / `Ctrl+R` | Refresh pacman sync databases (`sudo pacman -Sy`, with confirm) |
| | `Ctrl+P` | Open Command Palette (fuzzy filter & execute any TUI action) |
| | `S` / `L` / `H` | Open **Settings** modal (79 keys) / **Operation Log** / **Query History** |
| | `?` / `q` | Toggle Help modal / quit |
| **Search** | `type + Enter` | Query repos + AUR + Flatpak concurrently |
| | `Enter` / `i` / `r` | Install selected package / inspect details & deps / re-run search |
| **Installed** | `Enter` / `d` / `x` | Remove selected installed package |
| | `o` / `c` / `i` | Toggle orphans-only filter / clean package cache / inspect details |
| **Updates** | `Enter` / `U` / `c` | Upgrade one / upgrade all (respects Arch news guard) / clean cache |
| **Filter & Sort** | `F` | Live filter visible list (works with CJK names; `Enter` pins, `Esc`/`F` clears) |
| | `T` | Cycle sort order (when idle): `arrival → name → repo → version → votes` |
| **Navigation & Popups** | `↑↓` / `j` `k` / `g` `G` | Move row, scroll long popups, jump to top/bottom (`PageUp`/`PageDown`, `Home`/`End`) |
| | `y` | Copy focused package name to clipboard via OSC 52 |

<details>
<summary>Golden TUI snapshots (12 verified terminal layouts in <code>tests/snapshots/tui/</code>)</summary>

All TUI views and modals are regression-tested against golden layout snapshots in [`tests/snapshots/tui/`](tests/snapshots/tui/) covering `60x14` minimum floors through `200x50` wide terminals:

- `search_empty_60x14.txt`, `search_results_80x24.txt`, `search_preview_120x30.txt`, `search_wide_200x50.txt`
- `installed_80x24.txt`, `updates_80x24.txt`, `settings_60x14.txt`, `help_80x24.txt`, `info_80x24.txt`
- `confirm_80x24.txt`, `message_error_80x24.txt`, `no_color_ascii_80x24.txt`

See [`docs/tui.md`](docs/tui.md) for contrast, glyph set, row density, and accessibility rules.

</details>

---

## Desktop GUI

`pakmap-gui` shares core Rust models, search sources, safety validators, and the configuration engine with the CLI/TUI (`default-features = false` on `pakmap`), paired with a React + TypeScript + Vite frontend over Tauri 2 IPC.

- **Keyboard-first workspaces:** Switch tabs with `1` (**Search**), `2` (**Installed**), `3` (**Updates**), `4` (**News**); open the command palette with `Ctrl+K`; view all shortcuts with `?`; open Settings with `s`; focus search with `/`; move rows with `j`/`k` or `↑`/`↓`; inspect with `Enter`; trigger primary action with `i`.
- **Safe elevation & previews:** Uses Polkit (`pkexec`) cleanly for privileged pacman transactions, inspects AUR `PKGBUILD` files with built-in syntax highlighting before builds, surfaces Arch Linux news warnings before system upgrades, and integrates AppImages from the dedicated GUI view.
- **Resilient tray:** System tray support uses `libayatana-appindicator` when present and unwinds safely without crashing in tray-less environments.

---

## AppImage Integration

`pakmap appimage` integrates AppImages into your desktop launcher without executing untrusted AppImage binaries during inspection:

```bash
# Download over HTTPS, verify SHA-256 checksum, inspect SquashFS via unsquashfs, and integrate
pakmap appimage install https://example.org/Tool.AppImage --sha256 <hex>

# Integrate an already-downloaded local AppImage
pakmap appimage integrate ~/Downloads/Tool.AppImage

# Inspect tracked installations or cleanly delete binary + icon + .desktop + receipt
pakmap appimage list
pakmap appimage remove <app-id>
```

Requires `squashfs-tools` (`unsquashfs`) installed on the host.

---

## Configuration

Every pakmap interface reads from the **same layered settings catalog** (`src/settings/`):

**Resolution priority:** **Built-in Defaults** &rarr; **User File** (`~/.config/pakmap/config.toml`) &rarr; **Project File** (`./pakmap.toml`) — or pass `--config <PATH>` per invocation.

Writes are atomic, protected by an on-disk fingerprint conflict check, and preserve user comments and whitespace via lexical line editing. Project configs (`./pakmap.toml`) apply to `search`, `tui`, and `theme` sections by default; `[behavior]` overrides from a project file require `PAKMAP_TRUST_PROJECT=1`.

### CLI Settings Commands

```bash
pakmap config list                     # show all 79 settings + 5 env knobs with origin, apply mode & danger tag
pakmap config get search.limit         # print effective resolved value
pakmap config set tui.preview_pane false
pakmap config unset tui.preview_pane   # revert key back to inherited default
pakmap config validate                 # detect unknown keys, invalid types, and deprecated aliases
pakmap config path                     # show resolved user & project file paths
pakmap config docs                     # print full generated example TOML (--init-config writes user file)
```

### Environment Variables

| Variable | Purpose |
|---|---|
| `PAKMAP_NOCONFIRM=1` | Skip interactive confirmations (`makepkg`, remove, refresh, upgrade, clean, Flatpak) |
| `PAKMAP_TRUST_PROJECT=1` | Trust `./pakmap.toml` completely, including `[behavior]` settings |
| `PAKMAP_SKIP_LIVE=1` | Run offline unit tests without hitting pacman sync DBs or live AUR endpoints |
| `PAKMAP_GUI_SMOKE_MS` | Cold-boot smoke deadline in milliseconds used by CI boot verification |
| `PAKMAP_GUI_FPBUDGET_MS` | First-IPC latency budget in milliseconds (CI release enforces `3000`) |

Full reference across all **79 keys** and write semantics: [`docs/settings.md`](docs/settings.md).

---

## Performance & Verification

| Metric | Measured Value | Details |
|---|---|---|
| **Installed Binary Footprint** | `~7.04 MB` CLI · `~10.37 MB` GUI | Stripped release (`opt-level = "z"`, fat LTO); GUI strictly enforced under `10.5 MB` |
| **Warm `package_info` IPC** | `~8 ms` warm (`0.9 s` cold) | Blocking pool `libalpm` + cached local DB queries ([`docs/gui-architecture.md`](docs/gui-architecture.md)) |
| **Incremental Rebuild Speedup** | `-54%` (per benchmark report) | Isolated `cli`/`tui` feature flags from `pakmap-gui` + workspace Cargo `resolver = "3"` |
| **Automated Test Coverage** | **698 tests** (`568` Rust + `71` Vitest + `59` E2E) | Includes accessibility & golden TUI layout suites ([interactive benchmark](https://kenjaku-dev.github.io/pakmap/benchmark.html)) |

<details>
<summary>Run the full verification suite locally</summary>

```bash
cargo fmt --all --check
cargo clippy --workspace --all-targets --locked -- -D warnings
PAKMAP_SKIP_LIVE=1 cargo test --workspace --locked
(export PATH="$HOME/.local/bin:$PATH" && cd gui && pnpm typecheck && pnpm lint && pnpm test && pnpm build)
(export PATH="$HOME/.local/bin:$PATH" && cd gui && pnpm exec playwright test)
```

</details>

---

## Troubleshooting

<details>
<summary>Official repository searches return 0 packages</summary>

The local pacman sync databases are missing or empty. Run `sudo pacman -Sy`, `pakmap --refresh`, or press `F5` / `Ctrl+R` inside the TUI.

</details>

<details>
<summary>Self-built <code>pakmap-gui</code> shows "Connection refused" in the window</summary>

Release GUI binaries must embed frontend `dist/` via `--features tauri/custom-protocol`. Rebuild with `make gui-release` instead of plain `cargo build --release -p pakmap-gui`.

</details>

<details>
<summary><code>sudo make install-gui</code> fails with <code>pnpm: command not found</code></summary>

`sudo`'s `secure_path` strips `~/.local/bin`. Run `make gui-release` as your normal user first, then run `sudo make install-gui` (install targets only copy built artifacts).

</details>

<details>
<summary>Linker collision with <code>/usr/lib/libcrypto.so</code> on Arch / CachyOS</summary>

If `libcrypto-awslc` is installed alongside OpenSSL, export `AWS_LC_SYS_USE_SYSTEM=0` (enabled by default inside [`Makefile`](Makefile)) so `aws-lc-sys` compiles statically.

</details>

<details>
<summary>Tray icon does not appear or <code>y</code> clipboard copy stays empty</summary>

- **System tray:** Requires `libayatana-appindicator` at runtime; when missing, pakmap logs the degraded tray state cleanly instead of crashing.
- **Clipboard (`y`):** Uses terminal OSC 52 escape sequences; multiplexers such as `tmux` may require `set -g allow-passthrough on`.

</details>

---

## Project Layout

```text
pakmap/
├── src/                        # pakmap crate (core lib + clap CLI + ratatui TUI)
│   ├── search/                 # concurrent repo (libalpm) & AUR (RPC v5) search
│   ├── sources/                # Flatpak source adapter
│   ├── install/                # repo, AUR, remove, refresh, upgrade, cache clean
│   ├── settings/               # 79-key catalog, layered resolver & atomic TOML writer
│   ├── appimage/               # HTTPS + SHA-256 download, unsquashfs extract & desktop integration
│   ├── safety/                 # path, name, URL, FS & text validation boundaries
│   └── tui/                    # ratatui app state, keybindings, settings modal & ui/ views
├── gui/                        # Tauri 2 desktop app
│   ├── src/                    # React + TypeScript + Vite frontend & ipc.ts facade
│   ├── src-tauri/src/          # crate-private Tauri commands (appimage, ops, pkgbuild, settings)
│   └── e2e/                    # 7 Playwright E2E spec suites + accessibility checks
├── pakmap-landing/             # Next.js static site & interactive benchmark dashboard
├── packaging/aur/              # PKGBUILD templates for pakmap and pakmap-gui
├── tests/                      # CLI/lib/TUI integration tests + 12 golden TUI snapshots
├── scripts/                    # version-sync.sh, aur-publish-guard.sh, release asset checks
└── docs/                       # Architecture specs, settings catalog, TUI notes & release runbook
```

---

## Documentation

| Document | Description |
|---|---|
| [`docs/tui.md`](docs/tui.md) | TUI design principles, contrast, row density, and golden snapshot contract |
| [`docs/settings.md`](docs/settings.md) | Drift-gated generated reference for all 79 settings keys and 5 env knobs |
| [`docs/gui-architecture.md`](docs/gui-architecture.md) · [`HTML`](docs/gui-architecture.html) | Tauri 2 IPC contract, cold-start budgets, error matrix & architecture visual |
| [`docs/release-workflow.md`](docs/release-workflow.md) | Git conventions, SemVer rules, version sync, and release QA playbook |
| [`docs/CONTRIBUTING.md`](docs/CONTRIBUTING.md) | Local toolchain setup, lint gates, and contributor guidelines |
| [`docs/SECURITY.md`](docs/SECURITY.md) | Command execution boundaries, trust model, and vulnerability reporting |
| [`docs/context.md`](docs/context.md) | Append-only chronological history of completed milestones |

---

## Contributing & License

Contributions are welcome — please read [`docs/CONTRIBUTING.md`](docs/CONTRIBUTING.md) before opening a pull request.

Licensed under the [MIT License](LICENSE).
