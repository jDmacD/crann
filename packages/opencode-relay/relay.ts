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
// - POST /mcp           The bridge MCP server (streamable HTTP, stateless,
//                       JSON responses): `escalate`, `notify_admiral`, and,
//                       with `incidents` configured, `list_open_incidents` and
//                       `log_incident` (an external command, e.g. a vault
//                       incident script).
// - GET  /healthz       Liveness, no auth.
//
// Every POST needs the bearer token. Event text is untrusted: it is cleaned
// (control and bidi characters, length) and delivered as synthetic input, not
// as the user's prompt.
import { timingSafeEqual } from "node:crypto";
import { readFileSync, writeFileSync, renameSync, mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";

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
  notify?: NotifyConfig | null;
  incidents?: IncidentsConfig | null;
  // Hours after its last activity before a relay-created session is archived.
  retention?: { watchHours: number; patrolHours: number } | null;
}

// An incident-log command (argv, no shell). The relay appends:
//   --open                                          list open incidents
//   --slug S --title T --status X --alert A --object O --summary M --body-file F
//   --update NAME [--status X] [--summary M] [--body-file F]
// and runs each write with --dry-run first.
export interface IncidentsConfig {
  command: string[];
  timeoutSeconds?: number;
}

// Push notifications through Home Assistant's REST API.
export interface NotifyConfig {
  url: string; // Home Assistant base URL
  tokenFile?: string | null;
  service: string; // notify service, e.g. mobile_app_fairphone_6
  timeZone: string;
  quietStart: string; // "HH:MM", local time; quiet hours may wrap midnight
  quietEnd: string;
  maxPerHour: number;
  openUrl?: string | null; // "Open" button target, e.g. the OpenCode web UI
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

export interface HeldNotification {
  title: string;
  message: string;
  severity: string;
  at: string;
}

export interface State {
  bridge?: string;
  groups: Record<string, { session: string; updated: string }>;
  held?: HeldNotification[];
}

export class StateStore {
  constructor(private path: string) {}

  load(): State {
    try {
      const s = JSON.parse(readFileSync(this.path, "utf8")) as State;
      return { bridge: s.bridge, groups: s.groups ?? {}, held: s.held ?? [] };
    } catch {
      return { groups: {}, held: [] };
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

export interface SessionInfo {
  id: string;
  metadata?: Record<string, string>;
  updated: number;
}

export interface Opencode {
  listSessions?(): Promise<SessionInfo[]>;
  archiveSession?(id: string): Promise<void>;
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
    async listSessions() {
      const out: SessionInfo[] = [];
      let cursor: string | undefined;
      for (let page = 0; page < 50; page++) {
        const r = await call("GET", `/api/session?archived=false&limit=200${cursor ? `&cursor=${encodeURIComponent(cursor)}` : ""}`);
        const items = Array.isArray(r?.data) ? r.data : (r?.data?.items ?? []);
        for (const x of items) out.push({ id: x.id, metadata: x.metadata ?? {}, updated: x.time?.updated ?? 0 });
        // The API's cursor is { previous, next }; next is absent on the last page.
        cursor = typeof r?.cursor === "string" ? r.cursor : (r?.cursor?.next ?? undefined);
        if (!cursor || !items.length) break;
      }
      return out;
    },
    // Archived sessions leave the default lists (and clients) but stay on
    // disk; PATCH archived=false restores one.
    async archiveSession(id) {
      await call("PATCH", `/api/session/${encodeURIComponent(id)}`, { archived: true });
    },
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

// ---------- notifications ----------

export interface Notification {
  title: string;
  message: string;
  severity: string;
}

export interface Notifier {
  send(n: Notification): Promise<void>;
}

export function haNotifier(cfg: NotifyConfig, token: string | null, fetchImpl: typeof fetch = fetch): Notifier {
  const base = cfg.url.replace(/\/+$/, "");
  return {
    async send(n) {
      const data: Record<string, unknown> = {
        tag: `starship-${Date.now()}`,
        group: "starship",
      };
      if (n.severity === "critical") {
        data.priority = "high";
        data.ttl = 0;
      }
      if (cfg.openUrl) data.actions = [{ action: "URI", title: "Open OpenCode", uri: cfg.openUrl }];
      const res = await fetchImpl(`${base}/api/services/notify/${encodeURIComponent(cfg.service)}`, {
        method: "POST",
        headers: {
          "content-type": "application/json",
          ...(token ? { authorization: `Bearer ${token}` } : {}),
        },
        body: JSON.stringify({ title: n.title, message: n.message, data }),
      });
      if (!res.ok) throw new Error(`Home Assistant notify: ${res.status} ${(await res.text()).slice(0, 200)}`);
    },
  };
}

const minutes = (hhmm: string) => {
  const [h, m] = hhmm.split(":").map(Number);
  return h * 60 + m;
};

export function localMinutes(d: Date, timeZone: string): number {
  const parts = new Intl.DateTimeFormat("en-GB", {
    timeZone,
    hour: "2-digit",
    minute: "2-digit",
    hourCycle: "h23",
  }).formatToParts(d);
  const get = (t: string) => Number(parts.find((p) => p.type === t)?.value ?? 0);
  return get("hour") * 60 + get("minute");
}

export function isQuiet(d: Date, cfg: Pick<NotifyConfig, "timeZone" | "quietStart" | "quietEnd">): boolean {
  const m = localMinutes(d, cfg.timeZone);
  const start = minutes(cfg.quietStart);
  const end = minutes(cfg.quietEnd);
  if (start === end) return false;
  return start < end ? m >= start && m < end : m >= start || m < end;
}

// ---------- relay ----------

export interface CommandResult {
  code: number;
  stdout: string;
  stderr: string;
}
export type Runner = (argv: string[], timeoutMs: number) => Promise<CommandResult>;

export const runCommand: Runner = async (argv, timeoutMs) => {
  const proc = Bun.spawn(argv, { stdout: "pipe", stderr: "pipe", stdin: "ignore" });
  const timer = setTimeout(() => proc.kill(), timeoutMs);
  const [stdout, stderr, code] = await Promise.all([
    new Response(proc.stdout).text(),
    new Response(proc.stderr).text(),
    proc.exited,
  ]);
  clearTimeout(timer);
  return { code, stdout, stderr };
};

export interface RelayDeps {
  config: Config;
  opencode: Opencode;
  state: StateStore;
  token: Buffer | null;
  notifier?: Notifier | null;
  runner?: Runner;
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

  // The session ID lets a watch name itself when it escalates.
  const withInstructions = (template: SessionTemplate, id: string, text: string) =>
    template.instructions
      ? `${template.instructions.trim()}\n\nThis session's ID is ${id}; pass it as \`session\` when you escalate.\n\n${text}`
      : text;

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
        first = withInstructions(config.watch, id, text);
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
        first = withInstructions(config.bridge, id, text);
      }
      await opencode.synthetic(id, first, description, metadata);
      return id;
    });
  }

  // ----- notifications to the Admiral -----

  const sent: number[] = [];
  const recent = () => {
    const hour = now().getTime() - 3600_000;
    while (sent.length && sent[0] < hour) sent.shift();
    return sent.length;
  };

  async function notifyAdmiral(n: Notification): Promise<string> {
    const cfg = config.notify;
    if (!cfg || !deps.notifier) throw new Error("notifications are not configured");
    const critical = n.severity === "critical";
    const hold = (why: string) =>
      serial(async () => {
        const s = state.load();
        s.held = [...(s.held ?? []), { ...n, at: now().toISOString() }].slice(-50);
        state.save(s);
        log(`held notification (${why}): ${n.title}`);
        return `held (${why}); it will be sent in a digest`;
      });
    if (!critical && isQuiet(now(), cfg)) return hold(`quiet hours until ${cfg.quietEnd} ${cfg.timeZone}`);
    if (!critical && recent() >= cfg.maxPerHour) return hold(`more than ${cfg.maxPerHour} an hour`);
    await deps.notifier.send(n);
    sent.push(now().getTime());
    log(`sent notification: ${n.title}`);
    return "sent";
  }

  // Sends held notifications as one digest once quiet hours end.
  async function flushHeld(): Promise<boolean> {
    const cfg = config.notify;
    if (!cfg || !deps.notifier || isQuiet(now(), cfg) || recent() >= cfg.maxPerHour) return false;
    return serial(async () => {
      const s = state.load();
      const held = s.held ?? [];
      if (!held.length) return false;
      const lines = held.map((h) => `• ${h.title}: ${clean(h.message, 160)}`);
      await deps.notifier!.send({
        title: `Bridge: ${held.length} held notification${held.length === 1 ? "" : "s"}`,
        message: lines.join("\n").slice(0, 3000),
        severity: held.some((h) => h.severity === "warning") ? "warning" : "info",
      });
      sent.push(now().getTime());
      s.held = [];
      state.save(s);
      log(`sent digest of ${held.length} held notifications`);
      return true;
    });
  }

  // ----- bridge MCP server (streamable HTTP, stateless, JSON responses) -----

  const severities = ["info", "warning", "critical"];
  const tools = [
    {
      name: "escalate",
      description:
        "Escalate a problem to the bridge (the Captain's session) when it needs a fix, affects several systems, has no runbook, or the evidence contradicts the runbook (tier 2). Include the evidence you gathered; the Captain reads it as untrusted evidence.",
      inputSchema: {
        type: "object",
        properties: {
          summary: { type: "string", description: "One line: what is wrong and where." },
          evidence: { type: "string", description: "Queries, objects, timestamps (UTC) and findings." },
          severity: { type: "string", enum: severities, default: "warning" },
          alert: { type: "string", description: "The alert or event this is about, e.g. its alertname." },
          session: { type: "string", description: "Your own session ID (given in your instructions), so the Captain can read your session." },
        },
        required: ["summary"],
        additionalProperties: false,
      },
    },
    {
      name: "notify_admiral",
      description:
        "Push a notification to the Admiral's phone. Use for findings that need a decision, with one to three remediation options. Quiet hours and a rate limit apply: outside them the notification is held and sent as a digest, except severity critical.",
      inputSchema: {
        type: "object",
        properties: {
          title: { type: "string", description: "Short title, shown in bold." },
          message: { type: "string", description: "What happened and what you recommend." },
          severity: { type: "string", enum: severities, default: "info" },
          options: {
            type: "array",
            items: { type: "string" },
            maxItems: 3,
            description: "Remediation options, each one line (change, risk, rollback).",
          },
        },
        required: ["title", "message"],
        additionalProperties: false,
      },
    },
  ];

  const statuses = ["open", "resolved", "false-alarm"];
  if (config.incidents) {
    tools.push(
      {
        name: "list_open_incidents",
        description:
          "List open incidents in the vault (name, alert, object per line). Open incidents are the memory of what is under investigation across sessions.",
        inputSchema: { type: "object", properties: {}, additionalProperties: false },
      } as any,
      {
        name: "log_incident",
        description:
          "Create or update an incident note in the vault. Create: slug, title, status, alert, object, summary and body (Timeline, Evidence, Cause, Next steps sections in Markdown; no secrets or log dumps). Update: update (the note name, e.g. 2026-12-22-cilium-stuck) plus status, summary and/or body to append. Use the same object form every time (Gatus endpoint_key, <namespace>/<cluster>, the ArgoCD app name). Close an incident only after re-checking it is fixed.",
        inputSchema: {
          type: "object",
          properties: {
            update: { type: "string", description: "Existing note name to update instead of creating one." },
            slug: { type: "string", description: "lowercase-hyphenated, for a new note" },
            title: { type: "string" },
            status: { type: "string", enum: statuses },
            alert: { type: "string" },
            object: { type: "string" },
            summary: { type: "string", description: "One line: cause and outcome." },
            body: { type: "string", description: "Markdown body (new note) or a note to append (update)." },
          },
          additionalProperties: false,
        },
      } as any,
    );
  }

  const severity = (v: unknown, dflt: string) => (severities.includes(String(v)) ? String(v) : dflt);
  const runner = deps.runner ?? runCommand;

  async function incidents(extra: string[]): Promise<string> {
    const cfg = config.incidents!;
    const r = await runner([...cfg.command, ...extra], (cfg.timeoutSeconds ?? 180) * 1000);
    const out = `${r.stdout}${r.stderr ? `\n${r.stderr}` : ""}`.trim().slice(-3000);
    if (r.code !== 0) throw new Error(`incident command exited ${r.code}: ${out}`);
    return out;
  }

  async function logIncident(args: Record<string, unknown>): Promise<string> {
    const str = (k: string, max = 300) => (typeof args[k] === "string" && args[k] ? clean(args[k], max) : undefined);
    const status = args.status === undefined ? undefined : statuses.includes(String(args.status)) ? String(args.status) : null;
    if (status === null) throw new Error(`status must be one of ${statuses.join(", ")}`);
    const argv: string[] = [];
    const update = str("update", 100);
    if (update) {
      if (!/^\d{4}-\d{2}-\d{2}-[a-z0-9-]{1,80}$/.test(update)) throw new Error("update must be a note name like 2026-12-22-some-slug");
      argv.push("--update", update);
      if (status) argv.push("--status", status);
      if (str("summary")) argv.push("--summary", str("summary")!);
      if (!status && !str("summary") && !args.body) throw new Error("an update needs status, summary or body");
    } else {
      // The incident script prefixes the date itself; a slug that starts with
      // one would name the note <date>-<date>-<slug>.
      const slug = str("slug", 80)?.replace(/^(\d{4}-\d{2}-\d{2}-)+/, "");
      if (!slug || !/^[a-z0-9][a-z0-9-]{0,79}$/.test(slug)) throw new Error("slug must be lowercase-hyphenated");
      for (const k of ["title", "alert", "object", "summary"]) if (!str(k)) throw new Error(`${k} is required for a new incident`);
      if (!status) throw new Error("status is required for a new incident");
      if (!args.body) throw new Error("body is required for a new incident");
      argv.push("--slug", slug, "--title", str("title", 120)!, "--status", status, "--alert", str("alert", 200)!,
        "--object", str("object", 200)!, "--summary", str("summary")!);
    }
    const dir = args.body ? mkdtempSync(join(tmpdir(), "relay-incident-")) : null;
    try {
      if (dir) {
        const file = join(dir, "body.md");
        writeFileSync(file, cleanBlock(args.body, 8000) + "\n", { mode: 0o600 });
        argv.push("--body-file", file);
      }
      await incidents([...argv, "--dry-run"]);
      return await incidents(argv);
    } finally {
      if (dir) rmSync(dir, { recursive: true, force: true });
    }
  }

  async function callTool(name: string, args: Record<string, unknown>): Promise<string> {
    if (name === "escalate") {
      if (!args.summary) throw new Error("summary is required");
      const summary = args.alert ? `[${clean(args.alert, 80)}] ${args.summary}` : String(args.summary);
      const sev = severity(args.severity, "warning");
      const id = await deliverToBridge(
        formatEscalation({
          summary,
          evidence: args.evidence as string | undefined,
          severity: sev,
          session: typeof args.session === "string" && /^ses_[A-Za-z0-9]{1,60}$/.test(args.session) ? args.session : undefined,
        }),
        "escalation",
        { source: "escalation", severity: sev },
      );
      return `Escalated to the bridge session (${id}).`;
    }
    if (name === "notify_admiral") {
      if (!args.title || !args.message) throw new Error("title and message are required");
      const options = Array.isArray(args.options) ? args.options.slice(0, 3).map((o) => clean(o, 200)) : [];
      const message =
        cleanBlock(args.message, 1500) + (options.length ? `\n\nOptions:\n${options.map((o, i) => `${i + 1}. ${o}`).join("\n")}` : "");
      return `Notification ${await notifyAdmiral({ title: clean(args.title, 120), message, severity: severity(args.severity, "info") })}.`;
    }
    if (config.incidents && name === "list_open_incidents") return (await incidents(["--open"])) || "No open incidents.";
    if (config.incidents && name === "log_incident") return logIncident(args);
    throw new Error(`unknown tool ${name}`);
  }

  async function rpc(msg: any): Promise<object | null> {
    const id = msg?.id;
    const isRequest = id !== undefined && id !== null;
    const reply = (result: object) => ({ jsonrpc: "2.0", id, result });
    const fail = (code: number, message: string) => ({ jsonrpc: "2.0", id: id ?? null, error: { code, message } });
    if (!msg || msg.jsonrpc !== "2.0" || typeof msg.method !== "string") return fail(-32600, "invalid request");
    if (!isRequest) return null; // notifications, e.g. notifications/initialized
    switch (msg.method) {
      case "initialize":
        return reply({
          // Stateless and tools-only, so accept the client's revision.
          protocolVersion: String(msg.params?.protocolVersion ?? "2025-06-18"),
          capabilities: { tools: {} },
          serverInfo: { name: "bridge", version: "0.2.0" },
          instructions:
            "The starship bridge. Watch officers escalate tier-2 problems with `escalate`; the Captain pushes decisions to the Admiral with `notify_admiral`.",
        });
      case "ping":
        return reply({});
      case "tools/list":
        return reply({ tools });
      case "tools/call": {
        const name = String(msg.params?.name ?? "");
        try {
          const text = await callTool(name, (msg.params?.arguments ?? {}) as Record<string, unknown>);
          return reply({ content: [{ type: "text", text }] });
        } catch (err) {
          log(`tool ${name} failed: ${(err as Error).message}`);
          return reply({ content: [{ type: "text", text: `error: ${(err as Error).message}` }], isError: true });
        }
      }
      default:
        return fail(-32601, `method not found: ${msg.method}`);
    }
  }

  async function handleMcp(req: Request): Promise<Response> {
    let body: any;
    try {
      body = await req.json();
    } catch {
      return Response.json({ jsonrpc: "2.0", id: null, error: { code: -32700, message: "parse error" } }, { status: 400 });
    }
    const results = (await Promise.all((Array.isArray(body) ? body : [body]).map(rpc))).filter((r) => r !== null);
    if (!results.length) return new Response(null, { status: 202 });
    return Response.json(Array.isArray(body) ? results : results[0]);
  }

  async function json<T>(req: Request): Promise<T | Response> {
    try {
      return (await req.json()) as T;
    } catch {
      return new Response("expected JSON", { status: 400 });
    }
  }

  // Archives watch and patrol sessions idle past their retention (never the
  // bridge), and forgets their groups. Archived sessions stay restorable
  // for debugging.
  async function cull(): Promise<number> {
    const r = config.retention;
    if (!r || !opencode.listSessions || !opencode.archiveSession) return 0;
    return serial(async () => {
      const t = now().getTime();
      let n = 0;
      for (const x of await opencode.listSessions!()) {
        if (x.metadata?.starship !== "watch") continue;
        const patrol = (x.metadata.group ?? "").startsWith("patrol/");
        const hours = patrol ? r.patrolHours : r.watchHours;
        if (t - x.updated < hours * 3600_000) continue;
        await opencode.archiveSession!(x.id);
        n++;
      }
      if (n) {
        const s = state.load();
        const live = new Set((await opencode.listSessions!()).map((x) => x.id));
        for (const [k, v] of Object.entries(s.groups)) if (!live.has(v.session)) delete s.groups[k];
        state.save(s);
        log(`archived ${n} idle session(s)`);
      }
      return n;
    });
  }

  async function handle(req: Request): Promise<Response> {
    const url = new URL(req.url);
    if (req.method === "GET" && url.pathname === "/healthz") return new Response("ok");
    if (req.method !== "POST") return new Response("method not allowed", { status: 405 });
    if (!authorised(req, deps.token)) return new Response("forbidden", { status: 403 });
    if (url.pathname === "/mcp") return handleMcp(req);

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
  }

  return Object.assign(handle, { flushHeld, notifyAdmiral, cull });
}
