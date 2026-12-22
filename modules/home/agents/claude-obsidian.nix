# claude-obsidian (Obsidian-vault memory) for every agent CLI: the plugin
# (skills, agents, hooks), its rules in the global prompt, a hook that blocks
# raw writes into a vault, and its portable CLI on PATH.
#
# The prompt section stays generic (no vault path, no methodology mode): the
# vault is discovered at runtime via .claude-obsidian.json /
# CLAUDE_OBSIDIAN_VAULT / current-directory discovery, per claude-obsidian's
# own compound-vault contract.
{ inputs, ... }:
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
      obsidian = cfg.claude-obsidian;

      # PreToolUse hook (Edit|Write): blocks raw writes under a claude-obsidian
      # vault's wiki/, .vault-meta/, or inbox/ directories, enforcing the rule
      # the prompt section states. The vault root is the nearest ancestor
      # directory containing .claude-obsidian.json.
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
      options.crann.agents.claude-obsidian = {
        enable = lib.mkEnableOption "the claude-obsidian plugin and its vault CLI";

        source = lib.mkOption {
          type = with lib.types; either package path;
          # claude-obsidian ships no flake.nix, so it's pulled in as a
          # flake=false input: a plain source tree, which is what a plugin
          # entry accepts. Use .outPath, not the input attrset itself: the
          # attrset only coerces to a path via __toString, which fails strict
          # `types.path` checking on older nixpkgs pins.
          default = inputs.claude-obsidian.outPath;
          defaultText = lib.literalExpression "inputs.claude-obsidian.outPath";
          description = "Source of the claude-obsidian plugin, added to crann.agents.plugins.";
        };

        blockRawVaultWrites = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = ''
            Install a PreToolUse hook that denies the agents' raw Write/Edit
            under a vault's wiki/, .vault-meta/ and inbox/, so mutations go
            through the claude-obsidian transaction core.
          '';
        };

        python.package = lib.mkOption {
          type = lib.types.package;
          default = pkgs.python311;
          defaultText = lib.literalExpression "pkgs.python311";
          description = "Python interpreter used to run claude-obsidian's portable CLI (scripts/claude-obsidian.py) and its hooks.";
        };
      };

      config = lib.mkIf (cfg.enable && obsidian.enable) {
        crann.agents = {
          plugins.claude-obsidian = obsidian.source;

          hooks.claude-obsidian-guard = lib.mkIf obsidian.blockRawVaultWrites {
            description = "Blocks raw Write/Edit into a claude-obsidian vault's wiki/, .vault-meta/ and inbox/";
            events.PreToolUse = [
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
          };

          context.claude-obsidian = {
            order = 200;
            text = claudeObsidianContext;
          };

          # The plugin's hooks call a bare python3.
          hookPackages = [ obsidian.python.package ];
        };

        home.packages = [
          # The plugin is linked under a store path that moves on every rev
          # bump, so expose the portable CLI under a stable name.
          (pkgs.writeShellScriptBin "claude-obsidian" ''
            exec ${obsidian.python.package}/bin/python3 ${obsidian.source}/scripts/claude-obsidian.py "$@"
          '')
        ];
      };
    };
}
