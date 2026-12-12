{
  isAarch64,
  tpmQemuOptions,
}:
{
  virtualisation = {
    # Same relative path as the installer's disk; `state_dir` is shared from
    # the test script before this node is started.
    diskImage = "./empty0.qcow2";
    useBootLoader = true;
    useDefaultFilesystems = false;
    useEFIBoot = isAarch64;
    efi.keepVariables = false;
    memorySize = 4096;
    cores = 4;
    qemu.options = tpmQemuOptions;

    # This node is only used to provide the QEMU invocation for the installed
    # disk, never booted from its own configuration.
    fileSystems."/" = {
      device = "/dev/disk/by-label/not-used";
      fsType = "ext4";
    };
  };
}
