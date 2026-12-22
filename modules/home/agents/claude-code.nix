# Claude Code adapter for crann.agents: renders the shared prompt, skills,
# hooks, plugins and MCP servers into programs.claude-code, plus Claude-only
# features (shell, browser integration, the Grafana alerts channel).
{ inputs, withSystem, ... }:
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
      cfg = agents.claude-code;
      ha = agents.mcp.homeAssistant;

      # claude-code with CLAUDE_CODE_SHELL defaulting to cfg.shell.
      # --set-default, so an explicit CLAUDE_CODE_SHELL in the environment wins.
      # makeWrapper points at the original store path rather than moving the
      # symlink, since the package already ships its own bin/.claude-wrapped.
      package =
        if cfg.shell == null then
          cfg.package
        else
          pkgs.symlinkJoin {
            name = "claude-code-shell-${cfg.package.version or "wrapped"}";
            paths = [ cfg.package ];
            nativeBuildInputs = [ pkgs.makeWrapper ];
            postBuild = ''
              rm $out/bin/claude
              makeWrapper ${lib.getExe' cfg.package "claude"} $out/bin/claude \
                --set-default CLAUDE_CODE_SHELL ${lib.escapeShellArg cfg.shell}
            '';
            inherit (cfg.package) meta;
            # home-manager's claude-code module reads package.version to pick how
            # it loads plugins, so the wrapper keeps it.
            passthru =
              (cfg.package.passthru or { })
              // lib.optionalAttrs (cfg.package ? version) {
                inherit (cfg.package) version;
              };
          };

      context = lib.concatStringsSep "\n" (
        lib.filter (s: s != "") [
          agents.build.context
          (lib.optionalString (cfg.context != null) cfg.context)
        ]
      );

      channel = cfg.channels.grafana;
    in
    {
      options.crann.agents.claude-code = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Whether to install Claude Code and render crann.agents into it.";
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
          description = "Text only Claude Code gets, after the shared crann.agents.context sections.";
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
      };

      config = lib.mkIf (agents.enable && cfg.enable) {
        programs.claude-code = {
          enable = true;
          inherit package;
          context = lib.mkIf (context != "") context;
          enableMcpIntegration = true;
          # Attrset form gives each plugin directory a stable name instead of
          # the list form's hash-derived store path name. Hooks ship as
          # plugins rather than settings, so ~/.claude/settings.json stays a
          # mutable file.
          plugins = agents.build.hookPlugins // agents.plugins;
          inherit (agents) skills;
          # Claude Code takes request headers from a command, so the token file
          # is read at connect time instead of the shared `{file:}` header.
          mcpServers = lib.mkIf (ha.enable && ha.tokenFile != null) {
            home-assistant = {
              type = "http";
              inherit (ha) url;
              headersHelper = toString (
                pkgs.writeShellScript "home-assistant-mcp-headers" ''
                  token=$(< ${lib.escapeShellArg ha.tokenFile})
                  printf '{"Authorization": "Bearer %s"}' "$token"
                ''
              );
            };
          };
        };

        # Claude Code registers itself for claude-cli:// links at runtime. Once
        # something enables xdg.mimeApps (crann.thunar does), home-manager owns
        # mimeapps.list and that registration would be lost, so declare it.
        xdg.mimeApps.defaultApplications = {
          "x-scheme-handler/claude-cli" = [ "claude-code-url-handler.desktop" ];
        };

        home.packages =
          lib.optional cfg.browser.enable cfg.browser.package
          ++ lib.optional channel.enable (
            let
              mcpConfig = pkgs.writeText "grafana-alerts-mcp.json" (
                builtins.toJSON {
                  mcpServers.grafana-alerts = {
                    type = "stdio";
                    command = lib.getExe channel.package;
                    env = {
                      CHANNEL_HOST = channel.host;
                      CHANNEL_PORT = toString channel.port;
                    }
                    // lib.optionalAttrs (channel.tokenFile != null) {
                      CHANNEL_TOKEN_FILE = channel.tokenFile;
                    };
                  };
                }
              );
            in
            # Custom channels aren't on the research-preview allowlist, so they
            # need the development flag (interactive sessions only; it shows a
            # confirmation dialog at startup). The wrapped package, so the
            # session gets the same shell as any other.
            pkgs.writeShellScriptBin channel.launcherName ''
              exec ${lib.getExe' package "claude"} \
                --mcp-config ${mcpConfig} \
                --dangerously-load-development-channels server:grafana-alerts \
                "$@"
            ''
          );
      };
    };
}
