import { RpcTarget } from "capnweb";
import type { FakeEngine } from "./engine";
import { CLIENT_ID, CLIENT_SECRET, REGISTRATION_TOKEN } from "./fixtures";
import { refusal } from "./refusal";
import { FakeSession } from "./session";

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
