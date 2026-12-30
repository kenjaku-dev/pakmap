# pakmap — agent notes

## What lives where

- `zig/` — **100% Native Zig `0.17.1` core**: CLI + `libvaxis` (`v0.6.0`) TUI + headless `--rpc` server + native `WebKit2GTK 4.1` desktop host (`pakmap-gui`, with `-Dgui-backend=webui` fallback via `pure-zig-webui`). Links system `libalpm` + `libpcre2-8` via `addTranslateC`. Key modules: `zig/src/{model,alpm,search,safety,process,config,install,sources,appimage,settings,tui,rpc,gui,gui_main,cli,output,main}.zig` + parity suite in `zig/tests/parity/`.
- `gui/` — React 19 + Vite 7 + Tailwind CSS 4 desktop frontend (`base: "./"`), embedded into `pakmap-gui` at build time (`-Dgui=true`), communicates over `gui/src/lib/zigGateway.ts` (dual native `WebKit2GTK` + `pure-zig-webui` bridge); own pnpm install; `gui/e2e/` = Playwright (64 specs across 8 spec files, mock-gateway + `@axe-core/playwright`); desktop launcher, AppStream metadata & hicolor icons in `gui/desktop/`.
- `pakmap-landing/` — Next.js static marketing site & interactive benchmark report (`public/benchmark.html`), **separate pnpm install**, has its own `AGENTS.md`.
- `packaging/aur/` — AUR PKGBUILDs (`pakmap` + `pakmap-gui`).
- `scripts/` — `pakmap-update.sh` (CLI+TUI+GUI self-updater), `version-sync.sh` (single-source version checker/fixer), `aur-publish-guard.sh`, `check-release-assets.sh`.
- `docs/` — `settings.md` (79-key reference), `release-workflow.md` (Git/SemVer/release playbook), `SECURITY.md`, `context.md` (append-only milestone log), `img/` (brand logo, hero banner, screenshots).

## Environment quirks

- pnpm is at `~/.local/bin` — `export PATH="$HOME/.local/bin:$PATH"` in every new shell or pnpm "doesn't exist".
- Arch-only builds (needs `pacman >= 5.1` / `libalpm`, `pcre2`, `zig >= 0.17.1`).
- `gui/` and `pakmap-landing/` each need their own `pnpm install --frozen-lockfile`.
- Use `PAKMAP_SKIP_LIVE=1` for fully offline Zig tests (no pacman DB / AUR network needed).
- Do not stage or delete `slide/` — untracked, user-owned material.

## Verification (full gate battery; CI mirrors it)

```bash
bash scripts/version-sync.sh
appstreamcli validate --no-net --override cid-desktopapp-is-not-rdns=info gui/desktop/pakmap-gui.metainfo.xml
desktop-file-validate gui/desktop/pakmap-gui.desktop
(cd zig && zig fmt --check . && PAKMAP_SKIP_LIVE=1 zig build test --summary all && zig build && PAKMAP_SKIP_LIVE=1 python3 tests/parity/phase7_rpc.py)
(export PATH="$HOME/.local/bin:$PATH" && cd gui && pnpm typecheck && pnpm lint && pnpm test && pnpm build && pnpm exec playwright test)
(cd zig && zig build -Dgui=true -Doptimize=ReleaseSmall -Dcpu=baseline)
(export PATH="$HOME/.local/bin:$PATH" && cd pakmap-landing && pnpm sync-version && pnpm typecheck && pnpm lint && pnpm build)
```

## Non-obvious traps

- **Version single source**: `zig/build.zig.zon` (`.version = "..."`) is the single source of truth. Run `bash scripts/version-sync.sh --fix` after bumping to sync `zig/src/version.zig`, `gui/src/lib/mockIpc.ts`, `install.sh`, `pakmap-landing/src/lib/version.ts`, and `packaging/aur/*/PKGBUILD` in the SAME commit.
- **Portable releases**: ALWAYS pass `-Dcpu=baseline` to `zig build -Doptimize=ReleaseSmall` so release binaries never emit host-only AVX-512 instructions.
- **Boot smoke contract**: `PAKMAP_SKIP_LIVE=1 PAKMAP_GUI_SMOKE_MS=15000 xvfb-run -a ./zig/zig-out/bin/pakmap-gui` — exit **0** = webview booted and issued `get_config_flags` IPC, exit **3** = no IPC, exit **4** = exceeded `PAKMAP_GUI_FPBUDGET_MS` (`PAKMAP_GUI_PROFILE=1` prints ms stage timings).
- **IPC layering**: frontend components must import backend calls only through `gui/src/lib/ipc.ts` (facade); `VITE_PAKMAP_MOCK_IPC=1` routes to `mockIpc.ts` (dev/E2E only; tree-shaken from prod).
- **Binary budget**: both `pakmap-zig` and `pakmap-gui` ship under **2.0 MB** (`ReleaseSmall -Dcpu=baseline`, release ceiling `4.0 MB`).

## Conventions

- Feature passes: run the full gate battery first, then land as **one commit + one push**.
- Commits use `git -c user.name=achraf -c user.email=achraf@pacseek.local commit …`.
- GUI styling: semantic Tailwind tokens (`--color-*` aliased to `--pk-*` primitives in `gui/src/index.css`) across 5 WCAG 2.2 AA themes (`Tokyo Night`, `Catppuccin Mocha`, `Nord`, `High Contrast`, `Crisp Light`).
