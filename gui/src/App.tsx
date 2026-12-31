// App — flagship desktop shell: collapsible Navigation Rail (with live updates
// badge), unified single-row top bar (inline Search on desktop), SWR-cached
// secondary workspaces, virtualized StagedResults, resizable split DetailPane
// with clickable dependencies, 5 WCAG AA themes/palettes, and Ctrl+K Palette.
import { Command, Palette, PanelLeftClose, PanelLeftOpen } from "lucide-react";
import {
  Suspense,
  lazy,
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
} from "react";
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
import type { PaletteCommand } from "./components/CommandPalette";
import { useSettings } from "./lib/useSettings";
import { ModalDialog } from "./components/dialog";
import { flattenRows, type SortOrder } from "./state/searchReducer";
import { useSearch } from "./lib/useSearch";
import { useOps } from "./lib/useOps";
import { DARK_PALETTES, useTheme } from "./lib/useTheme";
import { primaryPackageAction } from "./lib/packageActions";
import {
  clearRecentSearches,
  invalidateScreenCache,
  pushRecentSearch,
  readRecentSearches,
} from "./lib/screenCache";
import {
  getConfigFlags,
  getMaintenanceNote,
  mainWindowReady,
  onMaintenanceNote,
  onTrayCheckUpdates,
  readBootSnapshot,
} from "./lib/ipc";
import type { LegStage, OpRequest, RowRef } from "./types";

// Code-split secondary workspaces & overlays so cold startup only parses Search + Shell.
const loadUpdatesScreen = () => import("./components/UpdatesScreen");
const loadNewsScreen = () => import("./components/NewsScreen");
const loadAppImageScreen = () => import("./components/AppImageScreen");
const loadSettingsScreen = () => import("./components/SettingsScreen");
const loadCommandPalette = () => import("./components/CommandPalette");

const UpdatesScreen = lazy(() => loadUpdatesScreen().then((m) => ({ default: m.UpdatesScreen })));
const NewsScreen = lazy(() => loadNewsScreen().then((m) => ({ default: m.NewsScreen })));
const AppImageScreen = lazy(() => loadAppImageScreen().then((m) => ({ default: m.AppImageScreen })));
const SettingsScreen = lazy(() => loadSettingsScreen().then((m) => ({ default: m.SettingsScreen })));
const CommandPalette = lazy(() => loadCommandPalette().then((m) => ({ default: m.CommandPalette })));

const RAIL_COLLAPSED_KEY = "pakmap-rail-collapsed";
const DETAIL_WIDTH_KEY = "pakmap-detail-width";

function readDetailWidth(): number {
  try {
    const n = Number(localStorage.getItem(DETAIL_WIDTH_KEY));
    if (Number.isFinite(n) && n >= 320 && n <= 640) return n;
  } catch {
    /* ignore */
  }
  return 400;
}

function useIsDesktop(): boolean {
  const [desktop, setDesktop] = useState(() =>
    typeof window !== "undefined" && typeof window.matchMedia === "function"
      ? window.matchMedia("(min-width: 768px)").matches
      : true,
  );
  useEffect(() => {
    if (typeof window === "undefined" || typeof window.matchMedia !== "function") return;
    const mq = window.matchMedia("(min-width: 768px)");
    const onChange = () => setDesktop(mq.matches);
    onChange();
    mq.addEventListener("change", onChange);
    return () => mq.removeEventListener("change", onChange);
  }, []);
  return desktop;
}

function ScreenFallback() {
  return (
    <div className="mx-auto max-w-4xl space-y-3 p-6" aria-busy="true">
      <div className="skeleton h-6 w-40 rounded-md" />
      <div className="skeleton h-20 w-full rounded-xl" />
      <div className="skeleton h-12 w-full rounded-lg" />
      <div className="skeleton h-12 w-5/6 rounded-lg" />
    </div>
  );
}

export default function App() {
  const isDesktop = useIsDesktop();
  const search = useSearch();
  const ops = useOps();
  const theme = useTheme();

  const [tab, setTab] = useState<TabId>("search");
  const [railCollapsed, setRailCollapsed] = useState(() => {
    try {
      return localStorage.getItem(RAIL_COLLAPSED_KEY) === "1";
    } catch {
      return false;
    }
  });
  const [detailWidth, setDetailWidth] = useState<number>(() => readDetailWidth());
  const [updatesBadge, setUpdatesBadge] = useState<number | null>(null);
  const [recentSearches, setRecentSearches] = useState<string[]>(() => readRecentSearches());

  const [sort, setSort] = useState<SortOrder>("relevance");
  const [collapsed, setCollapsed] = useState<Partial<Record<LegStage, boolean>>>({});
  const [selection, setSelection] = useState<RowRef | null>(null);
  const [shortcuts, setShortcuts] = useState<{ open: boolean }>({ open: false });
  const [paletteOpen, setPaletteOpen] = useState(false);
  const [settingsOpen, setSettingsOpen] = useState(false);
  const [pending, setPending] = useState<{ req: OpRequest; spec: ConfirmSpec } | null>(null);
  const [readonly, setReadonly] = useState(() => readBootSnapshot()?.readonly ?? false);
  const [toast, setToast] = useState<string | null>(null);
  const [maintenanceNote, setMaintenanceNote] = useState<string | null>(null);

  const settingsCtl = useSettings(() => {
    void getConfigFlags().then((f) => setReadonly(f.readonly));
    search.reloadSummary();
  }, settingsOpen);

  const flashToast = useCallback((msg: string) => {
    setToast(msg);
    window.setTimeout(() => setToast((cur) => (cur === msg ? null : cur)), 1800);
  }, []);

  const toggleRail = useCallback(() => {
    setRailCollapsed((prev) => {
      const next = !prev;
      try {
        localStorage.setItem(RAIL_COLLAPSED_KEY, next ? "1" : "0");
      } catch {
        /* ignore */
      }
      return next;
    });
  }, []);

  // Resizable split handle pointer drag (desktop >= 1020px container)
  const draggingRef = useRef(false);
  const cleanupResizeRef = useRef<(() => void) | null>(null);
  useEffect(() => () => cleanupResizeRef.current?.(), []);

  const startDetailResize = useCallback(
    (e: React.PointerEvent<HTMLDivElement>) => {
      e.preventDefault();
      cleanupResizeRef.current?.();
      draggingRef.current = true;
      const startX = e.clientX;
      const startW = detailWidth;
      const onMove = (ev: PointerEvent) => {
        if (!draggingRef.current) return;
        const maxW = Math.max(320, Math.min(640, window.innerWidth - 360));
        const next = Math.max(320, Math.min(maxW, startW + (startX - ev.clientX)));
        setDetailWidth(next);
      };
      const cleanup = () => {
        draggingRef.current = false;
        window.removeEventListener("pointermove", onMove);
        window.removeEventListener("pointerup", onUp);
        cleanupResizeRef.current = null;
      };
      const onUp = () => {
        cleanup();
        setDetailWidth((cur) => {
          try {
            localStorage.setItem(DETAIL_WIDTH_KEY, String(Math.round(cur)));
          } catch {
            /* ignore */
          }
          return cur;
        });
      };
      cleanupResizeRef.current = cleanup;
      window.addEventListener("pointermove", onMove);
      window.addEventListener("pointerup", onUp);
    },
    [detailWidth],
  );

  useEffect(() => {
    let live = true;
    const hasBoot = readBootSnapshot() !== null;
    // Always issue getConfigFlags once at mount (boot-smoke contract + live sync).
    getConfigFlags().then((f) => {
      if (live) setReadonly(f.readonly);
    });
    const unlistenMaint = onMaintenanceNote((note) => {
      if (live && note) setMaintenanceNote(note);
    });
    if (!hasBoot) {
      getMaintenanceNote()
        .then((n) => {
          if (live && n) setMaintenanceNote(n);
        })
        .catch(() => {});
      void mainWindowReady().catch(() => {});
    }

    // Warm lazy JS chunks during idle time ONLY (no automatic ALPM/AUR network
    // storm on startup — Updates loads cleanly on demand with SWR caching).
    const preload = () => {
      void loadUpdatesScreen();
      void loadNewsScreen();
      void loadAppImageScreen();
      void loadSettingsScreen();
      void loadCommandPalette();
    };
    const idleId =
      typeof window.requestIdleCallback === "function"
        ? window.requestIdleCallback(preload, { timeout: 3200 })
        : window.setTimeout(preload, 2400);
    return () => {
      live = false;
      unlistenMaint();
      if (typeof window.cancelIdleCallback === "function") {
        window.cancelIdleCallback(idleId);
      } else {
        window.clearTimeout(idleId);
      }
    };
  }, []);

  // Invalidate client SWR caches whenever a mutating operation completes successfully.
  const lastOpIdRef = useRef<number | null>(null);
  useEffect(() => {
    const op = ops.state.op;
    if (op && op.status === "ok" && lastOpIdRef.current !== op.id) {
      lastOpIdRef.current = op.id;
      invalidateScreenCache(["updates", "stats"]);
    }
  }, [ops.state.op]);

  // Record completed non-empty searches in Recent Searches history.
  useEffect(() => {
    if (search.state.done && search.state.query.trim().length >= 2) {
      setRecentSearches(pushRecentSearch(search.state.query));
    }
  }, [search.state.done, search.state.query]);

  // Clear launch maintenance note once the user initiates their first search.
  useEffect(() => {
    if (!search.state.done) setMaintenanceNote(null);
  }, [search.state.done]);

  useEffect(() => {
    let live = true;
    let unlisten: (() => void) | null = null;
    void onTrayCheckUpdates(() => setTab("updates")).then((u) => {
      if (live) unlisten = u;
      else u();
    });
    return () => {
      live = false;
      unlisten?.();
    };
  }, []);

  const opBusy =
    ops.state.op !== null &&
    (ops.state.op.status === "running" || ops.state.op.status === "canceling");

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

  const requestAction = useCallback((req: OpRequest, spec: ConfirmSpec) => {
    setPending({ req, spec });
  }, []);

  const searchForTerm = useCallback(
    (term: string) => {
      setTab("search");
      search.run(term);
    },
    [search],
  );

  useEffect(() => {
    if (selection === null) return;
    const key = CSS.escape(`${selection.stage}/${selection.name}`);
    document.querySelector(`[data-rowkey="${key}"]`)?.scrollIntoView({ block: "nearest" });
  }, [selection]);

  // Window-level hotkeys — Ctrl+K (command palette), Ctrl+T (cycle dark palette),
  // "?" (shortcuts), "s" (settings) and 1–4 (areas) are global; "/", arrows,
  // j/k, i, c, Enter, Esc operate on Search.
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
      if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "t" && theme.resolved === "dark") {
        e.preventDefault();
        e.stopPropagation();
        theme.cyclePalette();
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
        const searchEdited =
          document.activeElement instanceof HTMLInputElement &&
          document.activeElement.getAttribute("aria-label") === "Search packages" &&
          document.activeElement.value.trim() !== search.state.query.trim();
        if (!searchEdited) {
          e.preventDefault();
          document.querySelector<HTMLElement>('aside[aria-label="Package detail"]')?.focus();
        }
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
  }, [move, selection, picked, tab, settingsOpen, readonly, opBusy, requestAction, flashToast, theme, search.state.query]);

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

  const updatesApi = useMemo(
    () => ({
      requestAction,
      readonly,
      busy: opBusy,
      onInspectOrphans: inspectOrphansInSearch,
      onCountChange: setUpdatesBadge,
    }),
    [requestAction, readonly, opBusy, inspectOrphansInSearch],
  );

  const currentPaletteLabel =
    DARK_PALETTES.find((p) => p.id === theme.palette)?.label ?? "Tokyo Night";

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
      ...DARK_PALETTES.map((p) => ({
        id: `palette-${p.id}`,
        label: `Dark palette: ${p.label}`,
        category: "Appearance",
        hint: theme.palette === p.id ? "Active dark palette" : "Synced with pakmap TUI",
        run: () => {
          theme.setPalette(p.id);
          if (!theme.locked && theme.resolved === "light") theme.setMode("dark");
          flashToast(`Palette: ${p.label}`);
        },
      })),
      {
        id: "open-shortcuts",
        label: "Show keyboard shortcuts",
        category: "Help",
        shortcut: "?",
        run: () => setShortcuts({ open: true }),
      },
    ];
    return cmds;
  }, [search, readonly, opBusy, requestAction, theme, flashToast]);

  const activeTabLabel = TABS.find((t) => t.id === tab)?.label ?? "Search";

  return (
    <div className="flex h-screen overflow-hidden bg-background text-foreground">
      {/* Desktop Navigation Rail (>= 768px) */}
      {isDesktop && (
        <aside
          aria-label="Workspace navigation"
          className={`flex shrink-0 flex-col border-r border-border bg-rail transition-[width] duration-150 ${
            railCollapsed ? "w-15" : "w-48"
          }`}
        >
          <div
            className={`flex h-12 shrink-0 items-center border-b border-border-subtle ${
              railCollapsed ? "justify-center px-2" : "justify-between gap-2 px-3"
            }`}
          >
            <div className="flex min-w-0 items-center gap-2 select-none">
              <BrandMark size={20} />
              {!railCollapsed && (
                <>
                  <h1 className="truncate text-sm font-bold tracking-tight text-foreground">
                    pakmap
                  </h1>
                  <span className="shrink-0 rounded-md border border-border-subtle bg-card px-1.5 py-0.5 font-mono text-2xs text-muted-foreground">
                    {search.summary ? `v${search.summary.app_version}` : "…"}
                  </span>
                </>
              )}
              <span className="sr-only">
                {search.summary ? `version ${search.summary.app_version}` : "loading"}
              </span>
            </div>
            {!railCollapsed && (
              <button
                type="button"
                aria-label="Collapse sidebar"
                title="Collapse sidebar"
                onClick={toggleRail}
                className="flex h-7 w-7 shrink-0 cursor-pointer items-center justify-center rounded-md text-muted-foreground transition-colors hover:bg-card-muted hover:text-foreground"
              >
                <PanelLeftClose size={14} aria-hidden="true" />
              </button>
            )}
          </div>

          <nav aria-label="Primary" className="flex-1 overflow-y-auto p-2">
            <Tabs
              active={tab}
              onChange={setTab}
              orientation="vertical"
              collapsed={railCollapsed}
              updatesBadge={updatesBadge}
            />
          </nav>

          <div className="flex flex-col gap-1.5 border-t border-border-subtle p-2">
            {railCollapsed && (
              <button
                type="button"
                aria-label="Expand sidebar"
                title="Expand sidebar"
                onClick={toggleRail}
                className="flex h-8 w-full cursor-pointer items-center justify-center rounded-md text-muted-foreground transition-colors hover:bg-card-muted hover:text-foreground"
              >
                <PanelLeftOpen size={14} aria-hidden="true" />
              </button>
            )}
            {theme.resolved === "dark" && (
              <button
                type="button"
                aria-label={railCollapsed ? `Cycle dark palette (${currentPaletteLabel})` : undefined}
                title={`Dark palette: ${currentPaletteLabel} (Ctrl+T)`}
                onClick={() => {
                  theme.cyclePalette();
                  const idx = DARK_PALETTES.findIndex((p) => p.id === theme.palette);
                  const next = DARK_PALETTES[(idx + 1) % DARK_PALETTES.length]!;
                  flashToast(`Palette: ${next.label}`);
                }}
                className={`flex h-8 cursor-pointer items-center rounded-lg border border-border-subtle bg-card/70 text-nano text-muted-foreground transition-colors hover:border-border hover:bg-card-muted hover:text-foreground ${
                  railCollapsed ? "justify-center px-1" : "gap-2 px-2.5"
                }`}
              >
                <Palette size={13} aria-hidden="true" className="shrink-0 text-accent-tertiary" />
                {!railCollapsed && <span className="truncate">{currentPaletteLabel}</span>}
              </button>
            )}
          </div>
        </aside>
      )}

      {/* Main Content Column */}
      <div className="flex min-w-0 flex-1 flex-col">
        <header className="flex h-12 shrink-0 items-center gap-2.5 border-b border-border bg-card px-3.5">
          {!isDesktop && (
            <>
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
                <Tabs active={tab} onChange={setTab} updatesBadge={updatesBadge} />
              </nav>
            </>
          )}

          {isDesktop && tab === "search" && (
            <div className="min-w-0 flex-1 max-w-2xl">
              <SearchField
                value={search.query}
                onInput={search.setQuery}
                onSubmit={search.run}
                onClear={search.clear}
              />
            </div>
          )}

          {isDesktop && tab !== "search" && (
            <div className="flex items-center gap-2">
              <span className="text-xs font-semibold text-foreground">{activeTabLabel}</span>
              <span className="text-2xs text-muted-foreground">· press 1 for Search</span>
            </div>
          )}

          <div className="ml-auto flex shrink-0 items-center gap-1.5">
            <button
              type="button"
              data-testid="open-palette"
              title="Command palette (Ctrl+K)"
              onClick={() => setPaletteOpen(true)}
              className="hidden h-8 cursor-pointer items-center gap-1.5 rounded-lg border border-border-subtle bg-background/70 px-2.5 text-nano text-muted-foreground transition-colors hover:border-border hover:bg-card-muted hover:text-foreground md:flex"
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
            {!isDesktop && (
              <div className="flex items-center gap-4 border-b border-border-subtle bg-card/80 px-4 py-2">
                <SearchField
                  value={search.query}
                  onInput={search.setQuery}
                  onSubmit={search.run}
                  onClear={search.clear}
                />
              </div>
            )}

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
                recentSearches={recentSearches}
                onPickRecent={searchForTerm}
                onClearRecent={() => {
                  clearRecentSearches();
                  setRecentSearches([]);
                }}
              />

              {picked !== null && (
                <div
                  className="@min-[1020px]:static absolute inset-y-0 right-0 z-10 flex w-85 max-w-full shadow-lg @min-[1020px]:w-[var(--detail-w)] @min-[1020px]:shadow-none"
                  style={{ "--detail-w": `${detailWidth}px` } as React.CSSProperties}
                >
                  <div
                    role="separator"
                    aria-orientation="vertical"
                    aria-label="Resize package detail panel"
                    title="Drag to resize detail pane"
                    onPointerDown={startDetailResize}
                    className="hidden w-1.5 shrink-0 cursor-col-resize bg-transparent transition-colors hover:bg-accent-secondary/50 @min-[1020px]:block"
                  />
                  <div className="min-w-0 flex-1">
                    <DetailPane
                      selection={picked}
                      actions={{ readonly, busy: opBusy, onAction: requestAction }}
                      onClose={() => setSelection(null)}
                      onPickDep={searchForTerm}
                    />
                  </div>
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
            <Suspense fallback={<ScreenFallback />}>
              <UpdatesScreen api={updatesApi} />
            </Suspense>
          </div>
        )}

        {tab === "news" && (
          <div
            role="tabpanel"
            id="panel-news"
            aria-labelledby="tab-news"
            className="min-h-0 flex-1 overflow-hidden"
          >
            <Suspense fallback={<ScreenFallback />}>
              <NewsScreen />
            </Suspense>
          </div>
        )}

        {tab === "appimages" && (
          <div
            role="tabpanel"
            id="panel-appimages"
            aria-labelledby="tab-appimages"
            className="min-h-0 flex-1 overflow-hidden"
          >
            <Suspense fallback={<ScreenFallback />}>
              <AppImageScreen readonly={readonly} />
            </Suspense>
          </div>
        )}

        {ops.state.op !== null && (
          <OpsBanner ops={ops.state} onCancel={() => void ops.cancel()} onDismiss={dismissOp} />
        )}

        <StatusStripe state={search.state} maintenanceNote={maintenanceNote} />
      </div>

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
        <Suspense fallback={null}>
          <CommandPalette commands={paletteCommands} onClose={() => setPaletteOpen(false)} />
        </Suspense>
      )}

      {shortcuts.open && <ShortcutsOverlay onClose={() => setShortcuts({ open: false })} />}

      {settingsOpen && (
        <Suspense fallback={null}>
          <SettingsScreen ctl={settingsCtl} onClose={() => setSettingsOpen(false)} />
        </Suspense>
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
          <span>Cycle dark palette</span>
          <span>{kbd("Ctrl+T")}</span>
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
