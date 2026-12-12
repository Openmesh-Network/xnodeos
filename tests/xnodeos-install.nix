{
  inputs,
  pkgs,
  system ? pkgs.stdenv.hostPlatform.system,
}:
let
  isAarch64 = pkgs.stdenv.hostPlatform.isAarch64;

  offline = import ./xnodeos-install/offline.nix {
    inherit pkgs;
    lib = pkgs.lib;
    configFixture =
      if isAarch64 then ./xnodeos-install-config-aarch64 else ./xnodeos-install-config-x86_64;
  };

  prebuilt =
    (inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      modules = [
        (import (offline.xnodeosSource.outPath + "/nix/os.nix") { inherit inputs; })
        (import ./xnodeos-install-module.nix)
        ({ ... }: { xnode.xnode-config = offline.xnodeConfigDir; })
      ];
    }).config.system.build.toplevel;

  testScript = builtins.readFile ./xnodeos-install/test-script.py;
in
pkgs.testers.runNixOSTest {
  name = "xnodeos-install";

  globalTimeout = 2 * 60 * 60;

  # QEMU uses accel=kvm:tcg, so builders without /dev/kvm still run this test
  # under TCG; don't restrict scheduling to KVM-capable machines.
  requiredFeatures.kvm = false;

  nodes.installer = import ./xnodeos-install/installer.nix {
    inherit (pkgs) lib;
    inherit inputs prebuilt;
    inherit (offline)
      xnodeosSource
      xnodeConfigDir
      generatedFlake
      generatedLock
      installerTree
      nodeNames
      nodePath
      ;
  };

  nodes.target = import ./xnodeos-install/target.nix {
    inherit isAarch64;
  };

  inherit testScript;
}
