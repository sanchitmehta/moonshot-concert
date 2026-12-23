import { createClient, type RedisClientOptions } from "redis";

/**
 * Redis clients for the API, with a stall watchdog.
 *
 * A silently dead TCP connection (no RST/FIN) leaves every command pending until the kernel gives up
 * (~15 min on Linux), so admissions and readiness hang far past the storefront's 9 s client timeout.
 * Seen 2026-12-23 11:26:52Z–11:42:48Z: every queue command hung, then failed with `read ETIMEDOUT`.
 *
 * node-redis does not catch this by itself: `commandOptions.timeout` only covers the time a command
 * waits to be written (the timer is cleared once it is on the socket), and `pingInterval` failures are
 * only emitted as errors. So the watchdog sends its own PING, races it against a timer, and on a miss
 * destroys the socket (rejecting everything pending) and dials a fresh connection.
 */
export const REDIS_CONNECT_TIMEOUT_MS = 5_000;
export const REDIS_WATCHDOG_INTERVAL_MS = 5_000;
export const REDIS_WATCHDOG_TIMEOUT_MS = 3_000;

type Warn = (details: object, message: string) => void;

export type WatchdogOptions = { intervalMs?: number; timeoutMs?: number };

export function createWatchedRedisClient(
  url: string,
  warn: Warn,
  credentialsProvider?: RedisClientOptions["credentialsProvider"],
  watchdog: WatchdogOptions = {},
) {
  const client = createClient({
    url,
    ...(credentialsProvider ? { credentialsProvider } : {}),
    socket: { connectTimeout: REDIS_CONNECT_TIMEOUT_MS },
  });
  client.on("error", error => warn({ err: error }, "Redis connection error"));

  const intervalMs = watchdog.intervalMs ?? REDIS_WATCHDOG_INTERVAL_MS;
  const timeoutMs = watchdog.timeoutMs ?? REDIS_WATCHDOG_TIMEOUT_MS;
  let busy = false;
  const timer = setInterval(async () => {
    if (busy || !client.isReady) return;
    busy = true;
    let timeout: NodeJS.Timeout | undefined;
    try {
      const stalled = await Promise.race([
        client.ping().then(() => false, () => false),
        new Promise<boolean>(resolve => { timeout = setTimeout(() => resolve(true), timeoutMs); }),
      ]);
      if (!stalled) return;
      warn({ timeoutMs }, "Redis connection stalled; reconnecting");
      client.destroy();
      await client.connect().catch(err => warn({ err }, "Redis reconnect after stall failed"));
    } finally {
      clearTimeout(timeout);
      busy = false;
    }
  }, intervalMs);
  timer.unref();
  return client;
}
