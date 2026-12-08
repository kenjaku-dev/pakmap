// App — v0.13 desktop shell: unified top bar (Brand + Tabs + Command Palette +
// Settings + Theme), staged Master-Detail Search with sort & collapsible legs,
// Updates with forced refresh & interactive orphans, News, AppImages, and a
// Ctrl+K Command Palette. Operations flow through ConfirmDialog → useOps → OpsBanner.
import { Command } from "lucide-react";
import { useCallback, useEffect, useMemo, useState } from "react";
import { kbd } from "./components/kbd";
import { ErrorCard } from "./components/ErrorCard";
import { FilterBar } from "./components/FilterBar";
import { SearchField } from "./components/SearchField";
import { StagedResults } from "./components/StagedResults";
import { DetailPane, type Selection } from "./components/DetailPane";
import { StatusStripe } from "./components/StatusStripe";
import { ConfirmDialog, type ConfirmSpec } from "./components/ConfirmDialog";
import { OpsBanner } from "./components/OpsBanner";
import { Tabs } from "./components/Tabs";
import { TABS, type TabId } from "./lib/tabs";
import { ThemeToggle } from "./components/ThemeToggle";
import { BrandMark } from "./components/BrandMark";
import { UpdatesScreen } from "./components/UpdatesScreen";
import { NewsScreen } from "./components/NewsScreen";
import { AppImageScreen } from "./components/AppImageScreen";
import { SettingsScreen } from "./components/SettingsScreen";
import { CommandPalette, type PaletteCommand } from "./components/CommandPalette";
import { useSettings } from "./lib/useSettings";
import { ModalDialog } from "./components/dialog";
import { flattenRows, type SortOrder } from "./state/searchReducer";
import { useSearch } from "./lib/useSearch";
import { useOps } from "./lib/useOps";
import { useTheme } from "./lib/useTheme";
import { primaryPackageAction } from "./lib/packageActions";
import {
  getConfigFlags,
  getMaintenanceNote,
  mainWindowReady,
  onTrayCheckUpdates,
} from "./lib/ipc";
import type { LegStage, OpRequest, RowRef } from "./types";

export default function App() {
  const search = useSearch();
  const ops = useOps();
  const theme = useTheme();
  const [tab, setTab] = useState<TabId>("search");
  const [sort, setSort] = useState<SortOrder>("relevance");
  const [collapsed, setCollapsed] = useState<Partial<Record<LegStage, boolean>>>({});
  const [selection, setSelection] = useState<RowRef | null>(null);
  const [shortcuts, setShortcuts] = useState<{ open: boolean }>({ open: false });
  const [paletteOpen, setPaletteOpen] = useState(false);
  const [settingsOpen, setSettingsOpen] = useState(false);
  const [pending, setPending] = useState<{ req: OpRequest; spec: ConfirmSpec } | null>(null);
  const [readonly, setReadonly] = useState(false);
  const [toast, setToast] = useState<string | null>(null);
  // v0.10.3 deferred phase: the launch prune's honest note (None = off /
  // nothing pruned). Transient like the TUI boot status: cleared on the
  // first search, so the next status line owns the stripe again.
  const [maintenanceNote, setMaintenanceNote] = useState<string | null>(null);
  // settings controller must survive the overlay (its writes patch App live)
  const settingsCtl = useSettings(() => {
    void getConfigFlags().then((f) => setReadonly(f.readonly));
    search.reloadSummary();
  });

  const flashToast = useCallback((msg: string) => {
    setToast(msg);
    window.setTimeout(() => setToast((cur) => (cur === msg ? null : cur)), 1800);
  }, []);

  useEffect(() => {
    let live = true;
    getConfigFlags().then((f) => {
      if (live) setReadonly(f.readonly);
    });
    // v0.10.3 deferred phase: fetch the launch-maintenance note once at
    // mount — the backend computed it during boot. A failed fetch degrades
    // to no note (boot honesty, never a crash).
    getMaintenanceNote()
      .then((n) => {
        if (live && n) setMaintenanceNote(n);
      })
      .catch(() => {});
    // v0.9.1 §4 splash: this mount is the "webview JS runs" proof — reveal
    // the main window + close the splash here. Fire-and-forget: failure
    // leaves the Rust fallback timer to reveal the window anyway.
    void mainWindowReady().catch(() => {});
    return () => {
      live = false;
    };
  }, []);

  // The note rides only the boot status: the first search's live "found so
  // far" line replaces it (TUI parity — the next status update owns the
  // line).
  useEffect(() => {
    if (!search.state.done) setMaintenanceNote(null);
  }, [search.state.done]);

  // v0.9 system tray: the tray's "Check for updates" menu item emits one
  // event; switching tabs re-mounts UpdatesScreen, which fetches on mount —
  // no extra refresh plumbing. The facade keeps the Tauri event API out of
  // the component tree (mock: no-op unlisten in browser E2E).
  useEffect(() => {
    let live = true;
    let unlisten: (() => void) | null = null;
    void onTrayCheckUpdates(() => setTab("updates")).then((u) => {
      if (live) unlisten = u;
      else u(); // component torn down before it armed → dispose immediately
    });
    return () => {
      live = false;
      unlisten?.();
    };
  }, []);

  const opBusy = ops.state.op !== null && ops.state.op.status === "running";

  // Fresh generation ⇒ the old selection belongs to a torn-down list.
  useEffect(() => setSelection(null), [search.state.generation]);

  const rows = useMemo(
    () => flattenRows(search.state, sort, collapsed),
    [search.state, sort, collapsed],
  );

  const picked = useMemo<Selection | null>(() => {
    if (selection === null) return null;
    const hit = rows.find((r) => r.leg === selection.stage && r.pkg.name === selection.name);
    return hit ? { leg: hit.leg, pkg: hit.pkg } : null;
  }, [rows, selection]);

  const move = useCallback(
    (delta: 1 | -1) => {
      if (rows.length === 0) return;
      const cur = selection
        ? rows.findIndex((r) => r.leg === selection.stage && r.pkg.name === selection.name)
        : -1;
      const next = rows[(cur + delta + rows.length) % rows.length];
      setSelection({ stage: next.leg, name: next.pkg.name });
    },
    [rows, selection],
  );

  const toggleCollapse = useCallback((leg: LegStage) => {
    setCollapsed((prev) => ({ ...prev, [leg]: !prev[leg] }));
  }, []);

  // Central op entry: App shows the confirm, then dispatches to useOps.
  const requestAction = useCallback((req: OpRequest, spec: ConfirmSpec) => {
    setPending({ req, spec });
  }, []);

  // Selection highlight scrolls into view; focus stays in the search input
  // (palette behavior) and AT picks the row up via the listbox's
  // aria-activedescendant.
  useEffect(() => {
    if (selection === null) return;
    const key = CSS.escape(`${selection.stage}/${selection.name}`);
    document.querySelector(`[data-rowkey="${key}"]`)?.scrollIntoView({ block: "nearest" });
  }, [selection]);

  // Window-level hotkeys — Ctrl+K (command palette), "?" (shortcuts), "s"
  // (settings) and 1–4 (areas) are global; "/", arrows, j/k, i, c, Enter, Esc
  // operate on the Search tab. While Settings is open, it owns Escape.
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (settingsOpen) {
        if (e.key === "Escape") {
          e.preventDefault();
          setSettingsOpen(false);
        }
        return;
      }
      if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "k") {
        e.preventDefault();
        e.stopPropagation();
        setPaletteOpen((open) => !open);
        return;
      }
      if (e.key === "?") {
        e.preventDefault();
        e.stopPropagation();
        setShortcuts({ open: true });
        return;
      }
      const typing =
        document.activeElement instanceof HTMLInputElement ||
        document.activeElement instanceof HTMLTextAreaElement ||
        document.activeElement instanceof HTMLSelectElement;
      if (e.key === "s" && !typing && !e.ctrlKey && !e.metaKey && !e.altKey) {
        e.preventDefault();
        e.stopPropagation();
        setSettingsOpen(true);
        return;
      }
      const tabByKey = TABS.find((t) => e.key === t.key);
      if (tabByKey !== undefined && !e.ctrlKey && !e.metaKey && !e.altKey) {
        if (!typing) {
          e.preventDefault();
          setTab(tabByKey.id);
        }
        return;
      }
      if (tab !== "search") return;

      if (e.key === "/" && !typing) {
        e.preventDefault();
        document.querySelector<HTMLInputElement>('input[aria-label="Search packages"]')?.focus();
      } else if (e.key === "ArrowDown" || e.key === "ArrowUp") {
        move(e.key === "ArrowDown" ? 1 : -1);
      } else if ((e.key === "j" || e.key === "k") && !typing && !e.ctrlKey && !e.metaKey) {
        e.preventDefault();
        move(e.key === "j" ? 1 : -1);
      } else if (e.key === "Escape" && !typing && selection !== null) {
        setSelection(null);
      } else if (e.key === "Enter" && selection !== null) {
        e.preventDefault();
        document.querySelector<HTMLElement>('aside[aria-label="Package detail"]')?.focus();
      } else if (
        e.key === "i" &&
        !typing &&
        !e.ctrlKey &&
        !e.metaKey &&
        picked !== null &&
        !readonly &&
        !opBusy
      ) {
        const action = primaryPackageAction(picked.pkg);
        if (action) {
          e.preventDefault();
          requestAction(action.req, action.spec);
        }
      } else if (e.key === "c" && !typing && !e.ctrlKey && !e.metaKey && picked !== null) {
        e.preventDefault();
        void navigator.clipboard?.writeText(picked.pkg.name).catch(() => {});
        flashToast(`Copied '${picked.pkg.name}'`);
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [move, selection, picked, tab, settingsOpen, readonly, opBusy, requestAction, flashToast]);

  const confirmRequested = useCallback(() => {
    if (pending === null) return;
    const { req } = pending;
    setPending(null);
    void ops.run(req);
  }, [pending, ops]);

  const dismissOp = useCallback(() => {
    ops.dismiss();
  }, [ops]);

  const inspectOrphansInSearch = useCallback(() => {
    setTab("search");
    search.browseLocal("orphans");
  }, [search]);

  const emptyActions = useMemo(
    () => ({
      onBrowseInstalled: () => search.browseLocal("installed"),
      onBrowseOrphans: () => search.browseLocal("orphans"),
      onOpenUpdates: () => setTab("updates"),
      onOpenSettings: () => setSettingsOpen(true),
    }),
    [search],
  );

  const paletteCommands = useMemo<PaletteCommand[]>(() => {
    const cmds: PaletteCommand[] = [
      ...TABS.map((t) => ({
        id: `tab-${t.id}`,
        label: `Go to ${t.label}`,
        category: "Navigation",
        shortcut: t.key,
        run: () => setTab(t.id),
      })),
      {
        id: "browse-installed",
        label: "Browse installed packages",
        category: "Search",
        hint: "List local pacman packages immediately",
        run: () => {
          setTab("search");
          search.browseLocal("installed");
        },
      },
      {
        id: "browse-orphans",
        label: "Browse orphaned packages",
        category: "Search",
        hint: "Dependencies nothing installed requires",
        run: () => {
          setTab("search");
          search.browseLocal("orphans");
        },
      },
      {
        id: "op-refresh",
        label: "Refresh package databases",
        category: "Maintenance",
        hint: readonly ? "Disabled in readonly mode" : "Runs pkexec pacman -Sy",
        disabled: readonly || opBusy,
        run: () =>
          requestAction(
            { kind: "refresh" },
            {
              title: "Refresh databases",
              body: ["Refreshes the sync databases (pkexec pacman -Sy)."],
              confirmLabel: "Refresh",
            },
          ),
      },
      {
        id: "op-clean",
        label: "Clean package cache",
        category: "Maintenance",
        hint: readonly ? "Disabled in readonly mode" : "Runs paccache with configured keep count",
        disabled: readonly || opBusy,
        run: () =>
          requestAction(
            { kind: "clean", args: {} },
            {
              title: "Clean package cache",
              body: [
                "Keeps the newest versions per package as set by behavior.clean_keep (default 2).",
                "Requires pacman-contrib (paccache); the polkit dialog is the confirmation.",
              ],
              confirmLabel: "Clean cache",
            },
          ),
      },
      {
        id: "open-settings",
        label: "Open Settings",
        category: "Preferences",
        shortcut: "s",
        run: () => setSettingsOpen(true),
      },
      {
        id: "theme-system",
        label: "Theme: Follow system",
        category: "Appearance",
        disabled: theme.locked,
        hint: theme.locked ? "Locked by [gui] theme in config" : undefined,
        run: () => theme.setMode("system"),
      },
      {
        id: "theme-dark",
        label: "Theme: Dark",
        category: "Appearance",
        disabled: theme.locked,
        hint: theme.locked ? "Locked by [gui] theme in config" : undefined,
        run: () => theme.setMode("dark"),
      },
      {
        id: "theme-light",
        label: "Theme: Light",
        category: "Appearance",
        disabled: theme.locked,
        hint: theme.locked ? "Locked by [gui] theme in config" : undefined,
        run: () => theme.setMode("light"),
      },
      {
        id: "open-shortcuts",
        label: "Show keyboard shortcuts",
        category: "Help",
        shortcut: "?",
        run: () => setShortcuts({ open: true }),
      },
    ];
    return cmds;
  }, [search, readonly, opBusy, requestAction, theme]);

  return (
    <div className="flex h-screen flex-col bg-background text-foreground">
      <header className="flex h-12 shrink-0 items-center gap-3 border-b border-border bg-card px-4">
        <div className="flex items-center gap-2 select-none">
          <BrandMark size={20} />
          <h1 className="text-sm font-bold tracking-tight text-foreground">pakmap</h1>
          <span className="sr-only">
            {search.summary ? `version ${search.summary.app_version}` : "loading"}
          </span>
          <span className="shrink-0 rounded-md border border-border-subtle bg-card-muted px-1.5 py-0.5 font-mono text-2xs text-muted-foreground">
            {search.summary ? `v${search.summary.app_version}` : "…"}
          </span>
        </div>

        <nav aria-label="Primary" className="ml-1">
          <Tabs active={tab} onChange={setTab} />
        </nav>

        <div className="ml-auto flex items-center gap-1.5">
          <button
            type="button"
            data-testid="open-palette"
            title="Command palette (Ctrl+K)"
            onClick={() => setPaletteOpen(true)}
            className="hidden h-8 cursor-pointer items-center gap-1.5 rounded-md border border-border-subtle bg-background/70 px-2 text-nano text-muted-foreground transition-colors hover:border-border hover:bg-card-muted hover:text-foreground md:flex"
          >
            <Command size={12} aria-hidden="true" />
            <span>Commands</span>
            <span
              aria-hidden="true"
              className="rounded bg-card-muted px-1 font-mono text-2xs text-muted-foreground"
            >
              Ctrl+K
            </span>
          </button>
          <SettingsButton onOpen={() => setSettingsOpen(true)} />
          <ThemeToggle
            mode={theme.mode}
            onChange={theme.setMode}
            locked={theme.locked}
            lockedReason={
              theme.locked ? "locked by [gui] theme in the config — edit it in Settings" : undefined
            }
          />
        </div>
      </header>

      {tab === "search" && (
        <div
          role="tabpanel"
          id="panel-search"
          aria-labelledby="tab-search"
          className="flex min-h-0 flex-1 flex-col"
        >
          <div className="flex items-center gap-4 border-b border-border-subtle bg-card/80 px-4 py-2.5">
            <SearchField
              value={search.query}
              onInput={search.setQuery}
              onSubmit={search.run}
              onClear={search.clear}
            />
          </div>

          <FilterBar
            filters={search.filters}
            sort={sort}
            flatpakAvailable={search.summary?.flatpak_enabled ?? true}
            onSource={search.setSource}
            onToggle={search.toggle}
            onSort={setSort}
          />

          {search.state.error !== null && (
            <ErrorCard
              code={search.state.error.code}
              message={search.state.error.message}
              hint={search.state.error.hint}
            />
          )}

          <main
            className="@container relative flex min-h-0 flex-1 overflow-hidden"
            aria-label="Search results"
          >
            <StagedResults
              state={search.state}
              sort={sort}
              collapsed={collapsed}
              onToggleCollapse={toggleCollapse}
              selected={selection}
              onSelect={setSelection}
              emptyActions={emptyActions}
            />

            {picked !== null && (
              <div className="@min-[1020px]:static absolute inset-y-0 right-0 z-10 @min-[1020px]:w-[min(25rem,42%)] w-85 max-w-full shadow-lg">
                <DetailPane
                  selection={picked}
                  actions={{ readonly, busy: opBusy, onAction: requestAction }}
                  onClose={() => setSelection(null)}
                />
              </div>
            )}

            {picked !== null && (
              <button
                type="button"
                className="@min-[1020px]:hidden absolute inset-0 z-[5] bg-black/40"
                aria-label="Close detail overlay"
                tabIndex={-1}
                onClick={() => setSelection(null)}
              />
            )}
          </main>
        </div>
      )}

      {tab === "updates" && (
        <div
          role="tabpanel"
          id="panel-updates"
          aria-labelledby="tab-updates"
          className="min-h-0 flex-1 overflow-hidden"
        >
          <UpdatesScreen
            api={{ requestAction, readonly, onInspectOrphans: inspectOrphansInSearch }}
          />
        </div>
      )}

      {tab === "news" && (
        <div
          role="tabpanel"
          id="panel-news"
          aria-labelledby="tab-news"
          className="min-h-0 flex-1 overflow-hidden"
        >
          <NewsScreen />
        </div>
      )}

      {tab === "appimages" && (
        <div
          role="tabpanel"
          id="panel-appimages"
          aria-labelledby="tab-appimages"
          className="min-h-0 flex-1 overflow-hidden"
        >
          <AppImageScreen />
        </div>
      )}

      {ops.state.op !== null && (
        <OpsBanner ops={ops.state} onCancel={() => void ops.cancel()} onDismiss={dismissOp} />
      )}

      <StatusStripe state={search.state} maintenanceNote={maintenanceNote} />

      {toast !== null && (
        <div
          aria-live="polite"
          className="toast-in pointer-events-none fixed bottom-11 right-4 z-40 rounded-lg border border-border bg-card px-3 py-1.5 font-mono text-nano text-foreground shadow-lg"
        >
          {toast}
        </div>
      )}

      {pending !== null && (
        <ConfirmDialog
          spec={pending.spec}
          onConfirm={confirmRequested}
          onClose={() => setPending(null)}
        />
      )}

      {paletteOpen && (
        <CommandPalette commands={paletteCommands} onClose={() => setPaletteOpen(false)} />
      )}

      {shortcuts.open && <ShortcutsOverlay onClose={() => setShortcuts({ open: false })} />}

      {settingsOpen && (
        <SettingsScreen ctl={settingsCtl} onClose={() => setSettingsOpen(false)} />
      )}
    </div>
  );
}

function SettingsButton({ onOpen }: { onOpen: () => void }) {
  return (
    <button
      type="button"
      aria-label="Open settings"
      data-testid="open-settings"
      title="Settings (s)"
      onClick={onOpen}
      className="flex h-10 w-10 cursor-pointer items-center justify-center rounded-md text-muted-foreground transition-colors hover:bg-card-muted hover:text-foreground"
    >
      <svg
        width={16}
        height={16}
        viewBox="0 0 24 24"
        fill="none"
        stroke="currentColor"
        strokeWidth={1.8}
        strokeLinecap="round"
        strokeLinejoin="round"
        aria-hidden="true"
      >
        <circle cx="12" cy="12" r="3" />
        <path d="M19.4 15a1.65 1.65 0 0 0 .33 1.82l.06.06a2 2 0 1 1-2.83 2.83l-.06-.06a1.65 1.65 0 0 0-1.82-.33 1.65 1.65 0 0 0-1 1.51V21a2 2 0 1 1-4 0v-.09a1.65 1.65 0 0 0-1-1.51 1.65 1.65 0 0 0-1.82.33l-.06.06a2 2 0 1 1-2.83-2.83l.06-.06a1.65 1.65 0 0 0 .33-1.82 1.65 1.65 0 0 0-1.51-1H3a2 2 0 1 1 0-4h.09a1.65 1.65 0 0 0 1.51-1 1.65 1.65 0 0 0-.33-1.82l-.06-.06a2 2 0 1 1 2.83-2.83l.06.06a1.65 1.65 0 0 0 1.82.33h.09a1.65 1.65 0 0 0 1-1.51V3a2 2 0 1 1 4 0v.09a1.65 1.65 0 0 0 1 1.51 1.65 1.65 0 0 0 1.82-.33l.06-.06a2 2 0 1 1 2.83 2.83l-.06.06a1.65 1.65 0 0 0-.33 1.82v.09a1.65 1.65 0 0 0 1.51 1H21a2 2 0 1 1 0 4h-.09a1.65 1.65 0 0 0-1.51 1z" />
      </svg>
    </button>
  );
}

function ShortcutsOverlay({ onClose }: { onClose: () => void }) {
  return (
    <ModalDialog label="Keyboard shortcuts" onClose={onClose}>
      <h2 className="mb-3 text-sm font-semibold">Keyboard shortcuts</h2>
      <ul className="space-y-2 text-xs text-muted-foreground">
        <li className="flex justify-between gap-4">
          <span>Command palette</span>
          <span>{kbd("Ctrl+K")}</span>
        </li>
        <li className="flex justify-between gap-4">
          <span>Focus search</span>
          <span>{kbd("/")}</span>
        </li>
        <li className="flex justify-between gap-4">
          <span>Search now (skip debounce)</span>
          <span>{kbd("Enter")}</span>
        </li>
        <li className="flex justify-between gap-4">
          <span>Move between rows</span>
          <span>
            {kbd("↑")} {kbd("↓")} / {kbd("j")} {kbd("k")}
          </span>
        </li>
        <li className="flex justify-between gap-4">
          <span>Open detail on selected row</span>
          <span>{kbd("Enter")}</span>
        </li>
        <li className="flex justify-between gap-4">
          <span>Install / remove selected package</span>
          <span>{kbd("i")}</span>
        </li>
        <li className="flex justify-between gap-4">
          <span>Copy selected package name</span>
          <span>{kbd("c")}</span>
        </li>
        <li className="flex justify-between gap-4">
          <span>Close detail / clear search</span>
          <span>{kbd("Esc")}</span>
        </li>
        <li className="flex justify-between gap-4">
          <span>Switch area</span>
          <span>
            {kbd("1")} {kbd("2")} {kbd("3")} {kbd("4")}
          </span>
        </li>
        <li className="flex justify-between gap-4">
          <span>Open settings</span>
          <span>{kbd("s")}</span>
        </li>
      </ul>
      <p className="mt-3 text-2xs text-muted-foreground">Esc closes this dialog.</p>
    </ModalDialog>
  );
}
