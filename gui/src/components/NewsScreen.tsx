// NewsScreen — Arch news feed (phase AD parity with the TUI news panel).
// Manual-intervention items surface both as a page-level banner (upgrade
// guard visibility) and a per-item badge. AF: links open through the shared
// Rust opener command (pakmap::safety::url gate only); the Rust news layer
// blanks unsafe links, and blank links disable Open/Copy in place (visible
// but inert — no removal, so screen-reader/axe structure stays stable).
import { Check, Copy } from "lucide-react";
import { useEffect, useMemo, useState } from "react";
import { getNews, normalizeGuiError, openExternal } from "../lib/ipc";
import { getCached, setCached } from "../lib/screenCache";
import type { NewsItemDto } from "../types";

const USE_SWR = import.meta.env.MODE !== "test";

export function NewsScreen() {
  const initialNews = USE_SWR ? getCached("news") : null;
  const [items, setItems] = useState<NewsItemDto[] | null>(() => initialNews?.value ?? null);
  const [error, setError] = useState<string | null>(null);
  const [openError, setOpenError] = useState<string | null>(null);
  const [copiedLink, setCopiedLink] = useState<string | null>(null);

  useEffect(() => {
    const cached = USE_SWR ? getCached("news") : null;
    if (cached && !cached.stale) return;
    let live = true;
    getNews()
      .then((n) => {
        if (!live) return;
        setItems(n);
        if (USE_SWR) setCached("news", n);
      })
      .catch((e) => {
        if (live && !cached) setError(normalizeGuiError(e).message);
      });
    return () => {
      live = false;
    };
  }, []);

  const interventions = useMemo(
    () => items?.filter((i) => i.needs_action) ?? [],
    [items],
  );

  if (error !== null) {
    return (
      <div className="p-4">
        <div role="alert" className="bg-destructive/10 px-4 py-2.5 text-xs">
          <span className="font-semibold text-destructive">news_failed</span>{" "}
          <span>{error}</span>
        </div>
      </div>
    );
  }
  if (items === null) {
    return (
      <div className="mx-auto h-full max-w-4xl space-y-3 overflow-y-auto px-5 py-5" aria-busy="true">
        <div className="skeleton h-6 w-32 rounded-md" />
        <div className="space-y-2.5 rounded-xl border border-border-subtle bg-card p-4">
          <div className="skeleton h-12 w-full rounded-md" />
          <div className="skeleton h-12 w-full rounded-md" />
          <div className="skeleton h-12 w-4/5 rounded-md" />
        </div>
        <p role="status" className="sr-only">
          Fetching Arch news…
        </p>
      </div>
    );
  }

  return (
    <div className="mx-auto h-full max-w-3xl overflow-y-auto px-4 py-4">
      <h2 className="text-base font-semibold tracking-tight">Arch news</h2>

      {openError !== null && (
        <div
          role="alert"
          className="mt-3 flex items-center justify-between gap-2 rounded-lg border border-destructive/40 bg-destructive-soft px-3 py-2 text-xs text-destructive"
        >
          <span>{openError}</span>
          <button
            type="button"
            onClick={() => setOpenError(null)}
            className="cursor-pointer rounded px-1.5 py-0.5 text-2xs hover:bg-card-muted"
          >
            Dismiss
          </button>
        </div>
      )}

      {interventions.length > 0 && (
        <div
          role="alert"
          className="mt-3 rounded-lg border border-destructive/40 bg-destructive-soft px-3.5 py-2.5"
        >
          <p className="text-xs font-semibold text-destructive">
            Manual intervention required before upgrading
          </p>
          <p className="mt-0.5 text-nano text-muted-foreground">
            {interventions.length} item(s) below describe steps you must take yourself — read
            them before running "Upgrade all".
          </p>
        </div>
      )}

      <ul
        role="list"
        className="mt-4 divide-y divide-border-subtle rounded-lg border border-border bg-card px-4"
      >
        {items.map((item, idx) => {
          // v0.9.3 Phase 3: unsafe links are blanked at the news source (the
          // Rust layer validates every link). Disabled — NOT removed — keeps
          // the row structure stable for assistive tech and avoids layout
          // jumps; the buttons remain visible, focusable-adjacent and
          // correctly announce their state to screen readers.
          const canOpen = item.link.length > 0;
          const isCopied = canOpen && copiedLink === item.link;
          return (
            <li key={item.link.length > 0 ? item.link : `unsafe-${idx}`} className="py-3">
              <div className="flex items-start justify-between gap-3">
                <div className="min-w-0">
                  <p className="text-xs font-medium leading-snug text-foreground">
                    {item.title}
                    {item.needs_action && (
                      <span className="ml-2 rounded bg-destructive-soft px-1.5 py-0.5 align-middle font-mono text-2xs text-destructive">
                        [ACTION REQUIRED]
                      </span>
                    )}
                  </p>
                  <p className="mt-1 font-mono text-2xs text-muted-foreground">
                    {item.pub_date ?? "unknown date"}
                    {!canOpen && (
                      <span className="ml-2 font-sans text-destructive">
                        link untrusted — copy disabled
                      </span>
                    )}
                  </p>
                </div>
                <div className="flex shrink-0 items-center gap-1.5">
                  <button
                    type="button"
                    disabled={!canOpen}
                    aria-label={`Open news item in browser: ${item.title}`}
                    onClick={() =>
                      void Promise.resolve(openExternal(item.link, item.title))
                        .then(() => setOpenError(null))
                        .catch((e) => setOpenError(normalizeGuiError(e).message))
                    }
                    className="shrink-0 cursor-pointer rounded-md border border-border px-2.5 py-1 text-2xs font-medium text-muted-foreground transition-colors hover:bg-card-muted hover:text-foreground disabled:cursor-not-allowed disabled:opacity-40 disabled:hover:bg-transparent"
                  >
                    Open
                  </button>
                  <button
                    type="button"
                    disabled={!canOpen}
                    aria-label={`Copy link to news item: ${item.title}`}
                    title={isCopied ? "Copied!" : "Copy link"}
                    onClick={() => {
                      void navigator.clipboard?.writeText(item.link).catch(() => {});
                      setCopiedLink(item.link);
                      window.setTimeout(() => setCopiedLink((cur) => (cur === item.link ? null : cur)), 1800);
                    }}
                    className="flex h-8 w-8 shrink-0 cursor-pointer items-center justify-center rounded-md text-muted-foreground transition-colors hover:bg-card-muted hover:text-foreground disabled:cursor-not-allowed disabled:opacity-40 disabled:hover:bg-transparent"
                  >
                    {isCopied ? (
                      <Check size={13} aria-hidden="true" className="text-accent" />
                    ) : (
                      <Copy size={13} aria-hidden="true" />
                    )}
                    <span className="sr-only">Copy link</span>
                  </button>
                </div>
              </div>
            </li>
          );
        })}
      </ul>

      {items.length === 0 && (
        <p className="mt-8 text-center text-xs text-muted-foreground">
          No news items available right now.
        </p>
      )}
    </div>
  );
}
