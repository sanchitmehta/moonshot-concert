import assert from "node:assert/strict";
import net from "node:net";
import { test } from "node:test";
import { createWatchedRedisClient } from "../src/redis-client.ts";

/** Minimal RESP server: answers every command until `silent` is set for a connection, then ignores it. */
async function fakeRedis() {
  const connections: { silent: boolean }[] = [];
  const server = net.createServer(socket => {
    const state = { silent: false };
    connections.push(state);
    socket.on("data", chunk => {
      if (state.silent) return;
      const text = chunk.toString();
      for (const _ of text.matchAll(/\*\d+\r\n/g)) socket.write(text.includes("PING") ? "+PONG\r\n" : "+OK\r\n");
    });
    socket.on("error", () => {});
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  return { url: `redis://127.0.0.1:${(server.address() as net.AddressInfo).port}`, connections, close: () => server.close() };
}

test("watchdog recycles a silently stalled Redis connection and fails pending commands fast", async () => {
  const redis = await fakeRedis();
  const warnings: string[] = [];
  const client = createWatchedRedisClient(redis.url, (_, message) => warnings.push(message), undefined, { intervalMs: 200, timeoutMs: 150 });
  try {
    await client.connect();
    await client.set("k", "v");

    redis.connections[0]!.silent = true; // socket stays open but never answers, like 2026-12-23 11:26:52Z
    const started = Date.now();
    await assert.rejects(client.set("k", "v"));
    assert.ok(Date.now() - started < 2_000, "pending command should be rejected by the watchdog, not hang");
    assert.ok(warnings.includes("Redis connection stalled; reconnecting"));

    await new Promise(resolve => setTimeout(resolve, 300));
    assert.equal(await client.set("k", "v"), "OK");
    assert.equal(redis.connections.length, 2, "a fresh connection should be dialled");
  } finally {
    client.destroy();
    redis.close();
  }
});
