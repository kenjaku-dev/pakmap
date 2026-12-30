// IPC facade — the app's single import point for backend calls.
// In mock mode (VITE_PAKMAP_MOCK_IPC=1, dev/E2E only) everything routes through
// the scripted gateway; in production the env replacement is a compile-time
// false and the mock module is tree-shaken out of the bundle.
import * as realGateway from "./zigGateway";
import * as mockGateway from "./mockIpc";
import { normalizeGuiError, type BootSnapshot } from "./zigGateway";
import type {
  AppImageEntry,
  ConfigFlags,
  ConfigSummary,
  EffectiveConfig,
  GuiError,
  NewsItemDto,
  OpMessage,
  OpRequest,
  PackageDto,
  PkgbuildResult,
  SearchEvent,
  SearchFilters,
  SettingsTarget,
  StatsDto,
  UpdatesResult,
} from "../types";

export type SearchEventSink = (event: SearchEvent) => void;
export { normalizeGuiError };
export type { BootSnapshot, GuiError };

const MOCK = import.meta.env.VITE_PAKMAP_MOCK_IPC === "1";
const gw = MOCK ? mockGateway : realGateway;

export function startSearch(
  query: string,
  filters: SearchFilters,
  sink: (event: SearchEvent) => void,
): Promise<{ generation: number }> {
  return gw.startSearch(query, filters, sink);
}

export function cancelSearch(): Promise<number> {
  return gw.cancelSearch();
}

export function getConfigSummary(): Promise<ConfigSummary> {
  return gw.getConfigSummary();
}

export function getPackageInfo(name: string): Promise<PackageDto> {
  return gw.getPackageInfo(name);
}

// ---------------------------------------------------------------------------
// AD operations surface
// ---------------------------------------------------------------------------

export function runOp(
  request: OpRequest,
  sink: (msg: OpMessage) => void,
): Promise<number> {
  return gw.runOp(request, sink);
}

export function cancelOperation(opId: number): Promise<boolean> {
  return gw.cancelOperation(opId);
}

export function dropOperation(opId: number): Promise<void> {
  return gw.dropOperation(opId);
}

export function getConfigFlags(): Promise<ConfigFlags> {
  return gw.getConfigFlags();
}

// ---------------------------------------------------------------------------
// Settings surface (v0.10.0 phase 2) — engine-backed reads/writes
// ---------------------------------------------------------------------------

/** Whole-catalog read: value/default/origin/apply/danger per key + warnings. */
export function getEffectiveConfig(): Promise<EffectiveConfig> {
  return gw.getEffectiveConfig();
}

/** Write one key via the engine (refusals arrive as GuiError codes). */
export function setConfigEntry(
  key: string,
  value: string,
  target: SettingsTarget,
  create: boolean,
): Promise<void> {
  return gw.setConfigEntry(key, value, target, create);
}

/** Reset one key by removal (back to the built-in default). */
export function unsetConfigEntry(key: string, target: SettingsTarget): Promise<void> {
  return gw.unsetConfigEntry(key, target);
}

/** Splash reveal (v0.9.1 §4): see tauriGateway/mock notes. */
export function mainWindowReady(): Promise<void> {
  return gw.mainWindowReady();
}

/** v0.10.3 deferred phase: the launch prune's honest note, or null (off /
 * nothing pruned). The note's lifetime is frontend-owned — App clears it on
 * the first search (TUI parity: transient boot status). */
export function getMaintenanceNote(): Promise<string | null> {
  return gw.getMaintenanceNote();
}

export function getUpdates(force = false): Promise<UpdatesResult> {
  return gw.getUpdates(force);
}

export function getNews(): Promise<NewsItemDto[]> {
  return gw.getNews();
}

export function getStats(): Promise<StatsDto> {
  return gw.getStats();
}

/** AppImage integration: list, integrate a local file, install by URL, remove. */
export function getAppImageEntries(): Promise<AppImageEntry[]> {
  return gw.getAppImageEntries();
}

export function integrateAppImage(path: string, name: string | null): Promise<AppImageEntry> {
  return gw.integrateAppImage(path, name);
}

export function installAppImage(
  url: string,
  sha256: string | null,
  allowUnverified: boolean,
  name: string | null,
): Promise<AppImageEntry> {
  return gw.installAppImage(url, sha256, allowUnverified, name);
}

export function removeAppImage(id: string): Promise<void> {
  return gw.removeAppImage(id);
}

/**
 * Open an external link via the shared Rust opener command (v0.9.3: package
 * pages AND news links through one gate; `auditName` labels the open in the
 * Rust log). Unsafe URLs reject with `invalid_url`.
 */
export function openExternal(url: string, auditName: string): Promise<void> {
  return gw.openExternal(url, auditName);
}

// ---------------------------------------------------------------------------
// v0.9 features — PKGBUILD review / package-URL opener / tray seam
// ---------------------------------------------------------------------------

/** Cache-first PKGBUILD review; fetch=true triggers the bounded refresh. */
export function getPkgbuild(name: string, fetch: boolean | null): Promise<PkgbuildResult> {
  return gw.getPkgbuild(name, fetch);
}

/** Open a package homepage after Rust-side validation (unsafe → invalid_url). */
export function openPackageUrl(name: string, url: string): Promise<void> {
  return gw.openPackageUrl(name, url);
}

/** Tray "Check for updates" → app switches to the Updates tab. */
export function onTrayCheckUpdates(handler: () => void): Promise<() => void> {
  return gw.onTrayCheckUpdates(handler);
}

/** Async background boot-maintenance note push (arrives off the critical boot path). */
export function onMaintenanceNote(handler: (note: string) => void): () => void {
  return gw.onMaintenanceNote(handler);
}

/** Synchronous inline boot snapshot injected into index.html by `pakmap-gui` Zig host. */
export function readBootSnapshot(): BootSnapshot | null {
  return gw.readBootSnapshot();
}

/** normalizeGuiError is re-exported above — shared by both gateways. */

export type { SearchEvent };
