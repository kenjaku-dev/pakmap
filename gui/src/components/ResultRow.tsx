// ResultRow — scannable desktop row with dual-font visual hierarchy:
// monospace for package name, tabular version, source chip and AUR metrics;
// sans-serif for the description. No nested interactive controls inside
// role="option" (WCAG/axe nested-interactive rule).
import type { LegStage, PackageDto } from "../types";
import { badgeLabels } from "./badges";

const LEG_TONE: Record<LegStage, string> = {
  repo: "text-accent-secondary",
  aur: "text-accent-tertiary",
  flatpak: "text-accent",
};

interface ResultRowProps {
  rowKey: string;
  leg: LegStage;
  pkg: PackageDto;
  selected: boolean;
  onSelect: () => void;
}

export function ResultRow({ rowKey, leg, pkg, selected, onSelect }: ResultRowProps) {
  const badges = badgeLabels(pkg);
  const showAurSignal = leg === "aur" && (pkg.votes !== null || pkg.popularity !== null);

  return (
    <div
      role="option"
      tabIndex={-1}
      id={`row-${rowKey.replace("/", "--")}`}
      data-rowkey={rowKey}
      aria-selected={selected}
      onClick={onSelect}
      className={
        "row-in group flex min-h-8 w-full cursor-pointer items-center gap-2.5 rounded-md border px-2.5 py-1 transition-colors " +
        (selected
          ? "border-accent-secondary bg-accent-secondary-soft"
          : "border-transparent hover:border-border-subtle hover:bg-card")
      }
      title={pkg.description ?? pkg.name}
    >
      <span className="min-w-44 max-w-60 shrink-0 truncate font-mono text-xs font-semibold text-foreground">
        {pkg.name}
      </span>
      <span className="min-w-20 max-w-28 shrink-0 truncate font-mono text-nano tabular-nums text-muted-foreground">
        {pkg.version}
      </span>
      <span
        className={`shrink-0 rounded border border-border-subtle bg-card-muted px-1.5 py-0.5 font-mono text-2xs uppercase tracking-wider ${LEG_TONE[leg]}`}
      >
        {pkg.repo}
      </span>
      {pkg.installed && (
        <span className="shrink-0 font-mono text-2xs font-semibold text-accent">
          [installed]
        </span>
      )}
      {badges.length > 0 && (
        <span className="shrink-0 font-mono text-2xs font-semibold text-destructive">
          [{badges.join("][")}]
        </span>
      )}
      <span className="min-w-0 flex-1 truncate text-xs text-muted-foreground">
        {pkg.description ?? ""}
      </span>
      {showAurSignal && (
        <span
          className="hidden shrink-0 rounded bg-card-muted px-1.5 py-0.5 font-mono text-2xs tabular-nums text-muted-foreground sm:inline-block"
          aria-label={
            pkg.votes !== null ? `${pkg.votes} AUR votes` : "AUR popularity"
          }
        >
          {pkg.votes !== null ? `+${pkg.votes}` : ""}
          {pkg.votes !== null && pkg.popularity !== null ? " · " : ""}
          {pkg.popularity !== null ? pkg.popularity.toFixed(1) : ""}
        </span>
      )}
    </div>
  );
}
