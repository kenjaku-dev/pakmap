// UpdatesScreen — phase AD parity + SWR instant tab switching + system health
// metric cards + direct per-row AUR Build & Update + layout-matched skeletons.
// Both legs load independently and degrade independently.
import { HardDrive, Package, RefreshCw, Search, ShieldAlert, Sparkles } from "lucide-react";
import { useCallback, useEffect, useState } from "react";
import { getStats, getUpdates, normalizeGuiError } from "../lib/ipc";
import { getCached, setCached } from "../lib/screenCache";
import type { OpRequest, StatsDto, UpdatesResult } from "../types";
import { ErrorCard } from "./ErrorCard";
import { QuickHint } from "./states";

const USE_SWR = import.meta.env.MODE !== "test";

export interface UpdatesApi {
  /** centralized action entry — App runs the confirm then op.run */
  requestAction: (
    req: OpRequest,
    confirm: { title: string; body: string[]; danger?: boolean; confirmLabel: string },
  ) => void;
  readonly: boolean;
  /** true while another mutating op is running or canceling */
  busy?: boolean;
  /** jump to the Search tab filtered to local orphans */
  onInspectOrphans?: () => void;
  /** sync live update count back to navigation badge */
  onCountChange?: (count: number) => void;
}

/** Relative age for the "AUR checked" chip (B6): coarse on purpose — the
 * memo TTL is 5 min, so anything past an hour is honest about staleness. */
function relAgo(epochSecs: number): string {
  const d = Math.max(0, Math.floor(Date.now() / 1000) - epochSecs);
  if (d < 4 * 60) return "just now";
  if (d < 60 * 60) return `${Math.floor(d / 60)}m ago`;
  if (d < 24 * 60 * 60) return `${Math.floor(d / (60 * 60))}h ago`;
  return `${Math.floor(d / (24 * 60 * 60))}d ago`;
}

export function UpdatesScreen({ api }: { api: UpdatesApi }) {
  const initialUpd = USE_SWR ? getCached("updates") : null;
  const initialStats = USE_SWR ? getCached("stats") : null;

  const [data, setData] = useState<UpdatesResult | null>(() => initialUpd?.value ?? null);
  const [stats, setStats] = useState<StatsDto | null>(() => initialStats?.value ?? null);
  const [error, setError] = useState<string | null>(null);
  const [rechecking, setRechecking] = useState(false);

  const load = useCallback(
    (force: boolean) => {
      let live = true;
      const cachedU = !force && USE_SWR ? getCached("updates") : null;
      const cachedS = !force && USE_SWR ? getCached("stats") : null;

      if (force) {
        setRechecking(true);
      } else if (!cachedU) {
        setData(null);
      }
      setError(null);

      const needUpdates = force || !cachedU || cachedU.stale;
      const needStats = force || !cachedS || cachedS.stale;

      const fetchStats = () => {
        if (!live || !needStats) return;
        getStats()
          .then((s) => {
            if (!live) return;
            setStats(s);
            if (USE_SWR) setCached("stats", s);
          })
          .catch(() => {
            /* stats chip row is additive — never blocks updates */
          });
      };

      if (needUpdates) {
        getUpdates(force)
          .then((u) => {
            if (!live) return;
            setData(u);
            if (USE_SWR) setCached("updates", u);
            api.onCountChange?.(u.repo.length + u.aur.length);
          })
          .catch((e) => {
            if (live && !cachedU) setError(normalizeGuiError(e).message);
          })
          .finally(() => {
            if (live) setRechecking(false);
            // Chain stats right after updates so backend reuses the fresh AUR
            // check count instead of hitting aur.archlinux.org twice in parallel.
            fetchStats();
          });
      } else {
        api.onCountChange?.(cachedU.value.repo.length + cachedU.value.aur.length);
        setRechecking(false);
        fetchStats();
      }
      return () => {
        live = false;
      };
    },
    [api],
  );

  useEffect(() => load(false), [load]);

  if (error !== null) {
    return <SingleCard code="updates_failed" message={error} />;
  }
  if (data === null) {
    return (
      <div className="mx-auto h-full max-w-4xl space-y-4 overflow-y-auto px-5 py-5" aria-busy="true">
        <div className="flex items-center justify-between">
          <div className="skeleton h-6 w-28 rounded-md" />
          <div className="flex gap-2">
            <div className="skeleton h-8 w-24 rounded-md" />
            <div className="skeleton h-8 w-32 rounded-md" />
          </div>
        </div>
        <div className="grid grid-cols-2 gap-2.5 sm:grid-cols-4">
          {[0, 1, 2, 3].map((k) => (
            <div key={k} className="skeleton h-20 rounded-xl" />
          ))}
        </div>
        <div className="space-y-2 rounded-xl border border-border-subtle bg-card p-4">
          <div className="skeleton h-10 w-full rounded-md" />
          <div className="skeleton h-10 w-full rounded-md" />
          <div className="skeleton h-10 w-5/6 rounded-md" />
        </div>
        <p role="status" className="sr-only">
          Checking for updates…
        </p>
      </div>
    );
  }

  const repoCount = data.repo.length;
  const aurCount = data.aur.length;
  const total = repoCount + aurCount;
  const ro = api.readonly;
  const actionDisabled = ro || Boolean(api.busy);

  return (
    <div className="mx-auto h-full max-w-4xl overflow-y-auto px-5 py-5">
      <div className="mb-4 flex flex-wrap items-center justify-between gap-3">
        <div>
          <h2 className="text-base font-semibold tracking-tight text-foreground">Updates</h2>
          <p className="text-nano text-muted-foreground">
            {total === 0
              ? "System packages are current"
              : `${total} update(s) ready · ${repoCount} official, ${aurCount} AUR`}
          </p>
        </div>
        <div className="flex flex-wrap items-center gap-2">
          <button
            type="button"
            disabled={rechecking}
            aria-label="Re-check updates"
            title="Bypass the 5-minute AUR cache and re-check now"
            onClick={() => load(true)}
            className="flex cursor-pointer items-center gap-1.5 rounded-lg border border-border bg-card px-2.5 py-1.5 text-xs transition-colors hover:bg-card-muted disabled:cursor-default disabled:opacity-50"
          >
            <RefreshCw
              size={13}
              aria-hidden="true"
              className={rechecking ? "animate-spin" : ""}
            />
            <span>{rechecking ? "Checking…" : "Re-check"}</span>
          </button>
          <button
            type="button"
            disabled={actionDisabled || total === 0}
            onClick={() =>
              api.requestAction(
                { kind: "upgrade" },
                {
                  title: "Full system upgrade",
                  body: [
                    `One transaction applies all ${total} update(s) (pkexec pacman -Syu --noconfirm).`,
                    "The polkit dialog is the confirmation. A system transaction is never killed mid-flight.",
                  ],
                  danger: true,
                  confirmLabel: "Upgrade system",
                },
              )
            }
            className="cursor-pointer rounded-lg bg-destructive-strong px-3 py-1.5 text-xs font-semibold text-white transition-colors hover:bg-destructive/90 disabled:cursor-default disabled:opacity-50"
          >
            Upgrade all ({total})
          </button>
          <button
            type="button"
            disabled={actionDisabled}
            onClick={() =>
              api.requestAction(
                { kind: "refresh" },
                {
                  title: "Refresh databases",
                  body: ["Refreshes the sync databases (pkexec pacman -Sy)."],
                  confirmLabel: "Refresh",
                },
              )
            }
            className="cursor-pointer rounded-lg border border-border bg-card px-3 py-1.5 text-xs transition-colors hover:bg-card-muted disabled:cursor-default disabled:opacity-50"
          >
            Refresh dbs
          </button>
          {data.orphans.length > 0 && (
            <button
              type="button"
              disabled={actionDisabled}
              onClick={() =>
                api.requestAction(
                  { kind: "remove_orphans" },
                  {
                    title: "Remove orphans",
                    body: [
                      `Removes ${data.orphans.length} orphaned package(s): ${data.orphans.join(", ")}.`,
                      "Orphans are packages installed as dependencies that no installed package requires.",
                    ],
                    danger: true,
                    confirmLabel: "Remove all",
                  },
                )
              }
              className="cursor-pointer rounded-lg border border-destructive/50 bg-card px-3 py-1.5 text-xs text-destructive transition-colors hover:bg-destructive-soft disabled:cursor-default disabled:opacity-50"
            >
              Remove orphans ({data.orphans.length})
            </button>
          )}
          <button
            type="button"
            disabled={actionDisabled}
            onClick={() =>
              api.requestAction(
                { kind: "clean", args: {} },
                {
                  title: "Clean package cache",
                  body: [
                    "Keeps the newest versions per package as set by behavior.clean_keep (default 2) — change it in Settings; the op journal shows the resolved -k value.",
                    "Requires the pacman-contrib package (paccache); the polkit dialog is the confirmation.",
                  ],
                  confirmLabel: "Clean cache",
                },
              )
            }
            className="cursor-pointer rounded-lg border border-border bg-card px-3 py-1.5 text-xs transition-colors hover:bg-card-muted disabled:cursor-default disabled:opacity-50"
          >
            Clean cache
          </button>
        </div>
      </div>

      {ro && (
        <QuickHint text="readonly mode is enabled — mutating actions are disabled (behavior.readonly in ~/.config/pakmap/config.toml)" />
      )}

      {stats !== null && (
        <div
          data-testid="stats-chips"
          className="mt-3 grid grid-cols-2 gap-2.5 sm:grid-cols-4"
          aria-label="System statistics"
        >
          <div className="rounded-xl border border-border-subtle bg-card px-3.5 py-2.5">
            <div className="flex items-center gap-1.5 text-2xs font-medium uppercase tracking-wider text-muted-foreground">
              <Package size={12} aria-hidden="true" className="text-accent" />
              <span>installed</span>
            </div>
            <p className="mt-1 font-mono text-sm font-semibold tabular-nums text-foreground">
              {stats.explicit + stats.dependencies}
            </p>
            <p className="text-2xs text-muted-foreground">
              {stats.explicit} explicit / {stats.dependencies} deps
            </p>
          </div>

          <div className="rounded-xl border border-border-subtle bg-card px-3.5 py-2.5">
            <div className="flex items-center gap-1.5 text-2xs font-medium uppercase tracking-wider text-muted-foreground">
              <Sparkles size={12} aria-hidden="true" className="text-accent-secondary" />
              <span>flatpak</span>
            </div>
            <p className="mt-1 font-mono text-sm font-semibold tabular-nums text-foreground">
              {stats.flatpak_installed}
            </p>
            <p className="text-2xs text-muted-foreground">
              {stats.updates_flatpak > 0 ? `${stats.updates_flatpak} pending` : "installed apps"}
            </p>
          </div>

          <div className="rounded-xl border border-border-subtle bg-card px-3.5 py-2.5">
            <div className="flex items-center gap-1.5 text-2xs font-medium uppercase tracking-wider text-muted-foreground">
              <HardDrive size={12} aria-hidden="true" className="text-accent-tertiary" />
              <span>pacman cache</span>
            </div>
            <p className="mt-1 font-mono text-sm font-semibold tabular-nums text-foreground">
              {stats.cache_pacman_fmt}
            </p>
            <p className="text-2xs text-muted-foreground">
              AUR checked{" "}
              <span className="font-mono text-foreground">
                {stats.aur_checked_at !== null ? relAgo(stats.aur_checked_at) : "—"}
              </span>
            </p>
          </div>

          <div className="rounded-xl border border-border-subtle bg-card px-3.5 py-2.5">
            <div className="flex items-center gap-1.5 text-2xs font-medium uppercase tracking-wider text-muted-foreground">
              <ShieldAlert size={12} aria-hidden="true" className="text-destructive" />
              <span>orphans</span>
            </div>
            <p className="mt-1 font-mono text-sm font-semibold tabular-nums text-foreground">
              {data.orphans.length}
            </p>
            <p className="text-2xs text-muted-foreground">
              {data.orphans.length === 0 ? "clean dependency tree" : "unused dependencies"}
            </p>
          </div>
        </div>
      )}

      {data.repo_err !== null && (
        <ErrorCard
          code="repo_updates_failed"
          message={data.repo_err}
          hint="check mirror connectivity; repo updates will retry on reload"
        />
      )}
      {data.aur_err !== null && (
        <ErrorCard
          code="aur_updates_failed"
          message={data.aur_err}
          hint="AUR RPC unreachable or unsupported mirror; AUR updates will retry on reload"
        />
      )}

      {data.repo.length > 0 && (
        <section className="mt-5">
          <h3 className="mb-2 text-nano font-semibold uppercase tracking-wider text-muted-foreground">
            Official repositories{" "}
            <span className="ml-1 font-mono normal-case tabular-nums">{data.repo.length}</span>
          </h3>
          <ul
            role="list"
            aria-label="Official repository updates"
            className="divide-y divide-border-subtle rounded-xl border border-border bg-card px-4"
          >
            {data.repo.map((u) => (
              <li key={u.name} className="flex items-center justify-between gap-3 py-2.5">
                <span className="min-w-0">
                  <span className="block truncate font-mono text-xs font-semibold text-foreground">
                    {u.name}
                  </span>
                  <span className="font-mono text-2xs tabular-nums text-muted-foreground">
                    {u.old_version} → <span className="text-accent">{u.new_version}</span>
                  </span>
                </span>
                <span className="flex shrink-0 items-center gap-2">
                  <span className="rounded-md border border-accent-secondary/30 bg-accent-secondary-soft px-1.5 py-0.5 font-mono text-2xs text-accent-secondary">
                    [{u.repo === "aur" ? "AUR" : u.repo.toUpperCase()}]
                  </span>
                  {u.out_of_date && (
                    <span className="rounded-full bg-destructive-soft px-2 py-0.5 font-mono text-2xs text-destructive">
                      [OOD]
                    </span>
                  )}
                  <button
                    type="button"
                    disabled={actionDisabled}
                    aria-label={`Update ${u.name}`}
                    onClick={() =>
                      api.requestAction(
                        { kind: "install_repo", args: { name: u.name } },
                        {
                          title: `Update ${u.name}`,
                          body: [
                            `${u.old_version} → ${u.new_version} (pkexec pacman -S --needed --noconfirm ${u.name}).`,
                          ],
                          confirmLabel: "Update package",
                        },
                      )
                    }
                    className="cursor-pointer rounded-lg border border-border px-2.5 py-1 text-nano font-medium transition-colors hover:border-accent/60 hover:bg-accent-soft hover:text-accent disabled:cursor-default disabled:opacity-50"
                  >
                    Update
                  </button>
                </span>
              </li>
            ))}
          </ul>
        </section>
      )}

      {data.aur.length > 0 && (
        <section className="mt-5">
          <h3 className="mb-2 text-nano font-semibold uppercase tracking-wider text-muted-foreground">
            AUR <span className="ml-1 font-mono normal-case tabular-nums">{data.aur.length}</span>
          </h3>
          <ul
            role="list"
            aria-label="AUR updates"
            className="divide-y divide-border-subtle rounded-xl border border-border bg-card px-4"
          >
            {data.aur.map((u) => (
              <li key={u.name} className="flex items-center justify-between gap-3 py-2.5">
                <span className="min-w-0">
                  <span className="block truncate font-mono text-xs font-semibold text-foreground">
                    {u.name}
                  </span>
                  <span className="font-mono text-2xs tabular-nums text-muted-foreground">
                    {u.old_version} → <span className="text-accent-tertiary">{u.new_version}</span>
                  </span>
                </span>
                <span className="flex shrink-0 items-center gap-2">
                  {u.out_of_date && (
                    <span className="rounded-full bg-destructive-soft px-2 py-0.5 font-mono text-2xs text-destructive">
                      [OOD]
                    </span>
                  )}
                  <button
                    type="button"
                    disabled={actionDisabled}
                    aria-label={`Build & update ${u.name}`}
                    onClick={() =>
                      api.requestAction(
                        { kind: "install_aur", args: { name: u.name } },
                        {
                          title: `Build & update ${u.name} (AUR)`,
                          body: [
                            `${u.old_version} → ${u.new_version}: clones from AUR, builds with makepkg, and installs with pacman.`,
                            "Review the PKGBUILD in the Search detail pane if you want to audit build steps first.",
                          ],
                          confirmLabel: "Build & update",
                        },
                      )
                    }
                    className="cursor-pointer rounded-lg border border-accent-tertiary/40 bg-accent-tertiary/12 px-2.5 py-1 text-nano font-medium text-accent-tertiary transition-colors hover:bg-accent-tertiary-strong hover:text-white disabled:cursor-default disabled:opacity-50"
                  >
                    Build &amp; update
                  </button>
                </span>
              </li>
            ))}
          </ul>
        </section>
      )}

      {data.orphans.length > 0 && (
        <section className="mt-5" aria-label="Orphaned packages">
          <div className="mb-2 flex items-center justify-between gap-2">
            <h3 className="text-nano font-semibold uppercase tracking-wider text-muted-foreground">
              Orphaned packages{" "}
              <span className="ml-1 font-mono normal-case tabular-nums">
                {data.orphans.length}
              </span>
            </h3>
            {api.onInspectOrphans && (
              <button
                type="button"
                onClick={api.onInspectOrphans}
                className="flex cursor-pointer items-center gap-1 rounded-md px-2 py-0.5 text-2xs font-medium text-accent-secondary transition-colors hover:bg-card-muted"
              >
                <Search size={11} aria-hidden="true" />
                <span>Inspect in Search</span>
              </button>
            )}
          </div>
          <ul
            role="list"
            aria-label="Orphaned packages list"
            className="divide-y divide-border-subtle rounded-xl border border-border bg-card px-4"
          >
            {data.orphans.map((name) => (
              <li key={name} className="flex items-center justify-between gap-3 py-2">
                <span className="min-w-0 truncate font-mono text-xs font-medium text-foreground">
                  {name}
                </span>
                <button
                  type="button"
                  disabled={actionDisabled}
                  aria-label={`Remove orphan ${name}`}
                  onClick={() =>
                    api.requestAction(
                      { kind: "remove", args: { name } },
                      {
                        title: `Remove ${name}`,
                        body: [
                          `Removes orphaned dependency ${name} (pkexec pacman -Rs --noconfirm).`,
                          "Removable sub-dependencies go too; your settings files are kept.",
                        ],
                        danger: true,
                        confirmLabel: "Remove",
                      },
                    )
                  }
                  className="cursor-pointer rounded-lg border border-destructive/50 px-2.5 py-1 text-nano text-destructive transition-colors hover:bg-destructive-soft disabled:cursor-default disabled:opacity-50"
                >
                  Remove
                </button>
              </li>
            ))}
          </ul>
        </section>
      )}

      {total === 0 && (
        <p className="mt-8 rounded-xl border border-border-subtle bg-card px-4 py-6 text-center text-xs text-muted-foreground">
          Everything is up to date. Run Refresh dbs after a config/mirror change.
        </p>
      )}
    </div>
  );
}

function SingleCard({ code, message }: { code: string; message: string }) {
  return (
    <div className="p-4">
      <ErrorCard code={code} message={message} hint={null} />
    </div>
  );
}
