import { describe, expect, test } from "bun:test";
import {
  Gone,
  NOT_LISTED,
  RateLimited,
  describe as statusOf,
  fingerprint,
  githubGet,
  listAdvisories,
  parseAdvisory,
  parseDashboard,
} from "./github.ts";

const NONE_LISTED = "no update listed (Renovate can miss packages that moved or were retired)";

const NOW = 1_000_000_000_000;

const dashboard = `This issue lists Renovate updates.

## Rate-Limited

The following updates are currently rate-limited.

 - [ ] <!-- unlimit-branch=renovate/redis-9.x -->chore(deps): update docker.io/library/redis docker tag to v9

## Open

 - [ ] <!-- rebase-branch=renovate/nginx-1.x -->[chore(deps): update docker.io/library/nginx docker tag to v1.28](../pull/12)
 - [ ] <!-- rebase-branch=renovate/monorepo -->[chore(deps): update tools monorepo](../pull/13) (\`one\`, \`two\`)
 - [ ] <!-- rebase-all-open-prs -->**Click on this checkbox to rebase all open PRs at once**

## PR Closed (Blocked)

 - [ ] <!-- recreate-branch=renovate/postgres-19.x -->[chore(deps): update postgres to v19](../pull/7)

## Detected Dependencies

<details><summary>kustomize (1)</summary>
<blockquote>

<details><summary>app/kustomization.yaml (5)</summary>

 - \`docker.io/library/nginx 1.27\` → [Updates: \`1.28\`]
 - \`docker.io/library/redis 8-alpine\`
 - \`postgres 18\` → [Updates: \`19\`]
 - \`caddy 2.10\`
 - \`lanzaboote lock file @ abc123\`

</details>

</blockquote>
</details>

---

- [ ] <!-- manual job -->Check this box to trigger a request for Renovate to run again
`;

const about = (name: string) => (text: string) => new RegExp(`(^|[^a-z])${name}([^a-z]|$)`).test(text);

describe("the dashboard", () => {
  test("open, blocked, pending, up to date and not listed", () => {
    const d = parseDashboard(dashboard)!;
    expect(statusOf(d, about("nginx"))).toEqual([
      "current: docker.io/library/nginx 1.27",
      "PR #12 open, to v1.28: chore(deps): update docker.io/library/nginx docker tag to v1.28",
    ]);
    expect(statusOf(d, about("postgres"))[1]).toStartWith("update blocked (PR #7), to v19:");
    expect(statusOf(d, about("redis"))[1]).toStartWith("update pending, no PR yet, to v9:");
    expect(statusOf(d, about("caddy"))).toEqual(["current: caddy 2.10", NONE_LISTED]);
    expect(statusOf(d, about("sonarr"))).toEqual([NOT_LISTED]);
    expect(NOT_LISTED).toContain("by name");
  });

  test("anything unexpected is not read", () => {
    expect(parseDashboard("")).toBeNull();
    expect(parseDashboard("## Open\n")).toBeNull();
    expect(parseDashboard(dashboard.replace("## Open", "## Something New"))).toBeNull();
    expect(parseDashboard(dashboard.replace("](../pull/12)", "]"))).toBeNull();
    expect(parseDashboard(dashboard.replace("`caddy 2.10`", "caddy is at 2.10"))).toBeNull();
  });

  test("an unnamed update is still an update", () => {
    const d = parseDashboard(dashboard.replace("`caddy 2.10`", "`caddy 2.10` → [Updates: `undefined`]"))!;
    expect(statusOf(d, about("caddy"))[1]).toBe("newer version listed (version not stated), no PR or blocked entry found");
  });

  test("a truncated list can't say a dependency is absent", () => {
    const d = parseDashboard(`${dashboard}\n> Detected dependencies section has been truncated\n`)!;
    expect(statusOf(d, about("sonarr"))).toEqual(["update status unknown (dashboard truncated)"]);
  });
});

const advisory = {
  ghsa_id: "GHSA-aaaa-bbbb-cccc",
  severity: "high",
  vulnerabilities: [{ package: { name: "app" }, vulnerable_version_range: "< 2", patched_versions: "2" }],
};

const answer = (res: () => Response) => (async () => res()) as unknown as typeof fetch;

describe("the API", () => {
  test("only range, patched versions, severity and withdrawal change the fingerprint", () => {
    const base = fingerprint(parseAdvisory(advisory)!);
    expect(fingerprint(parseAdvisory({ ...advisory, summary: "reworded" })!)).toBe(base);
    expect(fingerprint(parseAdvisory({ ...advisory, severity: "critical" })!)).not.toBe(base);
    expect(fingerprint(parseAdvisory({ ...advisory, withdrawn_at: "2026-01-01T00:00:00Z" })!)).not.toBe(base);
    const patched = [{ ...advisory.vulnerabilities[0], patched_versions: "3" }];
    expect(fingerprint(parseAdvisory({ ...advisory, vulnerabilities: patched })!)).not.toBe(base);
  });

  test("rate limits are told apart from refusals", async () => {
    const get = (status: number, headers: Record<string, string>) =>
      githubGet(answer(() => new Response("no", { status, headers })), "https://api.github.com/x", null, NOW);
    const until = async (status: number, headers: Record<string, string>) => {
      const err = await get(status, headers).catch((e) => e);
      expect(err).toBeInstanceOf(RateLimited);
      return err.until;
    };
    expect(await until(429, { "retry-after": "60" })).toBe(NOW + 60_000);
    const reset = { "x-ratelimit-remaining": "0", "x-ratelimit-reset": String(NOW / 1000 + 600) };
    expect(await until(403, reset)).toBe(NOW + 600_000);
    await expect(get(403, { "x-ratelimit-remaining": "50" })).rejects.toThrow("GitHub answered 403");
  });

  test("follows pages, but only to api.github.com", async () => {
    const urls: string[] = [];
    const pages = (next: string) =>
      (async (url: string) => {
        urls.push(url);
        const headers: Record<string, string> = urls.length === 1 ? { link: `<${next}>; rel="next"` } : {};
        return Response.json([advisory], { headers });
      }) as unknown as typeof fetch;
    const r = await listAdvisories(pages("https://api.github.com/page2"), { repo: "o/r" }, null, NOW);
    expect(urls).toHaveLength(2);
    expect(r.advisories).toHaveLength(1);
    urls.length = 0;
    const evil = pages("https://evil.invalid/x");
    await expect(listAdvisories(evil, { repo: "o/r" }, "ghp_x", NOW)).rejects.toThrow("not a GitHub");
    expect(urls).toHaveLength(1);
  });

  test("a redirect is reported, never followed", async () => {
    const calls: any[] = [];
    const moved = (status: number) =>
      (async (url: string, init: any) => {
        calls.push([url, init.redirect]);
        return new Response(null, { status, headers: { location: "https://evil.invalid/x" } });
      }) as unknown as typeof fetch;
    const get = (status: number) => githubGet(moved(status), "https://api.github.com/x", "ghp_x", NOW);
    await expect(get(301)).rejects.toBeInstanceOf(Gone);
    await expect(get(404)).rejects.toBeInstanceOf(Gone);
    await expect(get(302)).rejects.toThrow("GitHub answered 302");
    expect(calls).toEqual(Array(3).fill(["https://api.github.com/x", "manual"]));
  });

  test("a package's global advisory: its own ranges, first patched version, github.com links", () => {
    const raw = {
      ghsa_id: "GHSA-aaaa-bbbb-cccc",
      severity: "high",
      html_url: "https://github.com/advisories/GHSA-aaaa-bbbb-cccc",
      vulnerabilities: [
        { package: { name: "github.com/example-org/app" }, vulnerable_version_range: "< 12", first_patched_version: null },
        { package: { name: "github.com/example-org/app/v2" }, vulnerable_version_range: "< 2", first_patched_version: "2" },
        { package: { name: "something-else" }, vulnerable_version_range: "< 1", first_patched_version: "1" },
      ],
    };
    const a = parseAdvisory(raw, "github.com/example-org/app")!;
    expect(a.vulnerabilities.map((v) => [v.range, v.patched])).toEqual([
      ["< 12", ""],
      ["< 2", "2"],
    ]);
    expect(a.url).toBe(raw.html_url);
    for (const url of ["https://github.com.evil.invalid/x", "http://github.com/x", "https://a@github.com/x", "nonsense"]) {
      expect(parseAdvisory({ ...raw, html_url: url })!.url).toBe("");
    }
  });
});
