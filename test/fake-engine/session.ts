import { RpcTarget } from "capnweb";
import { addApiKey, type FakeEngine } from "./engine";
import { refusal } from "./refusal";

const WORKFLOW = {
  id: "workflow-1",
  name: "Hello",
  description: "",
  isEnabled: true,
  definition: {
    id: "workflow-1",
    name: "Hello",
    description: "",
    trigger: { type: "event", event: "follow.received" },
    tasks: [{ id: "task-1", type: "log", parameters: { message: "hello" } }],
  },
  revision: 1,
  /** The engine does not count runs: it answers with these for every workflow. */
  stats: { runsToday: 0, successRate: 100 },
  createdAt: "2026-12-30T12:00:00.000Z",
  updatedAt: "2026-12-31T12:00:00.000Z",
  taxonomy: [],
  groupIds: [],
};

const STREAM_SESSION = {
  id: "session-1",
  status: "open",
  startedAt: "2026-12-31T12:00:00.000Z",
  endedAt: null,
  segments: [{ id: "segment-1", startedAt: "2026-12-31T12:00:00.000Z", endedAt: null }],
};

const EVENT = {
  id: "event-1",
  type: "follow.received",
  source: "twitch",
  time: "2026-12-31T12:05:00.000Z",
  platform: "twitch",
  data: { userName: "friend" },
};

/** As the engine's alert step builds it; it is stored as text. */
const ALERT_ENVELOPE = {
  event: EVENT,
  id: "envelope-1",
  parameters: {
    layout: { behaviors: {}, layout: { height: 1080, width: 1920 }, widgets: { text: { widget: "woofx3:widget:text" } } },
    target: "",
  },
};

const ALERT = {
  id: "alert-1",
  payload: JSON.stringify(ALERT_ENVELOPE),
  workflowId: "",
  sourceEventId: EVENT.id,
  status: "completed",
  version: 3,
  envelopeId: ALERT_ENVELOPE.id,
  dispatchedAt: "2026-12-31T12:05:00.622296000Z",
  playedAt: "2026-12-31T12:05:01.000000000Z",
  completedAt: "2026-12-31T12:05:06.000000000Z",
  createdAt: "2026-12-31T12:05:00.622296000Z",
  updatedAt: "2026-12-31T12:05:06.000000000Z",
};

/** Tries to clear the screen, as a hostile chat message could. */
const HOSTILE_EVENT = { ...EVENT, id: "event-0", type: "chat\x1b[2J\x07", data: { userName: "mallory" } };

const CONFIG_BUNDLE = {
  format: "woofx3.config",
  version: 1,
  exportedAt: "2026-12-31T12:00:00.000Z",
  engineVersion: "v0.0.0-fake",
  includeMembers: false,
  requires: [],
  workflows: [],
  commands: [],
  groups: [{ name: "vip", description: "" }],
  resources: [],
};

/**
 * What a signed-in client can call. Every method here is served: to fake
 * another engine method, add it with the engine's name and result shape.
 */
export class FakeSession extends RpcTarget {
  /** `scopes` is what an API key may do, and null for a client that may do everything. */
  constructor(
    private readonly engine: FakeEngine,
    private readonly scopes: string[] | null
  ) {
    super();
  }

  /**
   * Refuses as the engine does. The methods the tests call with a limited key
   * check it. `#`, because capnweb serves a method only TypeScript calls private.
   */
  #requireScope(call: string, scope: string) {
    if (this.scopes !== null && !this.scopes.includes(scope)) {
      throw refusal("ScopeRefused", `${call} requires the scope ${scope}`);
    }
  }

  getEngineInfo() {
    return {
      engineSceneOverlayBaseUrl: "https://engine.example.com/overlay",
      overlayPublicUrl: "",
      version: "v0.0.0-fake",
      hosting: "self",
    };
  }

  getEngineCapabilities() {
    return { schema: 1, capabilities: ["alerts.replay", "clients.apiKeys"] };
  }

  echo(value: unknown) {
    return value;
  }

  /** One of each value capnweb can carry that JSON cannot. */
  specialValues() {
    return {
      missing: undefined,
      date: new Date(0),
      big: -7n,
      bytes: new TextEncoder().encode("hi"),
      infinite: Number.POSITIVE_INFINITY,
      list: [[], [undefined]],
    };
  }

  fail() {
    throw new Error("this method always fails");
  }

  createApiKey(request: { name: string; scopes: string[] }) {
    this.#requireScope("createApiKey", "clients:admin");
    return addApiKey(this.engine, request.name, request.scopes);
  }

  listApiKeys() {
    this.#requireScope("listApiKeys", "clients:admin");
    return [...this.engine.apiKeys].map(([clientId, { name, scopes, createdAt }]) => ({
      clientId,
      name,
      scopes,
      createdAt,
      lastUsedAt: null,
    }));
  }

  revokeApiKey(clientId: string) {
    this.#requireScope("revokeApiKey", "clients:admin");
    return { revoked: this.engine.apiKeys.delete(clientId) };
  }

  listPendingPairings() {
    return { ok: true, pairings: [...this.engine.pairings.values()] };
  }

  lookupPairing(request: { userCode: string }) {
    const pairing = this.engine.pairings.get(request.userCode.replaceAll("-", ""));
    return pairing ? { ok: true, pairing } : { ok: false, code: "not_found" };
  }

  decidePairing(request: { pairingId: string; decision: "approve" | "deny" }) {
    for (const [code, pairing] of this.engine.pairings) {
      if (pairing.pairingId === request.pairingId) {
        if (pairing.kind === "device" && request.decision === "approve") {
          const missingScopes = pairing.scopes.filter((scope) => this.scopes !== null && !this.scopes.includes(scope));
          if (missingScopes.length > 0) {
            return { ok: false, code: "scope_not_held", missingScopes };
          }
          pairing.status = "approved";
          return { ok: true };
        }
        this.engine.pairings.delete(code);
        if (pairing.kind === "device") {
          this.engine.denied.add(pairing.pairingId);
        }
        return { ok: true };
      }
    }
    return { ok: false, code: "not_found" };
  }

  listEngineModules() {
    return [
      {
        name: "Deck",
        version: "1.0.0",
        state: "active",
        createdByType: "USER",
        moduleId: "deck",
        moduleKey: "deck:1.0.0:0123456",
        manifest: null,
      },
    ];
  }

  getModules(query: { page: number; pageSize: number }) {
    const module = { id: "deck", name: "deck", description: "", taxonomy: ["system"], version: "1.0.0", author: "WoofX3", isInstalled: true, iconUrl: "" };
    return { modules: [module], total: 1, page: query.page, pageSize: query.pageSize };
  }

  installModuleZip(fileName: string, zipBase64: string) {
    return { success: true, message: `${fileName} holds ${Buffer.from(zipBase64, "base64").length} bytes` };
  }

  uninstallModule(moduleKey: string) {
    if (moduleKey !== "deck:1.0.0:0123456") {
      throw new Error(`uninstallModule: no module found for moduleKey "${moduleKey}"`);
    }
    return { requested: true };
  }

  getWorkflows(query: { page: number; pageSize: number }) {
    return { workflows: [{ ...WORKFLOW, isEnabled: this.engine.isWorkflowEnabled }], total: 1, page: query.page, pageSize: query.pageSize };
  }

  getWorkflow(id: string) {
    return id === WORKFLOW.id ? WORKFLOW : null;
  }

  setWorkflowEnabled(id: string, isEnabled: boolean) {
    this.engine.isWorkflowEnabled = isEnabled;
    return { id, isEnabled };
  }

  getWorkflowRuns() {
    return [
      {
        id: "run-1",
        workflowId: WORKFLOW.id,
        workflowName: WORKFLOW.name,
        status: "completed",
        startedAt: "2026-12-31T12:00:00.000Z",
        duration: 12,
        trigger: "manual",
        error: "",
      },
    ];
  }

  triggerWorkflowByName(
    workflowNameOrId: string,
    _parameters?: Record<string, string>,
    _userId?: string | null,
    _triggerId?: string | null,
    _triggeredBy?: string | null,
    options?: { triggerData?: Record<string, unknown> }
  ) {
    const status = options?.triggerData ? "started" : "requested";
    return { executionId: "", status, message: `Requested a run of "${workflowNameOrId}"`, triggerId: "trigger-1" };
  }

  getDashboardStats() {
    return { activeWorkflows: 1, totalWorkflows: 1, installedModules: 1, totalModules: 1, recentEvents: 17 };
  }

  getStreamStatus() {
    return { isLive: true, uptime: "01:00:00", viewerCount: 7 };
  }

  listStreamSessions() {
    return { sessions: [STREAM_SESSION], total: 1, limit: 50, offset: 0 };
  }

  getStreamSession(id: string) {
    return id === STREAM_SESSION.id ? STREAM_SESSION : null;
  }

  getStreamSessionTotals(sessionId: string) {
    return {
      sessionId,
      bits: 100,
      cheers: 1,
      subs: 0,
      giftedSubs: 0,
      follows: 2,
      raids: 0,
      raiders: 0,
      peakViewers: 9,
      averageViewers: 7,
      viewerSampleMinutes: 60,
    };
  }

  listEvents() {
    return { events: [EVENT, HOSTILE_EVENT], nextCursor: null };
  }

  listAlerts() {
    return { alerts: [ALERT], totalCount: 1, limit: 50, offset: 0 };
  }

  getAlertQueue() {
    return { ok: true, playing: [], waiting: [{ alertId: "alert-2", envelopeId: "envelope-2" }] };
  }

  skipCurrentAlert() {
    this.#requireScope("skipCurrentAlert", "stream:control");
    return { ok: true, skipped: 1 };
  }

  clearAlertQueue() {
    return { ok: true, cleared: 1 };
  }

  replayAlert(id: string) {
    return id === "alert-1" ? { ok: true, replayEnvelopeId: "envelope-3" } : { ok: false, reason: "no such alert" };
  }

  twitchSendChatMessage(_params: { message: string }) {
    return { ok: true, body: { data: [{ message_id: "message-1", is_sent: true }] } };
  }

  twitchSendChatAnnouncement(_params: { message: string }) {
    return { ok: true, body: null };
  }

  twitchGetUsers(params: { login?: string }) {
    return { ok: true, body: { data: params.login === "friend" ? [{ id: "42", login: "friend" }] : [] } };
  }

  twitchSendShoutout(_params: { to_broadcaster_id: string }) {
    return { ok: true, body: null };
  }

  exportConfig() {
    return CONFIG_BUNDLE;
  }

  previewImport(bundle: typeof CONFIG_BUNDLE) {
    const items = bundle.groups.map(({ name }) => ({ kind: "group", key: name, action: "create", targetName: name, reasons: [] }));
    return { onConflict: "skip", applyMembers: false, items, summary: { create: items.length }, missingModules: [] };
  }

  importConfig(bundle: typeof CONFIG_BUNDLE) {
    const items = bundle.groups.map(({ name }) => ({ kind: "group", key: name, action: "create", outcome: "created" }));
    return { items, summary: { created: items.length, failed: 0 } };
  }

  listLogFiles() {
    return [{ name: "api_20261231_1200.log", service: "api", sizeBytes: 12, modifiedAt: "2026-12-31T12:00:00.000Z" }];
  }

  queryLogs() {
    const record = { cursor: "c", timestamp: "2026-12-31T12:00:00.000Z", service: "api", level: "info", message: "ready" };
    return { records: [{ ...record, metadata: {} }], nextCursor: null };
  }
}
