// Entry point: opencode-relay <config.json>
// The config holds no secrets: tokenFile, opencode.passwordFile and
// notify.tokenFile are read at startup.
import {
  MAX_BODY,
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
const password = config.opencode.passwordFile ? readSecret(config.opencode.passwordFile) : null;
const auth = password ? `${config.opencode.username ?? "opencode"}:${password}` : null;
const notifier = config.notify
  ? haNotifier(config.notify, config.notify.tokenFile ? readSecret(config.notify.tokenFile) : null)
  : null;

const relay = createRelay({
  config,
  opencode: opencodeClient(config.opencode.url, auth),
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
    `${notifier ? `, notifying ${config.notify!.service}` : ""}`,
);
