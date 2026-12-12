# Test-only module added to the XnodeOS configuration that gets installed by
# `installer/install.sh`.
#
# `install.sh` only copies `flake.nix` and `flake.lock`, so this module is
# embedded verbatim into the generated configuration flake (see
# `tests/xnodeos-install.nix`). Keep it a single self-contained module.
{
  config,
  lib,
  modulesPath,
  pkgs,
  ...
}:
{
  # Give the test driver its virtio-console backdoor in the installed system,
  # the same way the normal NixOS test machinery does for test nodes.
  imports = [ (modulesPath + "/testing/test-instrumentation.nix") ];

  # The test driver runs commands as `timeout ... bash -c '...'`, queries
  # `systemctl`, uses `findmnt`, and `shutdown()` sends `poweroff`. The backdoor
  # script sources `/etc/profile`, which on XnodeOS resets PATH to the empty
  # `/run/current-system/sw/bin` that `nix/os/minimal.nix` produces.
  #
  # Keep the installed system itself as close to production as possible: give
  # these tools only to the test-only backdoor service, and stop the profile
  # from replacing that service's PATH.
  systemd.services.backdoor = {
    environment.__NIXOS_SET_ENVIRONMENT_DONE = "1";
    path = [
      pkgs.bash
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.util-linux
      config.systemd.package
    ];
  };

  # Keep version metadata constant so prebuilding the system does not bake in
  # the test's git revision.
  system.nixos.revision = lib.mkForce "constant-nixos-revision";
  system.nixos.versionSuffix = lib.mkForce "test";
  system.nixos.label = lib.mkForce "test";

  # The test has no network, and its generated lock references local store
  # paths that are not part of the installed closure. The daily, persistently
  # randomized auto-update timer can therefore fire during a boot and fail
  # nondeterministically. Updates are not what this test verifies.
  xnode.auto-update.enable = lib.mkForce false;
}
