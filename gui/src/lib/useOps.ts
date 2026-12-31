// useOps — owner hook for the single active operation. Enforces one active op at
// a time (matching backend OpsState), buffers any early messages that fire before
// `dispatch("start")` so instant terminal failures (e.g. readonly_mode) never
// leave the UI stuck in `"running"`, and guards cancel/dismiss lifecycles.
import { useCallback, useMemo, useReducer, useRef } from "react";
import {
  opsReducer,
  opLabel,
  type OpsAction,
  type OpsState,
} from "../state/opsReducer";
import { cancelOperation, dropOperation, normalizeGuiError, runOp } from "./ipc";
import type { OpMessage, OpRequest } from "../types";

export interface OpsApi {
  state: OpsState;
  run: (request: OpRequest, label?: string) => Promise<void>;
  cancel: () => Promise<void>;
  dismiss: () => void;
}

export function useOps(): OpsApi {
  const [state, dispatch] = useReducer(
    (s: OpsState, a: OpsAction) => opsReducer(s, a),
    { op: null } as OpsState,
  );

  // Single-active-op latch: prevents concurrent mutations while starting, running, or canceling.
  const activeRef = useRef(false);
  const busyId = useRef<number | null>(null);
  const latestId = useRef(0);

  const run = useCallback(async (request: OpRequest, label?: string) => {
    if (activeRef.current) return;
    activeRef.current = true;

    let started = false;
    const earlyMsgs: OpMessage[] = [];
    const onMsg = (msg: OpMessage) => {
      if (msg.kind === "done") {
        activeRef.current = false;
      }
      if (!started) {
        earlyMsgs.push(msg);
      } else {
        dispatch({ type: "message", msg });
      }
    };

    try {
      const id = await runOp(request, onMsg);
      latestId.current = id;
      busyId.current = id;
      dispatch({ type: "start", id, label: label ?? opLabel(request), request });
      started = true;
      for (const m of earlyMsgs) {
        dispatch({ type: "message", msg: m });
      }
    } catch (err) {
      activeRef.current = false;
      const syntheticId = latestId.current + 1;
      latestId.current = syntheticId;
      busyId.current = syntheticId;
      dispatch({ type: "start", id: syntheticId, label: label ?? opLabel(request), request });
      dispatch({
        type: "message",
        msg: {
          kind: "done",
          op_id: syntheticId,
          ok: false,
          exit_code: null,
          error: normalizeGuiError(err),
        },
      });
    }
  }, []);

  const cancel = useCallback(async () => {
    const id = busyId.current;
    if (id === null) return;
    const known = await cancelOperation(id);
    if (known) dispatch({ type: "cancel_sent", id });
  }, []);

  const dismiss = useCallback(() => {
    const cur = state.op;
    if (cur === null) return;
    if (cur.status === "running" || cur.status === "canceling") return; // protected
    activeRef.current = false;
    dispatch({ type: "dismiss" });
    void dropOperation(cur.id).catch(() => {}); // free the backend cancel-flag entry
  }, [state.op]);

  return useMemo(
    () => ({ state, run, cancel, dismiss }),
    [state, run, cancel, dismiss],
  );
}
