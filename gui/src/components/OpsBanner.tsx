// OpsBanner — the operation journal: spinner + label + current phase + the
// live line, full-width expandable journal with one-click copy, cancel button
// (phase-boundary semantics), and terminal state with dismiss.
import { Check, ChevronDown, ChevronUp, Copy, X } from "lucide-react";
import { useEffect, useState } from "react";
import type { OpsState } from "../state/opsReducer";

const SPIN = "inline-block animate-spin";

export function OpsBanner({
  ops,
  onCancel,
  onDismiss,
}: {
  ops: OpsState;
  onCancel: () => void;
  onDismiss: () => void;
}) {
  const op = ops.op;
  const [journalOpen, setJournalOpen] = useState(false);
  const [copied, setCopied] = useState(false);

  useEffect(() => {
    setCopied(false);
  }, [op?.id]);

  if (op === null) return null;

  const running = op.status === "running" || op.status === "canceling";
  const lastLine = op.lines[op.lines.length - 1] ?? "";
  const failed = op.status === "failed";

  const copyJournal = () => {
    void navigator.clipboard?.writeText(op.lines.join("\n")).catch(() => {});
    setCopied(true);
    window.setTimeout(() => setCopied(false), 1800);
  };

  return (
    <div
      role="status"
      aria-live="polite"
      aria-label={running ? "Operation progress" : "Operation result"}
      data-testid="ops-banner"
      className="banner-in border-t border-border bg-card px-4 py-2"
    >
      <div className="flex items-center gap-3">
        {running ? (
          <span
            className={SPIN}
            style={{
              borderTop: "2px solid currentColor",
              borderRight: "2px solid transparent",
              width: 12,
              height: 12,
              borderRadius: "50%",
            }}
            aria-hidden="true"
          />
        ) : (
          <span aria-hidden="true" className={failed ? "text-destructive" : "text-accent"}>
            {failed ? "✕" : "✓"}
          </span>
        )}

        <span className="max-w-44 shrink-0 truncate text-xs font-semibold text-foreground">
          {op.label}
        </span>

        <span className="shrink-0 rounded bg-card-muted px-1.5 py-0.5 font-mono text-2xs uppercase tracking-wide text-muted-foreground">
          {op.phase}
        </span>

        {running ? (
          <span className="min-w-0 flex-1 truncate font-mono text-nano text-muted-foreground">
            {op.status === "canceling"
              ? "canceling before the next phase — the running transaction is never killed mid-flight"
              : lastLine}
          </span>
        ) : (
          <span className="min-w-0 flex-1 truncate text-nano">
            {op.status === "ok" ? (
              <span className="text-muted-foreground">
                done
                {op.exit_code !== null ? (
                  <span className="font-mono"> (exit {op.exit_code})</span>
                ) : (
                  ""
                )}{" "}
                — remember to re-search for the current state
              </span>
            ) : (
              <span className="text-destructive">
                <strong className="font-mono">{op.error?.code ?? "op_failed"}</strong>{" "}
                {op.error?.message ?? "operation failed"}
                {op.error?.hint && (
                  <span className="text-muted-foreground"> — hint: {op.error.hint}</span>
                )}
              </span>
            )}
          </span>
        )}

        {running && (
          <button
            type="button"
            onClick={onCancel}
            disabled={op.status === "canceling"}
            className="shrink-0 cursor-pointer rounded-md border border-border px-2.5 py-1 text-nano text-foreground transition-colors hover:bg-card-muted disabled:cursor-default disabled:opacity-50"
          >
            Cancel
          </button>
        )}

        {op.lines.length > 0 && (
          <button
            type="button"
            aria-expanded={journalOpen}
            aria-label={journalOpen ? "Collapse operation journal" : "Expand operation journal"}
            onClick={() => setJournalOpen((v) => !v)}
            className="flex h-8 w-8 shrink-0 cursor-pointer items-center justify-center rounded-md text-muted-foreground transition-colors hover:bg-card-muted hover:text-foreground"
          >
            {journalOpen ? (
              <ChevronUp size={14} aria-hidden="true" />
            ) : (
              <ChevronDown size={14} aria-hidden="true" />
            )}
          </button>
        )}

        {!running && (
          <button
            type="button"
            aria-label="Dismiss operation result"
            onClick={onDismiss}
            className="flex h-8 w-8 shrink-0 cursor-pointer items-center justify-center rounded-md text-muted-foreground transition-colors hover:bg-card-muted hover:text-foreground"
          >
            <X size={14} aria-hidden="true" />
          </button>
        )}
      </div>

      {op.status === "failed" && !running && (
        <p className="mt-0.5 text-2xs text-muted-foreground">
          exit code <span className="font-mono">{op.exit_code ?? "none"}</span> · the transaction
          was never killed mid-flight · classified from the operation journal
        </p>
      )}

      {journalOpen && op.lines.length > 0 && (
        <div className="mt-2 rounded-lg border border-border-subtle bg-background/80 p-2">
          <div className="mb-1.5 flex items-center justify-between px-1">
            <span className="font-mono text-2xs uppercase tracking-wider text-muted-foreground">
              Operation journal ({op.lines.length} lines)
            </span>
            <button
              type="button"
              aria-label="Copy operation journal"
              onClick={copyJournal}
              className="flex cursor-pointer items-center gap-1 rounded px-2 py-0.5 text-2xs text-muted-foreground transition-colors hover:bg-card-muted hover:text-foreground"
            >
              {copied ? (
                <>
                  <Check size={11} aria-hidden="true" className="text-accent" />
                  <span className="text-accent">Copied</span>
                </>
              ) : (
                <>
                  <Copy size={11} aria-hidden="true" />
                  <span>Copy log</span>
                </>
              )}
            </button>
          </div>
          <pre
            data-testid="op-journal"
            className="max-h-40 overflow-y-auto rounded bg-card-muted p-2 text-left font-mono text-2xs leading-4 text-muted-foreground"
          >
            {op.lines.join("\n")}
            {running && "\n…"}
          </pre>
        </div>
      )}
    </div>
  );
}
