{
  lib,
  pkgs,
  configFixture,
}:
let
  lock = builtins.fromJSON (builtins.readFile ../../flake.lock);
  lockNodes = builtins.removeAttrs lock.nodes [ "root" ];
  nodeNames = builtins.attrNames lockNodes;

  # Only these files influence the installed configuration.
  xnodeosSource = lib.fileset.toSource {
    root = ../../.;
    fileset = lib.fileset.unions [
      ../../flake.nix
      ../../flake.lock
      ../../nix
    ];
  };

  sources = lib.mapAttrs (_: node: builtins.fetchTree node.locked) lockNodes;
  nodePath = name: sources.${name}.outPath;
  hasFlake = name: builtins.pathExists (nodePath name + "/flake.nix");

  # `flake.lock` references inputs either by node name or by a root-relative
  # follows path. Flattening every node into a top-level input means both must
  # resolve to a node name.
  resolveRef =
    ref:
    let
      walk =
        current: parts:
        if parts == [ ] then
          current
        else
          let
            value = lock.nodes.${current}.inputs.${builtins.head parts};
          in
          if builtins.isString value then
            walk value (builtins.tail parts)
          else
            walk (resolveRef value) (builtins.tail parts);
    in
    if builtins.isString ref then ref else walk "root" ref;

  rootInputNodes = lib.mapAttrs (_: resolveRef) lock.nodes.root.inputs;
  rootInputLocks = lib.mapAttrs (_: node: [ node ]) rootInputNodes;

  inputStanza =
    name:
    let
      node = lockNodes.${name};
      nodeInputs = node.inputs or { };
      follows = lib.concatStrings (
        map (input: ''
          ${input}.follows = "${resolveRef nodeInputs.${input}}";
        '') (builtins.attrNames nodeInputs)
      );
    in
    ''
      ${name} = {
        url = "path:${nodePath name}";
    ''
    + lib.optionalString (!hasFlake name) ''
      flake = false;
    ''
    + lib.optionalString (nodeInputs != { }) ''
        inputs = {
      ${follows}
        };
    ''
    + ''
      };
    '';

  # The generated flake and lock must evaluate without network access. The
  # filtered source's NAR hash is not known at evaluation time, so compute it
  # while building the lock.
  generatedLockTemplate = builtins.toJSON {
    version = 7;
    root = "root";
    nodes = {
      root = {
        inputs = {
          xnodeos = "xnodeos";
        }
        // lib.genAttrs nodeNames (name: name);
      };

      xnodeos = {
        inputs = rootInputLocks;
        locked = {
          type = "path";
          path = xnodeosSource.outPath;
          narHash = "__XNODEOS_SOURCE_NAR_HASH__";
        };
        original = {
          type = "path";
          path = xnodeosSource.outPath;
        };
      };
    }
    // lib.genAttrs nodeNames (
      name:
      let
        node = lockNodes.${name};
        nodeInputs = node.inputs or { };
      in
      {
        # Encode edges as follows paths. A plain node name makes Nix rewrite
        # the lock on every install and contact the substituters.
        inputs = lib.genAttrs (builtins.attrNames nodeInputs) (input: [ (resolveRef nodeInputs.${input}) ]);
        locked = {
          type = "path";
          path = nodePath name;
          narHash = sources.${name}.narHash;
        }
        // lib.optionalAttrs (node.locked ? lastModified) {
          inherit (node.locked) lastModified;
        }
        // lib.optionalAttrs (node.locked ? rev) {
          inherit (node.locked) rev;
        };
        original = {
          type = "path";
          path = nodePath name;
        };
      }
    );
  };

  generatedLock =
    pkgs.runCommandLocal "xnodeos-config-lock"
      {
        nativeBuildInputs = [ pkgs.nix ];
      }
      ''
        cp ${pkgs.writeText "xnodeos-config-lock-template.json" generatedLockTemplate} $out
        narHash=$(nix --extra-experimental-features nix-command hash path --type sha256 --sri ${xnodeosSource.outPath})
        substituteInPlace $out --replace-fail '__XNODEOS_SOURCE_NAR_HASH__' "$narHash"
      '';

  generatedFlake = ''
    {
      description = "XnodeOS test configuration";

      inputs = {
        xnodeos = {
          url = "path:${xnodeosSource.outPath}";
    ${lib.concatStrings (
      lib.mapAttrsToList (name: node: ''
        inputs.${name}.follows = "${node}";
      '') rootInputNodes
    )}
        };

    ${lib.concatStrings (map inputStanza nodeNames)}
      };

      outputs = { self, nixpkgs, xnodeos, ... }: {
        nixosConfigurations.xnode = nixpkgs.lib.nixosSystem {
          modules = [
            xnodeos.nixosModules.default
            (${builtins.readFile ../xnodeos-install-module.nix})
            ({ ... }: { xnode.xnode-config = ./xnode-config; })
          ];
        };
      };
    }
  '';

  # Keep this as a real repository directory, not a derivation output: the
  # prebuilt and installed configuration must resolve to the same
  # content-addressed store path.
  xnodeConfigDir = builtins.path {
    path = configFixture;
    name = "xnode-config";
  };

  # `installer/config.nix` reads `../config/flake.lock`, which is generated by
  # CI and not tracked, so provide a placeholder and apply the test-only
  # installer patches here.
  installerTree = pkgs.runCommandLocal "xnodeos-installer-config" { } ''
        mkdir -p $out/installer $out/config
        cp ${../../installer/config.nix} $out/installer/config.nix
        cp ${../../installer/install.sh} $out/installer/install.sh
        cp ${../../config/flake.nix} $out/config/flake.nix
        printf '%s' '{"nodes":{},"root":"root","version":7}' > $out/config/flake.lock

        # Pre-seed files that production detects, so the installed
        # `xnode-config` stays byte-for-byte identical to the prebuilt one.
        substituteInPlace $out/installer/install.sh \
          --replace-fail 'nixos-facter -o /var/lib/xnode-manager/host/config/xnode-config/hardware' \
          'if [ ! -e /var/lib/xnode-manager/host/config/xnode-config/hardware ]; then nixos-facter -o /var/lib/xnode-manager/host/config/xnode-config/hardware; fi' \
          --replace-fail '[ -d /sys/firmware/efi ] && BOOT="UEFI" || BOOT="BIOS"' 'if [ ! -e /var/lib/xnode-manager/host/config/xnode-config/boot ]; then
          [ -d /sys/firmware/efi ] && BOOT="UEFI" || BOOT="BIOS"
          fi'

        # The offline target store must already contain the prebuilt system;
        # rebuilding it from source is not possible without the build tools.
        substituteInPlace $out/installer/install.sh \
          --replace-fail '# Build configuration' '# Build configuration (test-only: seed the prebuilt closure)
    nix copy --no-check-sigs --to /mnt "$(readlink -f /etc/xnodeos-config-cache)"
    nix copy --no-check-sigs --to /mnt ${xnodeosSource.outPath}'
  '';
in
{
  inherit
    xnodeosSource
    nodeNames
    nodePath
    xnodeConfigDir
    generatedFlake
    generatedLock
    installerTree
    ;
}
