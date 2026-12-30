// Client-side stale-while-revalidate (SWR) cache for secondary workspaces
// (Updates, Stats, News, AppImages) + persisted recent search queries.
// Makes switching between Search / Updates / News / AppImages (1–4) instant (0ms)
// while silently revalidating stale entries in the background.
import type { AppImageEntry, NewsItemDto, StatsDto, UpdatesResult } from "../types";

export interface ScreenCacheMap {
  updates: UpdatesResult;
  stats: StatsDto;
  news: NewsItemDto[];
  appimages: AppImageEntry[];
}

export type ScreenCacheKey = keyof ScreenCacheMap;

interface CacheEntry<T> {
  value: T;
  storedAt: number;
}

const DEFAULT_TTL_MS: Record<ScreenCacheKey, number> = {
  updates: 5 * 60_000,
  stats: 60_000,
  news: 5 * 60_000,
  appimages: 60_000,
};

const store = new Map<ScreenCacheKey, CacheEntry<unknown>>();
const listeners = new Set<() => void>();

function notify(): void {
  for (const fn of listeners) fn();
}

export function subscribeScreenCache(fn: () => void): () => void {
  listeners.add(fn);
  return () => {
    listeners.delete(fn);
  };
}

export function getCached<K extends ScreenCacheKey>(
  key: K,
  now = Date.now(),
): { value: ScreenCacheMap[K]; stale: boolean } | null {
  const entry = store.get(key) as CacheEntry<ScreenCacheMap[K]> | undefined;
  if (!entry) return null;
  const stale = now - entry.storedAt >= DEFAULT_TTL_MS[key];
  return { value: entry.value, stale };
}

export function setCached<K extends ScreenCacheKey>(
  key: K,
  value: ScreenCacheMap[K],
  now = Date.now(),
): void {
  store.set(key, { value, storedAt: now });
  notify();
}

export function invalidateScreenCache(keys?: ReadonlyArray<ScreenCacheKey>): void {
  if (!keys) {
    store.clear();
  } else {
    for (const k of keys) store.delete(k);
  }
  notify();
}

// ---- Recent searches (localStorage, capped at 6 unique non-empty queries) ---
const RECENT_KEY = "pakmap-recent-searches";
const MAX_RECENT = 6;

export function readRecentSearches(): string[] {
  try {
    const raw = localStorage.getItem(RECENT_KEY);
    if (!raw) return [];
    const parsed: unknown = JSON.parse(raw);
    if (!Array.isArray(parsed)) return [];
    return parsed
      .filter((x): x is string => typeof x === "string" && x.trim().length > 0)
      .slice(0, MAX_RECENT);
  } catch {
    return [];
  }
}

export function pushRecentSearch(query: string): string[] {
  const q = query.trim();
  if (q.length < 2) return readRecentSearches();
  const prev = readRecentSearches().filter((x) => x !== q);
  const next = [q, ...prev].slice(0, MAX_RECENT);
  try {
    localStorage.setItem(RECENT_KEY, JSON.stringify(next));
  } catch {
    /* ignore storage restrictions */
  }
  return next;
}

export function clearRecentSearches(): void {
  try {
    localStorage.removeItem(RECENT_KEY);
  } catch {
    /* ignore */
  }
}
