{ inputs, withSystem, ... }:
{
  flake.modules.homeManager.ai-utils =
    {
      pkgs,
      lib,
      config,
      ...
    }:
    let
      cfg = config.crann.ai-utils;

      # claude-code with CLAUDE_CODE_SHELL defaulting to cfg.claude-code.shell.
      # --set-default, so an explicit CLAUDE_CODE_SHELL in the environment wins.
      # makeWrapper points at the original store path rather than moving the
      # symlink, since the package already ships its own bin/.claude-wrapped.
      claudeCodePackage =
        if cfg.claude-code.shell == null then
          cfg.claude-code.package
        else
          pkgs.symlinkJoin {
            name = "claude-code-shell-${cfg.claude-code.package.version or "wrapped"}";
            paths = [ cfg.claude-code.package ];
            nativeBuildInputs = [ pkgs.makeWrapper ];
            postBuild = ''
              rm $out/bin/claude
              makeWrapper ${lib.getExe' cfg.claude-code.package "claude"} $out/bin/claude \
                --set-default CLAUDE_CODE_SHELL ${lib.escapeShellArg cfg.claude-code.shell}
            '';
            inherit (cfg.claude-code.package) meta;
            # home-manager's claude-code module reads package.version to pick how
            # it loads plugins, so the wrapper keeps it.
            passthru =
              (cfg.claude-code.package.passthru or { })
              // lib.optionalAttrs (cfg.claude-code.package ? version) {
                inherit (cfg.claude-code.package) version;
              };
          };

      # Appended to programs.claude-code.context when the Home Assistant MCP
      # server is enabled, so sessions use it instead of SSH or hand-written
      # API calls. Generic: who the token belongs to and which tool sets are
      # exposed are decided in Home Assistant.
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

      # Appended to programs.claude-code.context when claude-obsidian is
      # enabled. Stays generic/portable (no vault path, no methodology mode)
      # since those are per-vault choices, not something crann can assume for
      # every consumer; the vault itself is discovered at runtime via
      # .claude-obsidian.json / CLAUDE_OBSIDIAN_VAULT / current-directory
      # discovery, per claude-obsidian's own compound-vault contract.
      # PreToolUse hook (Edit|Write): blocks raw writes under a claude-obsidian
      # vault's wiki/, .vault-meta/, or inbox/ directories, enforcing the rule
      # claudeObsidianContext states. The vault root is the nearest ancestor
      # directory containing .claude-obsidian.json. Ported from blueprint.
      block-vault-writes = pkgs.writeShellApplication {
        name = "block-vault-writes";
        runtimeInputs = with pkgs; [
          coreutils
          jq
        ];
        text = ''
          input="$(cat)"
          file_path="$(printf '%s' "$input" | jq -r '.tool_input.file_path // empty')"

          [ -z "$file_path" ] && exit 0

          abs_path="$(realpath -m -- "$file_path" 2>/dev/null)" || exit 0
          d="$(dirname -- "$abs_path")"

          vault_root=""
          while [ "$d" != "/" ]; do
            if [ -f "$d/.claude-obsidian.json" ]; then
              vault_root="$d"
              break
            fi
            d="$(dirname -- "$d")"
          done

          [ -z "$vault_root" ] && exit 0

          rel="''${abs_path#"$vault_root"/}"

          case "$rel" in
            wiki/*|wiki|.vault-meta/*|.vault-meta|inbox/*|inbox)
              reason="Blocked: '$rel' is inside claude-obsidian vault '$vault_root' (wiki/.vault-meta/inbox). Never use raw Write/Edit here -- use the claude-obsidian transaction core (read expected hashes, build a bundle, transaction inspect, then transaction apply) or the matching claude-obsidian:* skill (e.g. save, wiki-ingest) instead."
              jq -n --arg reason "$reason" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $reason}}'
              ;;
          esac
          exit 0
        '';
      };

      # Hooks ship as a managed plugin rather than programs.claude-code.settings,
      # so ~/.claude/settings.json stays a mutable file.
      guardPlugin = pkgs.runCommand "claude-obsidian-guard-plugin" { } ''
        mkdir -p $out/.claude-plugin $out/hooks
        cp ${
          pkgs.writers.writeJSON "plugin.json" {
            name = "claude-obsidian-guard";
            version = "1.0.0";
            description = "Blocks raw Write/Edit into a claude-obsidian vault's wiki/, .vault-meta/ and inbox/";
          }
        } $out/.claude-plugin/plugin.json
        cp ${
          pkgs.writers.writeJSON "hooks.json" {
            hooks.PreToolUse = [
              {
                matcher = "Edit|Write";
                hooks = [
                  {
                    type = "command";
                    command = lib.getExe block-vault-writes;
                    timeout = 10;
                  }
                ];
              }
            ];
          }
        } $out/hooks/hooks.json
      '';

      # PreToolUse hook on Bash that denies commands which could print a secret
      # into the transcript (see packages/secret-guard). A managed plugin, like
      # claude-obsidian-guard, so ~/.claude/settings.json stays mutable.
      secretGuardConfig = pkgs.writers.writeJSON "secret-guard.json" {
        inherit (cfg.secretGuard) extraSecretPaths extraSourcePatterns extraNeutralizers;
      };
      secretGuardPlugin = pkgs.runCommand "secret-guard-plugin" { } ''
        mkdir -p $out/.claude-plugin $out/hooks
        cp ${
          pkgs.writers.writeJSON "plugin.json" {
            name = "secret-guard";
            version = "1.0.0";
            description = "Blocks Bash commands that could print a secret into the transcript";
          }
        } $out/.claude-plugin/plugin.json
        cp ${
          pkgs.writers.writeJSON "hooks.json" {
            hooks.PreToolUse = [
              {
                matcher = "Bash";
                hooks = [
                  {
                    type = "command";
                    command = "${lib.getExe cfg.secretGuard.package} --config ${secretGuardConfig}";
                    timeout = 10;
                  }
                ];
              }
            ];
          }
        } $out/hooks/hooks.json
      '';

      claudeObsidianContext = ''
        ## claude-obsidian

        This machine has the claude-obsidian plugin enabled for persistent
        Obsidian-vault memory. When writing to a claude-obsidian vault
        (resolved via `.claude-obsidian.json`, `CLAUDE_OBSIDIAN_VAULT`, or
        workspace config):

        - Never use raw `Write`/`Edit` on a vault's `wiki/`. Always go through
          the plugin's transaction core (`claude-obsidian.transaction.v1`:
          read expected hashes, build a bundle, dry-run it, then apply it
          with the approved plan hash). Save and ingest bundles use
          `workflow inspect`/`workflow apply`, and apply only when both
          `storage_valid` and `workflow_complete` pass; other operations use
          `transaction inspect`/`transaction apply`. A raw write silently
          skips the vault's locking, hash verification, and required
          coupled index/log/hot-cache updates.
        - Never write `.vault-meta/`. The engine owns its locks, journals and
          retrieval indexes, and no bundle may target them. Change the
          methodology mode only with `claude-obsidian mode set`.
        - `inbox/` is the user's source intake. Read it, never modify it, and
          bring a source in with `capture plan`/`capture apply`, which writes
          to `.raw/captured/`.
        - The transaction engine only creates or replaces files. Moving or
          deleting pages (e.g. into a PARA archives folder) is a separate,
          explicitly approved migration, not something to do with `git mv`.
        - When operations are checkpointed (`claude-obsidian checkpoint <id>`),
          checkpoint each one before building the next bundle. A later
          operation that touches the same files (usually `index.md`,
          `log.md`, `hot.md`) makes the earlier checkpoint fail with
          `TRANSACTION_DRIFT`.
        - The save/ingest `workflow` gate rejects a `wiki/hot.md` over 500
          words. When adding to it, condense or drop an older line in the same
          bundle, and check the word count before `workflow inspect`.

        Prefer invoking the relevant `claude-obsidian:*` skill (save,
        wiki-ingest, wiki-query, wiki-mode, wiki-lint, ...) so its
        instructions load into context before touching vault state, rather
        than replaying the transaction pattern from memory alone.
      '';
    in
    {

      options.crann.ai-utils = {
        enable = lib.mkEnableOption "ai-utils";

        extraPackages = lib.mkOption {
          type = lib.types.listOf lib.types.package;
          default = [ pkgs.defuddle ];
          defaultText = lib.literalExpression "[ pkgs.defuddle ]";
          description = "Extra external tools available alongside ai-utils (e.g. defuddle, the optional HTML-to-Markdown cleaner used by claude-obsidian's defuddle skill). Replaces crann's default set.";
        };

        claude-code = {
          enable = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = "Whether to install and configure claude-code.";
          };

          package = lib.mkOption {
            type = lib.types.package;
            # Pull claude-code straight from the llm-agents input rather than via
            # its shared-nixpkgs overlay, so this module is portable to any
            # consumer without touching their nixpkgs.*. The input's own package
            # set already allows unfree, so the consumer doesn't need to.
            default = inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.claude-code;
            defaultText = lib.literalExpression "inputs.llm-agents.packages.\${system}.claude-code";
            description = "The claude-code package to use.";
          };

          shell = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = lib.getExe pkgs.bashInteractive;
            defaultText = lib.literalExpression "lib.getExe pkgs.bashInteractive";
            example = lib.literalExpression "lib.getExe pkgs.zsh";
            description = ''
              Shell that Claude Code's Bash tool runs commands in, set through
              CLAUDE_CODE_SHELL (a default, so an explicit CLAUDE_CODE_SHELL in the
              environment still wins). null leaves Claude Code on the login shell.

              Defaults to bash because the commands Claude writes are bash idioms.
              Under zsh they can misbehave: MULTIOS copies output redirected to
              /dev/null into a pipe as well (`cmd 2>&1 >/dev/null | ...` captures
              stdout too, which once printed a decrypted secret), unquoted variables
              aren't word-split, and an unmatched glob is an error (NOMATCH).
              Claude Code reads the shell's own startup files, so the user's bash
              config (e.g. home-manager's programs.bash) supplies PATH and session
              variables.
            '';
          };

          context = lib.mkOption {
            type = lib.types.nullOr lib.types.lines;
            default = null;
            description = "Extra text passed through to programs.claude-code.context (e.g. machine- or network-specific notes). Unset by default so this module stays portable.";
          };

          browser = {
            enable = lib.mkEnableOption ''
              a Chromium-based browser for Claude Code's browser integration
              (`/chrome`, the Claude in Chrome extension). Claude Code writes its
              native messaging manifest into the browser's own config directory
              (e.g. ~/.config/vivaldi/NativeMessagingHosts/) at runtime, so this
              module installs only the browser and leaves that directory unmanaged.
              The extension itself is installed from the Chrome Web Store'';

            package = lib.mkOption {
              type = lib.types.package;
              default = pkgs.vivaldi;
              defaultText = lib.literalExpression "pkgs.vivaldi";
              example = lib.literalExpression "pkgs.google-chrome";
              description = ''
                The browser to install. Anthropic officially supports Google Chrome
                and Microsoft Edge; Claude Code also detects the extension in other
                Chromium browsers (Vivaldi, Brave, Opera). Vivaldi is unfree, so the
                consumer's nixpkgs must allow unfree packages.
              '';
            };
          };
        };

        mcp.grafana = {
          enable = lib.mkEnableOption "the official Grafana MCP server (grafana/mcp-grafana) for Claude Code";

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

        mcp.homeAssistant = {
          enable = lib.mkEnableOption ''
            Home Assistant's built-in MCP server (the `mcp_server` integration)
            for Claude Code, as the `home-assistant` server. Without `tokenFile`
            it signs in with OAuth (run `/mcp` once). Which AI tool sets it
            exposes, and read-only mode, are set in Home Assistant under
            Settings > System > AI'';

          url = lib.mkOption {
            type = lib.types.str;
            example = "https://homeassistant.example.com/api/mcp";
            description = ''
              The MCP URL Home Assistant shows under Settings > System > AI:
              the main URL (`/api/mcp`) or an individual one such as
              `/api/mcp/assist`. Claude Code needs HTTPS, and the host should
              match Home Assistant's internal or external URL for OAuth.
            '';
          };

          tokenFile = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            example = "/run/user/1000/secrets/home_assistant_token";
            description = ''
              Path to a file holding a Home Assistant long-lived access token.
              When set, Claude Code gets the Authorization header from a
              headersHelper that reads this file at runtime, so the token never
              enters the Nix store and no OAuth sign-in is needed. Secret-manager
              agnostic: point it at a sops-nix/agenix path or any other file.
            '';
          };
        };

        mcp.zlib = {
          enable = lib.mkEnableOption ''
            the Z-Library MCP server (`zlib mcp` from heartleo/zlib) for Claude
            Code. Login is the CLI's own session file
            (~/.config/zlib/session.json, from `zlib login` or rendered by a
            secret manager); this module doesn't manage it'';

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
              the shell environment Claude Code was started from.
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

        channels.grafana = {
          enable = lib.mkEnableOption ''
            the Grafana alerts channel: a launcher that starts Claude Code with
            a channel server receiving Grafana webhook notifications. The
            server is loaded only in sessions started through the launcher
            (via --mcp-config), not in every session, so only one process
            binds the port'';

          package = lib.mkOption {
            type = lib.types.package;
            # crann's own package, via withSystem rather than inputs.self.
            default = withSystem pkgs.stdenv.hostPlatform.system (
              { config, ... }: config.packages.claude-channel-grafana
            );
            defaultText = lib.literalExpression "crann.packages.\${system}.claude-channel-grafana";
            description = "The channel server package.";
          };

          launcherName = lib.mkOption {
            type = lib.types.str;
            default = "claude-alerts";
            description = "Name of the launcher command added to home.packages.";
          };

          host = lib.mkOption {
            type = lib.types.str;
            default = "127.0.0.1";
            example = "192.168.178.103";
            description = "Address the webhook listener binds to. A non-loopback address requires tokenFile.";
          };

          port = lib.mkOption {
            type = lib.types.port;
            default = 8788;
            description = "Port the webhook listener binds to.";
          };

          tokenFile = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            example = "/run/user/1000/secrets/grafana_channel_token";
            description = ''
              Path to a file holding the bearer token Grafana's webhook contact
              point must send (Authorization header, scheme Bearer). Read at
              runtime so it never enters the Nix store. Required unless host
              is a loopback address.
            '';
          };
        };

        secretGuard = {
          enable = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = ''
              Whether to install the secret-guard hook: a Claude Code PreToolUse
              hook on Bash that denies commands which read a secret (sops -d,
              bws secret get/list, secretspec get/export, decrypted secret files,
              /proc/<pid>/environ, kubectl secret output) and could print it into
              the transcript, e.g. by capturing, piping to head/cat, echoing, or
              redirecting stdout while also piping it (zsh MULTIOS). Checking by
              exit code, length or hash, and passing the value straight into a
              command, stay allowed. It reads only the command text, so it guards
              against mistakes rather than being a security boundary.
            '';
          };

          package = lib.mkOption {
            type = lib.types.package;
            # crann's own package, via withSystem rather than inputs.self.
            default = withSystem pkgs.stdenv.hostPlatform.system (
              { config, ... }: config.packages.secret-guard
            );
            defaultText = lib.literalExpression "crann.packages.\${system}.secret-guard";
            description = "The secret-guard package.";
          };

          extraSecretPaths = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            example = [ "\\.password-store/" ];
            description = "Extra regexes for paths whose contents are secrets (added to sops-nix/secrets, /run/secrets, /proc/*/environ and ~/.config/bws/state).";
          };

          extraSourcePatterns = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            example = [ "^pass show\\b" ];
            description = "Extra regexes, matched against a command's program and arguments, for commands whose output is a secret.";
          };

          extraNeutralizers = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = "Extra programs whose output doesn't reveal their input (like sha256sum or wc).";
          };
        };

        claude-obsidian = {
          enable = lib.mkEnableOption "the claude-obsidian plugin and its vault CLI";

          source = lib.mkOption {
            type = with lib.types; either package path;
            # claude-obsidian ships no flake.nix, so it's pulled in as a
            # flake=false input: a plain source tree, which is exactly what
            # programs.claude-code.plugins entries accept. Use .outPath, not
            # the input attrset itself — the attrset only coerces to a path
            # via __toString/JSON serialization, which passed silently under
            # nix eval --json but fails strict `types.path` checking on older
            # nixpkgs pins (no isPath/isString match), throwing deep inside
            # `system.build.toplevel` merge instead of here.
            default = inputs.claude-obsidian.outPath;
            defaultText = lib.literalExpression "inputs.claude-obsidian.outPath";
            description = "Source of the claude-obsidian plugin, linked into Claude Code via programs.claude-code.plugins.";
          };

          blockRawVaultWrites = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = ''
              Install a PreToolUse hook that denies Claude Code's raw Write/Edit
              under a vault's wiki/, .vault-meta/ and inbox/, so mutations go
              through the claude-obsidian transaction core.
            '';
          };

          python.package = lib.mkOption {
            type = lib.types.package;
            default = pkgs.python311;
            defaultText = lib.literalExpression "pkgs.python311";
            description = "Python interpreter used to run claude-obsidian's portable CLI (scripts/claude-obsidian.py).";
          };
        };
      };

      config = lib.mkIf cfg.enable {

        programs.claude-code = {
          enable = cfg.claude-code.enable;
          package = claudeCodePackage;
          context =
            lib.mkIf
              (cfg.claude-code.context != null || cfg.claude-obsidian.enable || cfg.mcp.homeAssistant.enable)
              (
                lib.concatStringsSep "\n---\n" (
                  lib.optional (cfg.claude-code.context != null) cfg.claude-code.context
                  ++ lib.optional cfg.claude-obsidian.enable claudeObsidianContext
                  ++ lib.optional cfg.mcp.homeAssistant.enable homeAssistantContext
                )
              );
          # Attrset form (requires home-manager's newer either(attrsOf, listOf)
          # plugins type). Gives the plugin directory a stable name instead of
          # the list form's hash-derived store path name.
          plugins =
            lib.optionalAttrs cfg.claude-obsidian.enable (
              {
                claude-obsidian = cfg.claude-obsidian.source;
              }
              // lib.optionalAttrs cfg.claude-obsidian.blockRawVaultWrites {
                claude-obsidian-guard = guardPlugin;
              }
            )
            // lib.optionalAttrs cfg.secretGuard.enable {
              secret-guard = secretGuardPlugin;
            };
          mcpServers =
            lib.optionalAttrs cfg.mcp.zlib.enable {
              zlib =
                let
                  z = cfg.mcp.zlib;
                in
                {
                  type = "stdio";
                  command = lib.getExe z.package;
                  args = [
                    "mcp"
                  ]
                  ++ lib.optional z.readOnly "--read-only"
                  ++ map (g: "--disable-${g}") z.disable
                  ++ lib.optionals (z.allowedDir != null) [
                    "--allowed-dir"
                    z.allowedDir
                  ]
                  ++ z.extraArgs;
                  env =
                    lib.optionalAttrs (z.proxy != null) { ZLIB_PROXY = z.proxy; }
                    // lib.optionalAttrs (z.allowedDir != null) { ZLIB_DOWNLOAD_DIR = z.allowedDir; };
                };
            }
            // lib.optionalAttrs cfg.mcp.homeAssistant.enable {
              home-assistant = {
                type = "http";
                inherit (cfg.mcp.homeAssistant) url;
              }
              // lib.optionalAttrs (cfg.mcp.homeAssistant.tokenFile != null) {
                # Claude Code runs this for each connection and sends the JSON
                # object it prints as request headers.
                headersHelper = toString (
                  pkgs.writeShellScript "home-assistant-mcp-headers" ''
                    token=$(< ${lib.escapeShellArg cfg.mcp.homeAssistant.tokenFile})
                    printf '{"Authorization": "Bearer %s"}' "$token"
                  ''
                );
              };
            }
            // lib.optionalAttrs cfg.mcp.grafana.enable {
              grafana = {
                type = "stdio";
                command = lib.getExe cfg.mcp.grafana.package;
                args = lib.optional cfg.mcp.grafana.readOnly "--disable-write" ++ cfg.mcp.grafana.extraArgs;
                env = {
                  GRAFANA_URL = cfg.mcp.grafana.url;
                }
                // lib.optionalAttrs (cfg.mcp.grafana.tokenFile != null) {
                  GRAFANA_SERVICE_ACCOUNT_TOKEN_FILE = cfg.mcp.grafana.tokenFile;
                };
              };
            };
        };

        # Claude Code registers itself for claude-cli:// links at runtime. Once
        # something enables xdg.mimeApps (crann.thunar does), home-manager owns
        # mimeapps.list and that registration would be lost, so declare it.
        xdg.mimeApps.defaultApplications = lib.mkIf cfg.claude-code.enable {
          "x-scheme-handler/claude-cli" = [ "claude-code-url-handler.desktop" ];
        };

        home.packages =
          cfg.extraPackages
          ++ lib.optional (
            cfg.claude-code.enable && cfg.claude-code.browser.enable
          ) cfg.claude-code.browser.package
          ++ lib.optionals cfg.claude-obsidian.enable [
            cfg.claude-obsidian.python.package
            # The plugin is linked under a hash-named store path that moves on
            # every rev bump, so expose the portable CLI under a stable name
            # instead of making callers rediscover ~/.claude/skills/<hash>-.../
            # scripts/claude-obsidian.py by hand.
            (pkgs.writeShellScriptBin "claude-obsidian" ''
              exec ${cfg.claude-obsidian.python.package}/bin/python3 ${cfg.claude-obsidian.source}/scripts/claude-obsidian.py "$@"
            '')
          ]
          ++ lib.optional cfg.channels.grafana.enable (
            let
              ch = cfg.channels.grafana;
              mcpConfig = pkgs.writeText "grafana-alerts-mcp.json" (
                builtins.toJSON {
                  mcpServers.grafana-alerts = {
                    type = "stdio";
                    command = lib.getExe ch.package;
                    env = {
                      CHANNEL_HOST = ch.host;
                      CHANNEL_PORT = toString ch.port;
                    }
                    // lib.optionalAttrs (ch.tokenFile != null) {
                      CHANNEL_TOKEN_FILE = ch.tokenFile;
                    };
                  };
                }
              );
            in
            # Custom channels aren't on the research-preview allowlist, so they
            # need the development flag (interactive sessions only; it shows a
            # confirmation dialog at startup).
            pkgs.writeShellScriptBin ch.launcherName ''
              exec ${lib.getExe cfg.claude-code.package} \
                --mcp-config ${mcpConfig} \
                --dangerously-load-development-channels server:grafana-alerts \
                "$@"
            ''
          );
      };
    };
}
