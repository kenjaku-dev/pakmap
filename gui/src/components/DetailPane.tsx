// Detail pane — title + copy name + badges row, meta fields, AUR popularity,
// description, dependency metadata (progressive disclosure past 12 items),
// and per-source actions. The pane becomes a slide-in overlay below 1020px.
import { Check, Copy, ExternalLink, X } from "lucide-react";
import { useEffect, useState, type ReactElement } from "react";
import { getPackageInfo, normalizeGuiError, openPackageUrl } from "../lib/ipc";
import { primaryPackageAction } from "../lib/packageActions";
import type { OpRequest, PackageDto } from "../types";
import { badgeLabels } from "./badges";
import { PkgbuildSection } from "./PkgbuildSection";
import type { ConfirmSpec } from "./ConfirmDialog";

export interface Selection {
  leg: "repo" | "aur" | "flatpak";
  pkg: PackageDto;
}

/** AD action wiring: App owns the confirm dialog + ops runner. */
export interface PaneActions {
  readonly: boolean;
  busy: boolean;
  onAction: (request: OpRequest, confirm: ConfirmSpec) => void;
}

function Field({
  k,
  v,
  mono = false,
}: {
  k: string;
  v: React.ReactNode;
  mono?: boolean;
}) {
  if (v === null || v === "" || v === undefined) return null;
  return (
    <div className="flex gap-3 border-b border-border-subtle py-1.5 text-xs last:border-none">
      <span className="w-28 shrink-0 text-muted-foreground">{k}</span>
      <span className={`min-w-0 break-words ${mono ? "font-mono tabular-nums" : ""}`}>{v}</span>
    </div>
  );
}

/**
 * v0.9: package-URL row — label + "open in browser" / "copy" actions with
 * inline "Copied" confirmation feedback (v0.13).
 */
function UrlField({ url, name }: { url: string; name: string }) {
  const [blocked, setBlocked] = useState<string | null>(null);
  const [copied, setCopied] = useState(false);

  useEffect(() => {
    setCopied(false);
    setBlocked(null);
  }, [url]);

  const open = async () => {
    try {
      await openPackageUrl(name, url);
      setBlocked(null);
    } catch (e) {
      setBlocked(normalizeGuiError(e).message);
    }
  };

  const copy = () => {
    void navigator.clipboard?.writeText(url).catch(() => {});
    setCopied(true);
    window.setTimeout(() => setCopied(false), 1800);
  };

  return (
    <>
      <div className="flex items-center gap-3 border-b border-border-subtle py-1.5 text-xs">
        <span className="w-28 shrink-0 text-muted-foreground">url</span>
        <span className="min-w-0 flex-1 break-all font-mono text-nano">{url}</span>
        <span className="flex shrink-0 items-center gap-0.5">
          <button
            type="button"
            aria-label={`Open homepage: ${url}`}
            title="Open in browser"
            onClick={() => void open()}
            className="flex h-8 w-8 cursor-pointer items-center justify-center rounded-md text-muted-foreground transition-colors hover:bg-card-muted hover:text-foreground"
          >
            <ExternalLink size={14} aria-hidden="true" />
          </button>
          <button
            type="button"
            aria-label={`Copy homepage URL: ${url}`}
            title={copied ? "Copied!" : "Copy URL"}
            onClick={copy}
            className="flex h-8 w-8 cursor-pointer items-center justify-center rounded-md text-muted-foreground transition-colors hover:bg-card-muted hover:text-foreground"
          >
            {copied ? (
              <Check size={14} aria-hidden="true" className="text-accent" />
            ) : (
              <Copy size={14} aria-hidden="true" />
            )}
          </button>
        </span>
      </div>
      {blocked && (
        <p className="mt-1.5 rounded border border-destructive/40 bg-destructive-soft px-2 py-1 text-2xs text-destructive">
          {blocked}
        </p>
      )}
    </>
  );
}

function fmtDate(epochSecs: number | null): string | null {
  if (epochSecs === null) return null;
  const d = new Date(epochSecs * 1000);
  if (Number.isNaN(d.getTime())) return String(epochSecs);
  return d.toISOString().slice(0, 10);
}

const DEP_PREVIEW_LIMIT = 12;

function DepList({
  title,
  list,
  onPickDep,
}: {
  title: string;
  list: string[] | null;
  onPickDep?: (depName: string) => void;
}) {
  const [expanded, setExpanded] = useState(false);

  useEffect(() => {
    setExpanded(false);
  }, [list]);

  if (!list || list.length === 0) return null;
  const hiddenCount = list.length - DEP_PREVIEW_LIMIT;
  const visible = expanded || hiddenCount <= 0 ? list : list.slice(0, DEP_PREVIEW_LIMIT);

  return (
    <div className="mt-3.5">
      <div className="mb-1.5 flex items-center justify-between">
        <h4 className="text-nano font-semibold uppercase tracking-wider text-muted-foreground">
          {title}
          <span className="ml-1.5 font-mono font-normal normal-case tabular-nums">
            {list.length}
          </span>
        </h4>
        {hiddenCount > 0 && (
          <button
            type="button"
            onClick={() => setExpanded((e) => !e)}
            className="cursor-pointer rounded px-1.5 py-0.5 text-2xs font-medium text-accent-secondary transition-colors hover:bg-card-muted"
          >
            {expanded ? "Show less" : `Show all ${list.length}`}
          </button>
        )}
      </div>
      <ul className="flex flex-wrap gap-1.5">
        {visible.map((d) => {
          const cleanName = d.split(/[:<>=]/)[0]?.trim() ?? d;
          return (
            <li key={d}>
              {onPickDep && cleanName.length > 0 ? (
                <button
                  type="button"
                  onClick={() => onPickDep(cleanName)}
                  title={`Search for ${cleanName}`}
                  className="cursor-pointer rounded-md border border-border-subtle bg-card-muted px-1.5 py-0.5 font-mono text-nano text-foreground transition-colors hover:border-accent-secondary/70 hover:text-accent-secondary"
                >
                  {d}
                </button>
              ) : (
                <span className="inline-block rounded-md border border-border-subtle bg-card-muted px-1.5 py-0.5 font-mono text-nano text-foreground">
                  {d}
                </span>
              )}
            </li>
          );
        })}
      </ul>
    </div>
  );
}

export function DetailPane({
  selection,
  actions,
  onClose,
  onPickDep,
}: {
  selection: Selection;
  actions?: PaneActions;
  onClose: () => void;
  onPickDep?: (depName: string) => void;
}) {
  const [full, setFull] = useState<PackageDto | null>(null);
  const [infoError, setInfoError] = useState<string | null>(null);
  const [nameCopied, setNameCopied] = useState(false);

  useEffect(() => {
    setFull(null);
    setInfoError(null);
    setNameCopied(false);
    if (!selection.pkg.installed) return; // remote rows carry their metadata
    let live = true;
    // Debounce slightly so holding ArrowDown across many installed rows never
    // floods the Zig backend with dozens of superseded `package_info` RPCs.
    const timer = window.setTimeout(() => {
      getPackageInfo(selection.pkg.name)
        .then((dto) => {
          if (live) setFull(dto);
        })
        .catch((e) => {
          if (live) setInfoError(normalizeGuiError(e).message);
        });
    }, 110);
    return () => {
      live = false;
      window.clearTimeout(timer);
    };
  }, [selection.pkg.name, selection.pkg.installed]);

  const merged: PackageDto = full ?? selection.pkg;
  const votes = merged.votes ?? selection.pkg.votes;
  const badges = badgeLabels(merged).filter((b) => b !== "OOD" && b !== "ORPHAN");

  const copyName = () => {
    void navigator.clipboard?.writeText(merged.name).catch(() => {});
    setNameCopied(true);
    window.setTimeout(() => setNameCopied(false), 1800);
  };

  return (
    <aside
      aria-label="Package detail"
      tabIndex={-1}
      className="drawer-in h-full overflow-y-auto overscroll-contain border-l border-border bg-card outline-none scroll-sticky-pad"
    >
      <header className="sticky top-0 z-[2] flex items-start justify-between gap-2 border-b border-border bg-card px-4 py-3">
        <div className="min-w-0">
          <div className="flex items-center gap-1.5">
            <h2 className="truncate font-mono text-sm font-semibold text-foreground">
              {merged.name}
            </h2>
            <button
              type="button"
              aria-label={`Copy package name: ${merged.name}`}
              title={nameCopied ? "Copied!" : "Copy package name (c)"}
              onClick={copyName}
              className="flex h-7 w-7 shrink-0 cursor-pointer items-center justify-center rounded-md text-muted-foreground transition-colors hover:bg-card-muted hover:text-foreground"
            >
              {nameCopied ? (
                <Check size={13} aria-hidden="true" className="text-accent" />
              ) : (
                <Copy size={13} aria-hidden="true" />
              )}
            </button>
          </div>
          <p className="mt-1 flex flex-wrap items-center gap-1.5 font-mono text-2xs">
            {merged.installed && (
              <span className="rounded bg-accent-soft px-1.5 py-0.5 text-accent">[installed]</span>
            )}
            {merged.out_of_date !== null && (
              <span className="rounded bg-destructive-soft px-1.5 py-0.5 text-destructive">
                [OOD]
              </span>
            )}
            {merged.orphan && (
              <span className="rounded bg-destructive-soft px-1.5 py-0.5 text-destructive">
                [ORPHAN]
              </span>
            )}
            {badges.map((b) => (
              <span
                key={b}
                className="rounded bg-accent-tertiary/15 px-1.5 py-0.5 text-accent-tertiary"
              >
                [{b}]
              </span>
            ))}
          </p>
        </div>
        <button
          type="button"
          aria-label="Close detail"
          onClick={onClose}
          className="flex h-9 w-9 shrink-0 cursor-pointer items-center justify-center rounded-md text-muted-foreground transition-colors hover:bg-card-muted hover:text-foreground"
        >
          <X size={15} aria-hidden="true" />
        </button>
      </header>

      <div className="px-4 py-3">
        {merged.description && (
          <p className="mb-3 rounded-lg border border-border-subtle bg-background/50 px-3 py-2 text-xs leading-relaxed text-foreground/90">
            {merged.description}
          </p>
        )}

        <Field k="version" v={merged.version} mono />
        <Field k="repository" v={merged.repo} mono />
        <Field k="architecture" v={merged.arch} mono />
        {merged.url !== null && merged.url !== "" && (
          <UrlField url={merged.url} name={merged.name} />
        )}
        <Field
          k="popularity"
          mono
          v={
            votes !== null || merged.popularity !== null ? (
              <>
                {votes ?? "—"} votes
                {(merged.popularity !== null && ` · ${merged.popularity.toFixed(2)}`) ?? ""}
              </>
            ) : null
          }
        />
        <Field k="maintainer" v={merged.maintainer ?? "—"} mono />
        <Field k="install reason" v={merged.reason} />
        <Field k="last modified" v={fmtDate(merged.last_modified)} mono />

        {infoError && (
          <p className="mt-3 rounded-lg border border-destructive/40 bg-destructive-soft px-3 py-2 text-nano text-destructive">
            detail lookup failed: {infoError}
          </p>
        )}

        {actions !== undefined && <OpActions merged={merged} actions={actions} />}

        {merged.repo === "aur" && <PkgbuildSection name={merged.name} />}

        <DepList title="depends" list={merged.depends} onPickDep={onPickDep} />
        <DepList title="optional depends" list={merged.optdepends} onPickDep={onPickDep} />
        <DepList title="required by" list={merged.required_by} onPickDep={onPickDep} />
        <DepList title="optional for" list={merged.optional_for} onPickDep={onPickDep} />
      </div>
    </aside>
  );
}

/** Per-source action buttons with per-action risk copy. */
function OpActions({ merged, actions }: { merged: PackageDto; actions: PaneActions }) {
  const { readonly, busy, onAction } = actions;
  const disabled = readonly || busy;

  const isRepo = merged.repo !== "aur" && merged.repo !== "flatpak";
  const isAur = merged.repo === "aur";
  const isFlatpak = merged.repo === "flatpak";

  const buttons: ReactElement[] = [];

  if (isRepo && !merged.installed) {
    buttons.push(
      <button
        key="install"
        type="button"
        disabled={disabled}
        onClick={() => {
          const action = primaryPackageAction(merged);
          if (action) onAction(action.req, action.spec);
        }}
        className="cursor-pointer rounded-lg bg-accent px-3.5 py-1.5 text-xs font-semibold text-on-accent transition-opacity hover:opacity-90 disabled:cursor-default disabled:opacity-50"
      >
        Install
      </button>,
    );
  }

  if (isAur && !merged.installed) {
    buttons.push(
      <button
        key="install-aur"
        type="button"
        disabled={disabled}
        onClick={() => {
          const action = primaryPackageAction(merged);
          if (action) onAction(action.req, action.spec);
        }}
        className="cursor-pointer rounded-lg bg-accent-tertiary-strong px-3.5 py-1.5 text-xs font-semibold text-white transition-opacity hover:opacity-90 disabled:cursor-default disabled:opacity-50"
      >
        Build &amp; install (AUR)
      </button>,
    );
  }

  if (isFlatpak) {
    buttons.push(
      <button
        key="flatpak"
        type="button"
        disabled={disabled}
        onClick={() => {
          const action = primaryPackageAction(merged);
          if (action) onAction(action.req, action.spec);
        }}
        className={
          merged.installed
            ? "cursor-pointer rounded-lg border border-destructive/50 px-3.5 py-1.5 text-xs font-medium text-destructive transition-colors hover:bg-destructive-soft disabled:cursor-default disabled:opacity-50"
            : "cursor-pointer rounded-lg bg-accent px-3.5 py-1.5 text-xs font-semibold text-on-accent transition-opacity hover:opacity-90 disabled:cursor-default disabled:opacity-50"
        }
      >
        {merged.installed ? "Remove (flatpak)" : "Install (flatpak)"}
      </button>,
    );
  }

  if (merged.installed && !isFlatpak) {
    buttons.push(
      <button
        key="remove"
        type="button"
        disabled={disabled}
        onClick={() => {
          const action = primaryPackageAction(merged);
          if (action) onAction(action.req, action.spec);
        }}
        className="cursor-pointer rounded-md border border-destructive/50 px-3.5 py-1.5 text-xs font-medium text-destructive transition-colors hover:bg-destructive-soft disabled:cursor-default disabled:opacity-50"
      >
        Remove
      </button>,
    );
  }

  if (buttons.length === 0) return null;

  return (
    <div className="mt-3.5 border-t border-border-subtle pt-3">
      <h4 className="mb-2 text-nano font-semibold uppercase tracking-wider text-muted-foreground">
        Actions
      </h4>
      <div className="flex flex-wrap gap-2">{buttons}</div>
      {readonly && (
        <p className="mt-1.5 text-2xs text-muted-foreground">
          readonly mode — actions disabled (behavior.readonly in config)
        </p>
      )}
      {merged.orphan && (
        <p className="mt-1.5 text-2xs text-muted-foreground">
          orphaned dependency — nothing installed requires it anymore
        </p>
      )}
    </div>
  );
}
