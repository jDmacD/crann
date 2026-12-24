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

// Moved (301) or not there (404): a name to fix in the configuration.
export class Gone extends Error {
  constructor(status: number) {
    super(`GitHub answered ${status}`);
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
      // Never followed, so the token goes nowhere else; the status says why.
      redirect: "manual",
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
  if (res.status === 301 || res.status === 404) throw new Gone(res.status);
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
  url: string; // the advisory's page, "" unless on github.com
}

// Where advisories are read from: a repository's own, or GitHub's reviewed
// database for a package.
export type AdvisorySource = { repo: string; package?: null } | { repo?: null; package: string };

const str = (v: unknown) => (typeof v === "string" ? v : "");

function githubPage(v: unknown): string {
  try {
    const u = new URL(str(v));
    return u.protocol === "https:" && u.host === "github.com" && !u.username && !u.password ? u.href : "";
  } catch {
    return "";
  }
}

// With `wanted`, only that package's ranges are kept (also under a major
// version suffix, "…/v2"), unless none carries the name.
export function parseAdvisory(v: any, wanted?: string): Advisory | null {
  if (!/^GHSA(-[0-9a-z]{4}){3}$/i.test(str(v?.ghsa_id))) return null;
  const severity = str(v.severity);
  const all: any[] = Array.isArray(v.vulnerabilities) ? v.vulnerabilities : [];
  const name = wanted?.toLowerCase();
  const own = name
    ? all.filter((x) => {
        const n = str(x?.package?.name).toLowerCase();
        return n === name || n.startsWith(`${name}/`);
      })
    : [];
  return {
    ghsa: v.ghsa_id,
    url: githubPage(v.html_url),
    cve: /^CVE-\d{4}-\d{4,7}$/.test(str(v.cve_id)) ? v.cve_id : null,
    severity: ["critical", "high", "medium", "low"].includes(severity) ? (severity as Advisory["severity"]) : "unknown",
    summary: str(v.summary),
    description: str(v.description),
    withdrawn: Boolean(v.withdrawn_at),
    vulnerabilities: (own.length ? own : all).map((x: any) => ({
      package: str(x?.package?.name),
      range: str(x?.vulnerable_version_range),
      // Repository advisories have the first, global ones the second.
      patched: str(x?.patched_versions) || str(x?.first_patched_version),
    })),
  };
}

// What makes a known advisory worth reporting again.
export function fingerprint(a: Advisory): string {
  const vulns = a.vulnerabilities.map((v) => JSON.stringify([v.package, v.range, v.patched])).sort();
  return createHash("sha256").update(JSON.stringify([a.severity, a.withdrawn, vulns])).digest("hex").slice(0, 16);
}

// Published advisories, newest first. All pages or an error.
export async function listAdvisories(
  fetchImpl: typeof fetch,
  source: AdvisorySource,
  token: string | null,
  now: number,
): Promise<{ advisories: Advisory[]; blockedUntil: number | null }> {
  let url: string | null = source.repo
    ? `${API}/repos/${source.repo}/security-advisories?state=published&sort=updated&direction=desc&per_page=100`
    : `${API}/advisories?affects=${encodeURIComponent(source.package!)}&per_page=100&sort=published&direction=desc`;
  const found = new Map<string, Advisory>();
  let blockedUntil: number | null = null;
  for (let page = 0; url && page < MAX_PAGES; page++) {
    const r: Page = await githubGet(fetchImpl, url, token, now);
    if (!Array.isArray(r.body)) throw new Error("GitHub: not a list of advisories");
    for (const raw of r.body) {
      const a = parseAdvisory(raw, source.package ?? undefined);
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

export const NOT_LISTED = "no dependency matched by name (it may be listed under another name)";

// What one dashboard says about one product. `matches` says whether a
// dependency name or an update's title is about it.
export function describe(dashboard: Dashboard, matches: (text: string) => boolean): string[] {
  const deps = dashboard.dependencies.filter((d) => matches(d.name));
  const names = deps.map((d) => new RegExp(`(?<![\\w./-])${literal(d.name)}(?![\\w./-])`));
  const related = dashboard.branches.filter((b) => matches(b.title) || names.some((n) => n.test(b.title)));
  if (!deps.length && !related.length) {
    return [dashboard.truncated ? "update status unknown (dashboard truncated)" : NOT_LISTED];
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
        : "no update listed (Renovate can miss packages that moved or were retired)",
    );
  }
  if (dashboard.truncated) out.push("dashboard truncated: there may be more");
  return out;
}
