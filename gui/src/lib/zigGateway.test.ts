// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  cancelOperation,
  cancelSearch,
  getConfigFlags,
  normalizeGuiError,
  openPackageUrl,
  runOp,
  startSearch,
} from "./zigGateway";
import type { OpMessage, SearchEvent } from "../types";

describe("zigGateway (pure-zig-webui bridge)", () => {
  let callMock: ReturnType<typeof vi.fn>;

  beforeEach(() => {
    callMock = vi.fn();
    window.webui = {
      isConnected: () => true,
      call: callMock as unknown as (name: string, ...args: unknown[]) => Promise<string>,
    };
  });

  afterEach(() => {
    delete window.webui;
    vi.restoreAllMocks();
  });

  it("unwraps ok envelopes for getConfigFlags", async () => {
    callMock.mockResolvedValueOnce(
      JSON.stringify({ ok: true, result: { readonly: false, flatpak_enabled: true } }),
    );
    const flags = await getConfigFlags();
    expect(flags).toEqual({ readonly: false, flatpak_enabled: true });
    expect(callMock).toHaveBeenCalledWith(
      "pakmap_rpc",
      JSON.stringify({ method: "get_config_flags", params: {} }),
    );
  });

  it("throws normalized GuiError when Zig rejects unsafe URL", async () => {
    callMock.mockResolvedValueOnce(
      JSON.stringify({
        ok: false,
        error: { code: "invalid_url", message: "refused", hint: "use https" },
      }),
    );
    await expect(openPackageUrl("evil", "javascript:alert(1)")).rejects.toEqual({
      code: "invalid_url",
      message: "refused",
      hint: "use https",
    });
  });

  it("buffers early search_stage pushes that arrive before startSearch resolves", async () => {
    callMock.mockImplementationOnce(async () => {
      // Simulate Zig pushing repo + done before returning generation 42
      window.__PAKMAP_PUSH__?.("search_stage", {
        generation: 42,
        stage: "repo",
        packages: [{ name: "ripgrep", version: "14.1.0-1", repo: "extra" }],
      });
      window.__PAKMAP_PUSH__?.("search_stage", {
        generation: 42,
        stage: "done",
        packages: [],
      });
      return JSON.stringify({ ok: true, result: 42 });
    });

    const received: SearchEvent[] = [];
    const { generation } = await startSearch(
      "ripgrep",
      {
        source: "all",
        aur_by: null,
        use_regex: false,
        installed_only: false,
        orphans_only: false,
        limit: 50,
      },
      (ev) => received.push(ev),
    );
    expect(generation).toBe(42);
    expect(received.map((e) => e.stage)).toEqual(["repo", "done"]);
    expect(received[0].packages[0].name).toBe("ripgrep");
  });

  it("streams op_message progress & done and forwards cancel_search / cancel_operation", async () => {
    callMock
      .mockResolvedValueOnce(JSON.stringify({ ok: true, result: 7 }))
      .mockResolvedValueOnce(JSON.stringify({ ok: true, result: true }))
      .mockResolvedValueOnce(JSON.stringify({ ok: true, result: 9 }));

    const msgs: OpMessage[] = [];
    const opId = await runOp({ kind: "refresh" }, (m) => msgs.push(m));
    expect(opId).toBe(7);

    window.__PAKMAP_PUSH__?.("op_message", {
      kind: "progress",
      op_id: 7,
      phase: "refresh",
      line: "syncing core",
    });
    window.__PAKMAP_PUSH__?.("op_message", {
      kind: "done",
      op_id: 7,
      ok: true,
      exit_code: 0,
      error: null,
    });

    expect(msgs).toHaveLength(2);
    expect(msgs[1]).toMatchObject({ kind: "done", ok: true, exit_code: 0 });
    expect(await cancelOperation(7)).toBe(true);
    expect(await cancelSearch()).toBe(9);
  });

  it("normalizes unknown non-object errors safely", () => {
    expect(normalizeGuiError("boom")).toEqual({
      code: "unknown",
      message: "boom",
      hint: null,
    });
  });

  it("supports native WebKit2GTK messageHandlers + direct object __PAKMAP_REPLY__ bridge", async () => {
    delete window.webui;
    const postMessage = vi.fn((payload: string) => {
      const parsed = JSON.parse(payload) as { id: number; method: string };
      expect(parsed.method).toBe("get_config_flags");
      // Direct JS object fast path (zero double JSON.parse)
      window.__PAKMAP_REPLY__?.(parsed.id, {
        ok: true,
        result: { readonly: true, flatpak_enabled: false },
      });
    });
    window.webkit = { messageHandlers: { pakmap_rpc: { postMessage } } };
    try {
      const flags = await getConfigFlags();
      expect(flags).toEqual({ readonly: true, flatpak_enabled: false });
      expect(postMessage).toHaveBeenCalledTimes(1);
    } finally {
      delete window.webkit;
    }
  });
});
