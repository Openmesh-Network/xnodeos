{ config, lib, ... }:
let
  cfg = config.xnode.minimal;
in
{
  options = {
    xnode.minimal = {
      enable = lib.mkEnableOption "disable unneeded default enabled options" // {
        default = true;
      };
    };
  };

  config = lib.mkIf cfg.enable {
    # Inspired by
    # https://github.com/nix-community/nixos-images/blob/main/nix/noninteractive.nix
    # https://github.com/NixOS/nixpkgs/blob/master/nixos/modules/profiles/minimal.nix
    # https://github.com/NixOS/nixpkgs/blob/master/nixos/modules/profiles/headless.nix

    system.disableInstallerTools = lib.mkDefault true;
    security.sudo.enable = lib.mkDefault false;
    documentation.enable = lib.mkDefault false;
    environment.defaultPackages = lib.mkDefault [ ];

    services.getty.enable = lib.mkDefault false;
    systemd.enableEmergencyMode = lib.mkDefault false;
    boot.kernelParams = [
      "panic=1"
      "boot.panic_on_fail"
    ];
  };
}
