# Flake checks beyond treefmt. Building secret-guard runs its allow/deny table
# (packages/secret-guard/test_secret_guard.py), building opencode-relay and
# security-news runs their bun tests, and building vault-search and
# opencode-usage runs their unit tests, so `nix flake check` and CI catch a
# regression.
{
  perSystem =
    { self', ... }:
    {
      checks.secret-guard = self'.packages.secret-guard;
      checks.opencode-relay = self'.packages.opencode-relay;
      checks.vault-search = self'.packages.vault-search;
      checks.security-news = self'.packages.security-news;
      checks.opencode-usage = self'.packages.opencode-usage;
    };
}
