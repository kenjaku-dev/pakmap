// StagedResults — three group blocks in policy order (Repo → AUR → Flatpak).
// Sticky collapsible headers carry live count badges and skeletons while each
// leg streams; rows are sorted per the active sort ring.
// ARIA: one labelled listbox per leg — axe-core's aria-required-children
// requires `option` rows as direct children.
import { ChevronDown, ChevronRight } from "lucide-react";
import type { LegStage, RowRef } from "../types";
import type { SearchState, SortOrder } from "../state/searchReducer";
import { LEGS, flattenRows, sortPackages } from "../state/searchReducer";
import { ResultRow } from "./ResultRow";
import { EmptyState, type EmptyStateActions } from "./states";

const LEG_META: Record<LegStage, { title: string; tone: string }> = {
  repo: { title: "Repo", tone: "text-accent-secondary" },
  aur: { title: "AUR", tone: "text-accent-tertiary" },
  flatpak: { title: "Flatpak", tone: "text-accent" },
};

interface StagedResultsProps {
  state: SearchState;
  sort: SortOrder;
  collapsed: Partial<Record<LegStage, boolean>>;
  onToggleCollapse: (leg: LegStage) => void;
  selected: RowRef | null;
  onSelect: (ref: RowRef) => void;
  emptyActions?: EmptyStateActions;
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
  listRef,
}: StagedResultsProps) {
  const allRows = flattenRows(state, sort);
  const isEmptyQuery =
    state.query === "" &&
    !state.filters.installed_only &&
    !state.filters.orphans_only &&
    allRows.length === 0;

  if (isEmptyQuery) {
    return (
      <div className="flex-1 overflow-auto p-4" ref={listRef}>
        <EmptyState actions={emptyActions} />
      </div>
    );
  }

  const visibleLegs = state.carriedDone ? LEGS.filter((l) => l === "repo") : LEGS;

  return (
    <div className="flex-1 overflow-auto px-4 pb-4 pt-2" ref={listRef}>
      {state.query === "" && allRows.length > 0 && (
        <p className="mb-2.5 rounded-md border border-border-subtle bg-card px-3 py-1.5 text-nano text-muted-foreground">
          {state.filters.orphans_only
            ? "Showing orphaned local packages — type to filter or clear orphans to search all sources."
            : state.filters.installed_only
              ? "Showing installed local packages — type to filter or clear installed to search all sources."
              : "Showing a filtered view of the current run — type a query to stream all sources."}
        </p>
      )}

      {visibleLegs.map((leg) => {
        const rawPkgs = state.groups[leg];
        const pkgs = rawPkgs === null ? null : sortPackages(rawPkgs, sort);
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
                >
                  {pkgs?.map((pkg) => (
                    <ResultRow
                      key={`${leg}/${pkg.name}`}
                      rowKey={`${leg}/${pkg.name}`}
                      leg={leg}
                      pkg={pkg}
                      selected={selected?.stage === leg && selected?.name === pkg.name}
                      onSelect={() => onSelect({ stage: leg, name: pkg.name })}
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

      {allRows.length === 0 && state.done && (state.query !== "" || state.carriedDone) && (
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
