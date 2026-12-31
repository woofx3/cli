import { RpcTarget } from "capnweb";
import { addApiKey, type FakeEngine, type FakePairing } from "./engine";
import { CLIENT_ID, CLIENT_SECRET, REGISTRATION_TOKEN } from "./fixtures";
import { refusal } from "./refusal";
import { FakeSession } from "./session";

const PAIRING_LIFETIME_MS = 600_000;
const POLL_INTERVAL_MS = 1_000;

interface OwnPairingRequest {
  pairingId: string;
  verifier: string;
}

/** What anyone can call before signing in. Refusals use the engine's own words. */
export class FakeGateway extends RpcTarget {
  constructor(private readonly engine: FakeEngine) {
    super();
  }

  ping() {
    return { status: "ok" };
  }

  registerClient(_description: string, options: { registrationToken?: string }) {
    if (!options.registrationToken) {
      throw refusal("RegistrationRefused", "This engine requires a registration token to register.");
    }
    if (options.registrationToken !== REGISTRATION_TOKEN) {
      throw refusal("RegistrationRefused", "The registration token does not match this engine's.");
    }
    return { clientId: CLIENT_ID, clientSecret: CLIENT_SECRET };
  }

  /** Device logins only: the browser's pairing is there from the start. */
  startPairing(request: { kind: "device"; description: string; verifierHash: string; scopes: string[] }) {
    const now = Date.now();
    const pairing: FakePairing = {
      pairingId: crypto.randomUUID(),
      kind: request.kind,
      scopes: request.scopes,
      description: request.description,
      startedAt: new Date(now).toISOString(),
      expiresAt: new Date(now + PAIRING_LIFETIME_MS).toISOString(),
      status: "pending",
    };
    const userCode = Array.from(crypto.getRandomValues(new Uint8Array(8)), (byte) => String.fromCharCode(65 + (byte % 26))).join("");
    this.engine.pairings.set(userCode, pairing);
    this.engine.verifierHashes.set(pairing.pairingId, request.verifierHash);
    return {
      ok: true,
      pairing: { pairingId: pairing.pairingId, userCode, expiresAt: pairing.expiresAt, pollIntervalMs: POLL_INTERVAL_MS },
    };
  }

  claimPairing(request: OwnPairingRequest) {
    if (this.engine.denied.delete(request.pairingId)) {
      return { status: "denied" };
    }
    const own = this.#ownPairing(request);
    if (!own) {
      return { status: "not_found" };
    }
    const [code, pairing] = own;
    if (pairing.kind !== "device" || pairing.status === "pending") {
      return { status: "pending" };
    }
    this.engine.pairings.delete(code);
    const { apiKey } = addApiKey(this.engine, pairing.description, pairing.scopes);
    return { status: "approved", kind: "device", apiKey };
  }

  cancelPairing(request: OwnPairingRequest) {
    const own = this.#ownPairing(request);
    if (!own) {
      return { ok: false, code: "not_found" };
    }
    this.engine.pairings.delete(own[0]);
    return { ok: true };
  }

  #ownPairing(request: OwnPairingRequest): [string, FakePairing] | undefined {
    const hash = new Bun.CryptoHasher("sha256").update(request.verifier).digest("base64url");
    if (this.engine.verifierHashes.get(request.pairingId) !== hash) {
      return undefined;
    }
    return [...this.engine.pairings].find(([, pairing]) => pairing.pairingId === request.pairingId);
  }

  authenticate(clientId: string, clientSecret: string) {
    if (clientId === CLIENT_ID && clientSecret === CLIENT_SECRET) {
      return new FakeSession(this.engine, null);
    }
    const key = this.engine.apiKeys.get(clientId);
    if (key?.secret !== clientSecret) {
      throw refusal("AuthenticationRefused", "Invalid client credentials");
    }
    return new FakeSession(this.engine, key.scopes);
  }
}
