// The two things security-news reads from GitHub: repository security
// advisories, and Renovate's "Dependency Dashboard" issues. Both are parsed
// here; cleaning and rendering are news.ts's job.
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";

// Not configurable: a token is only ever sent here.
export const API = "https://api.github.com";
const MAX_PAGES = 10;

export class RateLimited extends Error {
  constructor(public until: number) {
    super("GitHub rate limit reached");
  }
}

export function githubToken(path: string): string {
  const t = readFileSync(path, "utf8").trim();
  // Anything else could end up quoted in a header error.
  if (!/^[A-Za-z0-9_]+$/.test(t)) throw new Error(`${path} does not hold a GitHub token`);
  return t;
}

export interface Page {
  body: unknown;
  next: string | null;
  // Set when this answer used up the quota.
  blockedUntil: number | null;
}

export async function githubGet(fetchImpl: typeof fetch, url: string, token: string | null, now: number): Promise<Page> {
  if (!url.startsWith(`${API}/`)) throw new Error("not a GitHub API URL");
  let res: Response;
  try {
    res = await fetchImpl(url, {
      headers: {
        accept: "application/vnd.github+json",
        "x-github-api-version": "2022-11-28",
        "user-agent": "security-news",
        ...(token ? { authorization: `Bearer ${token}` } : {}),
      },
      redirect: "error",
      signal: AbortSignal.timeout(30_000),
    });
  } catch (err) {
    const msg = (err as Error).message;
    throw new Error(token ? msg.split(token).join("***") : msg);
  }
  const retry = Number(res.headers.get("retry-after") ?? NaN);
  const reset = Number(res.headers.get("x-ratelimit-reset") ?? NaN);
  const spent = res.headers.get("x-ratelimit-remaining") === "0";
  const until = retry >= 0 ? now + retry * 1000 : reset > 0 ? reset * 1000 : now + 3600_000;
  if (res.status === 429 || (res.status === 403 && (spent || retry >= 0))) throw new RateLimited(until);
  // Status only: a response body could echo the request.
  if (!res.ok) throw new Error(`GitHub answered ${res.status}`);
  const next = /<([^<>]+)>;\s*rel="next"/.exec(res.headers.get("link") ?? "")?.[1] ?? null;
  return { body: await res.json(), next, blockedUntil: spent ? until : null };
}

// ---------- advisories ----------

export interface Vulnerability {
  package: string;
  range: string;
  patched: string;
}

export interface Advisory {
  ghsa: string;
  cve: string | null;
  severity: "critical" | "high" | "medium" | "low" | "unknown";
  summary: string;
  description: string;
  withdrawn: boolean;
  vulnerabilities: Vulnerability[];
}

const str = (v: unknown) => (typeof v === "string" ? v : "");

export function parseAdvisory(v: any): Advisory | null {
  if (!/^GHSA(-[0-9a-z]{4}){3}$/i.test(str(v?.ghsa_id))) return null;
  const severity = str(v.severity);
  return {
    ghsa: v.ghsa_id,
    cve: /^CVE-\d{4}-\d{4,7}$/.test(str(v.cve_id)) ? v.cve_id : null,
    severity: ["critical", "high", "medium", "low"].includes(severity) ? (severity as Advisory["severity"]) : "unknown",
    summary: str(v.summary),
    description: str(v.description),
    withdrawn: Boolean(v.withdrawn_at),
    vulnerabilities: (Array.isArray(v.vulnerabilities) ? v.vulnerabilities : []).map((x: any) => ({
      package: str(x?.package?.name),
      range: str(x?.vulnerable_version_range),
      patched: str(x?.patched_versions),
    })),
  };
}

// What makes a known advisory worth reporting again.
export function fingerprint(a: Advisory): string {
  const vulns = a.vulnerabilities.map((v) => JSON.stringify([v.package, v.range, v.patched])).sort();
  return createHash("sha256").update(JSON.stringify([a.severity, a.withdrawn, vulns])).digest("hex").slice(0, 16);
}

// Published advisories, most recently updated first. All pages or an error.
export async function listAdvisories(
  fetchImpl: typeof fetch,
  repo: string,
  token: string | null,
  now: number,
): Promise<{ advisories: Advisory[]; blockedUntil: number | null }> {
  let url: string | null = `${API}/repos/${repo}/security-advisories?state=published&sort=updated&direction=desc&per_page=100`;
  const found = new Map<string, Advisory>();
  let blockedUntil: number | null = null;
  for (let page = 0; url && page < MAX_PAGES; page++) {
    const r: Page = await githubGet(fetchImpl, url, token, now);
    if (!Array.isArray(r.body)) throw new Error("GitHub: not a list of advisories");
    for (const raw of r.body) {
      const a = parseAdvisory(raw);
      if (a && !found.has(a.ghsa)) found.set(a.ghsa, a);
    }
    url = r.next;
    blockedUntil = r.blockedUntil;
  }
  return { advisories: [...found.values()], blockedUntil };
}

// ---------- Renovate's dashboard ----------

export interface Dependency {
  name: string;
  version: string;
  updates: string[];
}

export interface Branch {
  kind: "open" | "blocked" | "pending";
  title: string; // with the list of packages Renovate appends to groups
  pr: number | null;
}

export interface Dashboard {
  dependencies: Dependency[];
  branches: Branch[];
  truncated: boolean;
}

// Renovate's headings for lists of branches (dependency-dashboard.ts).
const SECTIONS = new Map<string, Branch["kind"]>([
  ["Open", "open"],
  ["PR Closed (Blocked)", "blocked"],
  ["PR Edited (Blocked)", "blocked"],
  ["Pending Approval", "pending"],
  ["Group Size Not Met", "pending"],
  ["Awaiting Schedule", "pending"],
  ["Rate-Limited", "pending"],
  ["Errored", "pending"],
  ["PR Creation Approval Required", "pending"],
  ["Pending Status Checks", "pending"],
  ["Pending Branch Automerge", "pending"],
  ["Other Branches", "pending"],
]);

// null for anything unexpected: a guess here could read as "no update".
export function parseDashboard(body: string): Dashboard | null {
  const dependencies: Dependency[] = [];
  const branches: Branch[] = [];
  let section = "";
  let detected = false;
  for (const raw of body.split(/\r?\n/)) {
    const line = raw.trim();
    if (line.startsWith("## ")) {
      section = line.slice(3).trim();
      detected ||= section === "Detected Dependencies";
      continue;
    }
    if (line.startsWith("- [")) {
      if (!line.includes("-branch=")) continue; // "all of these" boxes
      const box = /^- \[[ x]\] <!-- [a-zA-Z]+-branch=\S+ -->(.+)$/.exec(line);
      const kind = SECTIONS.get(section);
      if (!box || !kind) return null;
      const link = /^\[(.*)\]\(\.\.\/pull\/(\d+)\)(.*)$/.exec(box[1]);
      if (!link && kind === "open") return null;
      branches.push({ kind, title: link ? `${link[1]}${link[3]}` : box[1], pr: link ? Number(link[2]) : null });
      continue;
    }
    if (section === "Detected Dependencies" && line.startsWith("- ")) {
      const dep = /^- `([^` ]+) ([^`]+)`(?: → \[Updates: (`[^`]*`(?:, `[^`]*`)*)\])?$/.exec(line);
      if (!dep) return null;
      // Renovate writes "undefined" for some digest pins: an update all the same.
      const updates = [...(dep[3] ?? "").matchAll(/`([^`]*)`/g)].map((m) =>
        m[1] === "undefined" ? "version not stated" : m[1],
      );
      dependencies.push({ name: dep[1], version: dep[2], updates });
    }
  }
  if (!detected || !dependencies.length) return null;
  return { dependencies, branches, truncated: body.includes("Detected dependencies section has been truncated") };
}

const AUTHOR = "renovate[bot]";
const TITLE = "Dependency Dashboard";

// Needs a token with Issues: read on the repository, nothing more.
export async function readDashboard(
  fetchImpl: typeof fetch,
  repo: string,
  token: string,
  now: number,
): Promise<Dashboard> {
  const query = `state=open&creator=${encodeURIComponent(AUTHOR)}&sort=created&direction=asc&per_page=100`;
  const { body } = await githubGet(fetchImpl, `${API}/repos/${repo}/issues?${query}`, token, now);
  if (!Array.isArray(body)) throw new Error("GitHub: not a list of issues");
  const issue = body.find((i: any) => i?.title === TITLE && i.user?.login === AUTHOR && !i.pull_request);
  if (!issue) throw new Error("no Dependency Dashboard issue");
  const dashboard = parseDashboard(str(issue.body));
  if (!dashboard) throw new Error("the Dependency Dashboard is not in a known format");
  return dashboard;
}

const literal = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

const cap = <T>(list: T[], n: number, show: (x: T) => string) =>
  list.slice(0, n).map(show).concat(list.length > n ? [`(${list.length - n} more)`] : []);

// What one dashboard says about one product. `matches` says whether a
// dependency name or an update's title is about it.
export function describe(dashboard: Dashboard, matches: (text: string) => boolean): string[] {
  const deps = dashboard.dependencies.filter((d) => matches(d.name));
  const names = deps.map((d) => new RegExp(`(?<![\\w./-])${literal(d.name)}(?![\\w./-])`));
  const related = dashboard.branches.filter((b) => matches(b.title) || names.some((n) => n.test(b.title)));
  if (!deps.length && !related.length) {
    return [dashboard.truncated ? "update status unknown (dashboard truncated)" : "not listed"];
  }
  const current = [...new Set(deps.map((d) => `${d.name} ${d.version}`))];
  const out = [`current: ${current.length ? cap(current, 6, (s) => s).join("; ") : "not found"}`];
  out.push(
    ...cap(related, 6, (b) => {
      const to = / to ([\w.+-]*\d[\w.+-]*)/.exec(b.title)?.[1];
      const state =
        b.kind === "open"
          ? `PR #${b.pr} open`
          : b.kind === "blocked"
            ? `update blocked${b.pr ? ` (PR #${b.pr})` : ""}`
            : "update pending, no PR yet";
      return `${state}${to ? `, to ${to}` : ""}: ${b.title}`;
    }),
  );
  if (!related.length) {
    const listed = [...new Set(deps.flatMap((d) => d.updates))];
    out.push(
      listed.length
        ? `newer version listed (${cap(listed, 6, (s) => s).join(", ")}), no PR or blocked entry found`
        : "no update listed",
    );
  }
  if (dashboard.truncated) out.push("dashboard truncated: there may be more");
  return out;
}
