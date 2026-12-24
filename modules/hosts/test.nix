# Permanent test host — a single NixOS system that exercises crann's
# nixos-class modules and the integrated (useGlobalPkgs) home-manager path, plus
# a standalone homeConfigurations.test-home that exercises the homeManager-class
# modules on their own. The integrated path is deliberate: that's the case
# crann's portability rules are written for.
#
#   nix eval  .#nixosConfigurations.test.config.programs.steam.enable
#   nix eval  .#nixosConfigurations.test.config.programs.niri.enable
#   nix eval  .#nixosConfigurations.test.config.home-manager.users.test.programs.niri.settings.binds --json
#   nix build .#nixosConfigurations.test.config.system.build.toplevel
#   nix build .#homeConfigurations.test-home.activationPackage
#
# The bootloader / fileSystems / user / stateVersion below are throwaway stubs
# so a bare nixosSystem evaluates; unfree is allowed here (in the host, never in
# a feature module) because Steam is unfree.
{ inputs, config, ... }:
{
  # Standalone home-manager, exercising the homeManager-class niri module (the
  # entry point for non-NixOS home-manager). On NixOS the nixos module owns the
  # niri home config instead — see the note in the system config below.
  flake.homeConfigurations.test-home = inputs.home-manager.lib.homeManagerConfiguration {
    # Unfree is allowed here (in the host, never in a feature module) because
    # the vscode module under test pulls an unfree package.
    pkgs = import inputs.nixpkgs {
      system = "x86_64-linux";
      config.allowUnfree = true;
    };
    extraSpecialArgs = { inherit inputs; };
    modules = [
      config.flake.modules.homeManager.niri
      config.flake.modules.homeManager.stylix
      config.flake.modules.homeManager.vscode
      config.flake.modules.homeManager.agents
      config.flake.modules.homeManager.shells
      config.flake.modules.homeManager.terminal
      config.flake.modules.homeManager.git
      config.flake.modules.homeManager.kubernetes
      config.flake.modules.homeManager.helix
      config.flake.modules.homeManager.desktop
      config.flake.modules.homeManager.nix-utils
      config.flake.modules.homeManager.optnix
      config.flake.modules.homeManager.obsidian
      config.flake.modules.homeManager.remote-builder
      config.flake.modules.homeManager.yazi
      config.flake.modules.homeManager.vault-sync
      config.flake.modules.homeManager.security-news
      (
        { pkgs, ... }:
        {
          crann.niri.enable = true;
          crann.stylix.enable = true;
          crann.vscode.enable = true;
          crann.agents.enable = true;
          crann.agents.claude-obsidian.enable = true;
          crann.agents.claude-code.browser.enable = true;
          crann.agents.context.host = {
            order = 100;
            text = "- This is a test host";
          };
          crann.agents.skills.example = ''
            ---
            name: example
            description: A test skill that both CLIs should list.
            ---

            Say hello.
          '';
          crann.agents.mcp.github = {
            enable = true;
            tokenFile = "/run/secrets/github_mcp_token";
            tools = [
              "get_file_contents"
              "pull_request_read"
            ];
          };
          crann.agents.mcp.grafana = {
            enable = true;
            url = "https://grafana.example.invalid";
            tokenFile = "/run/secrets/grafana_mcp_token";
          };
          crann.agents.mcp.homeAssistant = {
            enable = true;
            url = "https://homeassistant.example.invalid/api/mcp";
            tokenFile = "/run/secrets/home_assistant_token";
          };
          crann.agents.mcp.kubernetes = {
            enable = true;
            kubeconfig = "/home/test/.kube/readonly.yaml";
          };
          crann.agents.mcp.zlib = {
            enable = true;
            proxy = "http://proxy.example.invalid:8888";
          };
          crann.agents.opencode = {
            enable = true;
            server = {
              enable = true;
              hostname = "0.0.0.0";
              passwordFile = "/run/secrets/opencode_password";
              publicUrl = "https://opencode.example.invalid";
              after = [ "sops-nix.service" ];
            };
            agents.reviewer = {
              description = "Reviews changes for correctness";
              model = "mistral/mistral-large-4";
              permissions = [
                {
                  action = "edit";
                  effect = "deny";
                }
              ];
              steps = 10;
              prompt = "Review the current changes. List findings by severity.";
            };
            relay = {
              enable = true;
              tokenFile = "/run/secrets/opencode_relay_token";
              after = [ "sops-nix.service" ];
              watch.allowTools = [
                "grafana_list_*"
                "home-assistant_search__search"
              ];
              patrols.cluster = {
                schedule = "*-*-* 08:30:00 Europe/Dublin";
                title = "Cluster patrol";
                text = "Check Argo CD apps and nodes.";
              };
              incidents.command = [
                "python3"
                "/home/test/ops/log-incident.py"
              ];
              notify = {
                enable = true;
                url = "https://homeassistant.example.invalid";
                tokenFile = "/run/secrets/home_assistant_token";
                service = "mobile_app_test";
                timeZone = "Europe/Dublin";
                quietHours = {
                  start = "00:00";
                  end = "08:00";
                };
              };
            };
          };

          crann.shells.enable = true;
          crann.shells.flakeInspectPath = "/home/test/blueprint";

          crann.terminal.enable = true;

          crann.git.enable = true;
          crann.git.userName = "test";
          crann.git.userEmail = "test@example.invalid";

          crann.kubernetes.enable = true;
          crann.kubernetes.extraPackages = [ pkgs.k3d ];

          crann.helix.enable = true;

          crann.desktop.enable = true;

          crann.nix-utils.enable = true;
          crann.nix-utils.nh.flakePath = "/home/test/blueprint";

          crann.optnix.enable = true;

          crann.obsidian.enable = true;

          # Needs crann.agents' claude-obsidian (enabled above).
          crann.vault-sync = {
            enable = true;
            remote = "ssh://git@example.org/test/vault.git";
            rerankOllamaUrl = "https://ollama.example.lan";
            search.enable = true;
          };

          crann.remote-builder.enable = true;
          crann.remote-builder.machines = [
            {
              hostName = "builder.lan";
              system = "aarch64-linux";
              sshKey = "/run/secrets/builder_ed25519";
            }
          ];

          crann.yazi.enable = true;

          crann.security-news = {
            enable = true;
            after = [ "sops-nix.service" ];
            miniflux = {
              url = "https://miniflux.example.invalid";
              categoryId = 1;
              tokenFile = "/run/secrets/miniflux_token";
            };
            relay.tokenFile = "/run/secrets/opencode_relay_token";
            randomizedDelaySec = "10min";
            advisories.repos = [
              {
                repo = "example-org/example-app";
                product = "Example App";
              }
              {
                package = "github.com/example-org/example-app";
                product = "Example App";
              }
            ];
            pending = {
              enable = true;
              repos = [ "example-org/example-deployments" ];
              tokenFile = "/run/secrets/github_issues_token";
            };
            inventory = {
              kubeconfig = "/home/test/.kube/readonly.yaml";
              products = [
                {
                  name = "Home Assistant";
                  aliases = [ "hass" ];
                }
              ];
              imageRules.argocd.aliases = [ "Argo CD" ];
            };
          };

          # Theming for the terminal module is surfaced here, on the host, not
          # baked into the module. Stylix autoEnables every target it knows
          # about; this is the seam where a host turns individual ones off.
          crann.stylix.extraSettings.targets = {
            ghostty.enable = true;
            foot.enable = true;
            kitty.enable = false;
            bat.enable = true;
            btop.enable = true;
            starship.enable = true;
            zellij.enable = true;
            # Not a terminal target: stylix autoEnables kde, whose
            # apply-plasma-theme script fails to build on this scaffold. We do not
            # run plasma, so turn it off here rather than in a feature module.
            kde.enable = false;
          };

          home.username = "test";
          home.homeDirectory = "/home/test";
          home.stateVersion = "26.05";
          # Required by home-manager's own nix.settings module (imported by
          # every home-manager config) to validate the generated nix.conf —
          # unrelated to crann.remote-builder itself, just a fixture need.
          nix.package = pkgs.nix;
        }
      )
    ];
  };

  flake.nixosConfigurations.test = inputs.nixpkgs.lib.nixosSystem {
    system = "x86_64-linux";
    specialArgs = { inherit inputs; };
    modules = [
      config.flake.modules.nixos.steam
      config.flake.modules.nixos.niri
      config.flake.modules.nixos.noctalia
      config.flake.modules.nixos.stylix
      config.flake.modules.nixos.desktop
      config.flake.modules.nixos.gdm
      config.flake.modules.nixos.k3s
      config.flake.modules.nixos.k3s-nvidia
      config.flake.modules.nixos.optnix
      config.flake.modules.nixos.remote-builder
      config.flake.modules.nixos.thunar
      config.flake.modules.nixos.telegraf-host
      inputs.home-manager.nixosModules.home-manager
      (
        { pkgs, ... }:
        {
          # --- system-level (nixos) modules under test ---
          crann.steam.enable = true;

          # k3s + the GPU add-on. Role is "server" here purely so the test
          # host doesn't also need a serverAddr; the GPU add-on's assertion
          # (k3s-nvidia requires k3s.enable) is exercised regardless of role.
          crann.k3s.enable = true;
          crann.k3s.role = "server";
          crann.k3s.tokenFile = "/run/secrets/k3s-token";
          crann.k3s.embeddedRegistry.enable = true;
          crann.k3s-nvidia.enable = true;

          # Native host Telegraf, with ZFS on and a host-added input merged in.
          crann.telegraf-host = {
            enable = true;
            environmentFile = "/run/secrets/telegraf-pg.env";
            zfs.enable = true;
            hubble.enable = true;
          };
          services.telegraf.extraConfig.inputs.prometheus = [
            { urls = [ "http://127.0.0.1:9090/metrics" ]; }
          ];

          # The nixos noctalia module contributes only the cachix substituter.
          crann.noctalia.cache.enable = true;

          # audio / bluetooth / upower / gvfs. Note this is the *nixos* class
          # `crann.desktop`; the home class has its own, set on the user below.
          crann.desktop.enable = true;

          crann.thunar.enable = true;

          # stylix ships a default scheme/fonts/cursor, so enabling it is enough.
          # extraSettings is merged last and overrides any crann default at the
          # host level — here swapping the scheme and supplying the wallpaper the
          # host wants (the image pass-through).
          crann.stylix.enable = true;
          crann.stylix.extraSettings = {
            base16Scheme = "${pkgs.base16-schemes}/share/themes/material-vivid.yaml";
            image = pkgs.fetchurl {
              url = "https://raw.githubusercontent.com/jDmacD/wallpapers/refs/heads/main/3840x1600/moon_rise.jpg";
              name = "moon_rise.jpg";
              sha256 = "sha256-0xTBpjInGsSkhjnKNQ6ZYygCGLTsehZb+o1k9mD4sgU=";
            };
          };

          # niri's system layer. This ALSO configures niri for home-manager users
          # (it injects the settings options + crann's defaults via
          # home-manager.sharedModules), so the test user below does NOT import
          # flake.modules.homeManager.niri — doing both would double-declare
          # programs.niri.*. The standalone home module is exercised separately by
          # flake.homeConfigurations.test-home.
          crann.niri.enable = true;
          crann.niri.extraSettings = {
            spawn-at-startup = [
              { command = [ "noctalia" ]; }
            ];
          };

          crann.optnix.enable = true;

          crann.gdm.enable = true;

          # Both roles at once — exercises the composability the module is
          # built for (a host can dispatch to remote builders and accept
          # builds from its own trusted clients simultaneously).
          crann.remote-builder.enable = true;
          crann.remote-builder.machines = [
            {
              hostName = "builder.lan";
              system = "aarch64-linux";
              sshKey = "/run/secrets/builder_ed25519";
            }
          ];
          crann.remote-builder.server.enable = true;
          crann.remote-builder.server.authorizedKeys = [
            "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDnim/f3xwmFw/DB9zeHtQSr9i2uKxwsiXkEgE2FdFcY test@test"
          ];

          # --- home-manager integration ---
          home-manager = {
            useGlobalPkgs = true;
            useUserPackages = true;
            extraSpecialArgs = { inherit inputs; };
            users.test = {
              imports = [
                config.flake.modules.homeManager.noctalia
                config.flake.modules.homeManager.shells
                config.flake.modules.homeManager.terminal
                config.flake.modules.homeManager.git
                config.flake.modules.homeManager.kubernetes
                config.flake.modules.homeManager.desktop
                config.flake.modules.homeManager.nix-utils
                config.flake.modules.homeManager.optnix
              ];
              # Same modules as test-home, exercised through the useGlobalPkgs
              # path this time.
              crann.noctalia.enable = true;
              # Shared desktop layer plus a host layer, so both files go
              # through `noctalia config validate` at build time.
              crann.noctalia.desktop.enable = true;
              crann.noctalia.hostSettings.wallpaper = {
                per_monitor_directories = true;
                monitor.portrait = {
                  match = "P2419H";
                  directory = "~/Pictures/Wallpapers/portrait";
                };
              };
              crann.shells.enable = true;
              crann.terminal.enable = true;
              crann.kubernetes.enable = true;
              crann.desktop.enable = true;
              crann.nix-utils.enable = true;
              crann.optnix.enable = true;
              # Identity left unset here on purpose — exercises the nullable
              # userName/userEmail path, where crann emits no user.* at all.
              crann.git.enable = true;
              # The nixos stylix module injects stylix's *home* module into each
              # user, so kde — whose apply-plasma-theme script fails to build on
              # this scaffold — is turned off here rather than system-wide.
              stylix.targets.kde.enable = false;
              home.stateVersion = "26.05";
            };
          };

          # --- throwaway host stubs so the system evaluates ---
          nixpkgs.config.allowUnfree = true;
          # This scaffold has no real GPU/driver config; suppress the
          # upstream assertion that otherwise requires one.
          hardware.nvidia-container-toolkit.suppressNvidiaDriverAssertion = true;
          # Required by home-manager's xdg.portal under the NixOS module +
          # useUserPackages (niri pulls in a portal); asserted otherwise.
          environment.pathsToLink = [
            "/share/applications"
            "/share/xdg-desktop-portal"
          ];
          users.users.test = {
            isNormalUser = true;
            home = "/home/test";
          };
          boot.loader.grub.enable = false;
          fileSystems."/" = {
            device = "none";
            fsType = "tmpfs";
          };
          system.stateVersion = "26.05";
        }
      )
    ];
  };
}
