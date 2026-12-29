# Flake checks beyond treefmt. Building secret-guard runs its allow/deny table
# (packages/secret-guard/test_secret_guard.py), building opencode-relay and
# security-news runs their bun tests, and building vault-search and
# opencode-usage runs their unit tests, so `nix flake check` and CI catch a
# regression.
#
# module-defaults renders the test home's relay.json and vault-search wrapper,
# with and without watch.opencode and search.sandbox = false: unset, neither
# option may leave a trace.
{ config, lib, ... }:
let
  testHome = config.flake.homeConfigurations.test-home;
in
{
  perSystem =
    {
      self',
      pkgs,
      system,
      ...
    }:
    {
      checks = {
        secret-guard = self'.packages.secret-guard;
        opencode-relay = self'.packages.opencode-relay;
        vault-search = self'.packages.vault-search;
        security-news = self'.packages.security-news;
        opencode-usage = self'.packages.opencode-usage;
      }
      // lib.optionalAttrs (system == "x86_64-linux") {
        module-defaults =
          let
            changed = testHome.extendModules {
              modules = [
                {
                  crann.agents.opencode.relay.watch.opencode.url = "http://decks:4096";
                  crann.vault-sync.search.sandbox = false;
                }
              ];
            };
            relay = home: toString home.config.systemd.user.services.opencode-relay.Service.ExecStart;
            search = home: home.config.programs.mcp.servers.vault.command;
          in
          pkgs.runCommand "crann-module-defaults" { nativeBuildInputs = [ pkgs.jq ]; } ''
            set -- ${relay testHome}
            jq -e '.watch | has("opencode") | not' "$2"
            cp "$2" default.json
            set -- ${relay changed}
            jq -e '.watch.opencode == {url: "http://decks:4096", passwordFile: null, username: "opencode"}' "$2"
            # Nothing else differs.
            cmp <(jq -S . default.json) <(jq -S 'del(.watch.opencode)' "$2")

            grep -qF -- --bwrap ${search testHome}
            if grep -qF -- --bwrap ${search changed}; then exit 1; fi
            touch $out
          '';
      };
    };
}
