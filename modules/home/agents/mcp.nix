# MCP servers crann knows how to set up, written to home-manager's
# programs.mcp.servers so every agent CLI adapter picks them up.
{ withSystem, ... }:
{
  flake.modules.homeManager.agents =
    {
      pkgs,
      lib,
      config,
      ...
    }:
    let
      cfg = config.crann.agents;
      ha = cfg.mcp.homeAssistant;
      z = cfg.mcp.zlib;
      g = cfg.mcp.grafana;
      k = cfg.mcp.kubernetes;

      homeAssistantContext = ''
        ## Home Assistant MCP

        The `home-assistant` MCP server (tools named
        `mcp__plugin_hm_home-assistant__*`) is Home Assistant's own MCP server
        (the `mcp_server` integration). Use it for Home Assistant work (states,
        templates, history, logs, config entries, actions and devices) before
        SSH, the Supervisor API or hand-written REST/websocket calls. It acts
        with the permissions of the Home Assistant user it signs in as, and
        its actions take effect immediately: confirm anything with physical
        or lasting side effects first. Websocket-only admin commands (users,
        discovery flows, Assist pipelines) aren't covered by it.
      '';
    in
    {
      options.crann.agents.mcp = {
        grafana = {
          enable = lib.mkEnableOption "the official Grafana MCP server (grafana/mcp-grafana)";

          package = lib.mkPackageOption pkgs "mcp-grafana" { };

          url = lib.mkOption {
            type = lib.types.str;
            example = "https://grafana.example.com";
            description = "Base URL of the Grafana instance (GRAFANA_URL).";
          };

          tokenFile = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            example = "/run/user/1000/secrets/grafana_mcp_token";
            description = ''
              Path to a file holding a Grafana service account token, read at
              runtime via GRAFANA_SERVICE_ACCOUNT_TOKEN_FILE so the token never
              enters the Nix store. Secret-manager agnostic: point it at a
              sops-nix/agenix path or any other file.
            '';
          };

          readOnly = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = "Pass --disable-write so the server only registers read tools.";
          };

          extraArgs = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            example = [
              "--disable-oncall"
              "--disable-incident"
            ];
            description = "Extra command-line arguments for mcp-grafana (e.g. --disable-<category> to trim the tool list).";
          };
        };

        kubernetes = {
          enable = lib.mkEnableOption "a Kubernetes MCP server (strowk/mcp-k8s-go) as `kubernetes`";

          package = lib.mkPackageOption pkgs "mcp-k8s-go" { };

          kubeconfig = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            example = "/home/alice/.kube/readonly.yaml";
            description = ''
              KUBECONFIG for the server. Point it at a least-privilege
              credential (e.g. a ServiceAccount bound to `view`); null uses the
              environment's. Read at runtime, never copied into the Nix store.
            '';
          };

          readOnly = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = "Pass --readonly, which drops every tool that can change the cluster (exec, apply, …).";
          };

          allowedContexts = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            example = [ "homelab" ];
            description = "Contexts the server may use (--allowed-contexts); empty allows all in the kubeconfig.";
          };
        };

        homeAssistant = {
          enable = lib.mkEnableOption ''
            Home Assistant's built-in MCP server (the `mcp_server` integration),
            as the `home-assistant` server. Without `tokenFile` it signs in with
            OAuth (run `/mcp` once). Which AI tool sets it exposes, and
            read-only mode, are set in Home Assistant under
            Settings > System > AI'';

          url = lib.mkOption {
            type = lib.types.str;
            example = "https://homeassistant.example.com/api/mcp";
            description = ''
              The MCP URL Home Assistant shows under Settings > System > AI:
              the main URL (`/api/mcp`) or an individual one such as
              `/api/mcp/assist`. It needs HTTPS, and the host should match Home
              Assistant's internal or external URL for OAuth.
            '';
          };

          tokenFile = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            example = "/run/user/1000/secrets/home_assistant_token";
            description = ''
              Path to a file holding a Home Assistant long-lived access token,
              read at runtime so it never enters the Nix store, and no OAuth
              sign-in is needed. The shared definition carries it as the header
              `Authorization: Bearer {file:<path>}`; Claude Code gets a
              headersHelper instead, and OpenCode's bridge reads the file.
            '';
          };
        };

        zlib = {
          enable = lib.mkEnableOption ''
            the Z-Library MCP server (`zlib mcp` from heartleo/zlib). Login is
            the CLI's own session file (~/.config/zlib/session.json, from
            `zlib login` or rendered by a secret manager); this module doesn't
            manage it'';

          package = lib.mkOption {
            type = lib.types.package;
            # crann's own package, via withSystem rather than inputs.self.
            default = withSystem pkgs.stdenv.hostPlatform.system ({ config, ... }: config.packages.zlib-cli);
            defaultText = lib.literalExpression "crann.packages.\${system}.zlib-cli";
            description = "The zlib package (CLI and MCP server).";
          };

          proxy = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            example = "http://vpn-gateway.example.lan:8888";
            description = ''
              HTTP proxy for all of the server's traffic (ZLIB_PROXY), e.g. a
              VPN gateway. Set here, it applies to every call regardless of
              the shell environment the agent was started from.
            '';
          };

          allowedDir = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = "${config.home.homeDirectory}/Downloads";
            defaultText = lib.literalExpression ''"''${config.home.homeDirectory}/Downloads"'';
            description = "Confine downloads and local-file tools to this directory (--allowed-dir); also the default download directory. null lifts the confinement.";
          };

          readOnly = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = "Pass --read-only: search and lookup tools only, no downloads.";
          };

          disable = lib.mkOption {
            type = lib.types.listOf (
              lib.types.enum [
                "download"
                "history-delete"
                "kindle"
                "metadata-edit"
                "weread"
              ]
            );
            default = [
              "history-delete"
              "kindle"
              "weread"
            ];
            description = "Tool groups to turn off (--disable-<name>). The default keeps search, download and metadata tools.";
          };

          extraArgs = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            example = [ "--log-level=info" ];
            description = "Extra command-line arguments for `zlib mcp`.";
          };
        };
      };

      config = lib.mkIf cfg.enable (
        lib.mkMerge [
          (lib.mkIf (g.enable || ha.enable || z.enable || k.enable) { programs.mcp.enable = true; })

          (lib.mkIf k.enable {
            programs.mcp.servers.kubernetes = {
              command = lib.getExe k.package;
              args =
                lib.optional k.readOnly "--readonly"
                ++ lib.optional (
                  k.allowedContexts != [ ]
                ) "--allowed-contexts=${lib.concatStringsSep "," k.allowedContexts}";
              env = lib.optionalAttrs (k.kubeconfig != null) { KUBECONFIG = k.kubeconfig; };
            };
          })

          (lib.mkIf g.enable {
            programs.mcp.servers.grafana = {
              command = lib.getExe g.package;
              args = lib.optional g.readOnly "--disable-write" ++ g.extraArgs;
              env = {
                GRAFANA_URL = g.url;
              }
              // lib.optionalAttrs (g.tokenFile != null) {
                GRAFANA_SERVICE_ACCOUNT_TOKEN_FILE = g.tokenFile;
              };
            };
          })

          (lib.mkIf ha.enable {
            programs.mcp.servers.home-assistant = {
              inherit (ha) url;
              headers = lib.mkIf (ha.tokenFile != null) {
                Authorization = "Bearer {file:${ha.tokenFile}}";
              };
            };
            crann.agents.context.home-assistant = {
              order = 300;
              text = homeAssistantContext;
            };
          })

          (lib.mkIf z.enable {
            programs.mcp.servers.zlib = {
              command = lib.getExe z.package;
              args = [
                "mcp"
              ]
              ++ lib.optional z.readOnly "--read-only"
              ++ map (group: "--disable-${group}") z.disable
              ++ lib.optionals (z.allowedDir != null) [
                "--allowed-dir"
                z.allowedDir
              ]
              ++ z.extraArgs;
              env =
                lib.optionalAttrs (z.proxy != null) { ZLIB_PROXY = z.proxy; }
                // lib.optionalAttrs (z.allowedDir != null) { ZLIB_DOWNLOAD_DIR = z.allowedDir; };
            };
          })
        ]
      );
    };
}
