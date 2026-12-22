# Flake checks beyond treefmt. Building secret-guard runs its allow/deny table
# (packages/secret-guard/test_secret_guard.py), and building opencode-relay
# runs its bun tests, so `nix flake check` and CI catch a regression.
{
  perSystem =
    { self', ... }:
    {
      checks.secret-guard = self'.packages.secret-guard;
      checks.opencode-relay = self'.packages.opencode-relay;
    };
}
