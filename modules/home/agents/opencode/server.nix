# OpenCode's background service, owned by a systemd user unit so it runs from
# boot (with linger) instead of from the first TUI. Every client attaches to
# it: the TUI finds it through ~/.local/state/opencode/service.json, and the
# web UI and the OpenCode app connect over HTTP once paired (`opencode-pair`).
# Sessions run in the service, so they continue with no client attached.
#
# Its settings live in ~/.config/opencode/service.json, which this unit
# rewrites on every start (password from passwordFile), so
# `opencode service set` no longer sticks: change them here. Restart with
# `systemctl --user restart opencode`; `opencode service restart` would start
# a replacement outside the unit.
{ ... }:
{
  flake.modules.homeManager.agents =
    {
      pkgs,
      lib,
      config,
      ...
    }:
    let
      agents = config.crann.agents;
      cfg = agents.opencode.server;
      opencode = lib.getExe' agents.opencode.finalPackage "opencode";
      configFile = "${config.xdg.configHome}/opencode/service.json";

      # A user unit can't order itself after the system's network-online.target,
      # so poll for the addresses. Gives up after a minute (under the 90 s start
      # timeout) and always exits 0: OpenCode must start without a LAN too.
      waitForAddresses = pkgs.writeShellScript "opencode-wait-for-addresses" ''
        set -u
        waited=0
        for address in "$@"; do
          until [ -n "$(${lib.getExe' pkgs.iproute2 "ip"} -o address show to "$address")" ]; do
            if [ "$waited" -ge 60 ]; then
              echo "no interface has $address after ''${waited}s, starting anyway" >&2
              exit 0
            fi
            ${lib.getExe' pkgs.coreutils "sleep"} 1
            waited=$((waited + 1))
          done
        done
      '';

      writeConfig = pkgs.writeShellScript "opencode-service-config" ''
        set -eu
        umask 077
        mkdir -p ${lib.escapeShellArg (dirOf configFile)}
        ${lib.getExe pkgs.jq} -n \
          --rawfile password ${lib.escapeShellArg cfg.passwordFile} \
          --arg hostname ${lib.escapeShellArg cfg.hostname} \
          --argjson port ${toString cfg.port} \
          --argjson cors ${lib.escapeShellArg (builtins.toJSON cfg.cors)} \
          '{hostname: $hostname, port: $port, password: ($password | rtrimstr("\n"))}
            + (if $cors == [] then {} else {cors: $cors} end)' \
          > ${lib.escapeShellArg configFile}.tmp
        mv ${lib.escapeShellArg configFile}.tmp ${lib.escapeShellArg configFile}
      '';

      pair = pkgs.writeShellScriptBin "opencode-pair" ''
        exec ${opencode} pair ${
          lib.optionalString (cfg.publicUrl != null) "--url ${lib.escapeShellArg cfg.publicUrl}"
        } "$@"
      '';
    in
    {
      options.crann.agents.opencode.server = {
        enable = lib.mkEnableOption ''
          a systemd user unit that runs OpenCode's background service, so
          sessions, the web UI and the OpenCode app are available from boot.
          For boot rather than first login, the host also needs
          `users.users.<name>.linger = true`'';

        hostname = lib.mkOption {
          type = lib.types.str;
          default = "127.0.0.1";
          example = "0.0.0.0";
          description = ''
            Address to listen on. Anything but loopback lets other machines
            reach a server that runs commands as this user, guarded only by
            the password: keep it on a trusted network.
          '';
        };

        port = lib.mkOption {
          type = lib.types.port;
          default = 49374;
          description = "Port to listen on (49374 is OpenCode's default on Linux).";
        };

        passwordFile = lib.mkOption {
          type = lib.types.str;
          example = "/run/user/1000/secrets/opencode_password";
          description = ''
            File holding the server password (Basic auth, user `opencode`;
            changing it signs out every paired client). Read when the unit
            starts, so it never enters the Nix store.
          '';
        };

        cors = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          example = [ "https://app.example.com" ];
          description = "Extra origins allowed to call the server from a browser.";
        };

        publicUrl = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "https://opencode.example.lan";
          description = ''
            URL clients reach the server at, e.g. through a reverse proxy. Used
            in the links `opencode-pair` prints; without it they point at
            127.0.0.1.
          '';
        };

        shell = lib.mkOption {
          type = lib.types.str;
          default =
            if config.programs.zsh.enable then
              lib.getExe config.programs.zsh.package
            else
              lib.getExe pkgs.bashInteractive;
          defaultText = lib.literalExpression "zsh if programs.zsh.enable, else bash";
          description = ''
            Login shell the service starts from, so it gets the PATH and
            session variables a terminal has (agent CLIs, MCP servers and
            hooks need them).
          '';
        };

        after = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          example = [ "sops-nix.service" ];
          description = "User units to start after, e.g. the one that provides passwordFile and the MCP servers' secrets.";
        };

        waitForAddresses = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          example = [ "192.168.1.10" ];
          description = ''
            IP addresses to wait for, for up to a minute in total, before the
            service starts (Linux). It starts anyway after that.
            `relay.host` is added when it is a specific non-loopback address,
            so OpenCode doesn't connect to the relay's `bridge` MCP server
            before the interface is up.
          '';
        };
      };

      config = lib.mkIf (agents.enable && agents.opencode.enable && cfg.enable) {
        home.packages = [ pair ];

        systemd.user.services.opencode = {
          Unit = {
            Description = "OpenCode background service";
            After = cfg.after;
            Wants = cfg.after;
            # A switch must not end running sessions (one may be doing the
            # switch). Changes apply at the next restart or boot.
            X-SwitchMethod = "keep-old";
          };
          Service = {
            ExecStartPre = [
              "${writeConfig}"
            ]
            ++ lib.optional (cfg.waitForAddresses != [ ]) (
              "${waitForAddresses} ${lib.escapeShellArgs cfg.waitForAddresses}"
            );
            ExecStart = "${cfg.shell} -lc ${lib.escapeShellArg "exec ${opencode} serve --service"}";
            Restart = "on-failure";
            RestartSec = 10;
          };
          Install.WantedBy = [ "default.target" ];
        };
      };
    };
}
