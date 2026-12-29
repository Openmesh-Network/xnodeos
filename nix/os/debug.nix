{ config, lib, ... }:
let
  cfg = config.xnode;
  debug =
    if (builtins.pathExists "${cfg.xnode-config}/debug") then
      builtins.readFile "${cfg.xnode-config}/debug"
    else
      "";
in
{
  config = lib.mkIf (debug != "") {
    # No debug disables password authentication entirely
    services.getty.enable = true;
    security.sudo.enable = true;

    boot.initrd.systemd.emergencyAccess = true;
    systemd.enableEmergencyMode = true;

    users.users.xnode = {
      password = debug;
      isNormalUser = true;
      extraGroups = [
        "wheel"
      ];
    };
  };
}
