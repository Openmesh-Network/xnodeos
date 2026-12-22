"""Collect the build-time inputs of a NixOS system derivation.

Usage: collect-build-inputs.py <root.drv>

The offline install test has no network access. `install.sh` writes the freshly
computed LUKS volume-key hash into `xnode-config/disks`, which changes the
NixOS derivation evaluated by the installer relative to `prebuilt`. Nix then
has to build derivations inside the installer VM, and their build inputs
(stdenv, ShellCheck, kmod, libxslt, source tarballs, patches, ...) are not part
of `prebuilt`'s runtime closure.

Use `nix derivation show --recursive` to walk the whole graph reachable from
<root.drv> and print every derivation with all of its output names as
`<drv path> <output name>` pairs. The Nix caller turns those pairs into
derivation references so Nix materializes the outputs on the host and
registers their closures in the installer VM.

Every derivation in the graph is listed, not just the ones downstream of the
xnode-config store path: `install.sh` also changes config files by content
(the `disks` volume-key hash), and such content changes are invisible to the
derivation graph because the config store path is not referenced by the
affected derivations. The set of derivations rebuilt in the VM therefore
cannot be predicted from path references alone — the VM rebuilds every
derivation whose output is not already in its store.

Fixed-output derivations (source tarballs, patches like bash53-002) are
included as well. `nix derivation show` reports only a hash for their
outputs, not a path, so the Nix caller recomputes the output path by importing
the .drv and taking `.outPath`, which also covers fixed-output derivations.
"""

import json
import os
import re
import subprocess
import sys
import tempfile
from collections import deque

STORE = "/nix/store"
INPUT_DRV = re.compile(r'\("/nix/store/([0-9a-z]{32}-[^"\\]+\.drv)",')


def nix_env(state_dir):
    env = os.environ.copy()
    env["NIX_REMOTE"] = "local"
    env["NIX_STATE_DIR"] = state_dir
    return env


def show_derivations(root_drv, env, quiet=False):
    data = json.loads(
        subprocess.check_output(
            [
                "nix",
                "--extra-experimental-features",
                "nix-command",
                "derivation",
                "show",
                "--recursive",
                root_drv,
            ],
            env=env,
            text=True,
            stderr=subprocess.DEVNULL if quiet else None,
        )
    )
    return {f"{STORE}/{base}": info for base, info in data["derivations"].items()}


def bootstrap_db(root_drv, state_dir, env):
    """Seed a throwaway store DB for `nix derivation show --recursive`.

    Nix's build sandbox mounts only the derivation's closure in /nix/store,
    without /nix/var/nix/db, so Nix considers those .drv paths invalid and
    cannot follow their references. Derivation inspection does not verify NAR
    contents, so dummy hashes suffice; the reference edges come from the
    mounted .drv files themselves.
    """
    registration = os.path.join(state_dir, "registration")
    refs_by_drv = {}
    queue = deque([root_drv])
    while queue:
        drv = queue.popleft()
        if drv in refs_by_drv or not os.path.isfile(drv):
            continue
        with open(drv, errors="replace") as f:
            refs = [f"{STORE}/{base}" for base in INPUT_DRV.findall(f.read())]
        refs_by_drv[drv] = refs
        queue.extend(refs)

    with open(registration, "w") as reg:
        for drv, refs in refs_by_drv.items():
            reg.write(f"{drv}\n{'0' * 64}\n0\n\n{len(refs)}\n")
            for ref in refs:
                reg.write(f"{ref}\n")
    with open(registration, "rb") as reg:
        subprocess.run(["nix-store", "--load-db"], stdin=reg, env=env, check=True)


def main():
    root_drv = sys.argv[1]

    state_dir = tempfile.mkdtemp(prefix="xnodeos-nix-state-")
    env = nix_env(state_dir)
    try:
        drvs = show_derivations(root_drv, env, quiet=True)
    except subprocess.CalledProcessError:
        bootstrap_db(root_drv, state_dir, env)
        drvs = show_derivations(root_drv, env)

    pairs = sorted(
        (drv, name) for drv, info in drvs.items() for name in info.get("outputs", {})
    )
    for drv, name in pairs:
        print(f"{drv} {name}")


if __name__ == "__main__":
    main()
