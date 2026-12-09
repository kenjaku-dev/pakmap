# pakmap — Agent Git, GitHub & Release Playbook

Operational handbook for coding agents handling version control, GitHub workflows, semantic versioning, and releases in `pakmap`.

---

## 1. General Git & GitHub Rules

### Workspace hygiene
- Check `git status --short` before staging. Stage only files belonging to the active task.
- Keep untracked owner-owned files untouched: never stage, modify, or delete `slide/` or `setup-rust-build.sh`.
- Never commit `.cargo/config.toml` or local linker/wrapper settings (`mold`, `clang`, `sccache`); CI runs on stock Arch containers.
- Keep `Cargo.lock` in sync whenever `Cargo.toml` or workspace crate versions change.

### Commit rules
- Follow Conventional Commits:
  - `feat:` — user-visible capability or new surface
  - `fix:` — bug fix or safety hardening
  - `perf:` — build-time or runtime performance improvement
  - `refactor:` — internal restructuring with no behavior change
  - `docs:` — documentation, diagrams, or agent playbooks
  - `chore:` — version bumps, CI/release plumbing, dependency hygiene
- Always commit with the repository's expected author identity:
  ```bash
  git -c user.name=achraf -c user.email=achraf@pacseek.local commit -m "<type>: <concise summary>"
  ```
- **One commit + one push per completed feature pass or release:** run the full verification gate battery *before* committing, then land the verified pass cleanly instead of pushing incremental WIP commits.

### History & remote safety
- Never run `git push --force` or `git push --force-with-lease` on `main`.
- Never delete, move, or re-tag a published `v*` release tag — `release.yml` tarballs, `SHASUMS256.txt`, and `install.sh` pins depend on immutable tags. If a released tag has a bug, fix forward with a new patch release (`vX.Y.(Z+1)`).
- Never use `git reset --hard` or `git checkout -- .` without explicit user confirmation.
- Never commit secrets, tokens, or personal credentials.

### GitHub checks (`gh`)
- After pushing `main` or a tag, verify workflow status with `gh`:
  ```bash
  gh run list --limit 5
  gh run watch <run-id>
  gh release view vX.Y.Z
  ```
- Do not consider a push or release complete until CI (`ci.yml`) and, for tags, Release (`release.yml`) and Pages (`pages.yml`, when `pakmap-landing/**` changed) report `completed / success`.

---

## 2. Versioning Policy — Strict Feature-Driven SemVer

`pakmap` uses **Strict Feature-Driven SemVer** (`MAJOR.MINOR.PATCH`). Choose the bump strictly from what ships in the release:

| Bump | Target | When to use | Concrete `pakmap` examples |
| :--- | :--- | :--- | :--- |
| **PATCH** | `0.X.(Y+1)` | Bug fixes, safety hardening, build/runtime optimizations, dead-code removal, internal refactoring, docs/playbook updates, and small backwards-compatible CLI/TUI enhancements on existing surfaces. | `v0.13.1`: Cargo feature gating (`-80` GUI crates), `app.rs`/`main.rs` decomposition, `--config` strict errors, `--installed-only` empty query, `--sort` CLI flag, TUI `SortCycle::VotesDesc`, `docs/release-workflow.md`. |
| **MINOR** | `0.(X+1).0` | Major new user-facing features, new screens/tabs/subcommands, major UI/UX overhauls, new IPC commands, or (while `< 1.0.0`) intentional breaking config/CLI changes with migration notes. | `v0.13.0`: five-phase GUI design overhaul, `Ctrl+K` command palette, `theme.preset` catalog key, `UpdatesScreen` orphan management. `v0.12.0`: five-phase TUI redesign & golden snapshots. |
| **MAJOR** | `(X+1).0.0` | Stability milestone (`1.0.0` public CLI/JSON/IPC compatibility promise), or breaking changes once `>= 1.0.0` (removed flags, incompatible JSON/IPC wire schema, dropped config format). | `v1.0.0`: formal stabilization of CLI `--json` schemas, Tauri IPC contract, and settings catalog. |

### Tie-breakers
- **Mixed fixes + small ergonomic flag on an existing command** → `PATCH`.
- **New subcommand, new GUI tab, new backend source, or new catalog section** → `MINOR`.
- **Docs-only commit** (e.g., landing page or architecture HTML refresh with no binary change) → commit and push to `main` without cutting a tag; tag only when releasing a version bump.
- **Direct release model:** once the full verification gate battery passes and the user has approved the plan/release, tag and push directly on `main` (no long-lived staging branch required).

### Version single-source contract
Root `Cargo.toml` (`[package] version`) is the **single source of truth**.

1. **Automated followers** — updated by `bash scripts/version-sync.sh --fix` (verified by `bash scripts/version-sync.sh`):
   - `gui/src-tauri/Cargo.toml` (`[package] version`)
   - `gui/src/lib/mockIpc.ts` (`app_version`)
   - `install.sh` (`PAKMAP_VERSION`)
   - `pakmap-landing/src/lib/version.ts` (`PAKMAP_VERSION`)
   - `packaging/aur/pakmap/PKGBUILD` and `packaging/aur/pakmap-gui/PKGBUILD` (`pkgver`)
2. **Release-commit followers** — update in the **same commit** as the `Cargo.toml` bump:
   - `Cargo.lock` (refresh with `cargo check --workspace`)
   - `README.md` & `INSTALL.md` (download tarball URLs and version callouts)
   - `Makefile` (if any version banner/comment references it)
   - `gui/desktop/pakmap-gui.metainfo.xml` (update screenshot tag URLs to `vX.Y.Z`)
   - `docs/gui-architecture.md` & `docs/gui-architecture.html` (header badge, metrics, test counts, binary sizes)
   - `pakmap-landing/public/benchmark.html` (append release measurement row/chart point)
   - `context.md` (append completed phase entry)
3. **Intentionally excluded:** `gui/src-tauri/tauri.conf.json` (inherits crate version) and `gui/package.json` (decorative, leave untouched).

---

## 3. End-to-End Release Runbook

Execute steps in exact order. Stop and fix on any red check.

### Step 1 — Pre-bump code & doc readiness
- Verify all planned code changes, tests, and user-facing docs (`README.md`, `docs/tui.md`, `docs/settings.md` if catalog changed) are complete.
- If `src/settings/catalog.rs` changed, regenerate `docs/settings.md`:
  ```bash
  PAKMAP_REGEN_DOCS=1 cargo test --lib settings::command
  ```

### Step 2 — Version bump & follower sync
1. Edit `[package] version = "X.Y.Z"` in root `Cargo.toml`.
2. Sync automated followers and verify:
   ```bash
   bash scripts/version-sync.sh --fix
   bash scripts/version-sync.sh
   ```
3. Refresh `Cargo.lock` (`AWS_LC_SYS_USE_SYSTEM=0 cargo check --workspace`).
4. Update release-commit followers (`README.md`, `INSTALL.md`, `gui/desktop/pakmap-gui.metainfo.xml`, `docs/gui-architecture.{md,html}`, `pakmap-landing/public/benchmark.html`, `context.md`).

### Step 3 — Full verification gate battery
Run in exact order (`fmt → clippy → tests → frontend → e2e → landing → release build → smoke`):

```bash
export PATH="$HOME/.local/bin:$PATH"
export AWS_LC_SYS_USE_SYSTEM=0

# 1. Rust fmt, clippy, workspace tests
cargo fmt --all --check
cargo clippy --workspace --all-targets --locked -- -D warnings
PAKMAP_SKIP_LIVE=1 cargo test --workspace --locked

# 2. GUI frontend + Playwright E2E
(cd gui && pnpm typecheck && pnpm lint && pnpm test && pnpm build)
(cd gui && pnpm exec playwright test)

# 3. Landing site
(cd pakmap-landing && pnpm sync-version && pnpm typecheck && pnpm lint && pnpm build)

# 4. Freedesktop metadata & version sync
appstreamcli validate --no-net --override cid-desktopapp-is-not-rdns=info gui/desktop/pakmap-gui.metainfo.xml
desktop-file-validate gui/desktop/pakmap-gui.desktop
bash scripts/version-sync.sh

# 5. Release binaries + size budget + xvfb boot smoke
make release
make gui-release
stat -c '%s %n' target/release/pakmap target/release/pakmap-gui
xvfb-run -a dbus-run-session -- env PAKMAP_GUI_SMOKE_MS=9000 PAKMAP_GUI_FPBUDGET_MS=3000 ./target/release/pakmap-gui
```

**Completion criteria:**
- Every command exits `0`.
- `target/release/pakmap-gui` size is `<= 10,500,000` bytes (fat LTO intact).
- Boot smoke exits `0` (exit `3` = missing `tauri/custom-protocol` embedded assets; exit `4` = exceeded `PAKMAP_GUI_FPBUDGET_MS`).
- Record the exact measured binary sizes and test counts in `docs/gui-architecture.{md,html}`, `pakmap-landing/public/benchmark.html`, and `context.md` before committing (if `pakmap-landing/` files were updated after step 3.3, re-run the `pakmap-landing` build once before committing).

### Step 4 — Commit, tag, and push (single push)
```bash
git status --short   # verify slide/ and setup-rust-build.sh are NOT staged
git add <verified release files>
git -c user.name=achraf -c user.email=achraf@pacseek.local commit -m "chore(release): vX.Y.Z — <short summary>"
git -c user.name=achraf -c user.email=achraf@pacseek.local tag -a vX.Y.Z -m "pakmap vX.Y.Z"
git push origin main vX.Y.Z
```

### Step 5 — Post-push CI & shipped-artifact QA
1. Watch `ci.yml`, `release.yml`, and (when `pakmap-landing/**` changed) `pages.yml` until all succeed via `gh run list` / `gh run watch`.
2. Download the shipped release tarballs and `SHASUMS256.txt` into a scratch directory under `/tmp`, verify checksums (`sha256sum -c SHASUMS256.txt`), verify `./pakmap --version` equals `pakmap X.Y.Z`, and run the xvfb smoke test against the shipped `pakmap-gui` binary (expect exit `0`).
3. Verify AUR readiness (manual publish stays with the owner's SSH key):
   ```bash
   bash scripts/aur-publish-guard.sh vX.Y.Z --network
   ```

### Step 6 — Local machine install (when requested by owner)
Install the freshly built release binaries and desktop/shell assets into `$HOME/.local` (no sudo required):
```bash
install -Dm755 target/release/pakmap "$HOME/.local/bin/pakmap"
make install-assets PREFIX="$HOME/.local"
make install-gui PREFIX="$HOME/.local"
"$HOME/.local/bin/pakmap" --version   # must print: pakmap X.Y.Z
```
