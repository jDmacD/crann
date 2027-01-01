// Entry point: opencode-relay <config.json>
// The config holds no secrets: tokenFile, opencode.passwordFile,
// watch.opencode.passwordFile and notify.tokenFile are read at startup.
import {
  MAX_BODY,
  type ServerConfig,
  StateStore,
  createRelay,
  haNotifier,
  loadConfig,
  opencodeClient,
  readSecret,
} from "./relay.ts";

const path = process.argv[2] ?? process.env.OPENCODE_RELAY_CONFIG;
if (!path) {
  console.error("usage: opencode-relay <config.json>");
  process.exit(2);
}

const config = loadConfig(path);
const token = config.tokenFile ? Buffer.from(readSecret(config.tokenFile)) : null;
const reportsToken = config.reports ? Buffer.from(readSecret(config.reports.tokenFile)) : null;
const client = (server: ServerConfig) => {
  const password = server.passwordFile ? readSecret(server.passwordFile) : null;
  return opencodeClient(server.url, password ? `${server.username ?? "opencode"}:${password}` : null);
};
const watch = config.watch.opencode;
const notifier = config.notify
  ? haNotifier(config.notify, config.notify.tokenFile ? readSecret(config.notify.tokenFile) : null)
  : null;

const relay = createRelay({
  config,
  opencode: client(config.opencode),
  watchOpencode: watch ? client(watch) : null,
  state: new StateStore(config.stateFile),
  token,
  reportsToken,
  notifier,
});

Bun.serve({
  hostname: config.listen.host,
  port: config.listen.port,
  maxRequestBodySize: MAX_BODY,
  fetch: relay,
  // Bun drops a connection idle for 10 s by default, before a timed-out
  // delivery to a hung watch server could answer 502, or a slow new_session
  // could answer at all.
  idleTimeout: 60,
});

// Held notifications go out as a digest once quiet hours end.
if (notifier) {
  setInterval(() => {
    relay.flushHeld().catch((err) => console.error(`opencode-relay: digest failed: ${(err as Error).message}`));
  }, 60_000);
}

// Idle watch and patrol sessions are archived hourly (relay.retention).
if (config.retention) {
  const tick = () => relay.cull().catch((err) => console.error(`opencode-relay: cull failed: ${(err as Error).message}`));
  setTimeout(tick, 60_000);
  setInterval(tick, 3600_000);
}

// The feed's open incidents, at start and every ten minutes.
if (config.reports && config.incidents) {
  void relay.refreshIncidents();
  setInterval(() => void relay.refreshIncidents(), 600_000);
}

console.error(
  `opencode-relay: listening on ${config.listen.host}:${config.listen.port}` +
    `${token ? " (bearer token required)" : ""}, forwarding to ${config.opencode.url}` +
    `${watch ? ` (watch sessions to ${watch.url})` : ""}` +
    `${notifier ? `, notifying ${config.notify!.service}` : ""}`,
);
