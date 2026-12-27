# security-news, home-manager class: a user timer that reads one Miniflux
# category, CISA's Known Exploited Vulnerabilities list and GitHub repository
# advisories, matches them against the cluster's running images and configured
# products, and writes a daily digest under stateDir/digest. With
# digestOnly = false, matches also go to opencode-relay
# (crann.agents.opencode.relay) as events. See packages/security-news/news.ts.
# Linux only.
{ withSystem, ... }:
{
  flake.modules.homeManager.security-news =
    {
      pkgs,
      lib,
      config,
      ...
    }:
    let
      cfg = config.crann.security-news;

      configFile = pkgs.writeText "security-news.json" (
        builtins.toJSON {
          inherit (cfg)
            stateDir
            digestOnly
            maxEntries
            maxArticleChars
            ;
          miniflux = {
            inherit (cfg.miniflux)
              url
              categoryId
              tokenFile
              generalFeeds
              quietDays
              ;
          };
          ollama = {
            inherit (cfg.ollama)
              url
              model
              numGpu
              numCtx
              numPredict
              timeoutSeconds
              ;
          };
          relay = { inherit (cfg.relay) url tokenFile source; };
          inventory = {
            kubectl = lib.getExe' cfg.inventory.kubectlPackage "kubectl";
            inherit (cfg.inventory) kubeconfig products imageRules;
          };
          kev = if cfg.kev.enable then { inherit (cfg.kev) url maxAgeDays; } else null;
          advisories =
            if cfg.advisories.repos == [ ] then
              null
            else
              { inherit (cfg.advisories) repos tokenFile minIntervalMinutes; };
          pending = if cfg.pending.enable then { inherit (cfg.pending) repos tokenFile; } else null;
        }
      );
    in
    {
      options.crann.security-news = {
        enable = lib.mkEnableOption "the security-news timer";

        package = lib.mkOption {
          type = lib.types.package;
          default = withSystem pkgs.stdenv.hostPlatform.system (
            { config, ... }: config.packages.security-news
          );
          defaultText = lib.literalExpression "crann.packages.\${system}.security-news";
          description = "The security-news package.";
        };

        schedule = lib.mkOption {
          type = lib.types.str;
          default = "hourly";
          description = "systemd OnCalendar expression.";
        };

        randomizedDelaySec = lib.mkOption {
          type = lib.types.str;
          default = "0";
          example = "10min";
          description = "systemd RandomizedDelaySec: spread each run over this long.";
        };

        after = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          example = [ "sops-nix.service" ];
          description = "User units to start after.";
        };

        stateDir = lib.mkOption {
          type = lib.types.str;
          default = "${config.xdg.stateHome}/security-news";
          defaultText = lib.literalExpression ''"''${config.xdg.stateHome}/security-news"'';
          description = "Holds the position in each source, the digests and inventory.md.";
        };

        digestOnly = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "List matches in the digest and post nothing to the relay.";
        };

        maxEntries = lib.mkOption {
          type = lib.types.ints.between 1 1000;
          default = 10;
          description = "Entries handled per source in one run; the rest wait for the next.";
        };

        maxArticleChars = lib.mkOption {
          type = lib.types.ints.positive;
          default = 12000;
          description = "Article text sent to the model. Matching reads it all.";
        };

        miniflux = {
          url = lib.mkOption {
            type = lib.types.str;
            example = "https://miniflux.example.org";
            description = "Miniflux base URL.";
          };
          categoryId = lib.mkOption {
            type = lib.types.ints.positive;
            example = 3;
            description = "ID of the category to read (`GET /v1/categories`).";
          };
          tokenFile = lib.mkOption {
            type = lib.types.str;
            example = "/run/user/1000/secrets/miniflux_token";
            description = ''
              File holding a Miniflux API key. Keys have no scopes: one has its
              user's full access, so create it for a dedicated non-admin
              Miniflux user used only for this.
            '';
          };
          generalFeeds = lib.mkOption {
            type = lib.types.attrsOf lib.types.str;
            default = {
              "home-assistant.io" = "Home Assistant";
            };
            description = ''
              Feeds that are mostly general news: the feed URL's host, without
              "www.", to the feed's own product, as named in the inventory. A
              post from one that matches only that product, with no security
              term, CVE or claim of exploitation, is listed under "Other"
              rather than as a match.
            '';
          };
          quietDays = lib.mkOption {
            type = lib.types.ints.positive;
            default = 30;
            description = ''
              The digest's feed health line names a feed whose newest entry is
              older than this.
            '';
          };
        };

        ollama = {
          url = lib.mkOption {
            type = lib.types.str;
            default = "http://127.0.0.1:11434";
            description = "Ollama base URL. Article text is sent here.";
          };
          model = lib.mkOption {
            type = lib.types.str;
            default = "qwen3.5:9b";
            description = "Installed model that extracts the fields.";
          };
          numGpu = lib.mkOption {
            type = lib.types.ints.unsigned;
            default = 8;
            description = "Layers offloaded to the GPU; low to leave room for other users of it.";
          };
          numCtx = lib.mkOption {
            type = lib.types.ints.positive;
            default = 8192;
            description = "Context window in tokens.";
          };
          numPredict = lib.mkOption {
            type = lib.types.ints.positive;
            default = 1024;
            description = "Most tokens in one answer.";
          };
          timeoutSeconds = lib.mkOption {
            type = lib.types.ints.positive;
            default = 300;
            description = "Time limit for one request.";
          };
        };

        relay = {
          url = lib.mkOption {
            type = lib.types.str;
            default = "http://127.0.0.1:8789";
            description = "opencode-relay base URL. Unused while digestOnly.";
          };
          tokenFile = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "File holding the relay's bearer token.";
          };
          source = lib.mkOption {
            type = lib.types.strMatching "[A-Za-z0-9_-]{1,40}";
            default = "security-news";
            description = "Events are posted to /event/<source>. Not one the relay treats specially.";
          };
        };

        inventory = {
          kubeconfig = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            example = "/home/alice/.kube/readonly.yaml";
            description = ''
              Kubeconfig used to list running pods' images; give it read-only
              credentials. Null leaves only `products`.
            '';
          };
          kubectlPackage = lib.mkOption {
            type = lib.types.package;
            default = pkgs.kubectl;
            defaultText = lib.literalExpression "pkgs.kubectl";
            description = "The kubectl package.";
          };
          products = lib.mkOption {
            type = lib.types.listOf (
              lib.types.submodule {
                options = {
                  name = lib.mkOption { type = lib.types.str; };
                  aliases = lib.mkOption {
                    type = lib.types.listOf lib.types.str;
                    default = [ ];
                  };
                };
              }
            );
            default = [ ];
            example = [
              {
                name = "Home Assistant";
                aliases = [ "hass" ];
              }
            ];
            description = "Software that isn't a container image. Matched as written, as whole words.";
          };
          imageRules = lib.mkOption {
            type = lib.types.attrsOf (
              lib.types.submodule {
                options = {
                  aliases = lib.mkOption {
                    type = lib.types.listOf lib.types.str;
                    default = [ ];
                    description = "Other names to match for this image.";
                  };
                  matchName = lib.mkOption {
                    type = lib.types.bool;
                    default = true;
                    description = "Match the image's own name. False with no aliases ignores the image.";
                  };
                };
              }
            );
            default = { };
            example = {
              redis = { };
              argocd.aliases = [ "Argo CD" ];
              python.matchName = false;
            };
            description = ''
              Rules by image name (the last path segment, without tag). Generic
              or very short names (python, redis, server, app …) are matched
              only when they have a rule; stateDir/inventory.md lists those
              without one.
            '';
          };
        };

        advisories = {
          repos = lib.mkOption {
            type = lib.types.listOf (
              lib.types.submodule {
                options = {
                  repo = lib.mkOption {
                    type = lib.types.nullOr (lib.types.strMatching "[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9_.-]+");
                    default = null;
                    example = "example-org/example-app";
                    description = "GitHub repository, owner/name, for its own advisories.";
                  };
                  package = lib.mkOption {
                    type = lib.types.nullOr lib.types.str;
                    default = null;
                    example = "github.com/example-org/example-app";
                    description = ''
                      Instead of repo: a package name, for GitHub's reviewed
                      advisories affecting it (`GET /advisories?affects=…`).
                      For projects that publish none in their repository.
                    '';
                  };
                  product = lib.mkOption {
                    type = lib.types.str;
                    example = "Example App";
                    description = ''
                      The product its advisories are about; they always count
                      as a match. Use an inventory name so the update lookup
                      finds it.
                    '';
                  };
                };
              }
            );
            default = [ ];
            description = ''
              Repositories or packages whose published security advisories
              are read. The first sight of one records a baseline; later new
              advisories, and changes to severity, vulnerable range or patched
              versions, are reported.
            '';
          };
          tokenFile = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = ''
              Optional file holding a GitHub token, to raise the limit of 60
              requests an hour per address. It needs no permissions.
            '';
          };
          minIntervalMinutes = lib.mkOption {
            type = lib.types.ints.positive;
            default = 360;
            description = "Least time between reads of one repository.";
          };
        };

        pending = {
          enable = lib.mkEnableOption "quoting Renovate's Dependency Dashboards for matched products";
          repos = lib.mkOption {
            type = lib.types.listOf (lib.types.strMatching "[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9_.-]+");
            default = [ ];
            example = [ "example-org/example-deployments" ];
            description = "Repositories with a Dependency Dashboard issue opened by renovate[bot].";
          };
          tokenFile = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = ''
              File holding a fine-grained GitHub token for `repos` with
              Issues: read and nothing else. Sent only to api.github.com.
            '';
          };
        };

        kev = {
          enable = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = "Also read CISA's Known Exploited Vulnerabilities list.";
          };
          url = lib.mkOption {
            type = lib.types.str;
            default = "https://www.cisa.gov/sites/default/files/feeds/known_exploited_vulnerabilities.json";
            description = "The KEV JSON feed.";
          };
          maxAgeDays = lib.mkOption {
            type = lib.types.ints.positive;
            default = 10;
            description = ''
              The digest's feed health line flags a list released longer ago
              than this.
            '';
          };
        };
      };

      config = lib.mkIf cfg.enable {
        assertions = [
          {
            assertion = pkgs.stdenv.hostPlatform.isLinux;
            message = "crann.security-news needs Linux (systemd).";
          }
          {
            assertion = cfg.inventory.kubeconfig != null || cfg.inventory.products != [ ];
            message = "crann.security-news.inventory needs a kubeconfig or products: nothing would match.";
          }
          {
            assertion = lib.all (s: (s.repo == null) != (s.package == null)) cfg.advisories.repos;
            message = "Each of crann.security-news.advisories.repos needs a repo or a package, not both.";
          }
          {
            assertion = cfg.pending.enable -> cfg.pending.tokenFile != null && cfg.pending.repos != [ ];
            message = "crann.security-news.pending needs repos and a tokenFile.";
          }
          {
            # The relay copies patrol titles to its /reports feed.
            assertion =
              !lib.elem cfg.relay.source [
                "patrol"
                "grafana"
                "escalation"
              ];
            message = "crann.security-news.relay.source must not be patrol, grafana or escalation.";
          }
        ];

        systemd.user.services.security-news = {
          Unit = {
            Description = "Match security news against what is running";
            After = cfg.after;
            Wants = cfg.after;
          };
          Service = {
            Type = "oneshot";
            ExecStart = "${lib.getExe cfg.package} ${configFile}";
          };
        };

        systemd.user.timers.security-news = {
          Unit.Description = "Read security news";
          Timer = {
            OnCalendar = cfg.schedule;
            Persistent = true;
            RandomizedDelaySec = cfg.randomizedDelaySec;
          };
          Install.WantedBy = [ "timers.target" ];
        };
      };
    };
}
