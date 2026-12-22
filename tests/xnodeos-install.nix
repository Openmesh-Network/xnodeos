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

  lib = pkgs.lib;

  prebuilt =
    (inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      modules = [
        (import (offline.xnodeosSource.outPath + "/nix/os.nix") { inherit inputs; })
        (import ./xnodeos-install-module.nix)
        ({ ... }: { xnode.xnode-config = offline.xnodeConfigDir; })
      ];
    }).config.system.build.toplevel;

  # `install.sh` writes a per-install LUKS volume-key hash into
  # `xnode-config/disks`, so the system built inside the offline installer VM
  # differs from `prebuilt` and must be rebuilt there. The VM rebuilds every
  # derivation whose output is not already in its store, so seed the build
  # inputs of the whole derivation graph of `prebuilt` — stdenv, ShellCheck,
  # kmod, libxslt, and also fixed-output sources like the bash tarball and
  # patches — into the VM so Nix can build them without network access.
  buildInputsSeed =
    let
      listing =
        pkgs.runCommandLocal "xnodeos-install-build-inputs-list"
          {
            nativeBuildInputs = [
              pkgs.python3
              pkgs.nix
            ];
          }
          ''
            mkdir -p $out
            python3 ${./xnodeos-install/collect-build-inputs.py} \
              ${prebuilt.drvPath} > $out/entries
          '';

      entries = builtins.filter (line: line != "") (
        lib.splitString "\n" (builtins.readFile "${listing}/entries")
      );

      seedPaths = lib.unique (
        map (
          line:
          let
            parts = lib.splitString " " line;
            drv = builtins.unsafeDiscardStringContext (builtins.elemAt parts 0);
            output = builtins.unsafeDiscardStringContext (builtins.elemAt parts 1);
          in
          (builtins.getAttr output (import drv)).outPath
        ) entries
      );
    in
    pkgs.runCommandLocal "xnodeos-install-build-inputs" { } ''
      mkdir -p $out
      printf '%s\n' ${lib.concatStringsSep " " (map toString seedPaths)} > $out/paths
    '';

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
    inherit inputs prebuilt buildInputsSeed;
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
