// Tabs — desktop navigation rail & compact tablist (Search | Updates | News | AppImages).
// Supports vertical (sidebar rail) and horizontal (compact header) orientations
// with proper ARIA tablist semantics, live Updates badge (aria-hidden so tab
// accessible names remain exact), and roving arrow-key navigation.
import { ArrowUpCircle, Box, Newspaper, Search } from "lucide-react";
import { useCallback } from "react";
import { TABS, type TabId } from "../lib/tabs";

const TAB_ICON: Record<TabId, typeof Search> = {
  search: Search,
  updates: ArrowUpCircle,
  news: Newspaper,
  appimages: Box,
};

export function Tabs({
  active,
  onChange,
  orientation = "horizontal",
  collapsed = false,
  updatesBadge = null,
}: {
  active: TabId;
  onChange: (tab: TabId) => void;
  orientation?: "horizontal" | "vertical";
  collapsed?: boolean;
  updatesBadge?: number | null;
}) {
  const onKey = useCallback(
    (e: React.KeyboardEvent<HTMLDivElement>) => {
      const idx = TABS.findIndex((t) => t.id === active);
      let next: number | null = null;
      const forward = orientation === "vertical" ? "ArrowDown" : "ArrowRight";
      const backward = orientation === "vertical" ? "ArrowUp" : "ArrowLeft";
      if (e.key === forward || e.key === "ArrowRight") next = (idx + 1) % TABS.length;
      else if (e.key === backward || e.key === "ArrowLeft")
        next = (idx - 1 + TABS.length) % TABS.length;
      else if (e.key === "Home") next = 0;
      else if (e.key === "End") next = TABS.length - 1;
      if (next !== null) {
        e.preventDefault();
        e.stopPropagation();
        onChange(TABS[next]!.id);
        document
          .querySelector<HTMLButtonElement>(`#tab-${TABS[next]!.id}`)
          ?.focus();
      }
    },
    [active, onChange, orientation],
  );

  if (orientation === "vertical") {
    return (
      <div
        role="tablist"
        aria-label="Areas"
        aria-orientation="vertical"
        onKeyDown={onKey}
        className="flex flex-col gap-1"
      >
        {TABS.map((t) => {
          const selected = active === t.id;
          const Icon = TAB_ICON[t.id];
          const showBadge = t.id === "updates" && updatesBadge !== null && updatesBadge > 0;
          return (
            <button
              key={t.id}
              id={`tab-${t.id}`}
              role="tab"
              type="button"
              aria-selected={selected}
              aria-controls={`panel-${t.id}`}
              aria-label={collapsed ? t.label : undefined}
              title={collapsed ? `${t.label} (${t.key})` : undefined}
              tabIndex={selected ? 0 : -1}
              onClick={() => onChange(t.id)}
              className={`group relative flex h-9 cursor-pointer items-center rounded-lg text-xs transition-colors ${
                collapsed ? "justify-center px-2" : "gap-2.5 px-2.5"
              } ${
                selected
                  ? "bg-card font-semibold text-foreground shadow-xs ring-1 ring-border"
                  : "text-muted-foreground hover:bg-card-muted/70 hover:text-foreground"
              }`}
            >
              <Icon
                size={15}
                aria-hidden="true"
                className={`shrink-0 ${selected ? "text-accent-secondary" : "text-muted-foreground group-hover:text-foreground"}`}
              />
              {!collapsed && <span className="truncate">{t.label}</span>}
              {showBadge && (
                <span
                  aria-hidden="true"
                  className={
                    collapsed
                      ? "absolute right-1 top-1 flex h-4 min-w-4 items-center justify-center rounded-full bg-accent px-1 font-mono text-2xs font-bold tabular-nums text-on-accent"
                      : "ml-auto rounded-full bg-accent-soft px-1.5 py-0.25 font-mono text-2xs font-semibold tabular-nums text-accent"
                  }
                >
                  {updatesBadge > 99 ? "99+" : updatesBadge}
                </span>
              )}
              {!collapsed && !showBadge && (
                <span
                  aria-hidden="true"
                  className="ml-auto rounded bg-card-muted px-1 font-mono text-2xs text-muted-foreground"
                >
                  {t.key}
                </span>
              )}
            </button>
          );
        })}
      </div>
    );
  }

  return (
    <div
      role="tablist"
      aria-label="Areas"
      onKeyDown={onKey}
      className="flex items-center gap-1 rounded-lg border border-border-subtle bg-background/70 p-0.5"
    >
      {TABS.map((t) => {
        const selected = active === t.id;
        const Icon = TAB_ICON[t.id];
        const showBadge = t.id === "updates" && updatesBadge !== null && updatesBadge > 0;
        return (
          <button
            key={t.id}
            id={`tab-${t.id}`}
            role="tab"
            type="button"
            aria-selected={selected}
            aria-controls={`panel-${t.id}`}
            tabIndex={selected ? 0 : -1}
            onClick={() => onChange(t.id)}
            className={`flex h-7 cursor-pointer items-center gap-1.5 rounded-md px-2.5 text-xs transition-colors ${
              selected
                ? "bg-card font-semibold text-foreground shadow-xs ring-1 ring-border"
                : "text-muted-foreground hover:bg-card-muted/60 hover:text-foreground"
            }`}
          >
            <Icon size={13} aria-hidden="true" className="shrink-0" />
            <span>{t.label}</span>
            {showBadge ? (
              <span
                aria-hidden="true"
                className="rounded-full bg-accent-soft px-1.5 font-mono text-2xs font-semibold tabular-nums text-accent"
              >
                {updatesBadge > 99 ? "99+" : updatesBadge}
              </span>
            ) : (
              <span
                aria-hidden="true"
                className="hidden rounded bg-card-muted px-1 font-mono text-2xs text-muted-foreground sm:inline"
              >
                {t.key}
              </span>
            )}
          </button>
        );
      })}
    </div>
  );
}
