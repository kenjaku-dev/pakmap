// Designed states — empty/first-run with actionable quick starters, quick hint,
// and consistent keyboard-first signifiers (1-4 areas, Ctrl+K, j/k).
import { ArrowUpCircle, PackageCheck, Settings, Trash2 } from "lucide-react";
import { kbd } from "./kbd";
import { BrandMark } from "./BrandMark";

export interface EmptyStateActions {
  onBrowseInstalled: () => void;
  onBrowseOrphans: () => void;
  onOpenUpdates: () => void;
  onOpenSettings: () => void;
}

export function EmptyState({ actions }: { actions?: EmptyStateActions }) {
  return (
    <div className="mx-auto flex max-w-xl flex-col items-center gap-4 pt-12 text-center">
      <BrandMark size={44} />
      <div className="space-y-1.5">
        <h2 className="text-base font-semibold tracking-tight text-foreground">
          Search Arch, AUR and Flatpak
        </h2>
        <p className="mx-auto max-w-md text-xs leading-relaxed text-muted-foreground">
          Results stream in per source — the repo leg lands first, AUR and Flatpak follow
          as they arrive. Nothing is joined behind the scenes.
        </p>
      </div>

      {actions && (
        <div
          className="mt-1 grid w-full max-w-lg grid-cols-2 gap-2 text-left sm:grid-cols-4"
          aria-label="Quick actions"
        >
          <button
            type="button"
            onClick={actions.onBrowseInstalled}
            className="flex cursor-pointer flex-col gap-1 rounded-lg border border-border bg-card p-3 transition-colors hover:border-accent-secondary/70 hover:bg-card-muted"
          >
            <PackageCheck size={15} aria-hidden="true" className="text-accent" />
            <span className="text-xs font-medium text-foreground">Installed</span>
            <span className="text-2xs text-muted-foreground">Browse localdb</span>
          </button>
          <button
            type="button"
            onClick={actions.onBrowseOrphans}
            className="flex cursor-pointer flex-col gap-1 rounded-lg border border-border bg-card p-3 transition-colors hover:border-accent-secondary/70 hover:bg-card-muted"
          >
            <Trash2 size={15} aria-hidden="true" className="text-destructive" />
            <span className="text-xs font-medium text-foreground">Orphans</span>
            <span className="text-2xs text-muted-foreground">Unused deps</span>
          </button>
          <button
            type="button"
            onClick={actions.onOpenUpdates}
            className="flex cursor-pointer flex-col gap-1 rounded-lg border border-border bg-card p-3 transition-colors hover:border-accent-secondary/70 hover:bg-card-muted"
          >
            <ArrowUpCircle size={15} aria-hidden="true" className="text-accent-secondary" />
            <span className="text-xs font-medium text-foreground">Updates</span>
            <span className="text-2xs text-muted-foreground">Repo &amp; AUR</span>
          </button>
          <button
            type="button"
            onClick={actions.onOpenSettings}
            className="flex cursor-pointer flex-col gap-1 rounded-lg border border-border bg-card p-3 transition-colors hover:border-accent-secondary/70 hover:bg-card-muted"
          >
            <Settings size={15} aria-hidden="true" className="text-accent-tertiary" />
            <span className="text-xs font-medium text-foreground">Settings</span>
            <span className="text-2xs text-muted-foreground">Shared config</span>
          </button>
        </div>
      )}

      <ul className="mt-2 grid grid-cols-1 gap-x-6 gap-y-1.5 rounded-lg border border-border-subtle bg-card/70 px-4 py-3 text-left text-nano text-muted-foreground sm:grid-cols-2">
        <li>
          {kbd("/")} focus search · {kbd("Enter")} search now
        </li>
        <li>
          {kbd("↑")}/{kbd("↓")} or {kbd("j")}/{kbd("k")} rows · {kbd("Enter")} detail
        </li>
        <li>
          {kbd("Ctrl+K")} command palette · {kbd("?")} shortcuts
        </li>
        <li>
          {kbd("1")}–{kbd("4")} areas · {kbd("Esc")} close / clear
        </li>
      </ul>

      <p className="text-nano text-muted-foreground">
        Configured limit and sources come from the shared config{" "}
        <span className="font-mono text-foreground">~/.config/pakmap/config.toml</span>.
      </p>
    </div>
  );
}

export function QuickHint({ text }: { text: string }) {
  return (
    <p className="rounded-lg border border-border bg-card px-3 py-2.5 text-xs text-muted-foreground">
      {text}
    </p>
  );
}
