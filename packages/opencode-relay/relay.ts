// opencode-relay: turns Grafana alert webhooks and other events into input for
// sessions on an OpenCode server, through its HTTP API.
//
// - POST /grafana       Grafana webhook. One watch session per alert group
//                       (groupKey); later notifications for the group queue
//                       into the same session, and a resolved group is
//                       forgotten after delivery.
// - POST /event/<source> Generic event {key?, title?, text, severity?} for
//                       Home Assistant automations, patrol timers and scripts.
//                       One watch session per <source>/<key>.
// - POST /escalate      {summary, evidence?, severity?, session?} from a watch
//                       session (later: the bridge MCP). Queued into the
//                       bridge session, created on demand.
// - GET  /healthz       Liveness, no auth.
//
// Every POST needs the bearer token. Event text is untrusted: it is cleaned
// (control and bidi characters, length) and delivered as synthetic input, not
// as the user's prompt.
import { timingSafeEqual } from "node:crypto";
import { readFileSync, writeFileSync, renameSync, mkdirSync } from "node:fs";
import { dirname } from "node:path";

export const MAX_BODY = 1024 * 1024;
const MAX_FIELD = 500;
const MAX_TEXT = 8000;
const MAX_ALERTS = 20;

// ---------- configuration ----------

export interface ModelRef {
  providerID: string;
  id: string;
  variant?: string;
}

export interface PermissionRule {
  action: string;
  resource: string;
  effect: "allow" | "deny" | "ask";
}

export interface SessionTemplate {
  agent?: string | null;
  model?: ModelRef | null;
  permissions?: PermissionRule[] | null;
  directory?: string | null;
  // Sent before the first event of a new session.
  instructions?: string | null;
  titlePrefix: string;
}

export interface Config {
  listen: { host: string; port: number };
  tokenFile?: string | null;
  opencode: { url: string; username?: string; passwordFile?: string | null };
  stateFile: string;
  watch: SessionTemplate;
  bridge: SessionTemplate;
}

export function loadConfig(path: string): Config {
  const c = JSON.parse(readFileSync(path, "utf8")) as Config;
  if (!c.listen?.port) throw new Error("config: listen.port is required");
  if (!c.opencode?.url) throw new Error("config: opencode.url is required");
  if (!c.stateFile) throw new Error("config: stateFile is required");
  if (!c.tokenFile && !isLoopback(c.listen.host)) {
    throw new Error(`config: tokenFile is required when listening on ${c.listen.host}`);
  }
  return c;
}

export const isLoopback = (h: string) => h === "localhost" || h === "::1" || h.startsWith("127.");

export function readSecret(path: string): string {
  const s = readFileSync(path, "utf8").trim();
  if (!s) throw new Error(`${path} is empty`);
  return s;
}

// ---------- untrusted text ----------

export function clean(value: unknown, max = MAX_FIELD): string {
  const s = String(value ?? "")
    .replace(/[\u0000-\u001f\u007f-\u009f\u200b-\u200f\u202a-\u202e\u2066-\u2069]/g, " ")
    .replace(/\s+/g, " ")
    .trim();
  return s.length > max ? `${s.slice(0, max)}…` : s;
}

// Multi-line variant for free text: keeps newlines, strips everything else.
export function cleanBlock(value: unknown, max = MAX_TEXT): string {
  const s = String(value ?? "")
    .replace(/\r\n?/g, "\n")
    .replace(/[\u0000-\u0009\u000b-\u001f\u007f-\u009f\u200b-\u200f\u202a-\u202e\u2066-\u2069]/g, " ")
    .replace(/[ \t]+/g, " ")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
  return s.length > max ? `${s.slice(0, max)}…` : s;
}

// Attribute values in the <event ...> wrapper: no quotes or angle brackets.
const attr = (v: unknown) => clean(v, 100).replace(/["<>]/g, "'");

// Content inside the wrapper must not be able to close it.
const fence = (s: string) => s.replace(/<\/?(event|alert)\b/gi, (m) => m.replace("<", "‹"));

// ---------- Grafana ----------

export interface GrafanaAlert {
  status?: string;
  labels?: Record<string, string>;
  annotations?: Record<string, string>;
  startsAt?: string;
  fingerprint?: string;
  generatorURL?: string;
  dashboardURL?: string;
}

export interface GrafanaPayload {
  status?: string;
  receiver?: string;
  groupKey?: string;
  commonLabels?: Record<string, string>;
  alerts?: GrafanaAlert[];
  truncatedAlerts?: number;
}

export function formatAlert(a: GrafanaAlert): string {
  const labels = a.labels ?? {};
  const ann = a.annotations ?? {};
  const icon = a.status === "resolved" ? "✅" : "🔴";
  const lines = [
    `${icon} ${clean(a.status)} · ${clean(labels.alertname)}${labels.name ? ` · ${clean(labels.name)}` : ""}`,
  ];
  if (ann.summary) lines.push(`  summary: ${clean(ann.summary)}`);
  if (ann.description) lines.push(`  description: ${clean(ann.description)}`);
  if (a.startsAt) lines.push(`  since: ${clean(a.startsAt)}`);
  const otherLabels = Object.entries(labels)
    .filter(([k]) => !["alertname", "name", "grafana_folder"].includes(k))
    .map(([k, v]) => `${clean(k)}=${clean(v)}`);
  if (otherLabels.length) lines.push(`  labels: ${otherLabels.join(", ")}`);
  const dashboard = ann.dashboard_url || a.dashboardURL;
  if (dashboard) lines.push(`  dashboard: ${clean(dashboard)}`);
  if (ann.runbook_url) lines.push(`  runbook: ${clean(ann.runbook_url)}`);
  if (a.generatorURL) lines.push(`  rule: ${clean(a.generatorURL)}`);
  if (a.fingerprint) lines.push(`  fingerprint: ${clean(a.fingerprint)}`);
  return lines.join("\n");
}

export function formatGrafana(p: GrafanaPayload): string {
  const alerts = Array.isArray(p.alerts) ? p.alerts : [];
  const shown = alerts.slice(0, MAX_ALERTS).map(formatAlert);
  const hidden = alerts.length - shown.length + (p.truncatedAlerts ?? 0);
  if (hidden > 0) shown.push(`(${hidden} more alerts not shown)`);
  const body = shown.join("\n\n") || "(webhook carried no alerts)";
  const firing = alerts.filter((a) => a.status !== "resolved").length;
  return (
    `<event source="grafana" status="${attr(p.status)}" alertname="${attr(p.commonLabels?.alertname ?? "multiple")}" ` +
    `count="${alerts.length}" firing="${firing}" receiver="${attr(p.receiver)}">\n${fence(body)}\n</event>`
  );
}

// ---------- generic events ----------

export interface EventPayload {
  key?: string;
  title?: string;
  text?: string;
  severity?: string;
}

export function formatEvent(source: string, e: EventPayload): string {
  const head = e.title ? `${clean(e.title)}\n\n` : "";
  return (
    `<event source="${attr(source)}" key="${attr(e.key ?? "")}" severity="${attr(e.severity ?? "info")}">\n` +
    `${fence(head + cleanBlock(e.text ?? ""))}\n</event>`
  );
}

export interface EscalationPayload {
  summary?: string;
  evidence?: string;
  severity?: string;
  session?: string;
}

export function formatEscalation(e: EscalationPayload): string {
  return (
    `<event source="escalation" severity="${attr(e.severity ?? "warning")}" from="${attr(e.session ?? "")}">\n` +
    `${fence(`${clean(e.summary, 1000)}\n\n${cleanBlock(e.evidence ?? "")}`.trim())}\n</event>`
  );
}

// ---------- state ----------

export interface State {
  bridge?: string;
  groups: Record<string, { session: string; updated: string }>;
}

export class StateStore {
  constructor(private path: string) {}

  load(): State {
    try {
      const s = JSON.parse(readFileSync(this.path, "utf8")) as State;
      return { bridge: s.bridge, groups: s.groups ?? {} };
    } catch {
      return { groups: {} };
    }
  }

  save(s: State) {
    mkdirSync(dirname(this.path), { recursive: true });
    const tmp = `${this.path}.tmp`;
    writeFileSync(tmp, JSON.stringify(s, null, 2), { mode: 0o600 });
    renameSync(tmp, this.path);
  }
}

// ---------- OpenCode API ----------

export class OpencodeError extends Error {
  constructor(
    public status: number,
    message: string,
  ) {
    super(message);
  }
}

export interface Opencode {
  sessionExists(id: string): Promise<boolean>;
  createSession(t: SessionTemplate, title: string, metadata: Record<string, string>): Promise<string>;
  synthetic(id: string, text: string, description: string, metadata: Record<string, string>): Promise<void>;
}

export function opencodeClient(url: string, auth: string | null, fetchImpl: typeof fetch = fetch): Opencode {
  const base = url.replace(/\/+$/, "");
  const headers: Record<string, string> = { "content-type": "application/json" };
  if (auth) headers.authorization = `Basic ${Buffer.from(auth).toString("base64")}`;

  async function call(method: string, path: string, body?: unknown): Promise<any> {
    const res = await fetchImpl(`${base}${path}`, {
      method,
      headers,
      body: body === undefined ? undefined : JSON.stringify(body),
    });
    const text = await res.text();
    if (!res.ok) throw new OpencodeError(res.status, `${method} ${path}: ${res.status} ${text.slice(0, 300)}`);
    return text ? JSON.parse(text) : null;
  }

  return {
    async sessionExists(id) {
      try {
        await call("GET", `/api/session/${encodeURIComponent(id)}`);
        return true;
      } catch (err) {
        if (err instanceof OpencodeError && (err.status === 404 || err.status === 400)) return false;
        throw err;
      }
    },
    async createSession(t, title, metadata) {
      const body: Record<string, unknown> = { title, metadata };
      if (t.agent) body.agent = t.agent;
      if (t.model) body.model = t.model;
      if (t.permissions) body.permissions = t.permissions;
      if (t.directory) body.location = { directory: t.directory };
      const r = await call("POST", "/api/session", body);
      const id = r?.data?.id;
      if (typeof id !== "string") throw new Error("POST /api/session: no session id in response");
      return id;
    },
    async synthetic(id, text, description, metadata) {
      await call("POST", `/api/session/${encodeURIComponent(id)}/synthetic`, {
        text,
        description,
        metadata,
        delivery: "queue",
      });
    },
  };
}

// ---------- relay ----------

export interface RelayDeps {
  config: Config;
  opencode: Opencode;
  state: StateStore;
  token: Buffer | null;
  log?: (msg: string) => void;
  now?: () => Date;
}

export function authorised(req: Request, token: Buffer | null): boolean {
  if (!token) return true;
  const header = req.headers.get("authorization") ?? "";
  const presented = Buffer.from(header.replace(/^Bearer\s+/i, ""));
  return presented.length === token.length && timingSafeEqual(presented, token);
}

const keyPart = (s: string) => clean(s, 200);

export function createRelay(deps: RelayDeps) {
  const { config, opencode, state } = deps;
  const log = deps.log ?? ((m: string) => console.error(`opencode-relay: ${m}`));
  const now = deps.now ?? (() => new Date());
  // Serialise session lookups so two webhooks for one group can't both
  // create a session.
  let chain: Promise<unknown> = Promise.resolve();
  const serial = <T>(fn: () => Promise<T>): Promise<T> => {
    const p = chain.then(fn, fn);
    chain = p.catch(() => undefined);
    return p;
  };

  // Create a session; returns its ID and the text to send first. The
  // instructions travel in the same message as the first event: the server
  // gives each queued input its own model turn.
  async function open(template: SessionTemplate, title: string, metadata: Record<string, string>) {
    const id = await opencode.createSession(template, `${template.titlePrefix}${title}`, metadata);
    log(`created session ${id} (${template.titlePrefix}${title})`);
    return id;
  }

  const withInstructions = (template: SessionTemplate, text: string) =>
    template.instructions ? `${template.instructions.trim()}\n\n${text}` : text;

  // Deliver to the group's watch session, creating it if missing or gone.
  async function deliverToGroup(
    groupKey: string,
    title: string,
    text: string,
    description: string,
    metadata: Record<string, string>,
    forget: boolean,
  ): Promise<string> {
    return serial(async () => {
      const s = state.load();
      let id = s.groups[groupKey]?.session;
      if (id && !(await opencode.sessionExists(id))) {
        log(`session ${id} for ${groupKey} is gone; creating a new one`);
        id = undefined;
      }
      if (!id && forget) {
        // A resolved group nobody is watching: nothing to follow up.
        log(`skipped resolved ${groupKey}: no watch session`);
        return "";
      }
      let first = text;
      if (!id) {
        id = await open(config.watch, title, { starship: "watch", group: clean(groupKey, 100) });
        first = withInstructions(config.watch, text);
      }
      await opencode.synthetic(id, first, description, metadata);
      if (forget) delete s.groups[groupKey];
      else s.groups[groupKey] = { session: id, updated: now().toISOString() };
      state.save(s);
      return id;
    });
  }

  async function deliverToBridge(text: string, description: string, metadata: Record<string, string>) {
    return serial(async () => {
      const s = state.load();
      let id = s.bridge;
      if (id && !(await opencode.sessionExists(id))) id = undefined;
      let first = text;
      if (!id) {
        id = await open(config.bridge, "bridge", { starship: "bridge" });
        s.bridge = id;
        state.save(s);
        first = withInstructions(config.bridge, text);
      }
      await opencode.synthetic(id, first, description, metadata);
      return id;
    });
  }

  async function json<T>(req: Request): Promise<T | Response> {
    try {
      return (await req.json()) as T;
    } catch {
      return new Response("expected JSON", { status: 400 });
    }
  }

  return async function handle(req: Request): Promise<Response> {
    const url = new URL(req.url);
    if (req.method === "GET" && url.pathname === "/healthz") return new Response("ok");
    if (req.method !== "POST") return new Response("method not allowed", { status: 405 });
    if (!authorised(req, deps.token)) return new Response("forbidden", { status: 403 });

    try {
      if (url.pathname === "/grafana") {
        const p = await json<GrafanaPayload>(req);
        if (p instanceof Response) return p;
        const alerts = Array.isArray(p.alerts) ? p.alerts : [];
        const groupKey = `grafana/${keyPart(p.groupKey ?? p.commonLabels?.alertname ?? "unknown")}`;
        const resolved = p.status === "resolved" && alerts.every((a) => a.status === "resolved");
        const id = await deliverToGroup(
          groupKey,
          clean(p.commonLabels?.alertname ?? "alert", 80),
          formatGrafana(p),
          `grafana ${clean(p.status, 20)}`,
          { source: "grafana", status: clean(p.status, 20) },
          resolved,
        );
        return Response.json({ session: id });
      }

      const ev = url.pathname.match(/^\/event\/([A-Za-z0-9_-]{1,40})$/);
      if (ev) {
        const source = ev[1];
        const e = await json<EventPayload>(req);
        if (e instanceof Response) return e;
        if (!e.text && !e.title) return new Response("text or title required", { status: 400 });
        const key = keyPart(e.key ?? e.title ?? "event");
        const id = await deliverToGroup(
          `${source}/${key}`,
          `${source}: ${clean(e.title ?? key, 80)}`,
          formatEvent(source, e),
          `${source} event`,
          { source, severity: clean(e.severity ?? "info", 20) },
          false,
        );
        return Response.json({ session: id });
      }

      if (url.pathname === "/escalate") {
        const e = await json<EscalationPayload>(req);
        if (e instanceof Response) return e;
        if (!e.summary) return new Response("summary required", { status: 400 });
        const id = await deliverToBridge(formatEscalation(e), "escalation", {
          source: "escalation",
          severity: clean(e.severity ?? "warning", 20),
        });
        return Response.json({ session: id });
      }

      return new Response("not found", { status: 404 });
    } catch (err) {
      log(`delivery failed: ${(err as Error).message}`);
      // 502 makes Grafana retry and record the failure.
      return new Response("delivery to OpenCode failed", { status: 502 });
    }
  };
}
