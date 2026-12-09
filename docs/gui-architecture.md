# pakmap GUI — architecture & IPC contract

Phase AB record (2026-10-17, base `main @ 961baaa`). Decision locked: **Tauri 2.12 shell
over the existing `pakmap` core library** — React 19 + TypeScript + Tailwind 4 frontend,
WebKitGTK system webview, single binary, zero logic duplication.

Visual companion: [`gui-architecture.html`](./gui-architecture.html) (self-contained dark
diagram; PNG/PDF export via the ⋯ menu).

## Spike numbers (decision gate)

| Metric | Result | Gate |
|---|---|---|
| Release binary | **4.1 MB** (`target/release/pakmap-gui`) | ≤ 10 MB budget from the sprint — pass |
| `cargo build --release -p pakmap-gui` (cold) | 4m 01s | acceptable (deps cached after first build) |
| Smoke run `PAKMAP_GUI_SMOKE_MS=4000` | exit 0 **and** frontend IPC registered (boot-assert; pre-AF this proved process liveness only) | pass |
| webkit2gtk-4.1 | 2.54.1 present (pacman) | pass |
| Frontend `tsc --noEmit && vite build` | 31 modules, ~1.4 s, 71 KB gzip JS | pass |

Decision recorded: **Tauri confirmed** (no egui fallback needed). Startup/interaction
budgets (cold start ≤ 1 s interactive; repo leg paints first) are enforced in AF with
real measurements — the smoke harness proves the auto-quit path, not wall-clock budgets.

## Scope (frozen via parity matrix — anything not listed is v0.9)

### In scope (v0.8.0)

- **FR-1 Search parity:** staged streaming search (repo → AUR → flatpak) with the TUI's
  generation-guard semantics; filters: source, aur_by, regex, installed_only,
  orphans_only, limit.
- **FR-2 Inspection:** detail pane — description, version, repo, installed/update badge,
  AUR popularity, flatpak app id.
- **FR-3 Operations:** install / remove / upgrade / clean with pkexec escalation
  (polkit dialog), user-scope flatpak ops, honest failure states.
- **FR-4 Updates view** (repo + AUR), **FR-5 news feed**, **FR-6 orphans + related/
  diff actions**, **FR-7 config + theme reuse** (`config.toml` / `theme.toml` shared
  with CLI/TUI as single source of truth).

### Non-functional requirements

- **NFR-1** Cold start ≤ 1 s to interactive on release; first painted results = repo leg.
- **NFR-2** AUR warm pool fired at app launch (inherits the ~320 ms sprint guarantee).
- **NFR-3** No `unwrap`/`expect` in the GUI crate (same P5 lint contract as core).
- **NFR-4** CI gates: `cargo fmt/clippy` on the workspace, `pnpm -C gui typecheck/build`,
  166-test CLI/TUI contract stays green at every phase.
- **NFR-5** GUI never runs as root; pacman ops via pkexec, flatpak ops user-scope.

### Explicit out of scope (v0.8.0)

Flathub/Flatpak packaging (AUR PKGBUILD only, AE/AF), Windows/macOS, mobile, system tray,
daemon/service mode, i18n, auto-update, per-window multi-search, plugin surface.

### Parity matrix (TUI surface → GUI surface → phase)

| TUI surface | GUI equivalent | Phase |
|---|---|---|
| Search input (fuzzy, debounced) | search field + filter bar | AC |
| Staged per-source results (Repo/Aur/Flatpak) | per-leg stream groups, live totals | AC |
| Detail view | detail pane | AC |
| Install / remove (keybind flows) | row actions + confirm dialog + progress | AD |
| Update view | Updates tab | AD |
| Clean | Clean section | AD |
| News | News tab | AD |
| Orphans / related | sidebar tools | AD |
| Status bar / stats | status strip | AE polish |
| Themes | token-mapped light/dark/system | AE |

## Workspace & process layout

```text
pakmap/                        # workspace root; default-members = ["."] (CLI/TUI gates untouched)
├── src/                       # pakmap lib + CLI + TUI (frozen contract, 166 tests)
├── gui/
│   ├── package.json           # pnpm@12.14.0, vite 7, tauri CLI 2.12 lockstep
│   └── src-tauri/             # pakmap-gui crate (workspace member)
│       ├── src/lib.rs         # commands + event surface (this contract)
│       ├── tauri.conf.json    # identifier io.github.kenjaku-dev.pakmap, bundle off (AF)
│       └── capabilities/      # least-privilege IPC allowlist (core:default today)
└── .github/workflows/ci.yml   # path-filtered gui job (archlinux container)
```

`pakmap-gui` is a path-dependency consumer of `pakmap` (the lib). The CLI/TUI binaries
are untouched; `default-members = ["."]` keeps every existing bare `cargo` invocation
(root crate only) CI-compatible. MSRV is workspace-pinned to **1.90** (Tauri 2.12 policy).
Tauri crate, CLI, and JS API stay pinned in lockstep on 2.12.x; upgrades re-evaluated
after v0.8.0.

## IPC contract (single source of truth for AC/AD work)

Commands are `#[tauri::command]` fn's in `gui/src-tauri/src/lib.rs`, stateless over the
lib (no config duplication — `Config::load()`/lib calls own the truth). **Rust note:
commands must not be `pub fn`** — on rustc ≥ 1.99 the command macro's generated
`pub use {__cmd__*, …}` collides with `#[macro_export]` for public commands (E0255);
keep commands crate-private.

### Execution context (v0.11.0 — async command boundary)

Tauri runs synchronous commands on the webview main thread; the window cannot paint
or handle input while one is in flight. The heavy commands are `async fn` and move
their blocking body to `tauri::async_runtime::spawn_blocking`. The wire contract is
unchanged — same name, same args, same return shape; the JS side awaits the same
promise.

| Command | Context | Why (v0.11.0 measurement) |
|---|---|---|
| `get_updates` | async → blocking pool | blackholed AUR mirror 5.4 s + local repo scan 0.3 s |
| `get_news` | async → blocking pool | stalled feed hits the 10 s news cap |
| `get_stats` | async → blocking pool | AUR memo miss 5.4 s + flatpak subprocess |
| `package_info` | async → blocking pool | cold libalpm init + localdb scan 0.9 s (warm ≈ 8 ms) |
| `get_pkgbuild` | async → blocking pool | bounded git/network fetch (the v0.9 reference pattern) |
| `appimage_list` | async → blocking pool | local manifest read; stays off the main thread for consistency |
| `appimage_integrate` | async → blocking pool | staged copy hashed while written + bounded `unsquashfs` listing/cat |
| `appimage_install` | async → blocking pool | bounded HTTPS download (≤1 GiB, re-validated redirects) + verification + staged integration |
| `appimage_remove` | async → blocking pool | manifest update + deletion of tracked files |
| `search` | sync, spawns its own workers | returns the generation immediately |
| `run_op` | sync, spawns its own worker | returns the `op_id` immediately |
| boot / dispatch (`get_config_summary`, `get_config_flags`, `main_window_ready`, `maintenance_note`, `cancel_*`, `drop_operation`, `open_package_url`, settings reads/writes) | sync | local, sub-millisecond work |

A worker join failure (panic) degrades in place, never rejects: updates keep the
degraded `repo_err`/`aur_err` shape, news returns `[]`, stats return explicit zeros
with `aur_checked_at: None`, and `package_info` maps to `localdb_worker_failed`.
`gui/src-tauri/tests/command_context.rs` is the source-level drift gate (the core
crate's `include_str!` pattern) so the next command cannot silently regress to a
main-thread blocking body. It also pins the v0.11.1 AppImage command roster.

### Shipped (v0.11.1 — AppImage desktop integration; four commands, no new surface elsewhere)

| Command | Request | Response |
|---|---|---|
| `appimage_list` | — | `AppImageEntry[]` (from the atomic manifest) |
| `appimage_integrate` | `{ path, name: string \| null }` | `AppImageEntry` |
| `appimage_install` | `{ url, sha256: string \| null, allowUnverified, name }` | `AppImageEntry` |
| `appimage_remove` | `{ id }` | `()`; deletes only manifest-tracked files |

The GUI and CLI share `pakmap::appimage::service`; only the shell layer formats
output or exit codes. The backend never executes an AppImage: type-2 ELF layout
is validated with the AppImageKit formula
`max(e_shoff + e_shnum * e_shentsize, last_section.sh_offset + sh_size)`,
`unsquashfs -lls`/`-cat` read metadata from the verified offset (no extraction
to disk, 64 KiB/4 MiB caps, symlink targets resolved only inside the archive),
the archive's `Exec=` is discarded, and SHA-256 is mandatory for URL installs.
The binary is staged under a random 0600 name, hashed from the exact bytes
renamed into the 0700 store, and the manifest read-modify-write is serialized
with `flock`; manifest paths are derived from (and checked against) the id.
Frontend calls go through `ipc.ts`; the scripted `mockIpc.ts` gateway powers the
E2E battery. Removal asks for confirmation in both shells (CLI requires
`--yes` without a TTY). This is a local integration tool — not a catalog, a
fourth search source, or a sandbox.

### Shipped (AB spike → AC search MVP; AD ops below)

| Command | Signature | Returns |
|---|---|---|
| `greet` | `{ name: string }` | `string` (IPC liveness probe) |
| `get_config_summary` | — | `ConfigSummary` (incl. `debounce_ms` clamped 50..=5000) |
| `search` | `{ query, filters, onEvent: Channel<SearchEvent> }` | `u64` generation; staged events stream on the channel |
| `cancel_search` | — | `u64` (new generation; in-flight sends drop) |
| `package_info` | `{ name }` | full `PackageDto` (installed rows: deps/reason via localdb) |

`filters` (`SearchFilters`) = `{ source: "all"|"repo"|"aur"|"flatpak", aur_by,
use_regex, installed_only, orphans_only, limit }`. Backend semantics mirror the TUI
orchestrator exactly: `installed_only`/`orphans_only` become the LOCAL path
(`search_local` + `list_orphans` intersection, enriched orphan badges) carried by a
payload `done` event; otherwise three parallel legs join sequentially, each sent the
moment it completes behind the `active_search` generation guard, then an empty `done`.
A one-shot AUR warm (HEAD) overlaps the repo leg.

`ConfigSummary` = `{ app_version, limit, source, timeout_secs, flatpak_enabled,
custom_aur_rpc, debounce_ms }` — resolved-effective config (user file, fail-open
defaults).

Frontend guard model: the hook binds a monotonic client identity into the per-call
event sink, so IPC ordering races cannot mix runs; the backend's own generation guard
prevents wasted sends for superseded searches. Vitest fixtures mirror the TUI's four
staged-flow tests (accumulate→swap, superseded discard, carried Done, fetch reset).

### Shipped (AD — operations)

| Command | Request | Response |
|---|---|---|
| `run_op` | `{ op: OpRequest, onEvent: Channel<OpMessage> }` | `u64` op_id; progress/done stream on the channel |
| `cancel_operation` | `{ opId }` | `bool` — flag is honored at phase boundaries only |
| `drop_operation` | `{ opId }` | frees the cancel-flag registry entry |
| `get_config_flags` | — | `{ readonly, flatpak_enabled }` (actions disable up-front; doubles as the smoke harness's IPC-proof probe by design — see *Runtime budgets*) |
| `get_updates` | — | `UpdatesResult` (both legs degrade independently) |
| `get_news` | — | `NewsItem[]` (RSS subset, `needs_action` flag) |
| `get_stats` | — | `GuiStats` (TUI `--stats` parity — AE) |

`OpRequest` is a tagged union on the wire: `{ "kind": "install_repo", "args":
{ "name" } }`, kinds `install_repo` / `install_flatpak` / `install_aur` / `remove` /
`remove_flatpak` / `remove_orphans` / `upgrade` / `refresh` / `clean { keep? }`.
`clean`'s `keep` is optional (additive contract change): **absent** → the backend
resolves `behavior.clean_keep` from the layered settings engine (`clean_flow`
loads `Config::load()`, the `settings::resolve` path); **present** → exact
per-call override. Clamped to >= 1 either way. The GUI never sends `keep` — the
setting decides; legacy `keep: 2` payloads stay valid (old senders unchanged).

Screen layout of the surface: AUR installs are `clone (bounded) → build (makepkg,
unprivileged, cwd=clone dir) → pkexec pacman -U`; the clone dir matches the
TUI/diff module (`diff::clone_dir_for`); built *.pkg.tar.{zst,xz,gz} artifacts are
globbed after makepkg. Repo ops are single-phase; flatpak ops run user-scope
unprivileged (`--noninteractive`). Post-op, the AUR update memo invalidates
(phase-Z audit rule: stale memos lie).

Replacement of the AB "planned" list: `updates` → `get_updates`; the `list_installed`
command was folded into the AC search local path (installed-only queries already hit
localdb); `stats` shipped in AE as `get_stats`. Mutating ops split into `run_op(kind,…)`
+ events instead of per-kind commands so one cancel-semantics implementation covers
all nine kinds.

Deferred v0.9 notes (recorded, not dropped): `get_updates`' `aur_err` stays `null` —
the lib's cached AUR check fails-open internally (`updates.rs`), so surfacing the
real error needs an API signature change that ripples into CLI/TUI callers; the
plan records it as deferred. `get_stats`' AUR count keeps the pre-existing 5-min
memo semantics (staleness documented, not new). `get_config_flags` intentionally
doubles as the xvfb smoke harness's IPC-proof probe (see *Runtime budgets*) —
surprising as a side effect, but content-real; the alternative (a dedicated
`__smoke_ping`) adds surface for something the probe already guarantees.

### Shipped (v0.9 — PKGBUILD review, package-URL opener, system tray)

| Command | Request | Response |
|---|---|---|
| `get_pkgbuild` | `{ name, fetch: bool \| null }` | `PkgbuildResult` (§pkgbuild review below) |
| `open_package_url` | `{ name, url }` | `()`; rejects `invalid_url` / `open_failed` |

**PKGBUILD review** (backend `gui/src-tauri/src/pkgbuild.rs`) — read-only in-GUI
PKGBUILD display for AUR rows, closing the "live PKGBUILD review stays a TUI
surface" divergence (see the Privilege model). Contract:

- **cache-first**: a plain view (`fetch: null`) reads the existing clone dir only
  (`diff::clone_dir_for` — traversal-guarded, same dir the TUI/install flow uses),
  never the network. Uncached packages report `source: "none"` and the UI offers an
  explicit **Fetch from AUR** action — no auto-fetch on view.
- **fetch-on-demand** (`fetch: true`) runs on a `spawn_blocking` worker: existing
  clone → bounded (60s) `git pull --ff-only`; missing clone → `--depth 1` clone of
  `https://aur.archlinux.org/<name>.git`. Failures are **fail-open**: `fetch_ok:
  false` plus whatever cached copy exists — a slow/offline network is never fatal.
- **wire shape** `PkgbuildResult = { name, source: "cache"|"fetched"|"none",
  content: string|null, truncated: bool, diff: string|null, fetch_ok: bool }`.
  Display cap **256KB** (`truncated` → UI points to aur.archlinux.org); diff cap
  8000 chars like `diff::git_diff_cached` but **offline** — the GUI cache path
  diffs the local working tree only; freshness is the explicit fetch.
- **trust boundary**: display-only — no build button in the review section (the
  build entry stays in OpActions with its risk copy); content renders HTML-escaped
  (`<pre>`, never `dangerouslySetInnerHTML`); content is never logged (only
  `{name, bytes}` at info, RUST_LOG opt-in). Names reuse `ops::validate_name`.

**Package-URL opener** — resolves the deferred v0.9 audit recommendation
("DetailPane URL stays inert text"). The URL field grows Open-in-browser + Copy
actions; opening routes through `open_package_url`, validating in Rust first:

- scheme gate: `https` only (`http` accepted for loopback dev targets) —
  `file:` / `javascript:` / `data:` and unknown schemes reject with `invalid_url`;
- embedded credentials (`user:pass@`) and control characters reject up front; the
  WHATWG parser strips TAB/CR/LF, so control chars are checked pre-parse;
- 2048-byte length cap;
- **no host allowlist — deliberate deviation from the v0.9 plan draft**: AUR
  metadata legitimately carries arbitrary upstream homepages (mozilla.org, …) and
  an allowlist would reject most legitimate openings. The boundary stays scheme
  + OS-browser isolation (external process; the webview never loads the URL).
  Recorded in the plan file.
- audit log: opened URLs log `{name, host}` only (never path/query) via
  `tracing`, target `pakmap_gui::opener`.
- v0.9.3: the frontend never invokes the opener plugin directly any more —
  package homepages AND news links route through the `open_package_url` Rust
  command, which validates via `pakmap::safety::url::validate_external_url`
  (same `invalid_url` envelope) before the plugin is touched. The
  `opener:allow-open-url` capability remains (the command needs it), but it
  is no longer reachable from component code. In NewsScreen, blank (unsafe)
  links disable Open/Copy IN PLACE instead of removing the buttons (axe).

**System tray** — Tauri 2 core `tray-icon` feature (no plugin): menu *Show
pakmap* / *Check for updates* / *Quit pakmap*; left-click raises + focuses the
main window; *Check for updates* emits one `tray:check-updates` event that the
frontend maps to the Updates tab (the screen re-mounts and fetches naturally —
no extra refresh plumbing). **Zero network from the tray**: the tooltip badge
("pakmap — N updates available") refreshes event-driven from `get_updates` /
`get_stats` (both commands now take an internal `AppHandle`) using the counts
those commands computed anyway — the 5-min AUR memo stays the only refresh
source, no TTL thread. Tray creation sits in `.setup()` and **fails gracefully**
(SNI-less Wayland/headless sessions: warn + run without the badge). It also
survives an **absent `libayatana-appindicator`**: the tray-icon appindicator
backend loads the `.so` lazily at build time and its loader `panic!`s (not a
`Result`) — caught with `catch_unwind` around `tray.build()`, warn + tray-less
degrade (canary: the first v0.9.0 release run exited 101 in a bare Arch
container). The AUR PKGBUILD declares `libayatana-appindicator` as a runtime
dep (healthy tray), the tarball depends on nothing new (graceful skip). No new
capability grants (menu/event/tray semantics ride `core:default`).

### Shipped (v0.9.1 — AUR error surfacing + last-checked chip)

| Command | Request | Response change |
|---|---|---|
| `get_updates` | — | `aur_err` now carries the real failure reason (was hardwired `null`) |
| `get_stats` | — | new field `aur_checked_at: number \| null` |

- **B5 — `aur_err` wired** (`src/updates.rs` + `lib.rs`): the lib's blocking AUR
  check grew `check_aur_updates_blocking_report -> AurUpdateReport
  {updates, checked_at_epoch, aur_err}`; every fail-silent break in the live
  check now carries a human phrase (`"AUR RPC unreachable (offline?)"`,
  `"AUR RPC returned HTTP n"`, read-failed, malformed-payload, and
  client-init failures). The **fail-open contract is untouched**: partial
  results are kept, `check_aur_updates_blocking` / `check_aur_updates_blocking_cached`
  keep their exact signatures (zero TUI/CLI ripple), and the frontend banner
  (`ErrorCard code="aur_updates_failed"`) needed no changes — only the backend
  stopped hardwiring `null`.
- **B6 — `aur_checked_at` chip** (`get_stats`): the same report feeds the AUR
  count and the wall-clock epoch of the last executed check; `GuiStats` gained
  `aur_checked_at: Option<u64>`, and the Updates screen's stats row shows an
  "AUR checked Xm ago" chip (hidden while `null`). The epoch is stamped at
  check start — an empty result carries it too (an empty list is a conclusion,
  not a degradation), and memo hits replay the cached epoch (the chip states
  how old the memo is, 5-min TTL).
- Tests: +2 lib tests (memo epoch stability across hits; err is `None` or one
  of the known phrases — both env-tolerant, memo tests serialized on a
  test-only lock) and 1 Playwright spec (chip renders a relative age, 35 → 36).

### Shipped (v0.9.1 — PKGBUILD regex highlighting)

`PkgbuildSection`'s `<pre>` now saturates the review content through
`pkgbuildHighlight.ts` (`gui/src/lib/`) — a **dependency-free, single-pass,
line-based tokenizer** (~2KB, no prism/shiki; bundle +1.8KB gzip ≈ +0.7KB):

- kinds: `key` (assignment identifiers like `pkgname=` / `md5sums_x86_64=`
  at line start with whitespace-only context), `comment` (whole lines and
  inline `#` tails), `string` (single/double quotes, `\`-escaped closes
  respected), `url` (`https?://` — unquoted at line start and inside
  strings), `variable` (`$var` / `${var}` — unquoted and in-string).
- **lossless invariant** (unit-tested): the token stream concatenates back
  to the exact input, so coloring can never mutate reviewed bytes; mid-line
  or bracketed candidates are never keys (anti-misspecification guard).
- rendering stays **escaped + display-only** (React text nodes, no
  `dangerouslySetInnerHTML`); the diff panel stays plain text by design;
  kinds map to the two-tier semantic palette (one accent slot per kind,
  `data-token-kind` attributes for tests).
- tests: +5 vitest (kinds + lossless) → 28; e2e cached-render spec asserts
  >5 colored spans and the exact key text.

### Shipped (v0.9.1 — splash window, cold-start feedback)

The ~1.1s cold start is webkit-init dominated; the splash **removes the
blank/late-paint interval**, not the init cost. Contract:

- `public/splash.html` (vite → `dist/splash.html`): **zero scripts** (CSP-safe
  by construction), CSS-only spinner, brand palette hardcoded to the dark
  primitives (paints before any runtime scheme stack).
- main window ships `visible: false`; `.setup()` builds the borderless
  320×200 splash (`WebviewWindowBuilder::App("splash.html")`, `skip_taskbar`),
  **fail-graceful** — a failed splash never blocks boot.
- reveal: the frontend's mount-time `main_window_ready` (facade
  `mainWindowReady()`, fire-and-forget) shows + focuses main and closes the
  splash; the browser/E2E mock path is a no-op.
- **never-invisible guard**: a 5s Rust-side fallback thread reveals main even
  if the webview JS never mounts (the old semantics of "you always get a
  window" is preserved).
- boot-smoke contract revalidated: `MS=300 → 3` (warming), `MS=2000/9000 → 0`
  (splash in the path).

### Shipped (v0.10.0 — settings engine surface)

The whole settings engine (generated reference: **docs/settings.md**)
surfaced over IPC — the GUI shares the lib's catalog instead of re-encoding
anything. Row semantics (value/origin/apply/danger/clamp) are identical to
`pakmap config list --json` and the TUI modal:

| Command | Request | Response |
|---|---|---|
| `get_effective_config` | — | every CATALOG row rendered resolved: value/default/kind/enum options/group/danger/surfaces/apply/**clamp badge**/desc/origin(+path)/file warning/valid flag |
| `set_config_entry` | `{ key, value, target: "user"\|"project", create }` | writes through `pakmap::settings::write` — the same doors as the CLI: refusal taxonomy → `{ code, message, hint }` GuiError envelope, owner/readonly guard, fingerprint conflict gate, temp+rename atomicity, comment-preserving line surgery |
| `unset_config_entry` | `{ key, target }` | same envelope; unset against a missing user file is a no-op (already default) |

- Commands stay crate-private and registered in `generate_handler!` (AB
  E0255 rule); **`get_config_flags` stays byte-identical** — it remains
  the smoke harness's first-IPC probe by design.
- Project writes ride `Config::default_path`/`project_path` +
  `PAKMAP_TRUST_PROJECT` (D2: user default, project files never created).
- Frontend imports go through the `ipc.ts` facade; the E2E mock mirrors the
  envelope and accepts trigger-value prefixes (`conflict:`/`policy:`/
  `unparseable:`) so specs can prove write → refetch → disable.

**D1 (theme redirect)**: `[gui] theme` (`device`, empty, or unknown → inject
NOTHING) is read Rust-side (`theme_init_script`) and injected as
`window.__PAKMAP_THEME_OVERRIDE` before first paint; the main window moves
from `tauri.conf.json` to a manual `build_main_window` (initialization
scripts exist only on `WebviewWindowBuilder`; properties mirror the old
entry exactly; `visible:false` + `main_window_ready`/5s fallback reveal
unchanged). The `index.html` inline bootstrap consults the override before
the stored pin, and ThemeToggle renders locked with a reason while an
override exists. CSP: the inline-bootstrap hash was recomputed plus three
injected-script hashes — `tauri.conf.json` `script-src` allows exactly four.

**Boot smoke contract unchanged**: same first-IPC probe (`get_config_flags`),
same exit codes (0 ok / 3 no IPC / 4 past first-IPC budget) — the injected
theme script rides the same CSP gate; a wrong hash blocks every script →
`get_config_flags` never fires → exit 3, which is why the phase-2 release
smoke (exit 0) doubles as the CSP-hash proof.

**Binary size**: the engine lives in the `pakmap` lib the GUI already links.
Phases 1–2 measured **+56,752 B local** (release 10,061,640 → 10,118,392 B);
the TUI settings phase (phase 3) landed at the **same local bytes** (fat-LTO
codegen absorbed ~600 new prod lines). Predicted shipped ≈10,088,784 B under
the raised **10,500,000 B** gate (owner decision; AGENTS.md).

### Shipped (v0.10.1 — the TUI overhaul phases 1–4; no IPC surface change)

D4 held through all four phases: the GUI crate is untouched. The only new
shared state is the catalog's 67th row `tui.preview_pane` (Appearance,
apply=NextLaunch) which rides the existing settings engine over IPC — no
command contract changes, `get_config_flags` byte-identical. Testing-strategy
counts refreshed (Lib 235 → 289/344; vitest 60, e2e 50 unchanged from
v0.10.0). Final local size **10,119,160 B (+896 B over the overhaul, still
380,840 B under the AP-b gate)** with the xvfb smoke green. Release
was deferred at the owner's D8 freeze checkpoint (AZ); the v0.10.1
plan retargeted the queued `v0.11.0` protocol, so the overhaul
ships under v0.10.1 — the release record lives in `docs/context.md` BF.


### Shipped (v0.10.3 — the launch-maintenance note; one command)

| Command | Request | Response |
|---|---|---|
| `maintenance_note` | — | `string \| null` — the boot prune's honest note (`Pruned N AUR clone dirs (…)`) or `null` (feature off / nothing stale / refused) |

The GUI joins the TUI's launch-time clone-cache maintenance
(`behavior.clean_interval_secs` > 0 **and** `behavior.clean_clones_days`
> 0 — the same two-key gate): `run()` computes the note BEFORE the
builder (plain fs work; the lib's `launch_maintenance` resolves the
stamp at `$XDG_DATA_HOME/pakmap/last-clone-prune.stamp` — deliberately
outside the cache base the tool deletes), the cell is builder-managed
(`MaintenanceNote`), and the command is a one-shot read. House degrade
rules hold: the boot helper is panic-isolated (`catch_unwind` → warn +
`None`, same reason `setup_tray` catches unwind), a poisoned lock reads
as `None`, and the frontend fetch degrades to no note (`.catch`) — a
maintenance fault can never kill boot. **Boot smoke contract
unchanged**: `get_config_flags` stays the first-IPC probe (the note
fetch is best-effort and never blocks the reveal).

Frontend (TUI parity): App fetches once at mount and hands the note to
`StatusStripe`, which appends it to the boot status line
(`… — Pruned 1 AUR clone dirs (512 B)`); the note is TRANSIENT — the
first search's live status clears it (an effect on `done`), mirroring
the TUI's "next status update replaces it". The mock gateway resolves
`null` (the mock backend is stateless), so the E2E footer assertions
stay pure search statuses; the note surface is vitest-covered
(StatusStripe append/absent 2 + the mock null contract 1). Testing: the
GUI core is hermetic via the lib's new `launch_maintenance_in(cfg,
data_dir)` seam (tempdir data dir; 3 tests: prunes+stamps, disabled
no-op, readonly refusal preserved). Rust naming trap kept honest: the
run() binding is `boot_note`, never `maintenance_note` — that name is
the command's and `generate_handler!` resolves through the shadow.


### Shipped (v0.10.3 — the Debug settings group; zero new commands)

No IPC surface change: the two Debug rows (`debug.log_level` enum
off/error/warn/info/debug/trace, default warn; `debug.log_file` optional
append path) ride the EXISTING settings command — the catalog grew a
`Debug` group and the engine serves the rows like any other. The mock
gateway stays its deliberate hand-built subset (no Debug rows; the
mock/E2E logging channel remains the `VITE_PAKMAP_MOCK_IPC` env var,
never a setting). Backend wiring: `run()` loads the config ONCE (the
same fail-open loader) for both the subscriber and the boot note, then
layers the filter `RUST_LOG env > config debug.log_level` (the CLI's
`--verbose` ladder sits between them on CLI surfaces; the GUI has no
verbose flag, so it passes 0) and switches the writer when
`debug.log_file` is set — stdout goes quiet, the file carries the logs.
Degrade rules: an unknown configured level fails open to warn (the
settings engine's enum check also refuses it at write time), an
unopenable log file degrades to the default writer, and subscriber init
failures are swallowed (a GUI boot never logs its own failure to a
console it may not have). No new failure-matrix codes (the logging path
never errors to the user); test rows unchanged (34 GUI / 63 vitest —
the logging resolver lives in the lib, 7 tests).


### Streaming events (one channel per operation)

Search mirrors the TUI's `SearchStage::{Repo, Aur, Flatpak, Done}` and reuses the same
`active_search` generation guard — superseded searches drop out incrementally, first leg
paints immediately:

```jsonc
// search://stage
{ "generation": 7, "stage": "repo",  "packages": [PackageDto…] }  // then "aur", "flatpak"
{ "generation": 7, "stage": "done",  "packages": [] }             // leg complete
```

Operations (AD) emit `{ kind: "progress"|"done" }` messages on one channel per op
(`indicatif` stays CLI-only; `percent` was dropped — pacman piped output carries no
reliable percentages, phases+lines are the honest signal):

```jsonc
// op messages
{ "kind": "progress", "op_id": 12, "phase": "install", "line": "installing htop-3.4" }
{ "kind": "done",     "op_id": 12, "ok": true, "exit_code": 0, "error": null }
{ "kind": "done",     "op_id": 13, "ok": false, "exit_code": 255,
  "error": { "code": "auth_dismissed", "message": "…", "hint": "…" } }
```

Frontend ops model: a single active operation (`opsReducer`) — progress lines
accumulate into a 100-line journal ring, `done` is terminal, messages for foreign
op ids and post-terminal stragglers are dropped, and dismissing the banner calls
`drop_operation`. One op runs at a time; the Cancel button stays honest with the
copy "cancels before the next phase — the running transaction is never killed
mid-flight".

### AD failure matrix (stderr/exit → `{ code, message, hint }`)

Classified from the bounded stderr tail in `ops.rs` (`classify_op_failure`); keep in
sync with the table when adding codes:

| code | trigger | the card tells the user |
|---|---|---|
| `pkexec_missing` | pkexec not on PATH (pre-flight) | install polkit + a polkit agent |
| `auth_dismissed` | pkexec "disapproved/dismissed/not authorized" | retry and answer the polkit dialog |
| `db_locked` | pacman "database is locked" | wait for the running pacman / stale db.lck |
| `network_failure` | sync/download failures, timeouts | check mirrors and retry |
| `unresolvable_deps` | "could not satisfy dependencies" | resolve the listed deps first |
| `package_not_found` | "target not found" | spelling/repo coverage |
| `readonly_mode` | `behavior.readonly = true` guard | how to turn readonly off |
| `paccache_missing` | paccache not installed | install pacman-contrib |
| `clone_prune_failed` | AUR clone-dir prune errored (phase 2) | check `~/.cache/pakmap` permissions — deletion is user-scope |
| `flatpak_missing` | flatpak not installed (pre-flight) | install flatpak or disable the leg |
| `aur_clone_failed` | git clone/pull failure (bounded 300s) | connectivity to aur.archlinux.org |
| `aur_build_empty` | makepkg produced no artifact | read the build journal (bad checksum/PKGBUILD) |
| `invalid_name` | empty/traversal package name | reject banner (guard, pre-flight) |
| `localdb_unreadable` | localdb read failed on both search paths (B4 fix) | db path/readability hint; remote rows still carry metadata |
| `localdb_worker_failed` | v0.11.0: the blocking-pool detail worker panicked (never a normal db failure — those stay `localdb_unreadable`) | retry — the local database read did not complete |
| `invalid_url` | package URL failed the opener validation matrix | copy the URL instead |
| `open_failed` | validation passed but the OS opener errored | copy the URL and open manually |
| `pkgbuild_worker_failed` | pkgbuild worker panicked (never: fetch failures — those fail open) | retry |
| `op_canceled` | cancel honored at a phase boundary | next-phase only, by design |
| `appimage_list_failed` | v0.11.1: manifest unreadable/corrupt/unsafe | fix or delete `pakmap/appimages.json` |
| `appimage_integrate_failed` | bad ELF layout, oversize/non-regular archive entry, hostile desktop entry, untracked destination | check `squashfs-tools`, the file and target paths |
| `appimage_install_failed` | non-https URL, missing/mismatched sha256, capped download, redirect to a private address | supply an exact `--sha256`; check the redirect target |
| `appimage_remove_failed` | unknown id, invalid manifest entry, or a file that could not be deleted | refresh the list, fix permissions and retry |
| `appimage_worker_failed` | blocking worker panicked (never a normal failure) | retry the operation |
| `op_failed` | anything else | last stderr line + exit code |

### Error envelope

All command errors reject with `{ code, message, hint? }` (`GuiError`). Strings are
mapped from the CLI's `error.rs` hints — one source of truth, no GUI-specific copies.
Seeded codes (AB): `empty_query`, `repo_search_failed`; AC adds `aur_search_failed`,
`flatpak_search_failed`, `config_unreadable`; AD adds the privilege/ops matrix
(`pkexec_missing`, `auth_dismissed`, `db_locked`, `flatpak_missing`, …) — each maps to
an actionable error card with the CLI's hint text.

### Frontend DTO

`PackageDto` (AC): every `Package` field the detail pane needs — `{ name, version,
description, repo, arch, url, installed, votes, popularity, out_of_date, maintainer,
last_modified, depends, optdepends, required_by, optional_for, reason, orphan }`;
list badges (`OOD`/`ORPHAN`/`UNMAINTAINED`) keep `Package::badges()` semantics.
camelCase? — no: Tauri serializes field names as-is (snake_case), the TS types mirror
the Rust structs 1:1.

### Privilege & cancellation model

- GUI process stays unprivileged; pacman ops spawn `pkexec pacman` (polkit owns the
  auth UI); flatpak ops run user-scope. Missing pkexec ⇒ actionable error, never a
  root GUI.
- GUI divergence from the TUI (documented, deliberate): pacman/paccache in the GUI
  run **always non-interactive** (`--noconfirm`) because there is no TTY — the polkit
  dialog replaces pacman's own confirm prompt. AUR builds run makepkg against the
  cloned PKGBUILD (`-srf --noconfirm`); **as of v0.9 the live PKGBUILD review is
  an in-GUI surface** (cache-first display, bounded fetch-on-demand — see
  §Shipped v0.9; this line previously documented that divergence, now closed);
  AUR dependency resolution inherits pacman -U's failure mode
  (missing AUR deps surface as `unresolvable_deps`).
- Cancellation: searches cancelable anytime (generation guard makes it free); pacman
  transactions never killed mid-transaction — op cancel applies between phases only
  (`OpsState` cancel flags are read at clone→build→install boundaries), surfaced in
  the UI copy, and the terminal event says so (`op_canceled`).
- Arch news guard: intervention items surface as a News-tab banner and per-item
  `[ACTION REQUIRED]` badges; the GUI does not gate the upgrade op on a live news
  fetch (divergence: the TUI prompts; the banner is the discoverable path).
- Links (news, package URLs) copy to the clipboard in AD; a real `tauri-plugin-opener`
  lands with AF packaging (capability addition).

## Theme system, visual identity & stats (AE)

### Theme model

The GUI theme is a **device preference** (webview `localStorage` key
`pakmap-theme`: `system | light | dark`, default `system`), not a repo config —
`theme.toml` stays the TUI's per-terminal override system (ratatui style strings),
and no shared-config fields were added (the frozen lib contract is 166 tests as
of v0.9.1 — only added-to, never changed; `get_stats` composes existing lib APIs
only). Inline bootstrap in `index.html`
resolves the mode **before first paint** (no dark-flash on light-system setups);
`data-theme` on `:root` is the CSS driver everything consumes.

Tokens are two-tier (`gui/src/index.css`):

- **primitives** `--pk-*` — one palette slot per value, assigned under
  `:root, :root[data-theme=dark]` (dark = brand default, = the landing
  `pakmap-landing/src/app/globals.css` palette) and `:root[data-theme=light]`;
- **semantic** `--color-*` — 1:1 aliases consumed by Tailwind utilities
  (`bg-card`, `text-muted-foreground`, …), so a switch is a variable
  reassignment, not a re-render. No hard-coded colors outside `index.css`
  (the two translucent gradients use `color-mix` against tokens).

The light scheme is an independently designed palette, **not an inversion**: accent
text shades move two steps deeper so text/focus stay ≥ 4.5:1 (`--text-2xs` badges
inherit the same audit):

| Slot | Dark (brand) | Light (derived, AA-verified) |
|---|---|---|
| background / card / card-muted | `#080d17` / `#0f1728` / `#162033` | `#f1f5f9` / `#ffffff` / `#e9eef6` |
| foreground / muted-foreground | `#f1f5f9` / `#94a3b8` | `#0f172a` / `#475569` |
| border | `#2a3a55` | `#cbd6e4` |
| accent (text-safe) | `#22c55e` | `#166534` |
| accent-secondary | `#38bdf8` | `#075985` |
| accent-tertiary | `#a78bfa` | `#6d28d9` |
| destructive | `#ef4444` | `#b91c1c` |
| `*-strong` solid fills | unchanged both themes — white-on-`#7c3aed` / `#b91c1c` is theme-independent |

TUI token correspondence (mapping, not coupling): `--accent` ↔ `theme.toml`
`repo_local`/`repo_extra` (green family), `--accent-tertiary` ↔ `repo_aur`
(magenta → violet light-safe shade), `--destructive` ↔ `border_error` (red
family), `highlight_*` → focus/selection styling.

### Toggle, motion, typography

- `ThemeToggle` (header, every tab): `radiogroup` with roving focus
  (`radiogroup` semantics: system/light/dark, arrow-key roaming, `aria-checked`),
  system option spelled out ("Follow system theme").
- Motion: streaming `row-in` (AC) plus `banner-in`, `modal-in`, skeleton
  shimmer — all keyframes live inside `@media (prefers-reduced-motion:
  no-preference)`; skeletons swap to a static opacity under `reduce`. The 160 ms
  body color transition is `.theme-anim`-scoped to *switches only* — on first
  paint it animated the whole body from its initial state (caught by the new
  e2e token check, hence the assertion reads the `--pk-*` token, not a sampled
  computed color).
- Typography scale gained named dense steps — `--text-2xs` (10 px micro
  badges/chips), `--text-nano` (11 px dense rows/hints) — and the body's 13 px
  stays the deliberate dense-tool exception (rest is Tailwind's ladder). Every
  arbitrary `text-[10–12px]` across components was replaced with the scale
  tokens; none remain.

### Brand & icons

`BrandMark` (`gui/src/components/BrandMark.tsx`) — chunky lowercase "p" whose
bowl carries a map-pin notch, sky "package" dot, on the `#080d17` tile. Same
geometry lives in `gui/src-tauri/icons/pakmap-logo.svg`; the shipped PNG set is
regenerated from it via `rsvg-convert` (commands are in the SVG header comment):
`32x32.png` / `128x128.png` / `128x128@2x.png` / `icon.png` (512) — Windows/mac
bundles remain out of scope (v0.9). The empty state now opens with the mark.

### Stats surface

`get_stats` returns `GuiStats`: the lib's `SysStats` (`--stats` parity: explicit/
dependencies split, orphans, per-source update counts, cache bytes) plus
pre-formatted cache strings via `lib::stats::human_bytes`. AUR count comes from
the existing 5-min update memo, flatpak count from the cached installed list —
no new network work. Rendered as an additive chip row on the Updates tab
(fail-open: a stats failure never blocks the updates list).

## Packaging & release (AF)

### Distribution model (deliberate, no Tauri bundling)

`bundle.active` stays `false` — deb/AppImage packaging is not pursued; the GUI
ships through three channels, all sharing one install layout
(`usr/bin/pakmap-gui`, `usr/share/applications/pakmap-gui.desktop`,
`usr/share/icons/hicolor/{32x32,128x128,256x256}/apps/pakmap-gui.png`, plus
v0.11.0 `usr/share/metainfo/pakmap-gui.metainfo.xml` and
`usr/share/doc/pakmap-gui/screenshots/*.png`). The CLI tarball carries its own
integration artifacts at the root — `pakmap`, `pakmap.bash`, `_pakmap`,
`pakmap.fish`, `pakmap.1` — generated from the clap parser by `release.yml`
and verified by `scripts/check-release-assets.sh` before publishing.
`install.sh` now fails closed when `SHASUMS256.txt` is missing (legacy ≤v0.9.2
keeps the old warn-and-continue path); `install.sh`, `make install-assets` and
the AUR PKGBUILDs install the same four artifacts.

1. **AUR `pakmap-gui`** — `packaging/aur/pakmap-gui/PKGBUILD` (pretty-sourced
   tag tarball, `pnpm install --frozen-lockfile && pnpm build && cargo build
   --release --locked -p pakmap-gui`; publishing steps in the adjacent README).
   Run deps: `webkit2gtk-4.1 gtk3 polkit pacman git pacman-contrib`;
   `flatpak` optional.
2. **GitHub release tarball** — `pakmap-gui-<v>-x86_64-linux.tar.gz`
   (install-layout tree; `tar xzf -C /`), built by `release.yml`.
3. **Source install** — `make gui-release && make install-gui`
   (`install-gui-assets` is the shared layout step the PKGBUILD mirrors).

`tauri.conf.json` no longer hardcodes `version` — it inherits the crate's
(single-source, like the landing's `sync-version`).

### `tauri-plugin-opener` (AF capability, least privilege)

Registered on the builder; the capability grants **only**
`opener:allow-open-url` — no `open-path` (the GUI never opens filesystem
targets from the frontend). v0.9 added `open_package_url` for
**package-provided** URLs (DetailPane homepages); **v0.9.3 made it the only
seam**: news links open the same way, and the frontend never calls the plugin
directly — `ipc.openExternal` resolves through the Rust gate
(`pakmap::safety::url::validate_external_url`: scheme/credential/control-char/
length rules; rejections surface as the shared `invalid_url` envelope) before
the plugin opens anything. The mock gateway now MIRRORS the gate in E2E
instead of no-oping: unsafe URLs reject with the same `invalid_url` envelope,
so unit and Playwright runs exercise the same reactions a user sees.
**v0.9.4: the mirror is fixture-pinned, not prose-pinned** — both suites run
`gui/src/lib/urlGateCases.json` (Rust via `include_str!`, vitest via a static
JSON import); the Rust gate is the oracle and the mock follows it
(UTF-8 byte cap, WHATWG backslash normalization, no-host and forbidden-host
-charset rejection). One documented strictness beyond the fixture: a bare `@`
with EMPTY userinfo (`https://@host/`) passes the gate and is refused by the
mock — no realistic UI path produces it.
Blank (unsafe) links disable Open/Copy in place in NewsScreen — see
§URL validation & opener discipline.

### Content Security Policy (v0.9, replaces `csp: null`)

`tauri.conf.json` ships a real CSP instead of the v0.8.0 `null`:
`default-src 'self'`; `script-src 'self'` **plus the sha256 hash of the
`index.html` theme-bootstrap inline script** (it must keep running pre-paint,
hence hash-allowed instead of script `unsafe-inline`; Tauri adds nonces for
its own injected runtime scripts); `style-src 'self' 'unsafe-inline'` (Tailwind
runtime style injection); `connect-src 'self' ipc: http://ipc.localhost` (the
two Tauri IPC transports); `img-src 'self' data:`; `font-src 'self' data:`;
`object-src` / `form-action` / `base-uri` / `frame-src` fully hardened. The
cross-validation gate re-ran successfully after the change: xvfb boot smoke
exits **0** (the frontend still issues IPC under the policy), so the hash was
computed from the exact bytes shipped in `dist`.

### System tray (v0.9)

Covered in §Shipped (v0.9) — core `tray-icon` feature, event-driven tooltip
badge, graceful SNI-less fail. Nothing in the tray triggers network or ops.

### CI wiring (gui job + release)

- `ci.yml` gui job now runs the full Playwright battery in the Arch container:
  the `chromium` package is installed as the **library carrier** for the
  downloaded Playwright build (browsers cached via actions/cache), then
  `playwright install chromium && playwright test` (36 specs, mock gateway,
  `reuseExistingServer` disabled in CI).
- `release.yml` builds the GUI alongside the CLI after the verify gate
  (needs `nodejs` + pnpm/action-setup + `webkit2gtk-4.1`) and attaches
  `pakmap-gui-<v>-x86_64-linux.tar.gz` to the GitHub release together with the
  CLI tarball; `generate_release_notes` drafts release notes.

### Runtime budgets (release, measured at v0.8.0)

- Binary size: CLI **6.1M** / GUI **9.0M** with assets embedded (≤ 10M NFR holds;
  ~1.2M of the AB-spike delta is the AF opener plugin pulling zbus, the embed adds
  ~80KB for the dist sidecar; opt-level "z" + lto + strip handle the rest). No
  deb/AppImage bundles, so no further bundling tax. v0.9 measures the GUI binary
  at **9.48M** (tray feature + url/tracing deps — still under the 10M NFR).
  v0.9.2 turns the cap into a release **gate**: release.yml fails on any
  `pakmap-gui` binary above the strict decimal **10,000,000 B** (v0.9.1 shipped
  9,947,480 — a single dependency bump could have silently breached it).
  v0.10.0 re-baselines the enforced ceiling to **10,500,000 B** (owner decision
  AP-b: the settings-engine phase pushed the predicted shipped size ≈32 KB
  over the old gate even at zero added scope; fat `lto = true` stays
  load-bearing — release.yml now hard-fails above 10,500,000).
- Startup: cold self-quit smoke walls **0.59s (MS=300)** – **2.28s (MS=2000)**,
  boot-assert exit 0 (first paint lands inside ~1.1s of process start — webkit2gtk
  init dominating; the timer overshoot walls are the self-quit timer plus
  ~0.2–0.7s graceful teardown). The gate is **content-real** since the AF fix:
  `PAKMAP_GUI_SMOKE_MS` now exits **3** when the frontend never issued IPC within
  the window — a release build without `--features tauri/custom-protocol`
  (dev-mode binary → webview stuck on the devUrl → "Could not connect to
  localhost") cross-validated both ways locally (no-feature=3, feature=0). The
  pre-fix smoke contract "exit 0" was content-blind and shipped exactly that bug
  in the first v0.8.0 GUI tarball (tag re-pointed after the fix; CI's gui job
  additionally runs an xvfb boot smoke on an embedded-asset debug build).
  v0.9 re-validation: with the strict CSP and tray creation in the boot path,
  the same smoke exits **0** on the release build.
  v0.9.2 adds a **first-IPC latency budget**: `PAKMAP_GUI_FPBUDGET_MS=<ms>` makes
  the smoke exit **4** when the shell's `get_config_flags` round-trip arrives
  later than the budget (stamp taken at `run()` start; first writer wins,
  races lose silently). The JS-mount round-trip is the earliest contract point
  CI can gate headless — visual first paint (~1.1s, webkit init) stays the UX
  budget. Release runs enforce `PAKMAP_GUI_FPBUDGET_MS=3000`: ~2.7× the
  measured latency — loose enough for runner jitter, tight enough to catch
  structural cold-start regressions; the devUrl failure mode still exits 3.
  The size cap is release-enforced the same way (see the size bullet — the
  enforced ceiling is the AP-b **10,500,000 B** since v0.10.0).
- Memory: main-process peak RSS **~141MB** steady (webkit2gtk webview baseline;
  side webprocesses scale with page content but are far smaller here).
  On GPU-less sessions (VMs, broken-compositor Wayland) `WEBKIT_DISABLE_COMPOSITING_MODE=1`
  set in the shell before launching `pakmap-gui` is a known webkit2gtk mitigation
  (software rendering, lower graphics-stack dependency). Documented, not wired:
  the launcher deliberately sets no env and mem256 implies no GPU assumptions to
  work around by default.

### Final design audit (webdesign-review quick scope: six domains)

- **accessibility** — instrumented: 12 axe scans, zero violations across both
  themes; live regions verified (`StatusStripe`, `OpsBanner` `aria-live=polite`
  without focus theft); dialogs trap and restore focus. Fixed in AF: the news
  copy fallback became a 24×24 icon-button target with a lucide `Copy` glyph
  (target-size + icon-set consistency).
- **usability / ux** — confirm dialogs name the consequence before the action;
  error cards carry the CLI's hint; cancel semantics are spelled out in copy;
  readonly explains itself; empty state teaches the hotkeys. No new findings.
- **ui / typography / color** — semantic two-tier tokens everywhere (no
  hard-coded colors outside `index.css`), named type scale, three accents max,
  AA verified dark and light.
- Recommendation **resolved in v0.9**: `DetailPane` URL no longer stays inert
  text — it gained Open-in-browser (Rust-validated `open_package_url`) and Copy
  actions; the old wording stays on the v0.8.0 record.

## Testing strategy (cross-phase)

| Layer | Tooling | Guards |
|---|---|---|
| Core lib | 176 unit tests (was 170 at the v0.9.3 tag; v0.9.4: 2 trait-wrapper tests rewritten 1:1 onto free functions, +5 pager-plan seam, +1 shared URL-gate fixture) — **235 at v0.10.0**: settings engine phases 1–3 (catalog↔FieldId parity, layered resolve, scanner/writer, CLI taxonomy, TUI modal state suite incl. the full stored-render `set()` roundtrip) — **289 lib (344 CLI/lib) at the D8 TUI overhaul (+54, shipped in v0.10.1)**: style/token registry (monochrome pin + catalog-parity drift gates), `ui/` split (stress matrix, panic sweep, floor/disjoint checks), keys.rs single-source keymap (resolver matrices + generated-legend flush/gates), phase-4 strip/chips/preview/debounce suites + snapshot suite 17→22 — **294 lib (350 CLI/lib) at v0.10.1 phase 1 (+6)**: updates tab joins the staged leg strip (`accumulate→Done` byte-parity triplet, superseded drop, trigger-arms, the repo spawn-guard drift gate that fixed the overhaul's inverted `planned[0]` guard, chrome copy made mode-honest Search/Updates; snapshot 22→23; dead `App.updates` field removed) — **296 lib (352 CLI/lib) at phase 2 (+2, verification-only sweep)**: selection-memory edges pinned (mid-search Tab sweep re-resolves against the newest generation after stale drops; the vanished-name fallback recorded as the documented v0.10 top-row reset — the plan's "nearest index" guess corrected) — **304 lib (361 CLI/lib) at phase 3 (+9, the results view lens)**: `F` quick-filter (list focus) as a pure D2 view lens (`self.packages` never reordered/filtered: `view_indices` projection, census `matches/population` band — unfiltered titles byte-exact to v0.10, empty-view branch, tri-state `F` toggle off→open→armed, CJK exact-fold, armed lens sticky across `apply_results` generations, selection re-seat top-row/None) + keys.rs swallow rows (Esc/Enter/Any first-with-FilterOpen guard, `F` uppercase beside lowercase `f`=TypeFromList) + one-row `filter:` inline line in layout/chrome (regions grew its 5th param; snapshot 23→24) — **312 lib (369 CLI/lib) at phase 4 (+8, the `T` sort cycle)**: second lens input `SortCycle::{Arrival→NameAsc→RepoAsc→VersionDesc}` (ring resets at Arrival) — `view_indices` composes **filter → sort → render**: sort orders the FILTERED survivors only, `self.packages` byte-identical across the whole ring (lens immutability pin), version ordening via `alpm::vercmp` desc (segment-aware: `1.10 > 1.9`) with folded-name tie-breaks for a total deterministic order (CJK fold determinism covered), the selection's NAME captured through the PRE-sort view then re-seated after (resync refactored onto the `resync_keeping_row(captured)` seam — both filter and sort paths share it), the wait-guard honesty (loading `T` only re-arms the frame — no half-generation sorts) in the action body, swallow-while-filter-open (the line types `T`), keys.rs `T` row (uppercase, List guard; lowercase `t` = TypeFromList) + `T:sort` footer tokens beside `F:filter` and a Sort help section — drift gates updated in-commit — **317 lib (374 CLI/lib) at phase 5 (+5, free riders)**: `y` yank (focused NAME via `osc52_copy_seq` = `ESC ] 52 ; c ; hand-rolled-standard-alphabet base64 BEL` queued through crossterm — no clipboard crate, ssh-surviving; empty-view press = silent no-op; hand-pin self-corrected where attention won over bit-stacking: `a&b` → `YSZi`) + `g`/`G` view walk (first/last of the COMPOSED lens — bounds under the armed filter and the version sort both tested, empty view de-selects) + rows/tokens/help in-commit (y:yank, g/G:top/bot — the word vs colon-token grammar ruled by the drift gate, like T:sort) + README troubleshooting line (OSC 52 needs a cooperating terminal, gnome-terminal lacks one) — **318 lib (375 CLI/lib) at v0.10.2 phase 1 (+1, dead-code sweep)**: six dead `pub fn`s deleted (refs=1 verified by a full-text sweep — both superseded TUI entries `run`/`run_with_cli`, the `remove_package` config-less wrapper, the orphaned `diff::cached_pkgbuild` since GUI v0.9's own reader, the settings-engine'd `layer_from_label`, and `App::new_with_cli` whose only other caller was the dead entry; the CLI-constructor filter test re-pointed 1:1 onto `new_with_config`) + the house `dead_code_gate` lib test (a runtime `format!`-composed fs-walk count pinning `allow(dead_code)` == 1, the documented chrome.rs const only — its first two runs DID fail honestly: the assert message carried the raw banned shape and the composed format! missed the underscore, exactly the self-match trap the spawn-guard documented) — **319 lib (376 CLI/lib) at v0.10.2 phase 2 (+1, dedupe single-source)**: the E1 pin test `flatpak_missing_hint_is_byte_pinned_to_the_single_owner` (the missing-flatpak hint had been cloned at five bail sites; `flatpak_missing_bail()` in `sources/flatpak.rs` is now the sole owner of the string, sites keep their deterministic `if !has_flatpak()` gates — the PATH probe is spawn-nondeterministic so the helper stays pure-Err for testability) with E2/E3/S1/E4 as call-site dedupes carrying no new tests (justified by the pre-existing suites staying green): `wants_prompt(noconfirm)` in main.rs (four `should_confirm(noconfirm, stdin.is_terminal())` handlers, E2), `arg_refs(args)` in sources/flatpak.rs (four `iter().map(as_str)` borrow maps — found in **flatpak.rs, not main.rs, correcting the plan's mis-attribution**; clippy then taught the honest signature: elided `'a` and `arg_refs(args)` not `arg_refs(&args)` at the `run_flatpak_inherit` site whose param is already `&[String]`, E3), arm-local send closures instead of premature cross-arm unification — the updates arm `send_leg(stage, source)` filters via `to_pkg` + text-gates inside, the search arm `send_stage(stage, pkgs)` sends prebuilt `Vec<Package>` with the gen-check re-read per call; the four byte-parity/superseded tests green untouched (S1), and `should_fetch_results()` (four copies of the mode/input fetch gate, E4); pedantic sweep collapsed one accepted finding (`output.rs` else{if} → else-if chain) while refusing **cast_possible_truncation ×17 / doc_markdown / too_many_lines / semicolon_if_nothing_returned / map_unwrap_or / must_use / needless_pass_by_value / manual_let_else** as churn  — **322 lib (378 CLI/lib) at v0.10.2 phase 3 (+2 tests + 1 ignored bench, S2 memoization)**: per-frame lens projection cached behind a fingerprint — `view_cache: RefCell<Option<(u64, Vec<usize>)>>` + `lens_fingerprint()` composing packages epoch (bumped at the THREE `self.packages` write sites: the apply_results swap + two clears) × packages.len() (the len term keeps the 40+ direct test fills — and the body.rs census test — off the stale path out-of-band) × the active needle (draft wins / armed sticky — typing narrows live and invalidates per keystroke) × the sort ring position; hits serve a CLONE by value (no borrowed escape; body.rs's two full per-frame calls + event-path view_package/view_len collapse between lens changes); selection moves and redraws NEVER invalidate (pinned). Plan misses corrected during execution — the guessed "flatpak-visible flag" fingerprint input is subsumed by the epoch (every population change passes a write site), and the plan's `/usr/bin/time -v on the xvfb GUI smoke` instrument cannot see the TUI lever (the smoke never draws a ratatui frame; honest rusage-wrapper readings, GNU time absent from the box: CPU 0.452→0.653s and RSS 178.1→177.9 MiB, within spawn noise, exit 0 both) — the direct evidence is the committed `#[ignore]` bench `lens_frame_cost_baseline_anchor` (body.rs draw shape × 1,200 rows × alternating needles): **19.07µs pre-cache vs 145ns with the cache = 131× per projected call** (baseline lives in the bench doc comment as the budget anchor); TDD honest red (E0599 lens_fingerprint / E0609 view_cache compile-fail, two tests) → green first pass; `lens_fingerprints_are_pairwise_distinct_for_the_four_lens_states` pins cycle-walk collisions; one perf-lint collapse echo (collapsible if-let → owned let-chains) — **v0.11.0: 349 lib / 418 CLI/lib offline (+1 AUR memo TTL single-flight test `memoized_report_honors_ttl_and_serves_the_stored_report`, guarding the concurrent `get_updates`/`get_stats` case); full workspace 467 passed, 1 ignored bench); **v0.11.1 audit: 387 lib / 473 CLI/lib offline (+38 AppImage hardening tests: ELF formula, staged hash, symlink/race, extraction caps, redirect matrix, manifest validation, concurrent commits); full workspace 511 passed, 1 ignored** — **v0.13.0: 403 lib / 520 CLI/lib (+2: `nested_private_dir_creates_trusted_intermediates` + `high_contrast_preset_overrides_defaults_only`); full workspace 558 passed, 1 ignored** — **v0.13.1: 409 lib / 529 CLI/lib (+9: `sort_packages_covers_all_orders_and_edge_cases`, `collect_sorted_packages_sorts_globally_across_all_sources`, `cache_size_honors_custom_config_cache_dir`, `new_with_config_initializes_sort_from_cli`, `high_contrast_preset_preview_shows_badge_and_default_omits_it`, plus 4 CLI binary tests in `config_cli.rs` covering strict `--config`, empty-query `--installed-only`, flatpak-only `--clean --dry-run`, and `--sort`); full workspace 567 passed, 1 ignored** | added-to only, never changed |
| Tauri commands | Rust unit tests in `gui/src-tauri` (38, v0.11.1 verified: +1 AppImage async/offload roster gate — was 37, v0.11.0 phase 2 verified — was 34 at v0.10.3: +3 for the execution-context drift gate (heavy commands stay async+offloaded, fast/boot roster stays sync, `get_pkgbuild` reference pattern); was 31 at v0.10.0: +3 for the launch-maintenance note: hermetic boot core prunes+stamps / disabled no-op / readonly refusal preserved; was 25 at v0.9.4: +6 for the settings surface: settings-DTO mapping, refusal-envelope shapes, project-target policy) — roster: URL-gate matrix `package_url_*`, pkgbuild caps/char-boundary, IPC budget/exit trio under v0.9.2–0.9.3 hardening: DTO full-field map, stage-name mirror, fail-open parse + AD: failure-matrix classification, keyof wire typed unions, name guard, makepkg-artifact glob); v0.13.0 adds optional `force: Option<bool>` on `get_updates` (memo bypass) and allows empty-query local browsing when `installed_only || orphans_only` — zero new commands | this contract |
| Stream reducer | vitest (28: 5 search staged protocol + 10 ops + 8 theme hook + 5 pkgbuild tokenizer) | staged protocol incl. superseded generations (mirrors the 4 TUI staged tests); ops: terminal-once semantics, ring cap, wrong-id guard, canceling copy; theme: boot resolution, pin-beats-OS, live system-follow listener. v0.9 note: URL/pkgbuild logic is Rust-side on purpose (single validation source), so its tests are Rust unit tests — no frontend validation duplication. v0.9.1: the tokenizer is frontend code (display-only coloring), hence vitest-tested with a lossless invariant. v0.9.3: +2 files → 35 — NewsScreen disabled-link component (4) + mock-opener⟷Rust-gate parity (3). v0.9.4: the parity suite (still 3 tests) is fixture-driven (`gui/src/lib/urlGateCases.json`, Rust `include_str!` ↔ vitest JSON import; Rust = oracle; mock fixes: UTF-8 byte cap, backslash normalization, no-host, forbidden host chars); v0.10.0: settings +25 → **60** — SettingsScreen controller (load/filter/target switch, rowErrors+conflict reload, origin patch on set/unset, D1 lock row, mock flags derived from the store); v0.10.3: +3 → **63** — StatusStripe maintenance-note append/absent (2) + the mock note null contract (the stateless dev/E2E backend); v0.11.1: +6 AppImageScreen → **69**; v0.13.0: +2 `sortPackages`/`flattenRows` collapse+sort tests → **71** (`isolate: false`, ~8s total) |
| E2E smoke | Playwright dev-browser battery (`pnpm e2e`), 59 specs | search: empty → streaming → done → detail, keyboard-complete, generation guard, error envelope, no-results, overlay below 1020px; AD: tablist semantics, updates both-legs render, confirm → progress → done → dismiss, cancel → `op_canceled`, classified failure card, news intervention banner; AE: theme boot/toggle/persistence/system-follow + light-token check (`e2e/theme.spec.ts`, with `emulateMedia`); v0.9 (`e2e/features.spec.ts`): pkgbuild cache render + diff, explicit-fetch flow with fresh badge, URL-row open/copy actions; v0.9.1: AUR-checked chip relative age + pkgbuild colored spans (keys render verbatim); v0.10.0: the settings door +12 specs + 3 theme-override specs → **battery 50**; v0.11.0: cancel race fixed; v0.11.1: `e2e/appimage.spec.ts` (+5) → **battery 55**; v0.13.0: +4 (`Ctrl+K` command palette + axe, segmented sort + collapsible legs, interactive orphans + forced re-check) → **battery 59** | **gated in CI since AF** (Arch container: system chromium as lib carrier, cached browser) |
| Accessibility | axe-core scans (`e2e/a11y.spec.ts`) — 13 scans: 10 key states in the dark brand default (incl. Command palette) **+ 3 light-scheme scans** (empty, list+detail, failed banner) | zero violations (wcag 2.1 A/AA); violations fail the battery; scans pin the theme explicitly (Playwright's default color scheme is light — an unpinned boot would silently flip semantics) |

## CI integration

Path filter `gui/**` gates a `gui` job (archlinux container: webkit2gtk-4.1, librsvg,
chromium, node 22 + pnpm): frontend install/build (frozen lockfile), eslint, vitest,
the **full Playwright battery** (AF), `cargo clippy -p pakmap-gui --locked
--all-targets -- -D warnings`, `PAKMAP_SKIP_LIVE=1 cargo test --locked -p pakmap-gui --test command_context`, and embedded-asset xvfb boot smoke (with `CARGO_INCREMENTAL=0` and `pakmap` consumed with `default-features = false`, cutting 80 CLI/TUI crates from the GUI build graph in v0.13.1).
`cargo fmt --all` runs in the rust job and covers the GUI crate's Rust files.
Tag pushes (`v*`) trigger `release.yml`: verify → CLI tarball **+ GUI tarball**
(AF) → GitHub release. The `ci-ok` aggregate job requires all triggered jobs green.
