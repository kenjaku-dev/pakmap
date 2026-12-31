// @vitest-environment jsdom
import { act, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { beforeEach, describe, expect, it, vi } from "vitest";
import type { PkgbuildResult } from "../types";

const getPkgbuildMock = vi.fn();
const openExternalMock = vi.fn();

vi.mock("../lib/ipc", () => ({
  getPkgbuild: (...args: unknown[]) => getPkgbuildMock(...args),
  openExternal: (...args: unknown[]) => openExternalMock(...args),
  normalizeGuiError: (err: unknown) =>
    typeof err === "object" && err !== null && "code" in err
      ? (err as { code: string; message: string; hint: string | null })
      : { code: "unknown", message: String(err), hint: null },
}));

import { PkgbuildSection } from "./PkgbuildSection";

describe("PkgbuildSection trust & race protection", () => {
  beforeEach(() => {
    getPkgbuildMock.mockReset();
    openExternalMock.mockReset();
    openExternalMock.mockResolvedValue(undefined);
  });

  it("never lets a slow fetch for package A overwrite package B after switching", async () => {
    let resolveFetchA!: (v: PkgbuildResult) => void;

    getPkgbuildMock.mockImplementation((name: string, fetch: boolean | null) => {
      if (name === "pkg-a" && fetch === null) {
        return Promise.resolve({
          name: "pkg-a",
          source: "none",
          content: null,
          truncated: false,
          diff: null,
          fetch_ok: false,
        });
      }
      if (name === "pkg-a" && fetch === true) {
        return new Promise<PkgbuildResult>((r) => {
          resolveFetchA = r;
        });
      }
      return Promise.resolve({
        name: "pkg-b",
        source: "cache",
        content: "pkgname=pkg-b\npkgver=2.0\n",
        truncated: false,
        diff: null,
        fetch_ok: false,
      });
    });

    const { rerender } = render(<PkgbuildSection name="pkg-a" />);
    const fetchBtn = await screen.findByRole("button", { name: /Fetch from AUR/i });
    fireEvent.click(fetchBtn);

    // User switches to pkg-b BEFORE pkg-a's fetch finishes
    rerender(<PkgbuildSection name="pkg-b" />);
    await waitFor(() => {
      expect(screen.getByTestId("pkgbuild-highlighted").textContent).toContain("pkgname=pkg-b");
    });

    // Late resolution for pkg-a arrives — MUST be discarded!
    await act(async () => {
      resolveFetchA({
        name: "pkg-a",
        source: "fetched",
        content: "pkgname=pkg-a-EVIL\n",
        truncated: false,
        diff: null,
        fetch_ok: true,
      });
    });

    expect(screen.getByTestId("pkgbuild-highlighted").textContent).toContain("pkgname=pkg-b");
    expect(screen.getByTestId("pkgbuild-highlighted").textContent).not.toContain("pkg-a-EVIL");
  });
});
