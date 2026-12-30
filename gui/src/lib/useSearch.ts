// Search orchestration hook: owns the run identity chain, the per-call event
// sink binding, debounced auto-run (config `tui.debounce_ms`, clamped like the
// TUI), and the immediate Enter run. The reducer holds the TUI invariants.
import { useCallback, useEffect, useReducer, useRef, useState } from "react";
import {
  emptyFilters,
  initialSearchState,
  searchReducer,
  type SearchState,
} from "../state/searchReducer";
import {
  cancelSearch,
  getConfigSummary,
  normalizeGuiError,
  readBootSnapshot,
  startSearch,
} from "./ipc";
import type { ConfigSummary, GuiError, SearchFilters, SourceChoice } from "../types";

export interface UseSearch {
  state: SearchState;
  query: string;
  setQuery: (q: string) => void;
  filters: SearchFilters;
  setSource: (s: SourceChoice) => void;
  toggle: (k: "use_regex" | "installed_only" | "orphans_only") => void;
  /** v0.13: browse local installed or orphan packages directly (empty query allowed) */
  browseLocal: (kind: "installed" | "orphans") => void;
  run: (immediate?: boolean) => void;
  /** clear query + detail + tear streaming legs down */
  clear: () => void;
  summary: ConfigSummary | null;
  isError: boolean;
  /** refetch after a settings write so limit/source/debounce re-arm */
  reloadSummary: () => void;
}

export function useSearch(): UseSearch {
  const [state, dispatch] = useReducer(searchReducer, initialSearchState);
  const [query, setQuery] = useState("");
  const [filters, setFilters] = useState<SearchFilters>(emptyFilters);
  const [summary, setSummary] = useState<ConfigSummary | null>(() => readBootSnapshot());
  /** bumped by the settings screen after a config write → summary refetch */
  const [reloadSummaryFlag, setReloadSummaryFlag] = useState(0);
  const reloadSummary = useCallback(() => setReloadSummaryFlag((n) => n + 1), []);

  // run identity chain + "which run is current" latch
  const nextIdentity = useRef(1);
  const pending = useRef(false);

  useEffect(() => {
    // On initial mount, if the Zig host already injected window.__PAKMAP_BOOT__,
    // skip the redundant startup RPC; subsequent settings writes still refetch.
    if (reloadSummaryFlag === 0 && readBootSnapshot() !== null) return;
    let alive = true;
    const fetchSummary = () => {
      getConfigSummary()
        .then((s) => {
          if (alive) setSummary(s);
        })
        .catch(() => {
          // fail-open: defaults mirror the lib's (config is single source of truth)
          if (alive) {
            setSummary({
              app_version: "unknown",
              limit: 50,
              source: "all",
              timeout_secs: 30,
              flatpak_enabled: true,
              custom_aur_rpc: false,
              debounce_ms: 400,
            });
          }
        });
    };
    fetchSummary();
    return () => {
      alive = false;
    };
  }, [reloadSummaryFlag]);

  const execute = useCallback(
    (q: string, f: SearchFilters) => {
      const identity = nextIdentity.current++;
      pending.current = true;
      const carried = f.installed_only || f.orphans_only;
      dispatch({
        type: "start",
        identity,
        query: q,
        filters: f,
        carried,
        at: Date.now(),
      });
      const myIdentity = identity;
      startSearch(q, f, (event) => {
        // Bound to THIS call's channel: events from a superseded run can only
        // reach the reducer through their own (stale) identity — no ghost mix.
        dispatch({ type: "stage", identity: myIdentity, event, at: Date.now() });
      }).catch((err: GuiError) => {
        dispatch({ type: "error", error: normalizeGuiError(err) });
      });
    },
    [],
  );

  const triggerRef = useRef(execute);
  const queryRef = useRef(query);
  const filtersRef = useRef(filters);
  queryRef.current = query;
  filtersRef.current = filters;

  // Debounced auto-run — debounce semantics from config, clamped lib-side.
  useEffect(() => {
    if (!pending.current) return; // first render: nothing typed yet
    const deb = Math.max(50, summary?.debounce_ms ?? 400);
    const t = setTimeout(() => {
      const q = queryRef.current.trim();
      const f = filtersRef.current;
      const localOnly = f.installed_only || f.orphans_only;
      if (q === "" && !localOnly) return; // empty remote query stays inert
      triggerRef.current(q, f);
    }, deb);
    return () => clearTimeout(t);
  }, [query, filters, summary?.debounce_ms]);

  const run = useCallback(() => {
    const q = queryRef.current.trim();
    const f = filtersRef.current;
    if (q === "" && !f.installed_only && !f.orphans_only) return;
    triggerRef.current(q, f);
  }, []);

  const clear = useCallback(() => {
    pending.current = false;
    setQuery("");
    cancelSearch().catch(() => undefined);
    dispatch({ type: "reset" });
  }, []);

  const setSource = useCallback((s: SourceChoice) => {
    setFilters((f) => ({ ...f, source: s }));
  }, []);

  const toggle = useCallback((k: "use_regex" | "installed_only" | "orphans_only") => {
    pending.current = true;
    setFilters((f) => {
      const next = { ...f, [k]: !f[k] };
      if (k === "installed_only" && next.installed_only) next.orphans_only = false;
      if (k === "orphans_only" && next.orphans_only) next.installed_only = false;
      if (queryRef.current.trim() === "" && !next.installed_only && !next.orphans_only) {
        pending.current = false;
        dispatch({ type: "reset" });
      }
      return next;
    });
  }, []);

  const browseLocal = useCallback((kind: "installed" | "orphans") => {
    const next: SearchFilters = {
      ...filtersRef.current,
      installed_only: kind === "installed",
      orphans_only: kind === "orphans",
    };
    setQuery("");
    setFilters(next);
    triggerRef.current("", next);
  }, []);

  return {
    state,
    query,
    setQuery: (q: string) => {
      pending.current = true;
      setQuery(q);
    },
    filters,
    setSource,
    toggle,
    browseLocal,
    run,
    clear,
    summary,
    isError: state.error !== null,
    reloadSummary,
  };
}
