# secret-guard: a PreToolUse hook on the shell tool that denies commands which
# could print a secret into the transcript (see packages/secret-guard).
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
      sg = cfg.secretGuard;

      secretGuardConfig = pkgs.writers.writeJSON "secret-guard.json" {
        inherit (sg) extraSecretPaths extraSourcePatterns extraNeutralizers;
      };
    in
    {
      options.crann.agents.secretGuard = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = ''
            Whether to install the secret-guard hook: a PreToolUse hook on the
            shell tool (Claude Code's Bash, OpenCode's shell) that denies
            commands which read a secret (sops -d, bws secret get/list,
            secretspec get/export, decrypted secret files, /proc/<pid>/environ,
            kubectl secret output) and could print it into the transcript, e.g.
            by capturing, piping to head/cat, echoing, or redirecting stdout
            while also piping it (zsh MULTIOS). Checking by exit code, length or
            hash, and passing the value straight into a command, stay allowed.
            It reads only the command text, so it guards against mistakes
            rather than being a security boundary.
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

      config = lib.mkIf (cfg.enable && sg.enable) {
        crann.agents.hooks.secret-guard = {
          description = "Blocks Bash commands that could print a secret into the transcript";
          events.PreToolUse = [
            {
              matcher = "Bash";
              hooks = [
                {
                  type = "command";
                  command = "${lib.getExe sg.package} --config ${secretGuardConfig}";
                  timeout = 10;
                }
              ];
            }
          ];
        };
      };
    };
}
