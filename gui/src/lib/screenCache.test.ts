// @vitest-environment jsdom
import { beforeEach, describe, expect, it } from "vitest";
import {
  clearRecentSearches,
  getCached,
  invalidateScreenCache,
  pushRecentSearch,
  readRecentSearches,
  setCached,
} from "./screenCache";

describe("screenCache", () => {
  beforeEach(() => {
    invalidateScreenCache();
    clearRecentSearches();
  });

  it("stores, reads fresh/stale status, and invalidates entries cleanly", () => {
    const t0 = 10_000;
    setCached("news", [], t0);
    expect(getCached("news", t0 + 1000)).toEqual({ value: [], stale: false });
    expect(getCached("news", t0 + 6 * 60_000)).toEqual({ value: [], stale: true });

    invalidateScreenCache(["news"]);
    expect(getCached("news", t0 + 1000)).toBeNull();
  });

  it("tracks deduplicated recent searches capped at 6 items", () => {
    for (const q of ["firefox", "zig", "neovim", "ripgrep", "bat", "fd", "fzf"]) {
      pushRecentSearch(q);
    }
    expect(readRecentSearches()).toEqual(["fzf", "fd", "bat", "ripgrep", "neovim", "zig"]);

    // Re-pushing moves to front without duplicating
    pushRecentSearch("bat");
    expect(readRecentSearches()[0]).toBe("bat");
    expect(readRecentSearches()).toHaveLength(6);

    // 1-char queries ignored
    pushRecentSearch("a");
    expect(readRecentSearches()[0]).toBe("bat");
  });
});
