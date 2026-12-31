import { RpcTarget } from "capnweb";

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
