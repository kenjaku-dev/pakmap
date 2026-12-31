// @vitest-environment jsdom
import { act, renderHook } from "@testing-library/react";
import { describe, expect, it, vi, beforeEach } from "vitest";
import type { OpMessage, OpRequest } from "../types";

const runOpMock = vi.fn();
const cancelOpMock = vi.fn();
const dropOpMock = vi.fn();

vi.mock("./ipc", () => ({
  runOp: (...args: unknown[]) => runOpMock(...args),
  cancelOperation: (...args: unknown[]) => cancelOpMock(...args),
  dropOperation: (...args: unknown[]) => dropOpMock(...args),
  normalizeGuiError: (err: unknown) =>
    typeof err === "object" && err !== null && "code" in err
      ? (err as { code: string; message: string; hint: string | null })
      : { code: "unknown", message: String(err), hint: null },
}));

import { useOps } from "./useOps";

describe("useOps state machine & race protection", () => {
  beforeEach(() => {
    runOpMock.mockReset();
    cancelOpMock.mockReset();
    dropOpMock.mockReset();
    dropOpMock.mockResolvedValue(undefined);
  });

  it("replays instant done messages that arrive before runOp resolves (never stuck running)", async () => {
    runOpMock.mockImplementationOnce(
      async (_req: OpRequest, sink: (m: OpMessage) => void) => {
        sink({
          kind: "done",
          op_id: 1,
          ok: false,
          exit_code: null,
          error: { code: "readonly_mode", message: "refused", hint: null },
        });
        return 1;
      },
    );

    const { result } = renderHook(() => useOps());
    await act(async () => {
      await result.current.run({ kind: "refresh" });
    });

    expect(result.current.state.op?.status).toBe("failed");
    expect(result.current.state.op?.error?.code).toBe("readonly_mode");
  });

  it("rejects overlapping run() calls while an operation is active", async () => {
    let finishOp!: () => void;
    let savedSink!: (m: OpMessage) => void;
    runOpMock.mockImplementationOnce(
      async (_req: OpRequest, sink: (m: OpMessage) => void) => {
        savedSink = sink;
        await new Promise<void>((r) => {
          finishOp = r;
        });
        return 7;
      },
    );

    const { result } = renderHook(() => useOps());
    const p1 = act(async () => {
      void result.current.run({ kind: "refresh" });
      await result.current.run({ kind: "upgrade" });
    });
    expect(runOpMock).toHaveBeenCalledTimes(1);

    finishOp();
    await p1;

    act(() => {
      savedSink({ kind: "done", op_id: 7, ok: true, exit_code: 0, error: null });
    });
    expect(result.current.state.op?.status).toBe("ok");
  });
});
