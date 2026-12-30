// ResultRow — memoized, scannable desktop row with dual-font visual hierarchy:
// monospace for package name, tabular version, source pill and AUR metrics;
// sans-serif for the description. No nested interactive controls inside
// role="option" (WCAG/axe nested-interactive rule).
import { memo, useCallback } from "react";
import type { LegStage, PackageDto } from "../types";
import { badgeLabels } from "./badges";

const LEG_PILL: Record<LegStage, string> = {
  repo: "border-accent-secondary/30 bg-accent-secondary-soft text-accent-secondary",
  aur: "border-accent-tertiary/30 bg-accent-tertiary/12 text-accent-tertiary",
  flatpak: "border-accent/30 bg-accent-soft text-accent",
};

interface ResultRowProps {
  rowKey: string;
  leg: LegStage;
  pkg: PackageDto;
  selected: boolean;
  onSelectRow: (leg: LegStage, name: string) => void;
}

export const ResultRow = memo(function ResultRow({
  rowKey,
  leg,
  pkg,
  selected,
  onSelectRow,
}: ResultRowProps) {
  const badges = badgeLabels(pkg);
  const showAurSignal = leg === "aur" && (pkg.votes !== null || pkg.popularity !== null);
  const handleClick = useCallback(() => {
    onSelectRow(leg, pkg.name);
  }, [onSelectRow, leg, pkg.name]);

  return (
    <div
      role="option"
      tabIndex={-1}
      id={`row-${rowKey.replace("/", "--")}`}
      data-rowkey={rowKey}
      aria-selected={selected}
      onClick={handleClick}
      className={
        "row-in row-contain group flex min-h-9 w-full cursor-pointer items-center gap-2.5 rounded-lg border px-3 py-1.5 transition-colors " +
        (selected
          ? "border-accent-secondary/80 bg-accent-secondary-soft shadow-xs"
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
        className={`shrink-0 rounded-md border px-1.5 py-0.5 font-mono text-2xs uppercase tracking-wider ${LEG_PILL[leg]}`}
      >
        {pkg.repo}
      </span>
      {pkg.installed && (
        <span className="inline-flex shrink-0 items-center gap-1 rounded-full border border-accent/35 bg-card px-2 py-0.5 font-mono text-2xs font-semibold text-accent">
          <span aria-hidden="true" className="size-1.5 rounded-full bg-accent" />
          [installed]
        </span>
      )}
      {badges.length > 0 && (
        <span className="inline-flex shrink-0 items-center gap-1">
          {badges.map((b) => (
            <span
              key={b}
              className="rounded-full border border-destructive/35 bg-card px-2 py-0.5 font-mono text-2xs font-semibold text-destructive"
            >
              [{b}]
            </span>
          ))}
        </span>
      )}
      <span className="min-w-0 flex-1 truncate text-xs text-muted-foreground">
        {pkg.description ?? ""}
      </span>
      {showAurSignal && (
        <span
          className="hidden shrink-0 rounded-md border border-border-subtle bg-card-muted px-1.5 py-0.5 font-mono text-2xs tabular-nums text-muted-foreground sm:inline-block"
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
});
