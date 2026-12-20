# k3s, NixOS-class module. A single k3s node — server (control-plane) or
# agent (worker) — selected via `crann.k3s.role`, with the firewall holes,
# join-token secret, and the NFS client and Ceph/Rook storage prerequisites
# both roles need.
#
# Ported from two fleets that had each grown a near-duplicate copy of this:
# one selected the role from a hardcoded hostname, the other hardcoded a
# fixed agent role and server address. Neither belongs in a reusable module,
# so both became `crann.k3s.role` / `crann.k3s.serverAddr`, set per host.
# Server-only tuning (disabling traefik/flannel/kube-proxy for a Cilium CNI,
# extra --tls-san names, etc.) is likewise not baked in — it goes in
# `crann.k3s.extraFlags` on the server host.
#
# Secret management is deliberately not this module's concern — crann does
# not assume sops (or any other secret manager) is what a consumer uses.
# `crann.k3s.tokenFile` takes a plain path to the cluster join token; wire it
# to `config.sops.secrets."k3s/token".path`, agenix, or whatever the consumer
# already has.
#
# The k3s package comes from nixpkgs-multiverse, pinned to `crann.k3s.version`
# (default 1.35.9+k3s1, matching `k3s --version` on the fleet), rather than
# `pkgs.k3s`/`pkgs.k3s_1_35`: a consumer's own nixpkgs pin frequently lacks
# the minor version line a running cluster needs. The multiverse attribute is
# derived from the version (`k3s_1_35` for 1.35.x), so a host moves k3s by
# changing `version` alone, still through multiverse. `crann.k3s.package`
# stays overridable for a host that wants its own nixpkgs' build.
#
# k3s's own `eviction-hard` sets only the two disk thresholds, which drops
# kubelet's default `memory.available<100Mi`; `crann.k3s.evictionHard`
# restores it (see the option for why it is a CLI flag).
#
# `crann.k3s.gracefulShutdown` turns on the kubelet's graceful node shutdown.
# Without it a `poweroff` stops k3s.service, whose KillMode=process leaves the
# containers running until systemd's final sweep kills them, in no particular
# order and possibly after the network and NFS mounts have gone. With it the
# kubelet holds a logind delay lock and terminates pods, each with its own grace
# period, before the shutdown goes on, so a single-node reboot needs no drain.
#
# `crann.k3s.registries` is k3s's registries.yaml as Nix. It is written to the
# store and passed with `--private-registry` rather than placed in /etc, so a
# change alters ExecStart and restarts k3s on switch (k3s reads it only at
# startup). `crann.k3s.embeddedRegistry` turns on k3s's embedded Spegel
# mirror: nodes serve image layers they already hold to each other, and
# containerd falls back to the upstream registry when no peer has them. The
# flag is server-only (agents follow the server), but every node needs the
# mirror entries, so enable it on all hosts of a cluster.
{ inputs, ... }:
{
  flake.modules.nixos.k3s =
    {
      pkgs,
      lib,
      config,
      ...
    }:
    let
      cfg = config.crann.k3s;
      # JSON is valid YAML. writeText avoids pkgs.formats.yaml's remarshal, whose
      # Python closure isn't cached for overlaid nixpkgs (the nix-pi Pi 5 hosts
      # built it from source on first deploy).
      registriesFile = pkgs.writeText "registries.yaml" (builtins.toJSON cfg.registries);
      # k3s's kubelet drop-in directory (`--config-dir`), under the default data dir.
      kubeletDropInDir = "/var/lib/rancher/k3s/agent/etc/kubelet.conf.d";
      shutdownDropIn = pkgs.writeText "50-crann-graceful-shutdown.conf" (
        builtins.toJSON {
          apiVersion = "kubelet.config.k8s.io/v1beta1";
          kind = "KubeletConfiguration";
          shutdownGracePeriod = "${toString cfg.gracefulShutdown.gracePeriod}s";
          shutdownGracePeriodCriticalPods = "${toString cfg.gracefulShutdown.criticalPodsGracePeriod}s";
        }
      );
      # "1.35.9+k3s1" -> "k3s_1_35", the nixpkgs attribute for that minor line.
      attr = "k3s_" + lib.replaceStrings [ "." ] [ "_" ] (lib.versions.majorMinor cfg.version);
      # `%%` because the flags end up in ExecStart, where `%` is a systemd specifier.
      evictionFlag = lib.optional (cfg.evictionHard != { }) (
        "--kubelet-arg=eviction-hard="
        + lib.concatStringsSep "," (
          lib.mapAttrsToList (k: v: "${k}<${lib.replaceStrings [ "%" ] [ "%%" ] v}") cfg.evictionHard
        )
      );
    in
    {
      imports = [ inputs.multiverse.nixosModules.default ];

      options.crann.k3s = {
        enable = lib.mkEnableOption "the k3s Kubernetes distribution";

        version = lib.mkOption {
          type = lib.types.str;
          default = "1.35.9+k3s1";
          example = "1.35.8+k3s1";
          description = ''
            The k3s version to pin through nixpkgs-multiverse. Must be a version
            multiverse's index has for the matching `k3s_<major>_<minor>`
            attribute.
          '';
        };

        package = lib.mkOption {
          type = lib.types.package;
          default = config.multiverse.pinned.${attr};
          defaultText = lib.literalExpression "config.multiverse.pinned.k3s_<major>_<minor> (from crann.k3s.version)";
          description = ''
            The k3s package to use. Defaults to `version`, pinned via
            nixpkgs-multiverse rather than the consumer's own nixpkgs.
          '';
        };

        role = lib.mkOption {
          type = lib.types.enum [
            "server"
            "agent"
          ];
          default = "server";
          description = "Whether this node is a k3s server (control-plane) or agent (worker).";
        };

        serverAddr = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "https://tpi01.lan:6443";
          description = "The k3s server URL agents join. Required when role is \"agent\"; ignored for servers.";
        };

        tokenFile = lib.mkOption {
          type = lib.types.nullOr lib.types.path;
          default = null;
          example = lib.literalExpression ''config.sops.secrets."k3s/token".path'';
          description = ''
            Path to the cluster join token shared by every node. Sourced
            from whatever secret manager the consumer already uses — this
            module has no opinion on it.
          '';
        };

        extraFlags = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          example = [
            "--disable=traefik"
            "--flannel-backend=none"
            "--tls-san foo.lan"
          ];
          description = "Extra flags appended after the base --node-name, eviction and registry flags.";
        };

        evictionHard = lib.mkOption {
          type = lib.types.attrsOf lib.types.str;
          default = {
            "memory.available" = "100Mi";
            "imagefs.available" = "5%";
            "nodefs.available" = "5%";
          };
          description = ''
            kubelet's hard eviction thresholds, passed as
            `--kubelet-arg=eviction-hard=...`. k3s sets only the two disk
            thresholds, which drops kubelet's default `memory.available<100Mi`;
            the default restores it and repeats k3s's disk thresholds, since the
            flag replaces the whole map. A CLI flag rather than kubelet config,
            because k3s writes its defaults to a kubelet.conf.d drop-in that
            would override it. Set to `{ }` to leave k3s's defaults alone.
          '';
        };

        gracefulShutdown = {
          enable = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = ''
              The kubelet's graceful node shutdown: on poweroff or reboot it
              terminates pods, each with its own grace period, before the
              system goes down. Writes the grace periods to a kubelet drop-in
              after k3s's own (which sets them to 0s) and logind's
              `InhibitDelayMaxSec` to match.
            '';
          };

          gracePeriod = lib.mkOption {
            type = lib.types.ints.positive;
            default = 120;
            description = ''
              Seconds the shutdown is delayed for all pods together
              (`shutdownGracePeriod`). A pod gets the smaller of its own
              `terminationGracePeriodSeconds` and this minus
              `criticalPodsGracePeriod`.
            '';
          };

          criticalPodsGracePeriod = lib.mkOption {
            type = lib.types.ints.unsigned;
            default = 30;
            description = ''
              Seconds of `gracePeriod` kept for critical pods
              (`system-cluster-critical`, `system-node-critical`), which stop
              after the others (`shutdownGracePeriodCriticalPods`).
            '';
          };
        };

        registries = lib.mkOption {
          type = (pkgs.formats.json { }).type;
          default = { };
          example = {
            mirrors."docker.io".endpoint = [ "https://mirror.example.lan:5000" ];
          };
          description = ''
            Contents of k3s's registries.yaml (`mirrors`, `configs`), passed
            with `--private-registry`. Left empty, k3s reads
            /etc/rancher/k3s/registries.yaml as usual.
          '';
        };

        embeddedRegistry = {
          enable = lib.mkEnableOption ''
            k3s's embedded registry mirror (Spegel), which shares image layers
            between nodes. Enable it on every node of the cluster: servers get
            `--embedded-registry`, and all nodes get mirror entries for
            `embeddedRegistry.mirrors`
          '';

          mirrors = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [
              "docker.io"
              "ghcr.io"
              "quay.io"
              "registry.k8s.io"
              "lscr.io"
              "nvcr.io"
              "public.ecr.aws"
            ];
            description = ''
              Registries whose images are shared between nodes. Each becomes an
              empty `mirrors` entry in `registries`, which leaves the upstream
              registry as the fallback endpoint.
            '';
          };
        };

        ceph.enable = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Bind-mount /lib/modules and enable nbd — required for Ceph/Rook storage on this node.";
        };

        nfs.enable = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = ''
            Install the NFS client (`mount.nfs`, rpcbind) so kubelet can mount
            pods' `nfs` volumes. Without it the mount fails with "mount program
            didn't pass remote address".
          '';
        };
      };

      config = lib.mkIf cfg.enable (
        lib.mkMerge [
          {
            assertions = [
              {
                assertion = cfg.role == "agent" -> cfg.serverAddr != null;
                message = "crann.k3s: serverAddr must be set when role is \"agent\".";
              }
              {
                assertion =
                  cfg.gracefulShutdown.enable
                  -> cfg.gracefulShutdown.criticalPodsGracePeriod < cfg.gracefulShutdown.gracePeriod;
                message = "crann.k3s: gracefulShutdown.criticalPodsGracePeriod must be less than gracePeriod.";
              }
              {
                assertion = cfg.tokenFile != null;
                message = "crann.k3s: tokenFile must be set to the cluster join token's path.";
              }
            ];

            crann.k3s.registries = lib.mkIf cfg.embeddedRegistry.enable {
              mirrors = lib.genAttrs cfg.embeddedRegistry.mirrors (_: { });
            };

            multiverse.enable = true;
            multiverse.pins.${attr} = cfg.version;

            networking.firewall.enable = false;
            networking.firewall.checkReversePath = false;
            networking.firewall.allowedTCPPorts = [
              6443 # k3s API server
              10250 # metrics port
              4240 # cilium health
              443
              80
            ]
            ++ lib.optional cfg.embeddedRegistry.enable 5001; # spegel p2p
            networking.firewall.allowedUDPPorts = [
              8472 # flannel/cilium vxlan (inter-node networking)
            ];

            services.k3s = {
              enable = true;
              package = cfg.package;
              role = cfg.role;
              tokenFile = cfg.tokenFile;
              serverAddr = lib.mkIf (cfg.role == "agent") cfg.serverAddr;
              extraFlags = toString (
                [ "--node-name ${config.networking.hostName}" ]
                ++ evictionFlag
                ++ lib.optional (cfg.registries != { }) "--private-registry=${registriesFile}"
                ++ lib.optional (cfg.embeddedRegistry.enable && cfg.role == "server") "--embedded-registry"
                ++ cfg.extraFlags
              );
            };
          }
          (lib.mkIf cfg.gracefulShutdown.enable {
            # The grace periods are kubelet config only (the CLI flags are gone),
            # and k3s's own drop-in, 00-k3s-defaults.conf, sets both to 0s. Drop-ins
            # override the --config file, so nixpkgs' services.k3s.gracefulNodeShutdown
            # (passed as --kubelet-arg=config=) would lose to it. A drop-in that sorts
            # after k3s's wins. Installed before each start, since k3s creates the
            # directory; a change alters ExecStartPre and restarts k3s on switch.
            systemd.services.k3s.preStart = ''
              install -D -m 0600 ${shutdownDropIn} ${kubeletDropInDir}/50-crann-graceful-shutdown.conf
            '';
            # logind caps a delay lock at InhibitDelayMaxSec (default 5 s). The
            # kubelet would otherwise write its own logind.conf.d drop-in.
            services.logind.settings.Login.InhibitDelayMaxSec = cfg.gracefulShutdown.gracePeriod;
          })
          (lib.mkIf cfg.nfs.enable {
            boot.supportedFilesystems.nfs = true;
          })
          (lib.mkIf cfg.ceph.enable {
            fileSystems."/lib/modules" = {
              device = "/run/booted-system/kernel-modules/lib/modules";
              fsType = "none";
              options = [ "bind" ];
              depends = [ "/run/booted-system/kernel-modules/lib/modules" ];
            };
            programs.nbd.enable = true;
            environment.systemPackages = [ pkgs.lvm2 ];
          })
        ]
      );
    };
}
