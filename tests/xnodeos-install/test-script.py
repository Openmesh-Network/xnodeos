import datetime as dt
import os
import shlex
import subprocess
import time

tpm_dir = os.environ["NIX_BUILD_TOP"]
os.makedirs(f"{tpm_dir}/swtpm", exist_ok=True)
tpm_proc = None

# A single swtpm instance serves one client and exits when that client
# disconnects, so restart it (keeping the persisted state) before each boot.
def start_swtpm():
    global tpm_proc
    if tpm_proc is not None:
        try:
            tpm_proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            tpm_proc.terminate()
            tpm_proc.wait()

    socket_path = f"{tpm_dir}/swtpm-sock"
    try:
        os.unlink(socket_path)
    except FileNotFoundError:
        pass

    tpm_proc = subprocess.Popen(
        [
            "@swtpm@",
            "socket",
            "--tpmstate",
            f"dir={tpm_dir}/swtpm",
            "--ctrl",
            f"type=unixio,path={socket_path}",
            "--tpm2",
        ]
    )

    deadline = time.monotonic() + 10
    while not os.path.exists(socket_path):
        rc = tpm_proc.poll()
        if rc is not None:
            raise RuntimeError(f"swtpm exited immediately with status {rc}")
        if time.monotonic() > deadline:
            raise RuntimeError("swtpm did not create its socket")
        time.sleep(0.05)


start_swtpm()

# Watch for services that fail after a successful start, for example after a
# network timeout.
FAILURE_OBSERVATION_SECONDS = 60

# `Restart=` services never enter `failed` while systemd is waiting to restart
# them; they stay `activating` with one of these sub states instead.
AUTO_RESTART_SUBSTATES = {"auto-restart", "auto-restart-queued"}


def service_states(machine):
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

    # The first boot promotes `future.pcrlock` to `current.pcrlock` and
    # re-locks it against the booted UKI. The second boot relies on that policy
    # for unattended unlock, so wait for the update before shutting down.
    machine.wait_for_unit("current-uki-pcrlock.service", timeout=dt.timedelta(minutes=5))

    # `multi-user.target` only waits for units ordered before it. This also
    # covers units with different ordering, and reports units that failed
    # during startup.
    _, running_state = machine.execute(
        "systemctl is-system-running --wait",
        check_return=False,
        timeout=dt.timedelta(minutes=10),
    )
    running_state = running_state.strip()
    assert running_state in ("running", "degraded"), (
        f"{phase}: unexpected system state {running_state!r}"
    )

    # Poll and accumulate failures: a unit that fails and is restarted can
    # disappear from `systemctl --failed` before the end of the window.
    baseline = service_states(machine)
    baseline_restarts = {
        unit: nrestarts for unit, (_, _, nrestarts, _) in baseline.items()
    }

    crash_loops = {
        unit: f"restarted {nrestarts}x during boot"
        for unit, (_, _, nrestarts, _) in baseline.items()
        if nrestarts > 0
    }

    failed_units = set()
    deadline = time.monotonic() + FAILURE_OBSERVATION_SECONDS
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

        if time.monotonic() >= deadline:
            break
        time.sleep(2)

    def unit_journal(unit):
        try:
            return machine.succeed(
                f"journalctl -u {shlex.quote(unit)} --no-pager -n 200"
            )
        except Exception as error:
            return f"(could not read journal: {error})"

    unexpected = sorted(failed_units - ALLOWED_FAILED)
    if unexpected:
        for unit in unexpected:
            print(f"{phase}: journal for {unit}:\n{unit_journal(unit)}")
    assert not unexpected, f"{phase}: unexpected failed units: {unexpected}"

    unexpected = {
        unit: reason
        for unit, reason in crash_loops.items()
        if unit not in ALLOWED_RESTARTS
    }
    if unexpected:
        for unit in sorted(unexpected):
            print(f"{phase}: journal for {unit}:\n{unit_journal(unit)}")
    assert not unexpected, f"{phase}: units failed and restarted: {unexpected}"

    print(f"{phase}: booted successfully")


ALLOWED_FAILED = {
    # Needs external network access (STUN/DNS), which the test does not
    # provide.
    "yggdrasil-jumper.service",
}

ALLOWED_RESTARTS = {
    # Restarted once when switching from the initrd to the real root.
    "systemd-journald.service",
    # See ALLOWED_FAILED: depending on its restart policy it may be observed
    # restarting instead of staying failed.
    "yggdrasil-jumper.service",
}

installer.start()

# `install-xnodeos.service` is a long-running oneshot, so `multi-user.target`
# is not reached until the install finishes. Wait for an independent target.
installer.wait_for_unit("network-online.target", timeout=dt.timedelta(minutes=10))

# The test pins `Restart=no`, so a failure stays failed instead of looping.
# A successful install ends with `reboot`, which closes the driver shell.
# `inactive` can mean still queued; with `RemainAfterExit=true` the unit is
# only done once it is `active` (or the VM has gone away because it rebooted).
deadline = time.monotonic() + 60 * 60
while True:
    try:
        status, output = installer.execute(
            "systemctl show -p ActiveState --value install-xnodeos.service"
        )
        state = output.strip()
    except Exception:
        state = "shutdown"
    if state == "failed":
        raise Exception(
            "installer failed:\n"
            + installer.succeed(
                "journalctl -u install-xnodeos.service --no-pager -n 300"
            )
        )
    if state in ("active", "shutdown"):
        break
    if time.monotonic() > deadline:
        raise Exception(f"installer timed out in state {state!r}")
    time.sleep(5)

installer.wait_for_shutdown(timeout=dt.timedelta(minutes=10))

# The target boots the disk the installer wrote. Sharing `state_dir` makes the
# relative `./empty0.qcow2` refer to the same file.
target.state_dir = installer.state_dir
start_swtpm()
target.start()
try:
    check_boot(target, "first boot")
finally:
    target.shutdown()

# Second boot: the pcrlock policy written by the first boot must allow the TPM
# to unlock the disk unattended.
start_swtpm()
target.start()
try:
    check_boot(target, "second boot")
finally:
    target.shutdown()
