import { describe, expect, test } from "bun:test";
import { fixedIn, parseRange, tagVersion } from "./versions.ts";

const source = { repo: "miniflux/v2" };
const vuln = (range: string, patched = "2.3.6", pkg = "miniflux.app/v2") => ({ package: pkg, range, patched });
const image = (tag: string) => `docker.io/miniflux/miniflux${tag}`;
const fixed = (tags: string[], ...vulns: ReturnType<typeof vuln>[]) =>
  fixedIn(source, "miniflux", vulns, tags.map(image));

describe("the running version against an advisory", () => {
  const range = vuln(">= 2.2.14, < 2.3.6");

  test("outside every range", () => {
    expect(fixed([":2.3.7"], range)).toEqual(["miniflux 2.3.7"]);
    expect(fixed([":v2.3.6@sha256:abc"], range)).toEqual(["miniflux v2.3.6"]);
    expect(fixed([":2.3.7"], range, vuln("< 2.3.4", "2.3.4"))).not.toBeNull();
  });

  test("affected, or in doubt", () => {
    const cases: [string[], ReturnType<typeof vuln>[]][] = [
      [[":2.3.5"], [range]], // affected
      [[":2.3.7", ":2.3.5"], [range]], // one of two is
      [[":2.3.7"], [range, vuln("<= 2.3.7", "")]], // one range of two has it
      [[":2.3.7"], [vuln("<= 2.3", "")]], // all of 2.3?
      [[":2.3.7"], [vuln("< 2.3.6", "2.3.8")]], // a newer fix on this line
      [[":latest"], [range]],
      [[":2.3"], [range]],
      [[""], [range]],
      [[":2.3.7-rc.1"], [range]],
      [[":2.3.7"], [vuln("")]],
      [[":2.3.7"], [vuln("all versions")]],
      [[":2.3.7"], [vuln("< 2.3.6, < 2.2.1")]],
      [[":2.3.7"], [vuln("2.3.5")]],
      [[":2.3.7"], [vuln("< 2.3.6", "2.3.6", "some-chart")]],
      [[":2.3.7"], []],
      [[], [range]],
    ];
    for (const [tags, vulns] of cases) expect([tags, vulns, fixed(tags, ...vulns)]).toEqual([tags, vulns, null]);
  });

  test("an image that carries the product's name counts too", () => {
    const images = ["envoyproxy/envoy:distroless-v1.38.0", "quay.io/cilium/cilium-envoy:v1.35.9-1767794330-abc"];
    const of = (list: string[]) =>
      fixedIn({ repo: "envoyproxy/envoy" }, "envoy", [vuln("< 1.37.1", "1.37.1", "")], list);
    expect(of(images.slice(0, 1))).toEqual(["envoy distroless-v1.38.0"]);
    expect(of(images)).toBeNull();
  });

  test("a distribution build tag is never fixed", () => {
    expect(tagVersion("12.4ubu2604-ls65")).toBeNull();
    expect(fixed([":12.4ubu2604-ls65"], vuln("< 2.0.0", "2.0.0"))).toBeNull();
  });

  // GHSA-4ghv-53cq-7wp3: the range stops short of the patched version.
  test("a patched version newer than the range's end wins", () => {
    const core = (tag: string) =>
      fixedIn(
        { repo: "home-assistant/core" },
        "home-assistant",
        [{ package: "", range: "< 2026.2.2", patched: "2026.2.3" }],
        [`ghcr.io/home-assistant/home-assistant:${tag}`],
      );
    expect(core("2026.2.2")).toBeNull();
    expect(core("2026.2.3")).toEqual(["home-assistant 2026.2.3"]);
  });

  test("ranges and tags", () => {
    expect(parseRange(">= 1.0.0, < 1.2")).toHaveLength(2);
    expect(parseRange("<=v2.14.3")).toHaveLength(1);
    expect(parseRange(">= 2.0, < 1.5")).toBeNull();
    expect(parseRange("< 2.x")).toBeNull();
    expect(parseRange("< 1.2.3 and >= 1.0")).toBeNull();
    expect(tagVersion("1.27-alpine")).toBeNull();
    expect(tagVersion("12.3.1-ubuntu")).toEqual([12, 3, 1]);
  });
});
