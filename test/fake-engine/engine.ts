/** What the fake engine remembers between requests, as each one is a session of its own. */
export interface FakeEngine {
  apiKeys: Map<string, FakeApiKey>;
  /** The pairings waiting for a decision, by their code. */
  pairings: Map<string, FakePairing>;
  isWorkflowEnabled: boolean;
}

export interface FakeApiKey {
  secret: string;
  name: string;
  scopes: string[];
  createdAt: string;
}

export interface FakePairing {
  pairingId: string;
  origin: string;
  description: string;
  startedAt: string;
  expiresAt: string;
  status: "pending" | "approved";
}

export function createFakeEngine(): FakeEngine {
  return {
    apiKeys: new Map(),
    pairings: new Map([
      [
        "BCDFGHJK",
        {
          pairingId: "pairing-1",
          origin: "https://app.example.com",
          description: "Chrome on Windows",
          startedAt: "2026-12-31T12:00:00.000Z",
          expiresAt: "2026-12-31T12:10:00.000Z",
          status: "pending",
        },
      ],
    ]),
    isWorkflowEnabled: true,
  };
}
