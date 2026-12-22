# crann.agents: what coding-agent CLIs on this host share, defined once and
# rendered by one adapter per CLI (claude-code.nix, opencode/). Codex or
# another CLI joins by adding an adapter that reads the same options.
#
#   - MCP servers: home-manager's programs.mcp.servers (mcp.nix fills it from
#     crann.agents.mcp.*). Adapters read it with enableMcpIntegration or their
#     own translation.
#   - Global prompt: crann.agents.context.<name> sections, joined in `order`.
#   - Skills: crann.agents.skills.<name>, a SKILL.md or a skill directory.
#   - Hooks: crann.agents.hooks.<name>, in Claude Code's hooks.json format,
#     which is the format every adapter reads (OpenCode through its bridge).
#   - Plugins: crann.agents.plugins.<name>, a Claude Code plugin directory
#     (skills/, agents/, hooks/). Claude Code loads it as is; other adapters
#     take it apart.
#
# The feature modules (mcp, secret-guard, claude-obsidian, vault-sync) only
# write these options, never a CLI's own.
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
      cfg = config.crann.agents;
      jsonFormat = pkgs.formats.json { };

      sections = lib.sortOn (s: s.order) (
        lib.mapAttrsToList (name: s: s // { inherit name; }) (
          lib.filterAttrs (_: s: s.enable && s.text != "") cfg.context
        )
      );

      # A Claude Code plugin that holds only hooks: the unit every adapter
      # consumes (Claude Code as a plugin, OpenCode through its bridge).
      mkHookPlugin =
        name: hook:
        pkgs.runCommand "${name}-hooks" { } ''
          mkdir -p $out/.claude-plugin $out/hooks
          cp ${
            jsonFormat.generate "plugin.json" {
              inherit name;
              inherit (hook) version description;
            }
          } $out/.claude-plugin/plugin.json
          cp ${jsonFormat.generate "hooks.json" { hooks = hook.events; }} $out/hooks/hooks.json
        '';
    in
    {
      options.crann.agents = {
        enable = lib.mkEnableOption "crann's shared setup for coding-agent CLIs (Claude Code, OpenCode)";

        extraPackages = lib.mkOption {
          type = lib.types.listOf lib.types.package;
          default = [ pkgs.defuddle ];
          defaultText = lib.literalExpression "[ pkgs.defuddle ]";
          description = "Extra external tools available alongside the agents (e.g. defuddle, the optional HTML-to-Markdown cleaner used by claude-obsidian's defuddle skill). Replaces crann's default set.";
        };

        context = lib.mkOption {
          type = lib.types.attrsOf (
            lib.types.submodule {
              options = {
                enable = lib.mkOption {
                  type = lib.types.bool;
                  default = true;
                  description = "Whether to include this section.";
                };
                text = lib.mkOption {
                  type = lib.types.lines;
                  default = "";
                  description = "The section, as Markdown. Start it with a `##` heading unless it opens the prompt.";
                };
                order = lib.mkOption {
                  type = lib.types.int;
                  default = 1000;
                  description = "Position in the prompt; lower comes first, ties sort by name.";
                };
              };
            }
          );
          default = { };
          example = lib.literalExpression ''
            {
              host = { order = 100; text = "- Its hostname is example"; };
              secrets.text = '''
                ## Secrets
                ...
              ''';
            }
          '';
          description = ''
            Sections of the global prompt every agent CLI gets (Claude Code's
            CLAUDE.md, OpenCode's AGENTS.md). crann's own sections use orders
            100 (host), 200 (claude-obsidian), 300 (Home Assistant) and 900
            (vault-sync). An adapter appends its own CLI-specific text.
          '';
        };

        skills = lib.mkOption {
          type = lib.types.attrsOf (lib.types.either lib.types.lines lib.types.path);
          default = { };
          description = ''
            Skills for every agent CLI: inline SKILL.md content, a SKILL.md file,
            or a skill directory. The name is the skill's directory name.
          '';
        };

        hooks = lib.mkOption {
          type = lib.types.attrsOf (
            lib.types.submodule {
              options = {
                description = lib.mkOption {
                  type = lib.types.str;
                  description = "What the hooks do; shown in Claude Code's plugin list.";
                };
                version = lib.mkOption {
                  type = lib.types.str;
                  default = "1.0.0";
                  description = "Plugin version Claude Code shows.";
                };
                events = lib.mkOption {
                  inherit (jsonFormat) type;
                  example = lib.literalExpression ''
                    {
                      PreToolUse = [
                        {
                          matcher = "Bash";
                          hooks = [ { type = "command"; command = "/path/to/check"; timeout = 10; } ];
                        }
                      ];
                    }
                  '';
                  description = ''
                    The `hooks` object of a Claude Code hooks.json: event name to
                    matcher groups. Matchers use Claude Code's tool names (Bash,
                    Edit, Write, ...); the OpenCode bridge maps its tools to them.
                    The bridge supports PreToolUse, SessionStart,
                    UserPromptSubmit and Stop.
                  '';
                };
              };
            }
          );
          default = { };
          description = "Hook sets for every agent CLI. Each becomes a hooks-only Claude Code plugin named after it.";
        };

        plugins = lib.mkOption {
          type = lib.types.attrsOf (lib.types.either lib.types.package lib.types.path);
          default = { };
          description = ''
            Claude Code plugin directories (skills/, agents/, hooks/hooks.json).
            Claude Code loads each as a plugin; OpenCode gets its skills as
            skills, its agents and a command per skill under `<name>:`, and its
            hooks through the bridge.
          '';
        };

        hookPackages = lib.mkOption {
          type = lib.types.listOf lib.types.package;
          default = [ ];
          description = ''
            Packages whose bin/ the hooks need on PATH even when the agent's
            server was started without a login environment (e.g. python3 for
            claude-obsidian's hooks).
          '';
        };

        build = lib.mkOption {
          readOnly = true;
          internal = true;
          description = "Rendered forms of the shared options, for the adapters.";
          type = lib.types.attrsOf lib.types.unspecified;
        };
      };

      config = lib.mkIf cfg.enable {
        crann.agents.build = {
          context = lib.concatMapStringsSep "\n" (s: lib.removeSuffix "\n" s.text + "\n") sections;
          hookPlugins = lib.mapAttrs mkHookPlugin cfg.hooks;
        };

        home.packages = cfg.extraPackages ++ cfg.hookPackages;
      };
    };
}
