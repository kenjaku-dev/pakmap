// FilterBar — segmented source control + toggle chips + sort order selector.
// Keyboard-reachable (Tab), aria-pressed state, crisp spacing and contrast.
import { ArrowUpDown } from "lucide-react";
import { memo } from "react";
import type { SearchFilters, SourceChoice } from "../types";
import { SORT_ORDERS, type SortOrder } from "../state/searchReducer";

const SOURCES: ReadonlyArray<{ id: SourceChoice; label: string }> = [
  { id: "all", label: "All" },
  { id: "repo", label: "Repo" },
  { id: "aur", label: "AUR" },
  { id: "flatpak", label: "Flatpak" },
];

interface FilterBarProps {
  filters: SearchFilters;
  sort: SortOrder;
  flatpakAvailable: boolean;
  onSource: (s: SourceChoice) => void;
  onToggle: (k: "use_regex" | "installed_only" | "orphans_only") => void;
  onSort: (s: SortOrder) => void;
}

function Chip({
  label,
  pressed,
  onClick,
  hint,
}: {
  label: string;
  pressed: boolean;
  onClick: () => void;
  hint: string;
}) {
  return (
    <button
      type="button"
      aria-pressed={pressed}
      title={hint}
      onClick={onClick}
      className={
        "h-7 cursor-pointer rounded-full border px-3 text-nano font-medium transition-colors " +
        (pressed
          ? "border-accent bg-accent-soft text-accent"
          : "border-border bg-card text-muted-foreground hover:border-accent-secondary/60 hover:text-foreground")
      }
    >
      {label}
    </button>
  );
}

export const FilterBar = memo(function FilterBar({
  filters,
  sort,
  flatpakAvailable,
  onSource,
  onToggle,
  onSort,
}: FilterBarProps) {
  return (
    <div
      className="flex flex-wrap items-center gap-2.5 border-b border-border bg-card/85 px-4 py-2"
      role="toolbar"
      aria-label="Search filters"
    >
      <div
        className="flex items-center rounded-lg border border-border bg-background/70 p-0.5"
        role="group"
        aria-label="Source filter"
      >
        {SOURCES.map((s) => {
          const disabled = s.id === "flatpak" && !flatpakAvailable;
          const active = filters.source === s.id;
          return (
            <button
              key={s.id}
              type="button"
              disabled={disabled}
              aria-pressed={active}
              onClick={() => onSource(s.id)}
              className={
                "h-6 cursor-pointer rounded-md px-2.5 text-nano font-medium transition-colors disabled:cursor-not-allowed disabled:opacity-40 " +
                (active
                  ? "bg-accent-secondary-soft text-accent-secondary shadow-xs"
                  : "text-muted-foreground hover:text-foreground")
              }
            >
              {s.label}
            </button>
          );
        })}
      </div>

      <span aria-hidden="true" className="h-4 w-px bg-border-subtle" />

      <div className="flex flex-wrap items-center gap-1.5">
        <Chip
          label="regex"
          hint="Interpret the query as a regular expression (matches like the TUI)"
          pressed={filters.use_regex}
          onClick={() => onToggle("use_regex")}
        />
        <Chip
          label="installed"
          hint="Only installed packages (localdb fast path — works even with an empty query)"
          pressed={filters.installed_only}
          onClick={() => onToggle("installed_only")}
        />
        <Chip
          label="orphans"
          hint="Installed as dependency with nothing requiring it (pacman -Qdt)"
          pressed={filters.orphans_only}
          onClick={() => onToggle("orphans_only")}
        />
      </div>

      <div
        className="ml-auto flex items-center gap-1.5"
        role="group"
        aria-label="Sort results"
      >
        <ArrowUpDown size={13} aria-hidden="true" className="shrink-0 text-muted-foreground" />
        <div className="flex items-center rounded-lg border border-border bg-background/70 p-0.5">
          {SORT_ORDERS.map((o) => {
            const active = sort === o.id;
            return (
              <button
                key={o.id}
                type="button"
                aria-pressed={active}
                onClick={() => onSort(o.id)}
                className={
                  "h-6 cursor-pointer rounded-md px-2 text-nano font-medium transition-colors " +
                  (active
                    ? "bg-card text-foreground shadow-xs ring-1 ring-border-subtle"
                    : "text-muted-foreground hover:text-foreground")
                }
              >
                {o.label}
              </button>
            );
          })}
        </div>
      </div>
    </div>
  );
});
