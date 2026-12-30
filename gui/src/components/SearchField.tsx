// SearchField — autoselect-on-focus, Enter forces immediate run (no debounce
// wait), Esc clears. Keeps a local typing buffer with 60ms coalescing so fast
// keystrokes never re-render the whole App tree on every single character.
import { Search, X } from "lucide-react";
import { memo, useEffect, useRef, useState } from "react";

interface SearchFieldProps {
  value: string;
  onInput: (v: string) => void;
  onSubmit: (v?: string) => void;
  onClear: () => void;
}

export const SearchField = memo(function SearchField({
  value,
  onInput,
  onSubmit,
  onClear,
}: SearchFieldProps) {
  const inputRef = useRef<HTMLInputElement>(null);
  const [local, setLocal] = useState(value);
  const timerRef = useRef<number | null>(null);
  const latestLocalRef = useRef(local);
  const lastSentRef = useRef(value);
  latestLocalRef.current = local;

  // Sync ONLY when parent changes `value` externally (e.g., Clear, Recent Search, or dep click),
  // never letting a stale parent echo overwrite newer keystrokes already typed locally.
  useEffect(() => {
    if (value !== lastSentRef.current) {
      lastSentRef.current = value;
      latestLocalRef.current = value;
      setLocal(value);
    }
  }, [value]);

  useEffect(() => {
    return () => {
      if (timerRef.current !== null) window.clearTimeout(timerRef.current);
    };
  }, []);

  // Primary focus: the search field is the screen's focal point (ui-design:
  // ONE primary focal point per viewport).
  useEffect(() => {
    inputRef.current?.focus();
  }, []);

  const flushUpstream = (next: string) => {
    if (timerRef.current !== null) {
      window.clearTimeout(timerRef.current);
      timerRef.current = null;
    }
    lastSentRef.current = next;
    onInput(next);
  };

  const handleChange = (next: string) => {
    latestLocalRef.current = next;
    setLocal(next);
    if (timerRef.current !== null) window.clearTimeout(timerRef.current);
    timerRef.current = window.setTimeout(() => {
      timerRef.current = null;
      lastSentRef.current = latestLocalRef.current;
      onInput(latestLocalRef.current);
    }, 60);
  };

  const handleClear = () => {
    if (timerRef.current !== null) {
      window.clearTimeout(timerRef.current);
      timerRef.current = null;
    }
    lastSentRef.current = "";
    latestLocalRef.current = "";
    setLocal("");
    onClear();
  };

  return (
    <form
      className="relative flex flex-1 items-center"
      role="search"
      onSubmit={(e) => {
        e.preventDefault();
        const cur = inputRef.current?.value ?? latestLocalRef.current;
        latestLocalRef.current = cur;
        setLocal(cur);
        flushUpstream(cur);
        onSubmit(cur);
      }}
    >
      <Search
        aria-hidden="true"
        size={16}
        className="pointer-events-none absolute left-3 text-muted-foreground"
      />
      <input
        ref={inputRef}
        value={local}
        onChange={(e) => handleChange(e.target.value)}
        onFocus={(e) => e.target.select()}
        onKeyDown={(e) => {
          if (e.key === "Escape") {
            e.preventDefault();
            handleClear();
          }
        }}
        type="text"
        aria-label="Search packages"
        placeholder="Search packages — / to focus, Enter to search now"
        spellCheck={false}
        autoComplete="off"
        className="h-8.5 w-full rounded-lg border border-border bg-card-muted pl-9 pr-9 text-xs text-foreground placeholder:text-muted-foreground/70 hover:border-accent-secondary/60 focus:border-accent-secondary focus-visible:outline-none"
      />
      {local !== "" && (
        <button
          type="button"
          aria-label="Clear search"
          onClick={handleClear}
          className="absolute right-3 grid size-5 cursor-pointer place-items-center rounded text-muted-foreground transition-colors hover:text-foreground"
        >
          <X size={14} />
        </button>
      )}
    </form>
  );
});
