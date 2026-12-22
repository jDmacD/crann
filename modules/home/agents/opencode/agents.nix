# OpenCode agents declared in Nix: crann.agents.opencode.agents.<id> becomes
# ~/.config/opencode/agents/<id>.md (frontmatter plus the prompt as the
# body), next to the agents converted from crann.agents.plugins. Fields follow
# OpenCode V2's agent options (https://opencode.ai/docs/agents/).
{ ... }:
{
  flake.modules.homeManager.agents =
    {
      lib,
      config,
      ...
    }:
    let
      agents = config.crann.agents;
      cfg = agents.opencode.agents;

      ruleType = lib.types.submodule {
        options = {
          action = lib.mkOption { type = lib.types.str; };
          resource = lib.mkOption {
            type = lib.types.str;
            default = "*";
          };
          effect = lib.mkOption {
            type = lib.types.enum [
              "allow"
              "deny"
              "ask"
            ];
          };
        };
      };

      agentType = lib.types.submodule (
        { name, ... }:
        {
          options = {
            description = lib.mkOption {
              type = lib.types.str;
              description = "What the agent is for; shown to the model choosing a subagent.";
            };
            mode = lib.mkOption {
              type = lib.types.enum [
                "primary"
                "subagent"
                "all"
              ];
              default = "subagent";
            };
            model = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              example = "mistral/mistral-large-4";
              description = "`provider/model[#variant]`; null inherits (subagents: the parent session's model).";
            };
            permissions = lib.mkOption {
              type = lib.types.listOf ruleType;
              default = [ ];
              description = "Ordered rules appended to the global ones; the last match wins.";
            };
            steps = lib.mkOption {
              type = lib.types.nullOr lib.types.ints.positive;
              default = null;
              description = "Maximum model steps per input; the last step must answer in text.";
            };
            hidden = lib.mkOption {
              type = lib.types.bool;
              default = false;
            };
            color = lib.mkOption {
              type = lib.types.nullOr (lib.types.strMatching "#[0-9a-fA-F]{6}");
              default = null;
            };
            prompt = lib.mkOption {
              type = lib.types.lines;
              default = "";
              description = "System prompt (the file's body). Non-empty replaces the provider's base prompt.";
            };
            name = lib.mkOption {
              type = lib.types.str;
              default = name;
              readOnly = true;
              internal = true;
            };
          };
        }
      );

      render =
        a:
        let
          front = {
            inherit (a) description mode;
          }
          // lib.optionalAttrs (a.model != null) { inherit (a) model; }
          // lib.optionalAttrs (a.permissions != [ ]) { inherit (a) permissions; }
          // lib.optionalAttrs (a.steps != null) { inherit (a) steps; }
          // lib.optionalAttrs a.hidden { hidden = true; }
          // lib.optionalAttrs (a.color != null) { inherit (a) color; };
        in
        # JSON is valid YAML, so the frontmatter needs no YAML generator.
        "---\n${builtins.toJSON front}\n---\n\n${a.prompt}";
    in
    {
      options.crann.agents.opencode.agents = lib.mkOption {
        type = lib.types.attrsOf agentType;
        default = { };
        example = lib.literalExpression ''
          {
            reviewer = {
              description = "Reviews changes for correctness";
              model = "mistral/mistral-large-4";
              permissions = [ { action = "edit"; effect = "deny"; } ];
              steps = 10;
              prompt = "Review the current changes. List findings by severity.";
            };
          }
        '';
        description = "OpenCode agents, written to ~/.config/opencode/agents/<id>.md.";
      };

      config = lib.mkIf (agents.enable && agents.opencode.enable && cfg != { }) {
        xdg.configFile = lib.mapAttrs' (
          id: a: lib.nameValuePair "opencode/agents/${id}.md" { text = render a; }
        ) cfg;
      };
    };
}
