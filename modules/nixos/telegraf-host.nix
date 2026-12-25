# Host metrics from a native Telegraf, written to the TimescaleDB `metrics`
# database (PostgreSQL output) as the catalogue's Telegraf DaemonSet does, so
# the tables and queries are shared. Moved here from blueprint's troi module
# so nix-pi's pi04/pi05 can use it too (blueprint isn't a flake input of
# anything).
#
# Why native rather than the DaemonSet's host inputs: it keeps reporting while
# the cluster or the pod is down, and it reads what a pod can't read well:
# SMART, ZFS and systemd units. The catalogue's DaemonSet drops its own host
# inputs for these hosts (telegraf/helm/values.yaml, NATIVE_HOSTS).
#
# Inputs: cpu, mem, system, temp, disk, diskio, net and ethtool with the
# DaemonSet's settings; SMART every 5 min (`smart.enable`); failed or inactive
# services (`systemd_units`); ZFS pool health and ARC/dataset stats
# (`zfs.enable`); the Hubble port-distribution metric from the node's own
# Cilium agent (`hubble.enable`); NVIDIA GPU samples from the host's
# nvidia-smi (`nvidia.enable`); and OpenCode token usage from a user's
# database (`opencodeUsage.enable`). A host adds its own inputs, or extends
# these, through `services.telegraf.extraConfig.inputs.<name>` (merged with
# this module's). Give `inputs.exec`, `inputs.prometheus` and
# `processors.starlark` as lists: this module uses them, and lists concatenate
# where attrsets would merge into one table.
#
# Secret management isn't this module's concern: `environmentFile` is a plain
# path holding `PGPASSWORD=...` (sops template, agenix, ...). The rest of the
# libpq connection is set from the `database` options.
{ withSystem, ... }:
{
  flake.modules.nixos.telegraf-host =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.crann.telegraf-host;
      smartctl = "${pkgs.smartmontools}/bin/smartctl";
      nvme = "${pkgs.nvme-cli}/bin/nvme";
      zpool = "${config.boot.zfs.package}/bin/zpool";

      # The one command telegraf may run as the database's owner: sudo matches
      # the arguments exactly, so it can't be pointed at anything else.
      usageCommand = [
        "${cfg.opencodeUsage.package}/bin/opencode-usage"
        "export"
      ]
      ++ lib.concatMap (db: [
        "--db"
        db
      ]) cfg.opencodeUsage.databases;
      usageExec = [
        "/run/wrappers/bin/sudo"
        "-n"
        "-u"
        cfg.opencodeUsage.user
      ]
      ++ usageCommand;

      # Pool health for inputs.exec, as Influx line protocol (table zpool).
      # inputs.zfs only reads per-dataset objset stats on OpenZFS >= 2.1, not
      # pool state. healthy is 1 only for ONLINE; the error counts are the
      # pool's top-level read/write/checksum columns in `zpool status`.
      zpoolMetrics = pkgs.writeShellScript "telegraf-zpool" ''
        ${zpool} list -Hp -o name,health,size,allocated,free,capacity,fragmentation |
          while IFS=$'\t' read -r name health size alloc free cap frag; do
            healthy=0
            [ "$health" = ONLINE ] && healthy=1
            fields="health=\"$health\",healthy=''${healthy}i,size=''${size}i,allocated=''${alloc}i,free=''${free}i,capacity=''${cap}i"
            [ "$frag" != "-" ] && fields="$fields,fragmentation=''${frag}i"
            errors=$(${zpool} status -p "$name" | ${pkgs.gawk}/bin/awk -v p="$name" '$1 == p && NF >= 5 { print $3, $4, $5; exit }')
            if [ -n "$errors" ]; then
              read -r r w c <<< "$errors"
              fields="$fields,read_errors=''${r}i,write_errors=''${w}i,checksum_errors=''${c}i"
            fi
            echo "zpool,pool=$name $fields"
          done
      '';
    in
    {
      options.crann.telegraf-host = {
        enable = lib.mkEnableOption "a native Telegraf writing host metrics to TimescaleDB";

        environmentFile = lib.mkOption {
          type = lib.types.path;
          example = lib.literalExpression ''config.sops.templates."telegraf-pg.env".path'';
          description = ''
            Environment file with `PGPASSWORD=...` for the database user (and
            optionally any other libpq variable, which overrides `database`).
            Must be readable by the `telegraf` user.
          '';
        };

        database = {
          host = lib.mkOption {
            type = lib.types.str;
            default = "timescaledb.lan.jtec.xyz";
            description = "PostgreSQL host (PGHOST).";
          };
          port = lib.mkOption {
            type = lib.types.port;
            default = 5432;
            description = "PostgreSQL port (PGPORT).";
          };
          name = lib.mkOption {
            type = lib.types.str;
            default = "metrics";
            description = "Database (PGDATABASE).";
          };
          user = lib.mkOption {
            type = lib.types.str;
            default = "telegraf";
            description = "Database user (PGUSER).";
          };
          sslMode = lib.mkOption {
            type = lib.types.str;
            default = "require";
            description = "PGSSLMODE.";
          };
        };

        interfaces = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ "lan*" ];
          example = [ "end*" ];
          description = "NIC name globs for inputs.net and inputs.ethtool.";
        };

        bufferLimit = lib.mkOption {
          type = lib.types.ints.positive;
          default = 100000;
          description = ''
            `metric_buffer_limit`. Larger than the DaemonSet's 20000: the
            database is in the cluster, so this holds about an hour of a host's
            metrics through a cluster outage.
          '';
        };

        smart.enable = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Drive health every 5 min (tables smart_device, smart_attribute).";
        };

        hubble.enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Scrape the node's Cilium agent (host network, `127.0.0.1:9965`)
            for `hubble_port_distribution_total` every 5 min into table
            `hubble`, keeping only cross-namespace pairs (catalogue: evidence
            for CiliumNetworkPolicy allowlists). The cilium Helm values must
            enable the port-distribution metric.
          '';
        };

        nvidia.enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            NVIDIA GPU samples every 30 s from the driver's nvidia-smi (table
            `nvidia_smi`: power draw, P-state, GPU/encoder/decoder use, memory).
            Needs the NVIDIA driver (`hardware.nvidia`) on the host.
          '';
        };

        zfs.enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "ZFS pool health (table zpool), ARC and per-dataset I/O (zfs, zfs_pool).";
        };

        opencodeUsage = {
          enable = lib.mkEnableOption ''
            OpenCode token usage every minute (tables opencode_usage,
            opencode_cap, opencode_exporter). Telegraf runs the exporter as
            `user` through one sudo rule; only numbers and identifiers are
            read from the database, never conversation text'';

          user = lib.mkOption {
            type = lib.types.str;
            example = "alice";
            description = "Who runs OpenCode: the exporter runs as this user.";
          };

          databases = lib.mkOption {
            # No spaces or sudoers metacharacters: these go into the sudo rule.
            type = lib.types.nonEmptyListOf (lib.types.strMatching "/[A-Za-z0-9._/-]+");
            default = [
              "${config.users.users.${cfg.opencodeUsage.user}.home}/.local/share/opencode/opencode.db"
            ];
            defaultText = lib.literalExpression ''[ "<user's home>/.local/share/opencode/opencode.db" ]'';
            description = "OpenCode databases, with distinct file names (the `db` tag).";
          };

          package = lib.mkOption {
            type = lib.types.package;
            default = withSystem pkgs.stdenv.hostPlatform.system (
              { config, ... }: config.packages.opencode-usage
            );
            defaultText = lib.literalExpression "crann.packages.\${system}.opencode-usage";
            description = "The exporter.";
          };
        };
      };

      config = lib.mkIf cfg.enable {
        services.telegraf = {
          enable = true;
          environmentFiles = [ cfg.environmentFile ];
          extraConfig = {
            # As the DaemonSet (catalogue telegraf/helm/values.yaml).
            agent = {
              interval = "60s";
              round_interval = true;
              metric_batch_size = 1000;
              metric_buffer_limit = cfg.bufferLimit;
              collection_jitter = "5s";
              flush_interval = "60s";
              flush_jitter = "10s";
              omit_hostname = false;
              skip_processors_after_aggregators = true;
            };

            outputs.postgresql = {
              # Empty: libpq takes the connection from the PG* environment.
              connection = "";
              startup_error_behavior = "retry";
              tags_as_foreign_keys = true;
              timestamp_column_type = "timestamp with time zone";
              # New tables become compressed hypertables with 30-day retention.
              create_templates = [
                "CREATE TABLE {{ .table }} ({{ .columns }})"
                "SELECT create_hypertable({{ .table|quoteLiteral }}, by_range('time', INTERVAL '1 day'))"
                "ALTER TABLE {{ .table }} SET (timescaledb.compress, timescaledb.compress_segmentby = 'tag_id', timescaledb.compress_orderby = 'time DESC')"
                "SELECT add_compression_policy({{ .table|quoteLiteral }}, INTERVAL '2 days')"
                "SELECT add_retention_policy({{ .table|quoteLiteral }}, INTERVAL '30 days')"
              ];
            };

            # Keep only cross-namespace hubble series: same-namespace traffic
            # stays allowed by any policy, and host-sourced traffic (kubelet
            # probes, the node itself) is always admitted by Cilium.
            processors = lib.mkIf cfg.hubble.enable {
              starlark = [
                {
                  namepass = [ "hubble" ];
                  source = ''
                    def namespace(peer):
                        # <ns>/<workload> for local pods, <ns> for remote ones,
                        # reserved:... for everything else. Single quotes and no
                        # empty strings: Telegraf's TOML parser rejects double
                        # quotes here, and two single quotes end this Nix string.
                        if not peer or peer.startswith('reserved:'):
                            return None
                        return peer.split('/')[0]

                    def apply(metric):
                        src = metric.tags.get('source')
                        if src == 'reserved:host':
                            return None
                        ns = namespace(src)
                        if ns != None and ns == namespace(metric.tags.get('destination')):
                            return None
                        return metric
                  '';
                }
              ];
            };

            inputs = lib.mkMerge [
              {
                # --- the DaemonSet's host inputs, same settings ---
                cpu = {
                  interval = "10s";
                  percpu = false;
                  totalcpu = true;
                  collect_cpu_time = false;
                  report_active = true;
                };
                mem = { };
                system = { };
                temp = {
                  metric_format = "v2";
                  add_device_tag = true;
                  interval = "10s";
                };
                disk = {
                  ignore_fs = [
                    "tmpfs"
                    "devtmpfs"
                    "devfs"
                    "iso9660"
                    "overlay"
                    "aufs"
                    "squashfs"
                    "nsfs"
                    "ramfs"
                    "efivarfs"
                    "fuse.lxcfs"
                  ];
                  tagdrop.path = [
                    "/var/lib/kubelet/*"
                    "/var/lib/rancher/*"
                    "/run/*"
                    "/nix/store"
                    "/export/*"
                  ];
                };
                diskio = {
                  interval = "10s";
                  devices = [
                    "sd?"
                    "sd?[0-9]"
                    "nvme?n?"
                    "nvme?n?p?"
                    "mmcblk?"
                  ];
                  skip_serial_number = true;
                };
                net.interfaces = cfg.interfaces;
                ethtool = {
                  interface_include = cfg.interfaces;
                  fieldinclude = [
                    "*err*"
                    "*crc*"
                    "*fcs*"
                    "*missed*"
                    "*drop*"
                  ];
                  fieldexclude = [
                    "rxq*"
                    "txq*"
                  ];
                };

                # --- beyond the DaemonSet ---
                # Failed or inactive services (table systemd_units).
                systemd_units = {
                  interval = "300s";
                  unittype = "service";
                };
              }
              (lib.mkIf cfg.smart.enable {
                # Scans every drive; smartctl runs through sudo (rule below).
                smart = {
                  interval = "300s";
                  use_sudo = true;
                  path_smartctl = smartctl;
                  path_nvme = nvme;
                  attributes = true;
                };
              })
              (lib.mkIf cfg.hubble.enable {
                # Forwarded, non-reply flows by protocol and destination port,
                # source and destination as "<ns>/<workload>" (pods on this
                # node), "<ns>" (pods elsewhere) or a reserved identity. The
                # counters reset when the agent restarts and a flow crossing
                # nodes is counted on both, so only which pairs exist matters.
                prometheus = [
                  {
                    urls = [ "http://127.0.0.1:9965/metrics" ];
                    interval = "300s";
                    metric_version = 2;
                    name_override = "hubble";
                    fieldinclude = [ "hubble_port_distribution_total" ];
                    taginclude = [
                      "host"
                      "protocol"
                      "port"
                      "source"
                      "destination"
                    ];
                  }
                ];
              })
              (lib.mkIf cfg.nvidia.enable {
                nvidia_smi = {
                  bin_path = "${lib.getBin config.hardware.nvidia.package}/bin/nvidia-smi";
                  interval = "30s";
                  timeout = "10s";
                  # Per-process rows aren't needed; keep the per-GPU table.
                  namepass = [ "nvidia_smi" ];
                };
              })
              (lib.mkIf cfg.zfs.enable {
                exec = [
                  {
                    # One argv array per command (a plain string is deprecated since 1.39).
                    commands = [ [ "${zpoolMetrics}" ] ];
                    data_format = "influx";
                    timeout = "10s";
                  }
                ];
                zfs = {
                  poolMetrics = true;
                  datasetMetrics = true;
                };
              })
              (lib.mkIf cfg.opencodeUsage.enable {
                exec = [
                  {
                    commands = [ usageExec ];
                    data_format = "influx";
                    interval = "60s";
                    # The first run backfills 27 days.
                    timeout = "50s";
                  }
                ];
              })
            ];
          };
        };

        systemd.services.telegraf = {
          environment = {
            PGHOST = cfg.database.host;
            PGPORT = toString cfg.database.port;
            PGDATABASE = cfg.database.name;
            PGUSER = cfg.database.user;
            PGSSLMODE = cfg.database.sslMode;
          };
          path = lib.mkIf cfg.smart.enable [ "/run/wrappers" ]; # sudo, for inputs.smart
        };

        security.sudo.extraRules = lib.mkMerge [
          # smartctl needs raw device access; allow exactly these two binaries.
          (lib.mkIf cfg.smart.enable [
            {
              users = [ "telegraf" ];
              commands =
                map
                  (command: {
                    inherit command;
                    options = [ "NOPASSWD" ];
                  })
                  [
                    smartctl
                    nvme
                  ];
            }
          ])
          # The usage exporter, as the database's owner, with these arguments only.
          (lib.mkIf cfg.opencodeUsage.enable [
            {
              users = [ "telegraf" ];
              runAs = cfg.opencodeUsage.user;
              commands = [
                {
                  command = lib.concatStringsSep " " usageCommand;
                  options = [ "NOPASSWD" ];
                }
              ];
            }
          ])
        ];
      };
    };
}
