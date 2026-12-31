import { RpcTarget } from "capnweb";
import { CLIENT_ID, CLIENT_SECRET, REGISTRATION_TOKEN } from "./fixtures";
import { FakeSession } from "./session";

/** An error the way the engine throws a refusal: its marker is the name and starts the message. */
function refusal(marker: string, reason: string): Error {
  const error = new Error(`${marker}: ${reason}`);
  error.name = marker;
  return error;
}

/** What anyone can call before signing in. Refusals use the engine's own words. */
export class FakeGateway extends RpcTarget {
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
    if (clientId !== CLIENT_ID || clientSecret !== CLIENT_SECRET) {
      throw refusal("AuthenticationRefused", "Invalid client credentials");
    }
    return new FakeSession();
  }
}
