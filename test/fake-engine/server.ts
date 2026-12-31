// Serves the fake engine on a free loopback port and prints its URL.

import { newHttpBatchRpcResponse } from "capnweb";
import { FakeGateway } from "./gateway";

const server = Bun.serve({
  hostname: "127.0.0.1",
  port: 0,
  async fetch(request) {
    if (new URL(request.url).pathname !== "/api") {
      return new Response("not found", { status: 404 });
    }
    if (request.headers.has("origin")) {
      return new Response("origin refused", { status: 403 });
    }
    try {
      return await newHttpBatchRpcResponse(request, new FakeGateway());
    } catch (error) {
      return Response.json({ error: String(error) }, { status: 500 });
    }
  },
});

process.stdout.write(`${server.url.origin}\n`);
