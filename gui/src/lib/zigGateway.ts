// Real IPC gateway supporting BOTH native in-process WebKit2GTK 4.1
// (`window.webkit.messageHandlers.pakmap_rpc` + `window.__PAKMAP_REPLY__`) and
// `webui-dev/pure-zig-webui` (`window.webui.call("pakmap_rpc", json)`).
// Receives streamed search/operation/tray/maintenance pushes via `window.__PAKMAP_PUSH__`.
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

interface WebUiBridge {
  isConnected?: () => boolean;
  call: (name: string, ...args: unknown[]) => Promise<string>;
}

interface WebKitMessageHandler {
  postMessage: (payload: string) => void;
}

interface WebKitNamespace {
  messageHandlers?: {
    pakmap_rpc?: WebKitMessageHandler;
  };
}

export interface BootSnapshot extends ConfigSummary {
  readonly: boolean;
}

declare global {
  interface Window {
    webui?: WebUiBridge;
    webkit?: WebKitNamespace;
    __PAKMAP_REPLY__?: (id: number, rawOrEnvelope: unknown) => void;
    __PAKMAP_PUSH__?: (eventName: string, payload: unknown) => void;
    __PAKMAP_BOOT__?: Partial<BootSnapshot>;
  }
}

export function readBootSnapshot(): BootSnapshot | null {
  if (typeof window === "undefined") return null;
  const b = window.__PAKMAP_BOOT__;
  if (!b || typeof b !== "object" || typeof b.app_version !== "string") return null;
  return {
    app_version: b.app_version,
    readonly: Boolean(b.readonly),
    limit: typeof b.limit === "number" ? b.limit : 50,
    source: typeof b.source === "string" ? b.source : "all",
    timeout_secs: typeof b.timeout_secs === "number" ? b.timeout_secs : 30,
    flatpak_enabled: b.flatpak_enabled !== false,
    custom_aur_rpc: Boolean(b.custom_aur_rpc),
    debounce_ms: typeof b.debounce_ms === "number" ? b.debounce_ms : 400,
  };
}

type RpcEnvelope<T> =
  | { ok: true; result: T }
  | { ok: false; error: GuiError };

// Stream registries keyed by backend generation / op_id, with tiny early-event
// buffers so events that beat the Promise resolution are never dropped.
const searchSinks = new Map<number, SearchEventSink>();
const earlySearchEvents = new Map<number, SearchEvent[]>();

const opSinks = new Map<number, (msg: OpMessage) => void>();
const earlyOpMessages = new Map<number, OpMessage[]>();

const trayListeners = new Set<() => void>();
const maintenanceListeners = new Set<(note: string) => void>();

// Pending request table for the native WebKit2GTK message handler bridge.
let nextWebKitReqId = 1;
const pendingWebKitReplies = new Map<
  number,
  {
    resolve: (rawOrEnvelope: unknown) => void;
    reject: (err: unknown) => void;
    timer: ReturnType<typeof setTimeout>;
  }
>();

const MAX_EARLY_BUFFER_KEYS = 8;

function trimEarlyMap<V>(map: Map<number, V>): void {
  while (map.size > MAX_EARLY_BUFFER_KEYS) {
    const oldest = map.keys().next().value;
    if (oldest === undefined) break;
    map.delete(oldest);
  }
}

function defineBridgeGlobal(name: "__PAKMAP_REPLY__" | "__PAKMAP_PUSH__", fn: unknown): void {
  if (typeof window === "undefined") return;
  if (import.meta.env.MODE === "test") {
    (window as unknown as Record<string, unknown>)[name] = fn;
    return;
  }
  const desc = Object.getOwnPropertyDescriptor(window, name);
  if (desc && desc.configurable === false) return;
  try {
    Object.defineProperty(window, name, {
      value: fn,
      writable: false,
      configurable: false,
      enumerable: false,
    });
  } catch {
    (window as unknown as Record<string, unknown>)[name] = fn;
  }
}

function installPushDispatcher(): void {
  if (typeof window === "undefined") return;
  defineBridgeGlobal("__PAKMAP_REPLY__", (id: number, rawOrEnvelope: unknown) => {
    const entry = pendingWebKitReplies.get(id);
    if (!entry) return;
    clearTimeout(entry.timer);
    pendingWebKitReplies.delete(id);
    entry.resolve(rawOrEnvelope);
  });
  defineBridgeGlobal("__PAKMAP_PUSH__", (eventName: string, payload: unknown) => {
    if (eventName === "search_stage" && payload && typeof payload === "object") {
      const ev = payload as SearchEvent;
      const sink = searchSinks.get(ev.generation);
      if (sink) {
        sink(ev);
        if (ev.stage === "done") searchSinks.delete(ev.generation);
      } else {
        const buf = earlySearchEvents.get(ev.generation) ?? [];
        buf.push(ev);
        earlySearchEvents.set(ev.generation, buf);
        trimEarlyMap(earlySearchEvents);
      }
      return;
    }

    if (eventName === "op_message" && payload && typeof payload === "object") {
      const msg = payload as OpMessage;
      const sink = opSinks.get(msg.op_id);
      if (sink) {
        sink(msg);
        if (msg.kind === "done") opSinks.delete(msg.op_id);
      } else {
        const buf = earlyOpMessages.get(msg.op_id) ?? [];
        buf.push(msg);
        earlyOpMessages.set(msg.op_id, buf);
        trimEarlyMap(earlyOpMessages);
      }
      return;
    }

    if (eventName === "tray:check-updates") {
      for (const fn of trayListeners) fn();
      return;
    }

    if (eventName === "maintenance_note" && typeof payload === "string" && payload.length > 0) {
      for (const fn of maintenanceListeners) fn(payload);
    }
  });
}

installPushDispatcher();

type ResolvedBridge =
  | { kind: "webkit"; handler: WebKitMessageHandler }
  | { kind: "webui"; webui: WebUiBridge };

function detectBridgeNow(): ResolvedBridge | null {
  if (typeof window === "undefined") return null;
  const wk = window.webkit?.messageHandlers?.pakmap_rpc;
  if (wk && typeof wk.postMessage === "function") {
    return { kind: "webkit", handler: wk };
  }
  const w = window.webui;
  if (w && typeof w.call === "function") {
    if (typeof w.isConnected !== "function" || w.isConnected()) {
      return { kind: "webui", webui: w };
    }
  }
  return null;
}

async function waitForBridge(timeoutMs = 8000): Promise<ResolvedBridge> {
  if (typeof window !== "undefined" && (!window.__PAKMAP_PUSH__ || !window.__PAKMAP_REPLY__)) {
    installPushDispatcher();
  }
  const immediate = detectBridgeNow();
  if (immediate) return immediate;

  const deadline = Date.now() + timeoutMs;
  let tickMs = 2;
  while (Date.now() < deadline) {
    const found = detectBridgeNow();
    if (found) return found;
    await new Promise((r) => setTimeout(r, tickMs));
    tickMs = Math.min(15, tickMs * 2);
  }
  const w = typeof window !== "undefined" ? window.webui : undefined;
  if (w && typeof w.call === "function") return { kind: "webui", webui: w };
  throw normalizeGuiError({
    code: "bridge_unavailable",
    message: "Zig desktop bridge did not connect in time",
    hint: "Restart pakmap-gui or check local desktop host connectivity",
  });
}

const RPC_TIMEOUT_MS = 60_000;

async function rpc<T>(method: string, params: Record<string, unknown> = {}): Promise<T> {
  const bridge = await waitForBridge();
  let rawOrEnv: unknown;
  if (bridge.kind === "webkit") {
    const id = nextWebKitReqId++;
    rawOrEnv = await new Promise<unknown>((resolve, reject) => {
      const timer = setTimeout(() => {
        pendingWebKitReplies.delete(id);
        reject(
          normalizeGuiError({
            code: "rpc_timeout",
            message: `Zig backend did not reply to ${method} within ${RPC_TIMEOUT_MS / 1000}s`,
            hint: "Check connectivity or retry the action",
          }),
        );
      }, RPC_TIMEOUT_MS);
      pendingWebKitReplies.set(id, { resolve, reject, timer });
      try {
        bridge.handler.postMessage(JSON.stringify({ id, method, params }));
      } catch (e) {
        clearTimeout(timer);
        pendingWebKitReplies.delete(id);
        reject(e);
      }
    });
  } else {
    rawOrEnv = await bridge.webui.call("pakmap_rpc", JSON.stringify({ method, params }));
  }

  let env: RpcEnvelope<T>;
  if (typeof rawOrEnv === "string") {
    try {
      env = JSON.parse(rawOrEnv) as RpcEnvelope<T>;
    } catch (e) {
      throw normalizeGuiError({
        code: "invalid_rpc_reply",
        message: `Malformed response from Zig backend for ${method}: ${String(e)}`,
        hint: null,
      });
    }
  } else if (rawOrEnv && typeof rawOrEnv === "object" && "ok" in rawOrEnv) {
    env = rawOrEnv as RpcEnvelope<T>;
  } else {
    throw normalizeGuiError({
      code: "invalid_rpc_reply",
      message: `Unexpected reply shape from Zig backend for ${method}`,
      hint: null,
    });
  }
  if (!env.ok) {
    throw normalizeGuiError(env.error);
  }
  return env.result;
}

export async function startSearch(
  query: string,
  filters: SearchFilters,
  sink: SearchEventSink,
): Promise<{ generation: number }> {
  const generation = await rpc<number>("search", {
    query,
    filters,
    async_mode: true,
  });
  searchSinks.set(generation, sink);
  const buffered = earlySearchEvents.get(generation);
  if (buffered) {
    earlySearchEvents.delete(generation);
    for (const ev of buffered) {
      sink(ev);
      if (ev.stage === "done") searchSinks.delete(generation);
    }
  }
  return { generation };
}

export function cancelSearch(): Promise<number> {
  searchSinks.clear();
  earlySearchEvents.clear();
  return rpc<number>("cancel_search");
}

export function getConfigSummary(): Promise<ConfigSummary> {
  return rpc<ConfigSummary>("get_config_summary");
}

export function getPackageInfo(name: string): Promise<PackageDto> {
  return rpc<PackageDto>("package_info", { name });
}

export async function runOp(
  request: OpRequest,
  sink: (msg: OpMessage) => void,
): Promise<number> {
  const opId = await rpc<number>("run_op", { op: request });
  opSinks.set(opId, sink);
  const buffered = earlyOpMessages.get(opId);
  if (buffered) {
    earlyOpMessages.delete(opId);
    for (const msg of buffered) {
      sink(msg);
      if (msg.kind === "done") opSinks.delete(opId);
    }
  }
  return opId;
}

export function cancelOperation(opId: number): Promise<boolean> {
  return rpc<boolean>("cancel_operation", { opId });
}

export function dropOperation(opId: number): Promise<void> {
  opSinks.delete(opId);
  earlyOpMessages.delete(opId);
  return rpc<void>("drop_operation", { opId });
}

export function getConfigFlags(): Promise<ConfigFlags> {
  return rpc<ConfigFlags>("get_config_flags");
}

export function getEffectiveConfig(): Promise<EffectiveConfig> {
  return rpc<EffectiveConfig>("get_effective_config");
}

export async function setConfigEntry(
  key: string,
  value: string,
  target: SettingsTarget,
  create: boolean,
): Promise<void> {
  await rpc<unknown>("set_config_entry", { key, value, target, create });
}

export async function unsetConfigEntry(
  key: string,
  target: SettingsTarget,
): Promise<void> {
  await rpc<unknown>("unset_config_entry", { key, target });
}

export async function mainWindowReady(): Promise<void> {
  await rpc<unknown>("main_window_ready");
}

export function getMaintenanceNote(): Promise<string | null> {
  return rpc<string | null>("maintenance_note");
}

export function getUpdates(force = false): Promise<UpdatesResult> {
  return rpc<UpdatesResult>("get_updates", force ? { force: true } : {});
}

export function getNews(): Promise<NewsItemDto[]> {
  return rpc<NewsItemDto[]>("get_news");
}

export function getStats(): Promise<StatsDto> {
  return rpc<StatsDto>("get_stats");
}

export function getAppImageEntries(): Promise<AppImageEntry[]> {
  return rpc<AppImageEntry[]>("appimage_list");
}

export function integrateAppImage(
  path: string,
  name: string | null,
): Promise<AppImageEntry> {
  return rpc<AppImageEntry>("appimage_integrate", { path, name });
}

export function installAppImage(
  url: string,
  sha256: string | null,
  allowUnverified: boolean,
  name: string | null,
): Promise<AppImageEntry> {
  return rpc<AppImageEntry>("appimage_install", {
    url,
    sha256,
    allowUnverified,
    name,
  });
}

export async function removeAppImage(id: string): Promise<void> {
  await rpc<unknown>("appimage_remove", { id });
}

export function getPkgbuild(
  name: string,
  fetch: boolean | null,
): Promise<PkgbuildResult> {
  return rpc<PkgbuildResult>("get_pkgbuild", { name, fetch });
}

export async function openPackageUrl(name: string, url: string): Promise<void> {
  await rpc<unknown>("open_package_url", { name, url });
}

export async function onTrayCheckUpdates(handler: () => void): Promise<() => void> {
  trayListeners.add(handler);
  return () => {
    trayListeners.delete(handler);
  };
}

export function onMaintenanceNote(handler: (note: string) => void): () => void {
  maintenanceListeners.add(handler);
  return () => {
    maintenanceListeners.delete(handler);
  };
}

export async function openExternal(url: string, name: string): Promise<void> {
  await rpc<unknown>("open_package_url", {
    name: name.trim() || "external",
    url,
  });
}

export function normalizeGuiError(err: unknown): GuiError {
  if (
    typeof err === "object" &&
    err !== null &&
    "code" in err &&
    typeof (err as { code: unknown }).code === "string"
  ) {
    const e = err as { code: string; message?: unknown; hint?: unknown };
    return {
      code: e.code,
      message: typeof e.message === "string" ? e.message : String(e.message ?? ""),
      hint: typeof e.hint === "string" ? e.hint : null,
    };
  }
  return { code: "unknown", message: String(err), hint: null };
}
