{
  lib,
  inputs,
  prebuilt,
  tpmQemuOptions,
  xnodeosSource,
  xnodeConfigDir,
  generatedFlake,
  generatedLock,
  installerTree,
  nodeNames,
  nodePath,
}:
{
  imports = [
    (import "${installerTree}/installer/config.nix" {
      inputs = inputs // {
        config.nixosConfigurations.xnode.config.system.build.toplevel = prebuilt;
      };
    })

    ({ lib, ... }: {
      systemd.services.install-xnodeos = {
        preStart = ''
          install -Dm0644 ${xnodeConfigDir}/hardware /var/lib/xnode-manager/host/config/xnode-config/hardware
          install -Dm0644 ${xnodeConfigDir}/boot /var/lib/xnode-manager/host/config/xnode-config/boot
        '';
        serviceConfig.Restart = lib.mkForce "no";
      };
    })
  ];

  virtualisation = {
    diskImage = null;
    memorySize = 4096;
    cores = 4;
    emptyDiskImages = [ { size = 20480; } ];
    qemu.options = tpmQemuOptions;
    additionalPaths = [
      prebuilt
      xnodeosSource.outPath
    ]
    ++ map nodePath nodeNames;
  };

  environment.etc."xnodeos-config-file".text = lib.mkForce generatedFlake;
  environment.etc."xnodeos-config-lock".source = lib.mkForce generatedLock;
}
