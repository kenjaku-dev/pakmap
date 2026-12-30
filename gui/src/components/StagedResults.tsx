// StagedResults — three group blocks in policy order (Repo → AUR → Flatpak).
// Sticky collapsible headers carry live count badges and skeletons while each
// leg streams; rows are memo-sorted per leg and automatically windowed when a
// leg exceeds VIRTUAL_THRESHOLD (e.g. 1,500+ installed local packages) so
// scrolling stays locked at 60–120fps.
// ARIA: one labelled listbox per leg — axe-core's aria-required-children
// requires `option` rows as direct children.
import { ChevronDown, ChevronRight } from "lucide-react";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import type { LegStage, PackageDto, RowRef } from "../types";
import type { SearchState, SortOrder } from "../state/searchReducer";
import { LEGS, sortPackages } from "../state/searchReducer";
import { ResultRow } from "./ResultRow";
import { EmptyState, type EmptyStateActions } from "./states";

const LEG_META: Record<LegStage, { title: string; tone: string }> = {
  repo: { title: "Repo", tone: "text-accent-secondary" },
  aur: { title: "AUR", tone: "text-accent-tertiary" },
  flatpak: { title: "Flatpak", tone: "text-accent" },
};

const VIRTUAL_THRESHOLD = 80;
const ROW_STRIDE_PX = 38;
const OVERSCAN_ROWS = 12;

interface StagedResultsProps {
  state: SearchState;
  sort: SortOrder;
  collapsed: Partial<Record<LegStage, boolean>>;
  onToggleCollapse: (leg: LegStage) => void;
  selected: RowRef | null;
  onSelect: (ref: RowRef) => void;
  emptyActions?: EmptyStateActions;
  recentSearches?: string[];
  onPickRecent?: (q: string) => void;
  onClearRecent?: () => void;
  listRef?: React.RefObject<HTMLDivElement | null>;
}

export function StagedResults({
  state,
  sort,
  collapsed,
  onToggleCollapse,
  selected,
  onSelect,
  emptyActions,
  recentSearches,
  onPickRecent,
  onClearRecent,
  listRef,
}: StagedResultsProps) {
  const internalRef = useRef<HTMLDivElement | null>(null);
  const scrollElRef = listRef ?? internalRef;
  const [scrollTop, setScrollTop] = useState(0);
  const [viewportH, setViewportH] = useState(720);

  // Stable callback so React.memo on ResultRow skips re-renders on selection change.
  const handleSelectRow = useCallback(
    (stage: LegStage, name: string) => {
      onSelect({ stage, name });
    },
    [onSelect],
  );

  // Memoize sorted arrays per leg — moving selection up/down does ZERO re-sorting.
  const sortedRepo = useMemo(
    () => (state.groups.repo === null ? null : sortPackages(state.groups.repo, sort)),
    [state.groups.repo, sort],
  );
  const sortedAur = useMemo(
    () => (state.groups.aur === null ? null : sortPackages(state.groups.aur, sort)),
    [state.groups.aur, sort],
  );
  const sortedFlatpak = useMemo(
    () => (state.groups.flatpak === null ? null : sortPackages(state.groups.flatpak, sort)),
    [state.groups.flatpak, sort],
  );

  const sortedByLeg: Record<LegStage, PackageDto[] | null> = useMemo(
    () => ({ repo: sortedRepo, aur: sortedAur, flatpak: sortedFlatpak }),
    [sortedRepo, sortedAur, sortedFlatpak],
  );

  const totalCount =
    (sortedRepo?.length ?? 0) + (sortedAur?.length ?? 0) + (sortedFlatpak?.length ?? 0);
  const needsVirtual =
    (sortedRepo?.length ?? 0) > VIRTUAL_THRESHOLD ||
    (sortedAur?.length ?? 0) > VIRTUAL_THRESHOLD ||
    (sortedFlatpak?.length ?? 0) > VIRTUAL_THRESHOLD;

  useEffect(() => {
    if (!needsVirtual) return;
    const el = scrollElRef.current;
    if (!el) return;
    let raf = 0;
    const sync = () => {
      raf = 0;
      setScrollTop(el.scrollTop);
      setViewportH(el.clientHeight || 720);
    };
    const onScroll = () => {
      if (!raf) raf = window.requestAnimationFrame(sync);
    };
    sync();
    el.addEventListener("scroll", onScroll, { passive: true });
    window.addEventListener("resize", onScroll, { passive: true });
    return () => {
      el.removeEventListener("scroll", onScroll);
      window.removeEventListener("resize", onScroll);
      if (raf) window.cancelAnimationFrame(raf);
    };
  }, [needsVirtual, scrollElRef]);

  const isEmptyQuery =
    state.query === "" &&
    !state.filters.installed_only &&
    !state.filters.orphans_only &&
    totalCount === 0;

  if (isEmptyQuery) {
    return (
      <div className="flex-1 overflow-auto p-4" ref={scrollElRef}>
        <EmptyState
          actions={emptyActions}
          recentSearches={recentSearches}
          onPickRecent={onPickRecent}
          onClearRecent={onClearRecent}
        />
      </div>
    );
  }

  const visibleLegs = state.carriedDone ? LEGS.filter((l) => l === "repo") : LEGS;

  return (
    <div className="scroll-sticky-pad flex-1 overflow-auto overscroll-contain px-4 pb-4 pt-2" ref={scrollElRef}>
      {state.query === "" && totalCount > 0 && (
        <p className="mb-2.5 rounded-lg border border-border-subtle bg-card px-3 py-1.5 text-nano text-muted-foreground">
          {state.filters.orphans_only
            ? "Showing orphaned local packages — type to filter or clear orphans to search all sources."
            : state.filters.installed_only
              ? "Showing installed local packages — type to filter or clear installed to search all sources."
              : "Showing a filtered view of the current run — type a query to stream all sources."}
        </p>
      )}

      {visibleLegs.map((leg) => {
        const pkgs = sortedByLeg[leg];
        const isCollapsed = Boolean(collapsed[leg]);
        const activeId =
          !isCollapsed && selected && selected.stage === leg
            ? `row-${selected.stage}--${selected.name}`
            : undefined;
        const sectionTitle =
          state.carriedDone && leg === "repo"
            ? state.filters.orphans_only
              ? "Orphans"
              : state.filters.installed_only
                ? "Installed"
                : LEG_META[leg].title
            : LEG_META[leg].title;

        const useWindow = pkgs !== null && pkgs.length > VIRTUAL_THRESHOLD;
        let startIdx = 0;
        let endIdx = pkgs?.length ?? 0;
        if (useWindow && pkgs) {
          startIdx = Math.max(0, Math.floor(scrollTop / ROW_STRIDE_PX) - OVERSCAN_ROWS);
          const visibleCount = Math.ceil(viewportH / ROW_STRIDE_PX) + OVERSCAN_ROWS * 2;
          endIdx = Math.min(pkgs.length, startIdx + visibleCount);
          // Always keep keyboard-selected row mounted inside the window.
          if (selected && selected.stage === leg) {
            const selIdx = pkgs.findIndex((p) => p.name === selected.name);
            if (selIdx >= 0) {
              if (selIdx < startIdx) startIdx = Math.max(0, selIdx - 4);
              if (selIdx >= endIdx) endIdx = Math.min(pkgs.length, selIdx + 5);
            }
          }
        }
        const topPad = useWindow ? startIdx * ROW_STRIDE_PX : 0;
        const bottomPad = useWindow && pkgs ? Math.max(0, (pkgs.length - endIdx) * ROW_STRIDE_PX) : 0;
        const slice = pkgs ? (useWindow ? pkgs.slice(startIdx, endIdx) : pkgs) : null;

        return (
          <section key={leg} aria-label={`${LEG_META[leg].title} results`} className="mb-2">
            <header className="sticky top-0 z-[1] flex items-center gap-2 border-b border-border-subtle bg-background/95 px-1 py-1.5 backdrop-blur-xs">
              <button
                type="button"
                aria-expanded={!isCollapsed}
                aria-label={`Toggle ${LEG_META[leg].title} results`}
                onClick={() => onToggleCollapse(leg)}
                className="flex cursor-pointer items-center gap-1.5 rounded px-1 py-0.5 text-left transition-colors hover:bg-card-muted"
              >
                {isCollapsed ? (
                  <ChevronRight size={13} aria-hidden="true" className="text-muted-foreground" />
                ) : (
                  <ChevronDown size={13} aria-hidden="true" className="text-muted-foreground" />
                )}
                <h3
                  className={`text-nano font-semibold uppercase tracking-wider ${LEG_META[leg].tone}`}
                >
                  {sectionTitle}
                </h3>
              </button>
              <span
                data-testid={`count-${leg}`}
                className="min-w-7 rounded-md border border-border-subtle bg-card px-1.5 text-center font-mono text-2xs tabular-nums text-muted-foreground"
              >
                {pkgs === null ? "…" : String(pkgs.length)}
              </span>
              {pkgs === null && state.query !== "" && <SkeletonLine />}
            </header>

            {!isCollapsed && (
              <>
                <div
                  role="listbox"
                  aria-label={`${LEG_META[leg].title} results`}
                  tabIndex={-1}
                  aria-activedescendant={activeId}
                  className="mt-1 space-y-0.5"
                  style={
                    useWindow
                      ? { paddingTop: `${topPad}px`, paddingBottom: `${bottomPad}px` }
                      : undefined
                  }
                >
                  {slice?.map((pkg) => (
                    <ResultRow
                      key={`${leg}/${pkg.name}`}
                      rowKey={`${leg}/${pkg.name}`}
                      leg={leg}
                      pkg={pkg}
                      selected={selected?.stage === leg && selected?.name === pkg.name}
                      onSelectRow={handleSelectRow}
                    />
                  ))}
                </div>

                {pkgs !== null && pkgs.length === 0 && (
                  <p className="px-2 py-2 text-nano text-muted-foreground">
                    {leg === "flatpak"
                      ? "no flatpak results (or flatpak disabled)"
                      : "nothing found"}
                  </p>
                )}
              </>
            )}
          </section>
        );
      })}

      {totalCount === 0 && state.done && (state.query !== "" || state.carriedDone) && (
        <p className="mt-3 rounded-lg border border-border bg-card px-3.5 py-3 text-xs text-muted-foreground">
          {state.query !== ""
            ? `Nothing matches “${state.query}” — try fewer filters or a shorter query.`
            : "No matching local packages found."}
        </p>
      )}
    </div>
  );
}

function SkeletonLine() {
  return <span className="skeleton h-2 w-24 rounded" />;
}
