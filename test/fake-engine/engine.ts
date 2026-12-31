/** What the fake engine remembers between requests, as each one is a session of its own. */
export interface FakeEngine {
  apiKeys: Map<string, FakeApiKey>;
  /** The pairings waiting for a decision, by their code. */
  pairings: Map<string, FakePairing>;
  isWorkflowEnabled: boolean;
  /** The hash of the verifier that claims each device's pairing, by pairing id. */
  verifierHashes: Map<string, string>;
  /** The pairings that were turned away and have not been told yet, by pairing id. */
  denied: Set<string>;
}

export interface FakeApiKey {
  secret: string;
  name: string;
  scopes: string[];
  createdAt: string;
}

/** A browser is known by its origin; a device asks for scopes. */
export type FakePairing = PairingBase & ({ kind: "browser"; origin: string } | { kind: "device"; scopes: string[] });

interface PairingBase {
  pairingId: string;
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
          kind: "browser",
          origin: "https://app.example.com",
          description: "Chrome on Windows",
          startedAt: "2026-12-31T12:00:00.000Z",
          expiresAt: "2026-12-31T12:10:00.000Z",
          status: "pending",
        },
      ],
    ]),
    isWorkflowEnabled: true,
    verifierHashes: new Map(),
    denied: new Set(),
  };
}

/** Creates an API key the way both `createApiKey` and an approved device login do. */
export function addApiKey(engine: FakeEngine, name: string, scopes: string[]) {
  const clientId = crypto.randomUUID();
  const secret = Buffer.from(crypto.getRandomValues(new Uint8Array(32))).toString("hex");
  const createdAt = new Date().toISOString();
  engine.apiKeys.set(clientId, { secret, name, scopes, createdAt });
  const apiKey = `wx3_${clientId.replaceAll("-", "")}_${secret}`;
  return { clientId, name, scopes, createdAt, apiKey };
}
