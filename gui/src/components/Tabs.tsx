// Tabs — navigation (Search | Updates | News | AppImages). Proper tablist
// semantics: tabs are the only consumers of Tab/arrow keys here, each panel
// is labelled by its tab, active tab is aria-selected.
import { useCallback } from "react";
import { TABS, type TabId } from "../lib/tabs";

export function Tabs({
  active,
  onChange,
}: {
  active: TabId;
  onChange: (tab: TabId) => void;
}) {
  const onKey = useCallback(
    (e: React.KeyboardEvent<HTMLDivElement>) => {
      const idx = TABS.findIndex((t) => t.id === active);
      let next: number | null = null;
      if (e.key === "ArrowRight") next = (idx + 1) % TABS.length;
      else if (e.key === "ArrowLeft") next = (idx - 1 + TABS.length) % TABS.length;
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
    [active, onChange],
  );

  return (
    <div
      role="tablist"
      aria-label="Areas"
      onKeyDown={onKey}
      className="flex items-center gap-1 rounded-lg border border-border-subtle bg-background/70 p-0.5"
    >
      {TABS.map((t) => {
        const selected = active === t.id;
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
            <span>{t.label}</span>
            <span
              aria-hidden="true"
              className="hidden rounded bg-card-muted px-1 font-mono text-2xs text-muted-foreground sm:inline"
            >
              {t.key}
            </span>
          </button>
        );
      })}
    </div>
  );
}
