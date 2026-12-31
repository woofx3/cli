import { RpcTarget } from "capnweb";

/** What a call changes. Every call has a session of its own, so it lives out here. */
const workflows = [
  { id: "workflow-1", name: "Welcome new followers", isEnabled: true, runsToday: 12 },
  { id: "workflow-2", name: "Raid party", isEnabled: false, runsToday: 0 },
];
const apiKeys = [
  {
    clientId: "11111111-1111-1111-1111-111111111111",
    name: "stream deck",
    scopes: ["stream:read", "stream:control"],
    createdAt: "2026-12-01T09:00:00.000Z",
    lastUsedAt: null,
  },
];

/**
 * What a signed-in client can call. Every method here is served: to fake
 * another engine method, add it with the engine's name and result shape.
 */
export class FakeSession extends RpcTarget {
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

  getStreamStatus() {
    return { isLive: true, uptime: "1h 2m", viewerCount: 42, streamTitle: "Building a robot", gameName: "Makers" };
  }

  getDashboardStats() {
    return {
      activeWorkflows: workflows.filter((workflow) => workflow.isEnabled).length,
      totalWorkflows: workflows.length,
      installedModules: 1,
      totalModules: 1,
      recentEvents: 17,
    };
  }

  /** One event tries to clear the screen, as a hostile chat message could. */
  listEvents() {
    const event = (id: string, time: string, type: string, data: unknown) => ({
      id,
      type,
      source: "twitch",
      platform: "twitch",
      time,
      data,
    });
    return {
      events: [
        event("event-2", "2026-12-31T10:05:00.000Z", "follow.received", { userName: "ada" }),
        event("event-1", "2026-12-31T10:00:00.000Z", "chat\x1b[2J\x1b]0;owned\x07", { userName: "mallory" }),
      ],
      nextCursor: null,
    };
  }

  getAlertQueue() {
    return { ok: true, playing: [{ alertId: "alert-1", envelopeId: "envelope-1" }], waiting: [] };
  }

  listAlerts() {
    const alert = {
      id: "alert-1",
      payload: JSON.stringify({ parameters: { text: "ada followed" } }),
      workflowId: "",
      sourceEventId: "event-2",
      status: "playing",
      createdAt: "2026-12-31T10:05:00.000000000Z",
      updatedAt: "2026-12-31T10:05:01.000000000Z",
    };
    return { alerts: [alert], totalCount: 1, limit: 50, offset: 0 };
  }

  skipCurrentAlert() {
    return { ok: true, skipped: 1 };
  }

  clearAlertQueue() {
    return { ok: true, cleared: 0 };
  }

  getWorkflows() {
    const rows = workflows.map(({ runsToday, ...workflow }) => ({
      ...workflow,
      description: "",
      definition: null,
      stats: { runsToday, successRate: 1 },
      createdAt: "2026-12-01T09:00:00.000Z",
      updatedAt: "2026-12-30T09:00:00.000Z",
    }));
    return { workflows: rows, total: rows.length, page: 1, pageSize: 200 };
  }

  setWorkflowEnabled(id: string, isEnabled: boolean) {
    const workflow = workflows.find((candidate) => candidate.id === id);
    if (!workflow) {
      throw new Error(`no workflow ${id}`);
    }
    workflow.isEnabled = isEnabled;
    return { id, isEnabled };
  }

  getModules() {
    const module = {
      id: "spotify",
      name: "spotify",
      description: "",
      version: "1.2.0",
      author: "WoofX3",
      isInstalled: true,
      iconUrl: "",
    };
    return { modules: [module], total: 1, page: 1, pageSize: 200 };
  }

  listApiKeys() {
    return apiKeys;
  }

  revokeApiKey(clientId: string) {
    const index = apiKeys.findIndex((key) => key.clientId === clientId);
    if (index >= 0) {
      apiKeys.splice(index, 1);
    }
    return { revoked: index >= 0 };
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
}
