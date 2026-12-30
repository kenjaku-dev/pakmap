# pakmap — agent notes

## What lives where

- `zig/` — **Zig `0.17.1` native CLI + `libvaxis` (`v0.6.0`) TUI + `--rpc` engine** (v2.2.0 shipped `pakmap` binary, links `libalpm` + `libpcre2-8`): `zig/src/{model,alpm,search,safety,process,config,install,sources,appimage,settings,tui,rpc,cli,output,main}.zig` + parity suites in `zig/tests/parity/`. Verify with `cd zig && zig fmt --check . && PAKMAP_SKIP_LIVE=1 zig build test --summary all && zig build -Doptimize=ReleaseSmall -Dcpu=baseline`.
- `src/` + `tests/` — crate **`pakmap`**: Rust core library consumed by `pakmap-gui` (`default-features = false`) + reference golden snapshots (`tests/snapshots/tui/*.txt`) and Rust regression suites. Links `libalpm` — **Arch-only builds** (needs pacman 5.1+ / libalpm 16; assume the dev box is Arch).
- `gui/src-tauri/` — crate **`pakmap-gui`**: Tauri 2 backend, consumes `pakmap` with `default-features = false` (`use pakmap::...`). Commands are crate-private `fn`s — this is deliberate: local rustc 1.99 + the Tauri macro collide on `pub async fn` commands (E0255). Register every command in the `generate_handler![...]` list.
- `gui/` — frontend: React + Vite + Tailwind, own pnpm install; `gui/e2e/` = Playwright (55+ tests across 7 spec files, mock-gateway).
- `pakmap-landing/` — Next.js static marketing site, **separate pnpm install**, has its own auto-generated `AGENTS.md` about Next-version quirks.
- `packaging/aur/` — AUR PKGBUILDs (publish steps in the adjacent README).
- `src/settings/` + `gui/src-tauri/src/settings.rs` — **settings subsystem** (v0.10.0): one catalog (`src/settings/catalog.rs`, single source for keys/kinds/danger/apply), layered resolver, and the comment-preserving atomic writer; surfaced as CLI (`pakmap config …`), TUI (`src/tui/settings.rs` modal), and GUI IPC (crate-private commands). Generated reference **`docs/settings.md`** is drift-gated by a lib test — regenerate with `PAKMAP_REGEN_DOCS=1 cargo test --lib settings::command`.
- `docs/gui-architecture.md` — **source of truth for the IPC contract**, failure matrix, test truth table, runtime budgets. `docs/context.md` is the append-only log of completed build phases — append an entry there per finished phase.
- `docs/release-workflow.md` — **Git, GitHub, versioning (Strict Feature-Driven SemVer), and end-to-end release playbook**. Read it before committing, bumping versions, tagging, or publishing.

## Environment quirks

- pnpm is at `~/.local/bin` — `export PATH="$HOME/.local/bin:$PATH"` in every new shell or pnpm "doesn't exist".
- MSRV is pinned workspace-wide (`rust-version = 1.90` in `Cargo.toml`); local toolchain is far ahead (rustc 1.99).
- **Build acceleration lives in the user-global `~/.cargo/config.toml`** — `clang` as linker, `-fuse-ld=mold`, `target-cpu=native`, `rustc-wrapper = "sccache"`. The repo ships **no** `.cargo/config.toml` and CI containers install none of these: never commit linker/toolchain/wrapper config — it would break CI. sccache is user-local only; CI keeps `Swatinem/rust-cache` on `target/`.
- `[profile.dev]` ships `debug = "line-tables-only"` + `split-debuginfo = "unpacked"` (tracked, rustc-feature-only, CI-safe): slim debuginfo → faster debug links across both crates.
- `gui/` and `pakmap-landing/` each need their own `pnpm install --frozen-lockfile` (CI does `pnpm --dir gui ...`).
- Live integration tests (`tests/integration_search`, `make test`) need `sudo pacman -Sy` first; **`PAKMAP_SKIP_LIVE=1 cargo test --locked --lib` gives fully offline unit tests** (exactly how CI's rust job runs them).
- On Arch/CachyOS hosts with `libcrypto-awslc` installed (`/usr/lib/aws-lc/libcrypto.so`), set `AWS_LC_SYS_USE_SYSTEM=0` (exported by default in `Makefile`) so `aws-lc-sys` builds its vendored static library instead of colliding with `/usr/lib/libcrypto.so` under `mold`.
- Do not stage or delete `slide/` — untracked, user-owned material.

## Verification (full gate battery; CI mirrors it)

```bash
cargo fmt --all --check
cargo clippy --workspace --all-targets --locked -- -D warnings
cargo test --workspace --locked        # 567 tests (529 CLI/lib + 38 GUI crate)
(cd gui && pnpm typecheck && pnpm lint && pnpm test && pnpm build)   # vitest: 71
(cd gui && pnpm exec playwright test)
(cd pakmap-landing && pnpm sync-version && pnpm typecheck && pnpm lint && pnpm build)
(env PATH="$HOME/.local/bin:$PATH" make gui-release   # release GUI build with embedded assets; smoke separately, see "Boot smoke contract")
```
```
xvfb-run -a dbus-run-session -- env PAKMAP_GUI_SMOKE_MS=9000 ./target/release/pakmap-gui   # exit 0 expected
```

Order matters: fmt → clippy → tests; run e2e last. Run a single GUI test with `pnpm --dir gui exec playwright test e2e/theme.spec.ts`; single Rust test via `cargo -p` / `--test <name>` as usual.

The fast edit loop is `cargo check` / `cargo clippy` (no codegen) — reserve `cargo build` for when a binary is actually needed (smoke, install, GUI release). Measure phases with `make timings` (report in `target/cargo-timings/cargo-timing.html`). Installed user-level (`~/.local/bin`, via cargo — no sudo): `bacon` (save→check watch loop, `bacon --headless check` for non-TTY) and `cargo-nextest` (parallel tests — `cargo test` stays the CI command so results stay comparable).

## Non-obvious traps

- **Two binaries in the workspace**: bare `cargo install --git <repo>` fails ("multiple packages with binaries"); name the target — `cargo install --git ... --locked pakmap` for the CLI. The GUI is **not** cargo-installable (see next trap).
- **Tauri dev-mode trap**: release GUI builds MUST pass `--features tauri/custom-protocol`, else `generate_context!` skips embedding `dist/` and the webview loads the vite devUrl ("Connection refused"). This is how `make gui-release` and `release.yml` build.
- **Boot smoke contract**: `xvfb-run -a dbus-run-session -- env PAKMAP_GUI_SMOKE_MS=9000 ./target/release/pakmap-gui` — exit **0** = webview booted and issued IPC, exit **3** = no IPC (the devUrl failure mode above), exit **4** = IPC arrived past `PAKMAP_GUI_FPBUDGET_MS` (cold-start regression; unset var = no budget, release.yml enforces 3000). Both `ci.yml` (bare container = lib-less tray canary) and `release.yml` (installs `libayatana-appindicator` = tray-on canary) run it; don't remove either variant.
- `#![cfg_attr(test, allow(clippy::unwrap_used, ...))]` — `unwrap`/`expect` are `deny` in production code via root `[lints.clippy]`; integration test files re-allow at file top. No new unwraps in prod.
- **Version single source**: root `Cargo.toml` is it. `pakmap-landing/src/lib/version.ts` is auto-written by `scripts/sync-version.mjs` (predev/prebuild; commit the regenerated file). `tauri.conf.json` has no version field (inherits the crate). `gui/package.json`'s `version` is decorative and known-stale — leave it. `install.sh`'s `PAKMAP_VERSION` pin walks this same rule: **bump it in the SAME commit** as the Cargo version (README/INSTALL URLs too) so the script always matches its release; release.yml publishes `SHASUMS256.txt` and install.sh verifies against it.
- **CSP ↔ inline script coupling**: `tauri.conf.json` script-src sha256-allowlists the exact bytes of the inline theme-bootstrap script in `gui/index.html`. Editing that script means recomputing the hash or the app fails CSP on first paint.
- **IPC layering**: frontend code must import backend calls only through `gui/src/lib/ipc.ts` (facade); `VITE_PAKMAP_MOCK_IPC=1` routes to the scripted `mockIpc.ts` gateway (dev/E2E only; tree-shaken from prod bundle). Don't call `@tauri-apps/*` APIs from components.
- The system tray must degrade, never crash: `libappindicator-sys` panics (not errors) when `libayatana-appindicator`.so is absent — `setup_tray` catches that unwind and logs. Keep tray-less boot green in lib-less environments.

## Packaging & release

- Full Git, GitHub, SemVer decision matrix, and step-by-step release runbook live in **`docs/release-workflow.md`** — follow it for every version bump, tag, push, and shipped-artifact QA.
- Tag push `v*` → `release.yml` (Arch container): verify gate → CLI tarball + GUI install-layout tarball (`usr/` tree) → GitHub release with auto-notes. Both tarballs must receive the boot-smoke QA (download the shipped GUI tarball, run the xvfb smoke, expect exit 0).
- `pakmap-landing/**` → `pages.yml` deploys the site to GitHub Pages.
- `sudo make install-gui` requires `make gui-release` run **as your user first** (sudo's `secure_path` drops `~/.local/bin`); install targets are copy-only with a fail-fast guard.
- Release URLs in `README.md` and `scripts/version-sync.sh --fix` followers must be bumped in the same commit as the version bump.

## Conventions

- Feature passes: run the full gate battery first, then land as **one commit + one push** (owner's standing preference). Commits use `git -c user.name=achraf -c user.email=achraf@pacseek.local commit …`; the git identity `achraf <achraf@pacseek.local>` is expected in the log.
- GUI budget: shipped GUI binary ≤10.5M (raised from 10M in v0.10.0 by owner decision — the settings engine phase pushed the predicted shipped size ≈32 KB over the old gate even at zero added scope; measure after dependency changes). **fat `lto = true` is load-bearing for this**: measured locally (clang+native flags): fat = 9,967,144 B vs `lto = "thin"` = 12,074,952 B (+21%, over NFR). Do not change the LTO mode without a size re-check.
- gui styling: semantic Tailwind tokens (`--color-*` aliased to `--pk-*` primitives in `gui/src/index.css`); smallest text step `--text-nano`/`--text-2xs` (10–11px, no arbitrary sizes); icon buttons are 24×24 inside ≥40px touch targets.
