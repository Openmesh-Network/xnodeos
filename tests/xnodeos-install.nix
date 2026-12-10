# Realistic XnodeOS install test.
#
# This is a two-node NixOS VM test:
#
#   installer: boots the same installer configuration used by the ISO, with a
#              tmpfs root and a single empty virtio disk (`/dev/vda`).
#   target:    boots the disk the installer wrote (BIOS/OpenCore + UKI),
#              twice: once to bind the TPM/pcrlock state and once to verify the
#              resulting unattended LUKS unlock.
#
# Both nodes share the qcow2 disk and a real swtpm instance, like the upstream
# `nixos/tests/installer.nix` does.
#
# `installer/install.sh` copies only `flake.nix` and `flake.lock` into the
# target configuration directory, then evaluates it with
# `nix build --store /mnt`. To make that work offline we generate a
# configuration flake whose inputs are all `path:/nix/store/...` references
# resolved from the repository's own `flake.lock`.
{
  inputs,
  self,
  pkgs,
  system ? pkgs.stdenv.hostPlatform.system,
}:
let
  lib = pkgs.lib;

  lock = builtins.fromJSON (builtins.readFile ../flake.lock);
  lockNodes = builtins.removeAttrs lock.nodes [ "root" ];
  nodeNames = builtins.attrNames lockNodes;

  # Resolve a locked flake input to its unpacked store path.
  nodeInfo = name: builtins.fetchTree lockNodes.${name}.locked;
  nodePath = name: (nodeInfo name).outPath;

  hasFlake = name: builtins.pathExists (nodePath name + "/flake.nix");

  # A `flake.lock` input can be a node name or a root-relative follows path.
  # Since every lock node becomes a top-level input of the generated flake,
  # rewrite all references to the resolved node name.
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

  # A matching lock file. `install.sh` unconditionally copies
  # `/etc/xnodeos-config-lock`, and `nix build` must not try to reach the
  # network, so ship a complete lock for the flattened inputs.
  generatedLock = builtins.toJSON {
    version = 7;
    root = "root";
    nodes =
      {
        root = {
          inputs = {
            xnodeos = "xnodeos";
          } // lib.genAttrs nodeNames (name: name);
        };

        xnodeos = {
          inputs = lib.genAttrs [
            "nixpkgs"
            "xnode-builders"
            "disko"
            "xnode-manager"
            "xnode-auth"
          ] (name: name);
          locked = {
            type = "path";
            path = self.outPath;
            narHash = self.narHash;
          };
          original = {
            type = "path";
            path = self.outPath;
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
          inputs = lib.genAttrs (builtins.attrNames nodeInputs) (
            input: resolveRef nodeInputs.${input}
          );
          # The generated flake references every input by `path:`, so the lock
          # must say the same. Otherwise Nix would try to re-resolve the
          # original GitHub URLs (and possibly hit the network).
          #
          # `lastModified` and `rev` are preserved so that the path input looks
          # like the original flake input to `lib/flake-version-info.nix`.
          # Without them `lib.version` becomes `19700101.dirty`, which changes
          # the container system's label and forces a full rebuild from source.
          locked =
            {
              type = "path";
              path = nodePath name;
              narHash = (nodeInfo name).narHash;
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

  # The complete configuration flake that `install.sh` will evaluate on the
  # target. Only `flake.nix` and `flake.lock` are shipped (see the comment at
  # the top), so the test module is inlined and `./xnode-config` is created by
  # `install.sh`.
  generatedFlake = ''
    {
      description = "XnodeOS test configuration";

      inputs = {
        xnodeos = {
          url = "path:${self.outPath}";
          inputs.nixpkgs.follows = "nixpkgs";
          inputs.xnode-builders.follows = "xnode-builders";
          inputs.disko.follows = "disko";
          inputs.xnode-manager.follows = "xnode-manager";
          inputs.xnode-auth.follows = "xnode-auth";
        };

    ${lib.concatStrings (map inputStanza nodeNames)}
      };

      outputs = { self, nixpkgs, xnodeos, ... }: {
        nixosConfigurations.xnode = nixpkgs.lib.nixosSystem {
          modules = [
            xnodeos.nixosModules.default
            (${builtins.readFile ./xnodeos-install-module.nix})
            ({ ... }: { xnode.xnode-config = ./xnode-config; })
          ];
        };
      };
    }
  '';

  # `install.sh` writes these same files into the installed configuration
  # directory. Use the exact same directory bytes here, as a content-addressed
  # path: the flake's `./xnode-config` path input is content-addressed too, so
  # equal contents produce the same store path and the prebuilt target can be
  # substituted exactly.
  #
  # This is a real directory in the repository (rather than a `runCommand`
  # output) because derivation outputs are input-addressed and would produce a
  # different store path even with identical contents.
  xnodeConfigDir = builtins.path {
    path = ./xnodeos-install-config;
    name = "xnode-config";
  };

  # `installer/config.nix` reads `../config/flake.lock`, which is not tracked in
  # this repository (CI generates it as a side effect of building the config
  # flake first). Build a tiny fixture tree with the real installer files and a
  # placeholder lock so the test can import the real installer module without
  # committing a lock that would drift.
  installerTree = pkgs.runCommandLocal "xnodeos-installer-config" { } ''
    mkdir -p $out/installer $out/config
    cp ${../installer/config.nix} $out/installer/config.nix
    cp ${../installer/install.sh} $out/installer/install.sh
    cp ${../config/flake.nix} $out/config/flake.nix
    printf '%s' '{"nodes":{},"root":"root","version":7}' > $out/config/flake.lock

    # Test-only: the hardware report is pre-seeded so that the installed
    # `xnode-config` directory is byte-for-byte the directory that was
    # prebuilt. Production keeps running `nixos-facter` unconditionally.
    substituteInPlace $out/installer/install.sh \
      --replace-fail 'nixos-facter -o /var/lib/xnode-manager/host/config/xnode-config/hardware' \
      'if [ ! -e /var/lib/xnode-manager/host/config/xnode-config/hardware ]; then nixos-facter -o /var/lib/xnode-manager/host/config/xnode-config/hardware; fi'

    # Test-only: the test environment has no network and the installer image
    # only ships the runtime closure of the prebuilt system (the build-time
    # tools needed to rebuild it from source are intentionally absent).
    #
    # `nix build <flake>#toplevel` always *builds* the toplevel derivation, even
    # when its output is available from a substituter, so seed the target store
    # with the exact prebuilt system first. The subsequent flake build then
    # only evaluates the installed configuration (still catching eval errors)
    # and finds the output already valid in `/mnt`.
    substituteInPlace $out/installer/install.sh \
      --replace-fail '# Build configuration' '# Build configuration (test-only: seed the prebuilt closure so the offline build is a no-op)
nix copy --no-check-sigs --to /mnt "$(readlink -f /etc/xnodeos-config-cache)"'
  '';

  # Same module list as the generated flake, evaluated in the host store.
  prebuilt =
    (inputs.nixpkgs.lib.nixosSystem {
      modules = [
        (import ../nix/os.nix { inherit inputs; })
        (import ./xnodeos-install-module.nix)
        ({ ... }: { xnode.xnode-config = xnodeConfigDir; })
      ];
    }).config.system.build.toplevel;

  tpmQemuOptions = [
    "-chardev socket,id=chrtpm,path=$NIX_BUILD_TOP/swtpm-sock"
    "-tpmdev emulator,id=tpm0,chardev=chrtpm"
    "-device tpm-tis,tpmdev=tpm0"
  ];

  testScript = ''
    import datetime as dt
    import os
    import subprocess
    import time

    tpm_dir = os.environ["NIX_BUILD_TOP"]
    os.makedirs(f"{tpm_dir}/swtpm", exist_ok=True)
    tpm_proc = None

    # A single `swtpm socket` instance serves one client and exits when that
    # client disconnects. Restart it (reusing the persisted TPM state) before
    # every VM boot so the next QEMU can connect again.
    def start_swtpm():
        global tpm_proc
        if tpm_proc is not None:
            try:
                tpm_proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                tpm_proc.terminate()
                tpm_proc.wait()
        tpm_proc = subprocess.Popen(
            [
                "${pkgs.swtpm}/bin/swtpm",
                "socket",
                "--tpmstate",
                f"dir={tpm_dir}/swtpm",
                "--ctrl",
                f"type=unixio,path={tpm_dir}/swtpm-sock",
                "--tpm2",
            ]
        )
        time.sleep(0.2)
        rc = tpm_proc.poll()
        if rc is not None:
            raise RuntimeError(f"swtpm exited immediately with status {rc}")

    start_swtpm()

    # How long to watch for units that start successfully and then fail (for
    # example after a network timeout) once boot has completed. This is a
    # deliberate observation window: there is no systemd state that means
    # "nothing will fail later".
    FAILURE_OBSERVATION_SECONDS = 60

    # Services with `Restart=` never enter the `failed` state while systemd is
    # waiting to restart them: they are `activating` with one of these sub
    # states instead. They only become `failed` once the start limit is hit,
    # which `Restart=always` units may disable entirely.
    AUTO_RESTART_SUBSTATES = {"auto-restart", "auto-restart-queued"}

    def service_states(machine):
        """Return {unit: (active, sub, nrestarts, last_result)} for services."""
        states = {}
        for block in machine.succeed(
            "systemctl show --property=Id --property=ActiveState "
            "--property=SubState --property=NRestarts --property=Result "
            "-- '*.service'"
        ).split("\n\n"):
            props = {}
            for line in block.strip().splitlines():
                key, sep, value = line.partition("=")
                if sep:
                    props[key] = value
            if "Id" in props:
                states[props["Id"]] = (
                    props.get("ActiveState", ""),
                    props.get("SubState", ""),
                    int(props.get("NRestarts") or 0),
                    props.get("Result", ""),
                )
        return states

    def check_boot(machine, phase):
        machine.wait_for_unit("local-fs.target", timeout=dt.timedelta(minutes=10))
        machine.succeed("test -e /dev/mapper/disk0")
        machine.succeed("findmnt -n /nix")
        machine.succeed("findmnt -n /boot")
        machine.wait_for_unit("multi-user.target", timeout=dt.timedelta(minutes=15))

        # The first boot promotes the install-time `future.pcrlock` to
        # `current.pcrlock` and re-locks it against the booted UKI. The second
        # boot relies on that policy to unlock the disk unattended, so make
        # sure the update finished before shutting the machine down.
        machine.wait_for_unit("current-uki-pcrlock.service", timeout=dt.timedelta(minutes=5))

        # Wait for systemd to finish all queued startup jobs. `multi-user.target`
        # only waits for units ordered before it; this also covers units with
        # different ordering. It returns `degraded` (non-zero) if a unit failed
        # during startup, which the failure check below reports with details.
        _, running_state = machine.execute(
            "systemctl is-system-running --wait",
            check_return=False,
            timeout=dt.timedelta(minutes=10),
        )
        running_state = running_state.strip()
        assert running_state in ("running", "degraded"), (
            f"{phase}: unexpected system state {running_state!r}"
        )

        # `systemctl --failed` is a snapshot, so a unit that fails and is then
        # restarted can disappear again before a single end-of-window check.
        # Poll and accumulate failures to catch those transient failures too.
        #
        # `--failed` only knows about units that are *currently* failed. It
        # misses `Restart=` services that keep failing and being restarted:
        # those are `activating (auto-restart)` and never become `failed`
        # unless they hit their start limit. Track them explicitly by their
        # sub state and by their restart counter, so a crash loop can never
        # pass unnoticed.
        baseline = service_states(machine)
        baseline_restarts = {
            unit: nrestarts for unit, (_, _, nrestarts, _) in baseline.items()
        }

        # Services that failed and were restarted *during* boot are healthy
        # again by now and `--failed` won't show them, but their restart
        # counter still records the failure.
        crash_loops = {
            unit: f"restarted {nrestarts}x during boot"
            for unit, (_, _, nrestarts, _) in baseline.items()
            if nrestarts > 0 and unit not in ALLOWED_RESTARTS
        }

        failed_units = set()
        deadline = time.time() + FAILURE_OBSERVATION_SECONDS
        while True:
            for line in machine.succeed(
                "systemctl --failed --no-legend --plain"
            ).strip().splitlines():
                failed_units.add(line.split()[0])

            for unit, (active, sub, nrestarts, result) in service_states(machine).items():
                if active == "failed":
                    failed_units.add(unit)
                elif sub in AUTO_RESTART_SUBSTATES and result != "success":
                    crash_loops[unit] = f"{sub}, result={result}"
                elif nrestarts > baseline_restarts.get(unit, 0):
                    crash_loops[unit] = (
                        f"restarted {nrestarts - baseline_restarts.get(unit, 0)}x, "
                        f"result={result}"
                    )

            if time.time() >= deadline:
                break
            time.sleep(2)

        unexpected = sorted(failed_units - ALLOWED_FAILED)
        assert not unexpected, f"{phase}: unexpected failed units: {unexpected}"

        unexpected = {
            unit: reason
            for unit, reason in crash_loops.items()
            if unit not in ALLOWED_RESTARTS
        }
        assert not unexpected, f"{phase}: units failed and restarted: {unexpected}"

        print(f"{phase}: booted successfully")

    ALLOWED_FAILED = {
        # Needs external network access (STUN/DNS) which the test does not
        # provide. This is an expected environment limitation, not an install
        # or boot failure.
        "yggdrasil-jumper.service",
    }

    ALLOWED_RESTARTS = {
        # Restarted once when switching from the initrd to the real root; this
        # happens on every boot and is not a failure.
        "systemd-journald.service",
    }

    installer.start()

    # `install-xnodeos.service` is `WantedBy=multi-user.target` and is a
    # long-running oneshot, so `multi-user.target` is not reached until the
    # install either fails or reboots the machine. Wait for a target that
    # becomes active independently of the install instead.
    installer.wait_for_unit("network-online.target", timeout=dt.timedelta(minutes=10))

    # The test pins `Restart=no` on the install unit, so a failure leaves it
    # in the `failed` state instead of restarting forever. Poll until it
    # either succeeds or fails, and report the journal on failure. A
    # successful install ends with `reboot`, which closes the driver shell.
    deadline = time.time() + 60 * 60
    while True:
        try:
            status, output = installer.execute(
                "systemctl show -p ActiveState --value install-xnodeos.service"
            )
            state = output.strip()
        except Exception:
            # QEMU went away, i.e. the install triggered a reboot.
            state = "shutdown"
        if state == "failed":
            raise Exception(
                "installer failed:\n"
                + installer.succeed(
                    "journalctl -u install-xnodeos.service --no-pager -n 300"
                )
            )
        if state in ("active", "inactive", "deactivating", "shutdown"):
            break
        if time.time() > deadline:
            raise Exception(f"installer timed out in state {state!r}")
        time.sleep(5)

    # `install.sh` finishes with `reboot`; the driver starts QEMU with
    # `-no-reboot`, so a clean reboot shows up as the VM process exiting.
    installer.wait_for_shutdown(timeout=dt.timedelta(minutes=10))

    # The target boots the very disk the installer used. Sharing `state_dir`
    # makes the relative `./empty0.qcow2` refer to the same file.
    target.state_dir = installer.state_dir
    start_swtpm()
    target.start()
    try:
        check_boot(target, "first boot")
    finally:
        target.shutdown()

    # Second boot: the pcrlock policy written by the first boot must allow the
    # TPM to unlock the disk unattended.
    start_swtpm()
    target.start()
    try:
        check_boot(target, "second boot")
    finally:
        target.shutdown()
  '';
in
pkgs.testers.nixosTest {
  name = "xnodeos-install";

  globalTimeout = 2 * 60 * 60;

  nodes.installer =
    { lib, ... }:
    {
      imports = [
        (import "${installerTree}/installer/config.nix" {
          inputs = inputs // {
            config = {
              nixosConfigurations.xnode.config.system.build.toplevel = prebuilt;
            };
          };
        })

        # Test-only installer tweaks:
        #
        # - pre-seed the hardware report so `install.sh` (patched in the
        #   fixture tree to skip `nixos-facter` when the report exists) leaves
        #   the `xnode-config` directory identical to the prebuilt one;
        # - do not retry a failed install forever.
        ({ lib, ... }: {
          systemd.services.install-xnodeos = {
            preStart = ''
              install -Dm0644 ${xnodeConfigDir}/hardware /var/lib/xnode-manager/host/config/xnode-config/hardware
            '';
            serviceConfig.Restart = lib.mkForce "no";
          };
        })
      ];

      # The installer root is a tmpfs, so `install.sh`'s disk auto-detection
      # sees only the empty target disk as `/dev/vda`.
      virtualisation = {
        diskImage = null;
        memorySize = 4096;
        cores = 4;
        emptyDiskImages = [ { size = 20480; } ];
        qemu.options = tpmQemuOptions;
        additionalPaths = [ prebuilt ] ++ map nodePath nodeNames;
      };

      # Replace the ISO's config with the generated, self-contained flake.
      # `text` is a `lines` option, so use `mkForce` to replace the installer
      # module's default rather than concatenating with it.
      environment.etc."xnodeos-config-file".text = lib.mkForce generatedFlake;
      environment.etc."xnodeos-config-lock".text = lib.mkForce generatedLock;
    };

  nodes.target =
    { ... }:
    {
      virtualisation = {
        # Same relative path as the installer's `empty0.qcow2`; `state_dir` is
        # shared from the test script before this node is started.
        diskImage = "./empty0.qcow2";
        useBootLoader = true;
        useDefaultFilesystems = false;
        useEFIBoot = false;
        memorySize = 4096;
        cores = 4;
        qemu.options = tpmQemuOptions;

        # This node is never booted from its own configuration; it only exists
        # to provide the QEMU invocation for the installed disk.
        fileSystems."/" = {
          device = "/dev/disk/by-label/not-used";
          fsType = "ext4";
        };
      };
    };

  inherit testScript;
}
