// Entry point: opencode-relay <config.json>
// The config holds no secrets: tokenFile and opencode.passwordFile are read
// at startup.
import {
  MAX_BODY,
  StateStore,
  createRelay,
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
const password = config.opencode.passwordFile ? readSecret(config.opencode.passwordFile) : null;
const auth = password ? `${config.opencode.username ?? "opencode"}:${password}` : null;

const handle = createRelay({
  config,
  opencode: opencodeClient(config.opencode.url, auth),
  state: new StateStore(config.stateFile),
  token,
});

Bun.serve({
  hostname: config.listen.host,
  port: config.listen.port,
  maxRequestBodySize: MAX_BODY,
  fetch: handle,
});
console.error(
  `opencode-relay: listening on ${config.listen.host}:${config.listen.port}` +
    `${token ? " (bearer token required)" : ""}, forwarding to ${config.opencode.url}`,
);
