# OpenCode adapter for crann.agents. Renders the shared setup natively where
# OpenCode has a place for it, and through the claude-bridge plugin where it
# doesn't:
#   - prompt: AGENTS.md is the shared sections plus a note on OpenCode's names
#   - skills: ~/.config/opencode/skills (shared skills and each plugin's)
#   - plugins: each skill also as a `/<plugin>:<skill>` command, agents converted
#   - hooks: claude-bridge.js runs the Claude Code-format hooks
#   - MCP servers: programs.mcp.servers, registered by the same plugin, which
#     reads `{file:}` secrets at load time. opencode.json(c) stays unmanaged so
#     OpenCode can still write it; a server of the same name there wins.
#
# OpenCode's free hosted models are off (freeModels.enable), and so is its
# fallback to Claude Code's ~/.claude/skills (claudeSkills.enable), which
# would list every skill twice.
#
# cli.json is managed (keybinds that don't clash with zellij), so it is
# read-only: set terminal preferences through programs.opencode.cli.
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
      cfg = agents.opencode;

      envFlags =
        lib.optional (!cfg.freeModels.enable) "OPENCODE_DISABLE_FREE_MODELS"
        ++ lib.optional (!cfg.claudeSkills.enable) "OPENCODE_DISABLE_CLAUDE_CODE_SKILLS";

      # Set in a wrapper, not home.sessionVariables, so the background service
      # has them however it was started. --set-default: an explicit value wins.
      package =
        if envFlags == [ ] then
          cfg.package
        else
          pkgs.symlinkJoin {
            name = "opencode-crann-${lib.getVersion cfg.package}";
            paths = [ cfg.package ];
            nativeBuildInputs = [ pkgs.makeWrapper ];
            postBuild = ''
              wrapProgram $out/bin/opencode ${
                lib.concatMapStringsSep " " (flag: "--set-default ${flag} 1") envFlags
              }
            '';
            inherit (cfg.package) meta;
            # home-manager reads both.
            passthru = (cfg.package.passthru or { }) // {
              version = lib.getVersion cfg.package;
            };
          };

      # programs.mcp.servers in OpenCode's shape. File-backed env values
      # become `{file:}` like a header's, and the bridge reads them.
      toOpencodeServer =
        server:
        let
          s = lib.hm.mcp.transformMcpServer { inherit server; };
          isRemote = (s.url or null) != null;
          headers = s.headers or { };
        in
        lib.optionalAttrs ((s.enabled or null) == false) { disabled = true; }
        // (
          if isRemote then
            {
              type = "remote";
              inherit (s) url;
            }
            // lib.optionalAttrs (headers != { }) { inherit headers; }
            # Header credentials replace OAuth's discovery and sign-in.
            // lib.optionalAttrs (headers ? Authorization) { oauth = false; }
          else
            {
              type = "local";
              command = [ s.command ] ++ (s.args or [ ]);
            }
            // lib.optionalAttrs ((s.env or { }) != { }) { environment = s.env; }
        );

      mcpServers = lib.optionalAttrs config.programs.mcp.enable (
        lib.mapAttrs (_: toOpencodeServer) config.programs.mcp.servers
      );

      bridgeConfig = pkgs.writers.writeJSON "claude-bridge.json" {
        plugins = map (p: "${p}") (
          lib.optionals cfg.hooks.enable (
            lib.attrValues agents.build.hookPlugins ++ lib.attrValues agents.plugins
          )
        );
        path = map (p: "${p}/bin") agents.hookPackages;
        mcpServers = lib.optionalAttrs cfg.mcpServers.enable mcpServers // cfg.extraMcpServers;
        inherit (cfg) contextReminders;
      };

      bridge =
        pkgs.runCommand "opencode-claude-bridge"
          {
            nativeBuildInputs = [ pkgs.nodejs ];
            packageJson = builtins.toJSON {
              name = "claude-bridge";
              type = "module";
              exports."." = "./index.js";
            };
            passAsFile = [ "packageJson" ];
          }
          ''
            mkdir -p $out
            cp ${./claude-bridge.js} $out/claude-bridge.js
            cp ${./index.js} $out/index.js
            cp ${bridgeConfig} $out/config.json
            cp $packageJsonPath $out/package.json

            cp -r $out test && chmod -R u+w test
            cp ${./claude-bridge.test.js} test/claude-bridge.test.js
            (cd test && node --test)
          '';

      # One directory per skill: the shared ones, then each plugin's. Two
      # skills with one name fail the build rather than shadow each other.
      skills =
        pkgs.runCommand "opencode-skills"
          {
            sharedSkills = builtins.toJSON (
              lib.mapAttrs (
                name: skill:
                if lib.isString skill && !lib.hasPrefix builtins.storeDir skill then
                  pkgs.writeText "${name}-SKILL.md" skill
                else
                  "${skill}"
              ) agents.skills
            );
            pluginSources = lib.concatMapStringsSep " " (p: "${p}") (lib.attrValues agents.plugins);
            passAsFile = [ "sharedSkills" ];
            nativeBuildInputs = [ pkgs.jq ];
          }
          ''
            mkdir -p $out
            add() {
              if [ -e "$out/$1" ]; then
                echo "two skills are named $1" >&2
                exit 1
              fi
              if [ -d "$2" ]; then
                ln -s "$2" "$out/$1"
              else
                mkdir "$out/$1"
                ln -s "$2" "$out/$1/SKILL.md"
              fi
            }
            while IFS=$'\t' read -r name path; do
              add "$name" "$path"
            done < <(jq -r 'to_entries[] | [.key, .value] | @tsv' "$sharedSkillsPath")
            for source in $pluginSources; do
              for skill in "$source"/skills/*/; do
                [ -f "$skill/SKILL.md" ] || continue
                add "$(basename "$skill")" "''${skill%/}"
              done
            done
          '';

      # Each plugin's skills as `/<plugin>:<skill>` commands, and its agents.
      converted =
        pkgs.runCommand "opencode-plugin-commands"
          { nativeBuildInputs = [ (pkgs.python3.withPackages (p: [ p.pyyaml ])) ]; }
          ''
            mkdir -p $out/commands $out/agents
            ${lib.concatStrings (
              lib.mapAttrsToList (name: source: ''
                python3 ${./convert-plugin.py} ${source} ${lib.escapeShellArg "${name}:"} $out
              '') agents.plugins
            )}
          '';

      opencodeContext = ''
        ## OpenCode

        The guidance above is shared with Claude Code and uses its names. In OpenCode:

        - Tools: `Bash` is `shell`, `Write`/`Edit` are `write`/`edit`/`patch`.
        - MCP tools named `mcp__plugin_hm_<server>__<tool>` are
          `tools.<server>.<tool>` inside `execute`.
        - Skills named `<plugin>:<skill>` are loaded by `<skill>` alone, e.g.
          `save` for `claude-obsidian:save`.
        - The Claude Code hooks mentioned above run here too. Text they add arrives as
          `<context key="claude-hooks...">` blocks, and a blocked tool call fails with
          the hook's reason: follow it, don't work around it.
      '';

      context = lib.concatStringsSep "\n" (
        lib.filter (s: s != "") [
          agents.build.context
          opencodeContext
          (lib.optionalString (cfg.context != null) cfg.context)
        ]
      );
    in
    {
      options.crann.agents.opencode = {
        enable = lib.mkEnableOption "OpenCode, with crann.agents' prompt, skills, hooks, plugins and MCP servers";

        package = lib.mkPackageOption pkgs "opencode" { };

        finalPackage = lib.mkOption {
          type = lib.types.package;
          readOnly = true;
          default = package;
          defaultText = lib.literalExpression "the wrapped package";
          description = "The package as installed, with the wrapper's environment.";
        };

        freeModels.enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Offer OpenCode's free hosted models. Off by default: OpenCode falls back
            to one when no other model is configured, so prompts, and the vault notes
            the recall hook adds to them, could go to a model nobody chose.
          '';
        };

        claudeSkills.enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Let OpenCode also load skills from Claude Code's directories
            (~/.claude/skills and a project's .claude/skills). Off by default:
            this module gives OpenCode every crann skill itself, and Claude
            Code's directory would list each one twice. Turning it off also
            hides a project's own .claude/skills.
          '';
        };

        hooks.enable = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = ''
            Run crann.agents' hooks (and those of crann.agents.plugins) in
            OpenCode: PreToolUse, SessionStart, UserPromptSubmit and Stop.
          '';
        };

        mcpServers.enable = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = ''
            Register programs.mcp.servers in OpenCode. A server of the same
            name in opencode.json(c) takes precedence.
          '';
        };

        context = lib.mkOption {
          type = lib.types.nullOr lib.types.lines;
          default = null;
          description = "Text only OpenCode gets, after the shared crann.agents.context sections.";
        };

        contextReminders = lib.mkOption {
          type = lib.types.attrsOf (
            lib.types.submodule {
              options = {
                levels = lib.mkOption {
                  type = lib.types.nonEmptyListOf (
                    lib.types.submodule {
                      options = {
                        tokens = lib.mkOption {
                          type = lib.types.ints.positive;
                          description = "Context size at which to send `text`.";
                        };
                        text = lib.mkOption {
                          type = lib.types.str;
                          description = "The reminder; `{tokens}` becomes the current size.";
                        };
                      };
                    }
                  );
                  description = "Each is sent once, when the context first reaches it.";
                };
                repeat = lib.mkOption {
                  type = lib.types.nullOr lib.types.ints.positive;
                  default = null;
                  description = "Send the top level's text again every this many tokens above it.";
                };
              };
            }
          );
          default = { };
          example = lib.literalExpression ''
            {
              build = {
                levels = [
                  {
                    tokens = 150000;
                    text = "This session's context is about {tokens} tokens.";
                  }
                ];
                repeat = 100000;
              };
            }
          '';
          description = ''
            By agent name: reminders about a long session's context size (input
            plus cache read and write of its latest step), added to the session
            as an instruction entry. Main sessions only, never subagents. A
            compaction starts the levels over.
          '';
        };

        extraMcpServers = lib.mkOption {
          type = lib.types.attrsOf (lib.types.attrsOf lib.types.anything);
          default = { };
          example = lib.literalExpression ''
            {
              bridge = {
                type = "remote";
                url = "http://127.0.0.1:8789/mcp";
                headers.Authorization = "Bearer {file:/run/user/1000/secrets/token}";
                oauth = false;
              };
            }
          '';
          description = ''
            MCP servers for OpenCode only, in OpenCode's format, registered by
            the same plugin as programs.mcp.servers (so `{file:}` values are
            read at load time). For servers Claude Code shouldn't get, e.g.
            opencode-relay's bridge.
          '';
        };
      };

      config = lib.mkIf (agents.enable && cfg.enable) {
        assertions = [
          {
            assertion = lib.versionAtLeast (lib.getVersion cfg.package) "2";
            message = "crann.agents.opencode needs OpenCode 2 or later (its plugin uses the V2 API).";
          }
        ];

        programs.opencode = {
          enable = true;
          inherit package;
          inherit context;
          # Zellij's default keys take these before OpenCode sees them, so they move
          # behind the leader (ctrl+x). mkDefault: a host can override each one.
          cli.keybinds = lib.mapAttrs (_: lib.mkDefault) {
            "command.palette.show" = "<leader>p,super+k"; # ctrl+p: pane mode
            "open.menu" = "<leader>o"; # ctrl+o: session mode
            "variant.cycle" = "<leader>v"; # ctrl+t: tab mode
            "session.background" = "<leader>z"; # ctrl+b: tmux mode
          };
          mutableSettings = false;
          validateFiles.cli = true;
          # OpenCode 2 ignores tui.json; stylix still sets it, which only warns.
          tui = lib.mkForce { };
        };

        # recursive, so the directories stay writable for the user's own files.
        xdg.configFile = {
          "opencode/plugins/claude-bridge".source = bridge;
          "opencode/skills" = {
            source = skills;
            recursive = true;
          };
          "opencode/commands" = {
            source = "${converted}/commands";
            recursive = true;
          };
          "opencode/agents" = {
            source = "${converted}/agents";
            recursive = true;
          };
        };
      };
    };
}
