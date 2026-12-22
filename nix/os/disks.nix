{ inputs }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.xnode;
  disks = lib.splitString "\n" (builtins.readFile "${cfg.xnode-config}/disks");
in
{
  imports = [
    inputs.disko.nixosModules.default
  ];

  config = lib.mkMerge [
    {
      boot.initrd.supportedFilesystems.vfat = true;
      boot.initrd.services.udev.rules = ''
        SUBSYSTEM=="block", KERNEL=="dm-*", ATTR{dm/name}=="disk[0-9]*", SYMLINK+="xnode-root"
      '';
      services.udev.extraRules = ''
        SUBSYSTEM=="block", KERNEL=="dm-*", ATTR{dm/name}=="disk[0-9]*", SYMLINK+="xnode-root"
      '';

      fileSystems = {
        "/" = {
          device = "/dev/xnode-root";
          fsType = "btrfs";
          options = [
            "lazytime"
            "noatime"
            "compress-force=zstd:1"
            "subvol=root"
            "degraded"
            "user_subvol_rm_allowed"
          ];
        };
        "/nix" = {
          device = "/dev/xnode-root";
          fsType = "btrfs";
          options = [
            "lazytime"
            "noatime"
            "compress-force=zstd:1"
            "subvol=nix"
            "degraded"
          ];
        };
        "/boot" = {
          device = "/dev/xnode-root";
          fsType = "btrfs";
          options = [
            "lazytime"
            "noatime"
            "compress-force=zstd:1"
            "subvol=boot"
            "degraded"
          ];
        };
      };
    }
    {
      disko.devices = {
        disk = builtins.listToAttrs (
          lib.lists.imap0 (
            index: disk:
            let
              disk-parts = lib.splitString " " disk;
              path = lib.elemAt disk-parts 0;
              volume-key = lib.elemAt disk-parts 1;
            in
            {
              name = "disk${builtins.toString index}";
              value = {
                device = "/dev/${path}";
                type = "disk";
                content = {
                  type = "gpt";
                  partitions = {
                    ESP = {
                      size = "1G";
                      type = "EF00";
                      content = {
                        type = "filesystem";
                        format = "vfat";
                        extraArgs = [
                          "-n"
                          "EFI"
                        ];
                        mountpoint = "/boot${builtins.toString index}";
                        mountOptions = [
                          "umask=0077"
                        ];
                      };
                    };
                    LUKS = {
                      size = "100%";
                      content = {
                        type = "luks";
                        name = "disk${builtins.toString index}";
                        passwordFile = "/tmp/secret.key";
                        settings = {
                          allowDiscards = true;
                          bypassWorkqueues = true;
                          crypttabExtraOpts = [
                            "tpm2-device=auto"
                            "fixate-volume-key=${volume-key}"
                            "nofail"
                          ];
                        };
                      };
                    };
                  };
                };
              };
            }
          ) disks
        );
      };
    }
    {
      services.btrfs.autoScrub = {
        enable = true;
        fileSystems = [ "/" ];
      };

      services.beesd.filesystems."ROOT".spec = "/dev/xnode-root";

      systemd.services.esp-sync = {
        wantedBy = [ "multi-user.target" ];
        description = "Sync /boot to all ESPs";
        serviceConfig = {
          Type = "notify";
          NotifyAccess = "all";
        };
        path = [
          pkgs.inotify-tools
          config.systemd.package
          pkgs.util-linux
          pkgs.rsync
        ];
        script = ''
          inotifywait --monitor --recursive --event close_write,create,delete,moved_to,moved_from /boot/ 2> >( 
            # Wait for readiness message
            while read line; do
              echo "$line" >&2
              if [ "$line" = "Watches established." ]; then
                systemd-notify --ready
              fi
            done
          ) | while read line; do 
            if [ -z "$debounce" ]; then
              debounce=1
              echo "TRIGGER: $line"
              (
                sleep 0.01
                debounce=
                ${lib.readFile ./scripts/esp-sync.sh}
              ) &
            else
              echo "DEBOUNCED: $line"
            fi
          done
        '';
      };
    }
  ];
}
