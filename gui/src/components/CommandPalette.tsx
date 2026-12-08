// CommandPalette — Ctrl+K universal command center (v0.13 desktop UX).
// Lets keyboard-first users jump between areas, trigger local views, run
// maintenance ops (through App's confirm dialog), toggle theme, or open help.
import { Search } from "lucide-react";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { ModalDialog } from "./dialog";
import { kbd } from "./kbd";

export interface PaletteCommand {
  id: string;
  label: string;
  category: string;
  hint?: string;
  shortcut?: string;
  disabled?: boolean;
  run: () => void;
}

export function CommandPalette({
  commands,
  onClose,
}: {
  commands: PaletteCommand[];
  onClose: () => void;
}) {
  const [query, setQuery] = useState("");
  const [index, setIndex] = useState(0);
  const inputRef = useRef<HTMLInputElement>(null);

  const filtered = useMemo(() => {
    const q = query.trim().toLowerCase();
    if (q === "") return commands;
    return commands.filter(
      (c) =>
        c.label.toLowerCase().includes(q) ||
        c.category.toLowerCase().includes(q) ||
        (c.hint?.toLowerCase().includes(q) ?? false),
    );
  }, [commands, query]);

  const safeIndex = filtered.length === 0 ? 0 : Math.min(index, filtered.length - 1);

  const runSelected = useCallback(
    (cmd: PaletteCommand | undefined) => {
      if (!cmd || cmd.disabled) return;
      onClose();
      cmd.run();
    },
    [onClose],
  );

  // Attach native keydown on the input directly (fires before ModalDialog's
  // panel listener calls stopPropagation, so ArrowUp/ArrowDown/Enter work).
  useEffect(() => {
    const el = inputRef.current;
    if (el === null) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "ArrowDown") {
        e.preventDefault();
        if (filtered.length > 0) setIndex((i) => (i + 1) % filtered.length);
      } else if (e.key === "ArrowUp") {
        e.preventDefault();
        if (filtered.length > 0)
          setIndex((i) => (i - 1 + filtered.length) % filtered.length);
      } else if (e.key === "Enter") {
        e.preventDefault();
        runSelected(filtered[safeIndex]);
      }
    };
    el.addEventListener("keydown", onKey);
    return () => el.removeEventListener("keydown", onKey);
  }, [filtered, safeIndex, runSelected]);

  return (
    <ModalDialog label="Command palette" wide onClose={onClose}>
      <h2 className="mb-2.5 text-xs font-semibold uppercase tracking-wider text-muted-foreground">
        Command palette
      </h2>
      <form
        className="relative mb-2.5 flex items-center"
        onSubmit={(e) => {
          e.preventDefault();
          runSelected(filtered[safeIndex]);
        }}
      >
        <Search
          size={15}
          aria-hidden="true"
          className="pointer-events-none absolute left-3 text-muted-foreground"
        />
        <input
          ref={inputRef}
          data-autofocus
          type="text"
          value={query}
          onChange={(e) => {
            setQuery(e.target.value);
            setIndex(0);
          }}
          aria-label="Filter commands"
          placeholder="Type a command or area…"
          spellCheck={false}
          autoComplete="off"
          className="h-9 w-full rounded-lg border border-border bg-card-muted pl-9 pr-3 text-xs text-foreground placeholder:text-muted-foreground/70 focus:border-accent-secondary focus-visible:outline-none"
        />
      </form>

      <div
        role="listbox"
        aria-label="Available commands"
        className="max-h-72 space-y-0.5 overflow-y-auto"
      >
        {filtered.length === 0 ? (
          <p className="px-3 py-6 text-center text-xs text-muted-foreground">
            No matching commands for “{query}”.
          </p>
        ) : (
          filtered.map((cmd, idx) => {
            const active = idx === safeIndex;
            return (
              <button
                key={cmd.id}
                type="button"
                role="option"
                aria-selected={active}
                disabled={cmd.disabled}
                onMouseEnter={() => setIndex(idx)}
                onClick={() => runSelected(cmd)}
                className={
                  "flex w-full cursor-pointer items-center justify-between gap-3 rounded-md border px-3 py-2 text-left transition-colors disabled:cursor-not-allowed disabled:opacity-45 " +
                  (active
                    ? "border-accent-secondary bg-accent-secondary-soft text-foreground"
                    : "border-transparent text-foreground hover:bg-card-muted")
                }
              >
                <span className="min-w-0">
                  <span className="block truncate text-xs font-medium">{cmd.label}</span>
                  {cmd.hint && (
                    <span className="block truncate text-2xs text-muted-foreground">
                      {cmd.hint}
                    </span>
                  )}
                </span>
                <span className="flex shrink-0 items-center gap-2">
                  <span className="rounded bg-card-muted px-1.5 py-0.5 text-2xs text-muted-foreground">
                    {cmd.category}
                  </span>
                  {cmd.shortcut && <span>{kbd(cmd.shortcut)}</span>}
                </span>
              </button>
            );
          })
        )}
      </div>

      <p className="mt-2.5 flex items-center justify-between border-t border-border-subtle pt-2 text-2xs text-muted-foreground">
        <span>
          {kbd("↑")} {kbd("↓")} navigate · {kbd("Enter")} run
        </span>
        <span>{kbd("Esc")} close</span>
      </p>
    </ModalDialog>
  );
}
