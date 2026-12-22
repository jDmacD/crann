# k3s-nvidia, NixOS-class module. Lets a k3s agent run GPU pods through the
# NVIDIA container runtime in CDI mode. Layers on `crann.k3s` (asserted
# enabled), since GPU support is optional. The driver itself is the host's
# business (`hardware.nvidia.*`); this module needs one to be present.
#
# How it fits together:
#
# - `hardware.nvidia-container-toolkit` (nixpkgs) generates a CDI spec for
#   the host's GPUs at boot (/run/cdi/nvidia-container-toolkit.json, unit
#   nvidia-container-toolkit-cdi-generator). The spec lists the device
#   nodes, the driver libraries under /nix/store and the hooks, with paths
#   that are right for NixOS.
# - The toolkit's runtimes go on k3s's service PATH. k3s looks the binaries
#   up there at start (pkg/agent/containerd/runtimes.go) and registers the
#   `nvidia`, `nvidia-cdi` and `nvidia-experimental` handlers in the
#   containerd config it generates itself, in containerd 2's v3 format.
#   No containerd template: an earlier version of this module wrote
#   config.toml.tmpl with the v2 plugin path, which made k3s fall back to
#   a v2 config on containerd 2.
# - /etc/nvidia-container-runtime/config.toml sets mode = "cdi", so the
#   `nvidia` handler (the RuntimeClass k3s ships) resolves devices from the
#   CDI spec as well. Its default, "auto", picks legacy mode, which calls
#   nvidia-container-cli and ldconfig and doesn't work on NixOS: pods got
#   the driver libraries but no nvidia-smi.
#
# In a pod, NVIDIA_VISIBLE_DEVICES then names CDI devices of kind
# nvidia.com/gpu: `all`, an index such as `0` (the spec's default
# device-name-strategy), or a full name such as `nvidia.com/gpu=all`.
#
# Not set here: the node label the device plugin's affinity looks for
# (`nvidia.com/gpu.present=true`). k3s applies --node-label only when a node
# first registers, so an existing node needs `kubectl label`.
{ ... }:
{
  flake.modules.nixos.k3s-nvidia =
    {
      pkgs,
      lib,
      config,
      ...
    }:
    let
      cfg = config.crann.k3s-nvidia;
      tools = lib.getOutput "tools" cfg.package;
    in
    {
      options.crann.k3s-nvidia = {
        enable = lib.mkEnableOption "the NVIDIA container runtime (CDI mode) for k3s GPU workloads";

        package = lib.mkPackageOption pkgs "nvidia-container-toolkit" { };
      };

      config = lib.mkIf cfg.enable {
        assertions = [
          {
            assertion = config.crann.k3s.enable;
            message = "crann.k3s-nvidia requires crann.k3s.enable = true.";
          }
        ];

        hardware.nvidia-container-toolkit = {
          enable = true;
          package = cfg.package;
          mount-nvidia-executables = true;
        };

        systemd.services.k3s = {
          # k3s registers the nvidia runtimes it finds on its own PATH.
          path = [ tools ];
          # Start k3s after the CDI spec exists, so the first GPU pods
          # after a boot find their devices.
          wants = [ "nvidia-container-toolkit-cdi-generator.service" ];
          after = [ "nvidia-container-toolkit-cdi-generator.service" ];
        };

        environment.etc."nvidia-container-runtime/config.toml".text = ''
          [nvidia-container-runtime]
          mode = "cdi"

          [nvidia-container-runtime.modes.cdi]
          default-kind = "nvidia.com/gpu"
          spec-dirs = ["/etc/cdi", "/var/run/cdi"]
        '';

        # The earlier version's template is a symlink the NixOS k3s module
        # leaves behind when containerdConfigTemplate goes back to null; k3s
        # would keep rendering it (v2, old toolkit path). Remove it unless a
        # host sets its own template.
        systemd.tmpfiles.rules = lib.mkIf (config.services.k3s.containerdConfigTemplate == null) [
          "r /var/lib/rancher/k3s/agent/etc/containerd/config.toml.tmpl"
        ];

        environment.systemPackages = [ tools ];
      };
    };
}
