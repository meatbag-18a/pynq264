# pynq/: pinned toolchain

Everything needed to build this project, at fixed versions, reinstallable
after an AppVM reboot. No containers.

| File | What |
|---|---|
| `debs.txt` | Debian 13 packages as `package=version` |
| `python-constraints.txt` | pip pins for the toolchain venv, applied through `PIP_CONSTRAINT`; `python-constraints.lock` holds the full freeze once it exists |
| `src/*` | git submodules pinned to exact commits, fetched shallow on demand |
| `install.sh` | installs the debs, fetches the sources, builds into `opt/` |
| `env.sh` | `source` this to put the tools on `PATH` |
| `opt/` | build output (git-ignored, lives in /home so it survives reboots) |

## Pinned sources

| Submodule | Commit | Notes |
|---|---|---|
| `toolchain-installer` | `b33bbfd9` (main, 2026-12-07) | openXC7's build functions, which hold the yosys/nextpnr/prjxray patches; `install.sh` sources it and does not run its `main()` |
| `yosys` | `b4c586fd` = `v0.71` | the version that toolchain-installer pins |
| `nextpnr` | `12b4fb47` | openXC7/nextpnr (himbaechel xilinx); same as toolchain-installer's `NEXTPNR_HASH` |
| `prjxray` | `5b7b4ce0` | openXC7/prjxray; `PRJXRAY_HASH` |
| `prjxray-db` | `6ce4c9ce` | openXC7/prjxray-db; `PRJXRAY_DB_HASH` (must match the nextpnr pin) |
| `ghdl-yosys-plugin` | `c21051d6` (master, 2026-11-28) | VHDL front end for hardh264, built against the yosys above and Debian's ghdl 5.0.1 |
| `u-boot` | `55084065` = `v2026.10` | SPL and boot chain. Only checked out here; the project Makefile will build it |

`install.sh build` refuses to run if the yosys, nextpnr, prjxray or
prjxray-db pins disagree with the hashes in the pinned toolchain-installer.
fpga-assembler (`fpga-as`) is not used, which avoids Bazel; `fasm2frames`
and `xc7frames2bit` from prjxray do the same job, more slowly.

## Usage

After every AppVM reboot:
```bash
pynq/install.sh          # reinstalls the debs; rebuilds only if a pin changed
source pynq/env.sh
```

Other commands:
```bash
pynq/install.sh debs --update-pins   # if Debian superseded a pinned version
pynq/install.sh build --force        # rebuild everything
pynq/install.sh freeze               # after the first build: lock all pip versions
pynq/install.sh reclaim              # delete source checkouts after building, to free disk
```

## Caveats
- **Disk:** `/home` had 4.6 GB free on 2026-12-09. The sources (prjxray-db
  is the big one) plus build trees and `opt/` probably need **~6 GB**.
  Enlarge the AppVM's private volume first, or run `reclaim` straight after
  the build.
- **Time:** the first build on 2 vCPUs (yosys, nextpnr, the prjxray Python
  stack with numpy and scipy) takes hours. nextpnr builds the xc7z020 chip
  database the first time a design uses it.
- **Untested:** nothing in `install.sh build` has been run yet. The first
  run is part of Phase 0. The pinned Debian versions were all confirmed
  available on 2026-12-09.
- `mirrorctl` is built on the recording PC, not here, so Rust isn't pinned.
