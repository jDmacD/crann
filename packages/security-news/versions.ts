// Is the running version of an advisory's product outside every vulnerable
// range? Every doubt counts as "can't say", which leaves the advisory a match.
// Only GitHub's structured fields and the running images' tags are read.
import type { AdvisorySource, Vulnerability } from "./github.ts";

type Version = number[];

// Three or four numbers: "1.27" or "7" move under one's feet. Only suffixes
// naming a base image, never "-rc.1" or the like.
const TAG =
  /^(?:distroless-)?v?(\d+(?:\.\d+){2,3})(?:-(?:alpine|debian|ubuntu|distroless|slim|bookworm|bullseye|trixie)[\d.]*)?$/i;

const reference = (image: string) => {
  const ref = image.split("@")[0];
  const [name, tag = ""] = ref.slice(ref.lastIndexOf("/") + 1).split(":");
  return { name: name.toLowerCase(), tag };
};

export function tagVersion(tag: string): Version | null {
  return TAG.exec(tag)?.[1].split(".").map(Number) ?? null;
}

function compare(a: Version, b: Version): number {
  for (let i = 0; i < Math.max(a.length, b.length); i++) {
    const d = (a[i] ?? 0) - (b[i] ?? 0);
    if (d) return Math.sign(d);
  }
  return 0;
}

interface Bound {
  op: string;
  version: Version;
}

const BOUND = /(>=|<=|<|>|=)\s*v?(\d+(?:\.\d+){0,3})/g;
const RANGE = /^\s*(?:(?:>=|<=|<|>|=)\s*v?\d+(?:\.\d+){0,3}(?:\s*,\s*|\s+|$))+$/;

// One interval: at most one lower and one upper bound, or one exact version.
// "< 1.35.1, < 1.34.5" lists branches, which reading as "and" would get wrong.
export function parseRange(range: string): Bound[] | null {
  if (!RANGE.test(range)) return null;
  const bounds = [...range.matchAll(BOUND)].map((m) => ({ op: m[1], version: m[2].split(".").map(Number) }));
  const lower = bounds.filter((b) => b.op.startsWith(">"));
  const upper = bounds.filter((b) => b.op.startsWith("<"));
  if (bounds.some((b) => b.op === "=")) return bounds.length === 1 ? bounds : null;
  if (lower.length > 1 || upper.length > 1) return null;
  if (lower[0] && upper[0] && compare(lower[0].version, upper[0].version) > 0) return null;
  return bounds;
}

function within(v: Version, { op, version }: Bound): boolean {
  // "<= 2.3" may well mean every 2.3.x.
  if ((op === "<=" || op === "=") && compare(v.slice(0, version.length), version) === 0) return true;
  const c = compare(v, version);
  return op === ">=" ? c >= 0 : op === ">" ? c > 0 : op === "<=" ? c <= 0 : op === "<" ? c < 0 : c === 0;
}

// "github.com/o/argo-cd/v3" → "argocd", "miniflux.app/v2" → "miniflux"
const bare = (name: string) =>
  name
    .toLowerCase()
    .replace(/\/v\d+$/, "")
    .replace(/^.*\//, "")
    .replace(/\.(app|io|com|org|dev|net)$/, "")
    .replace(/[^a-z0-9]/g, "");

// The running "name tag" pairs if all of them are outside all the ranges,
// else null. Images that only carry the product in their name
// ("cilium-envoy" for envoy) count too.
export function fixedIn(
  source: AdvisorySource,
  product: string,
  vulnerabilities: Vulnerability[],
  images: string[],
): string[] | null {
  const wanted = product.toLowerCase();
  const running = images.map(reference).filter((r) => r.name === wanted || r.name.split("-").includes(wanted));
  if (!running.length || !vulnerabilities.length) return null;
  const names = new Set([product, source.repo?.split("/")[1] ?? "", source.package ?? ""].map(bare));
  names.delete("");
  for (const v of vulnerabilities) {
    // Another package has versions of its own, which say nothing here.
    if (v.package ? !names.has(bare(v.package)) : !source.repo) return null;
    const bounds = parseRange(v.range);
    if (!bounds) return null;
    const patched = (v.patched.match(/\d+(?:\.\d+){1,3}/g) ?? []).map((p) => p.split(".").map(Number));
    for (const r of running) {
      const version = tagVersion(r.tag);
      if (!version || bounds.every((b) => within(version, b))) return null;
      // A fix on the same release line that is newer than what runs.
      if (patched.some((p) => p[0] === version[0] && p[1] === version[1] && compare(p, version) > 0)) return null;
    }
  }
  return [...new Set(running.map((r) => `${r.name} ${r.tag}`))].sort();
}
