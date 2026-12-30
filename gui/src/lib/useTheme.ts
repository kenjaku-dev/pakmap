// useTheme — device theme (system | light | dark) + dark palette presets
// synced with pakmap's TUI themes (Tokyo Night, Catppuccin Mocha, Nord, High Contrast).
// D1 (v0.10.0): a backend override (window.__PAKMAP_THEME_OVERRIDE from
// [gui] theme) LOCKS the light/dark mode; palette presets customize the dark
// appearance orthogonally without breaking D1 or existing theme contracts.
import { useCallback, useEffect, useState } from "react";

export type ThemeMode = "system" | "light" | "dark";
export type Resolved = "light" | "dark";
export type DarkPalette = "tokyo-night" | "catppuccin" | "nord" | "high-contrast";

export const DARK_PALETTES: ReadonlyArray<{ id: DarkPalette; label: string }> = [
  { id: "tokyo-night", label: "Tokyo Night" },
  { id: "catppuccin", label: "Catppuccin Mocha" },
  { id: "nord", label: "Nord" },
  { id: "high-contrast", label: "High Contrast" },
];

const KEY = "pakmap-theme";
const PALETTE_KEY = "pakmap-palette";

/** Backend-injected value ([gui] theme ≠ device); absent when device. */
export function themeOverride(): ThemeMode | null {
  const ov = (window as { __PAKMAP_THEME_OVERRIDE?: unknown }).__PAKMAP_THEME_OVERRIDE;
  return ov === "system" || ov === "light" || ov === "dark" ? ov : null;
}

export function systemPrefersLight(): boolean {
  return typeof window !== "undefined" &&
    window.matchMedia !== undefined &&
    window.matchMedia("(prefers-color-scheme: light)").matches;
}

export function readStoredMode(): ThemeMode {
  try {
    const raw = localStorage.getItem(KEY);
    if (raw === "light" || raw === "dark" || raw === "system") return raw;
  } catch {
    /* storage unavailable (e.g. restrictive webview) → system */
  }
  return "system";
}

export function readStoredPalette(): DarkPalette {
  try {
    const raw = localStorage.getItem(PALETTE_KEY);
    if (
      raw === "tokyo-night" ||
      raw === "catppuccin" ||
      raw === "nord" ||
      raw === "high-contrast"
    ) {
      return raw;
    }
  } catch {
    /* ignore */
  }
  return "tokyo-night";
}

export function resolveTheme(mode: ThemeMode): Resolved {
  if (mode !== "system") return mode;
  return systemPrefersLight() ? "light" : "dark";
}

export function applyResolved(resolved: Resolved, animate = false): void {
  const root = document.documentElement;
  if (animate && !root.classList.contains("theme-anim")) {
    root.classList.add("theme-anim");
    window.setTimeout(() => root.classList.remove("theme-anim"), 240);
  }
  root.dataset.theme = resolved;
}

export function applyPalette(palette: DarkPalette, animate = false): void {
  const root = document.documentElement;
  if (animate && !root.classList.contains("theme-anim")) {
    root.classList.add("theme-anim");
    window.setTimeout(() => root.classList.remove("theme-anim"), 240);
  }
  root.dataset.palette = palette;
}

interface MediaQueryListLike {
  addEventListener: (type: string, cb: () => void) => void;
  removeEventListener: (type: string, cb: () => void) => void;
}

function schemeMedia(): MediaQueryListLike | null {
  return window.matchMedia !== undefined
    ? window.matchMedia("(prefers-color-scheme: light)")
    : null;
}

export function useTheme(): {
  mode: ThemeMode;
  resolved: Resolved;
  setMode: (mode: ThemeMode) => void;
  palette: DarkPalette;
  setPalette: (palette: DarkPalette) => void;
  cyclePalette: () => void;
  locked: boolean;
} {
  const override = themeOverride();
  const [mode, setModeState] = useState<ThemeMode>(() => override ?? readStoredMode());
  const [resolved, setResolved] = useState<Resolved>(() =>
    resolveTheme(override ?? readStoredMode()),
  );
  const [palette, setPaletteState] = useState<DarkPalette>(() => readStoredPalette());

  const sync = useCallback((m: ThemeMode, animate: boolean) => {
    const r = resolveTheme(m);
    setResolved(r);
    applyResolved(r, animate);
  }, []);

  useEffect(() => {
    if (mode !== "system") return;
    const mq = schemeMedia();
    sync(mode, false);
    if (mq === null) return;
    const cb = () => sync("system", true);
    mq.addEventListener("change", cb);
    return () => mq.removeEventListener("change", cb);
  }, [mode, sync]);

  useEffect(() => {
    sync(mode, false);
  }, [mode, sync]);

  useEffect(() => {
    applyPalette(palette, false);
  }, [palette]);

  const setMode = useCallback((m: ThemeMode) => {
    if (themeOverride() !== null) return;
    try {
      localStorage.setItem(KEY, m);
    } catch {
      /* ignore */
    }
    setModeState(m);
    applyResolved(resolveTheme(m), true);
  }, []);

  const setPalette = useCallback((p: DarkPalette) => {
    try {
      localStorage.setItem(PALETTE_KEY, p);
    } catch {
      /* ignore */
    }
    setPaletteState(p);
    applyPalette(p, true);
  }, []);

  const cyclePalette = useCallback(() => {
    setPaletteState((cur) => {
      const idx = DARK_PALETTES.findIndex((p) => p.id === cur);
      const next = DARK_PALETTES[(idx + 1) % DARK_PALETTES.length]!.id;
      try {
        localStorage.setItem(PALETTE_KEY, next);
      } catch {
        /* ignore */
      }
      applyPalette(next, true);
      return next;
    });
  }, []);

  return {
    mode,
    resolved,
    setMode,
    palette,
    setPalette,
    cyclePalette,
    locked: override !== null,
  };
}
