# Flake checks beyond treefmt. Building secret-guard runs its allow/deny table
# (packages/secret-guard/test_secret_guard.py), so `nix flake check` and CI
# catch a regression in its rules.
{
  perSystem =
    { self', ... }:
    {
      checks.secret-guard = self'.packages.secret-guard;
    };
}
