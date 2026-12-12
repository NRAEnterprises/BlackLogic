# BlackLogic

BlackLogic is a Bash-based Arch Linux installation and recovery toolkit designed for systems using LVM thin provisioning and Btrfs. It automates the creation of a resilient, bootable root filesystem with a fallback recovery workflow so the system can still boot and be repaired if a partitioning or mount issue occurs.

The project focuses on:

- automated Arch Linux installation
- LVM thin-pool root volume setup
- Btrfs root filesystem construction
- EFI + boot partition management
- recovery and repair helpers for failed installs
- staged orchestration for safer preparation and installation

## Project goals

BlackLogic aims to keep a system bootable by creating a structured installation flow that separates:

- environment preparation
- drive formatting and partition setup
- installation of the base OS
- post-install recovery and verification

This is especially useful when working with a custom Arch installation layout that includes a dedicated recovery or surgery volume, thin-provisioned root storage, and persistent boot/EFI partitions.

## Repository layout

- `blacklogic.sh` — main orchestrator that runs the full pipeline
- `blacklogic-01-env.sh` — environment validation and setup
- `blacklogic-02-format.sh` — disk formatting and LVM/Btrfs preparation
- `blacklogic-03-install.sh` — Arch bootstrap, package install, GRUB setup
- `blacklogic-04-aftermath.sh` — final post-install cleanup and verification
- `blacklogic-keep-awake.sh` — keep-awake lock (prevents sleep, dim, screen savers)
- `blacklogic-pool-agent.sh` — intelligent thin-pool monitoring and dynamic expansion agent
- `blacklogic-ensure-tools.sh` — shared dependency installer (network + USB fallback)
- `blacklogic-fix-drives.sh` — repair helper for drive/partition problems
- `blacklogic-fix-mount.sh` — remount and recovery helper
- `blacklogic-fix-network.sh` — network configuration recovery helper
- `black_build.sh` — standalone build script for creating the base architecture manually
- `black_surgery.sh` — surgical recovery/maintenance helper
- `black_aftermath.sh` — legacy aftermath workflow

## Quick Start

1. Boot into a live Arch environment as root.
2. Confirm the target disks and partitions you want to overwrite.
3. Review the scripts to ensure they match your hardware and install plan.
4. Run the full pipeline:

```bash
bash /path/to/blacklogic.sh
```

If you want to run a single stage without the orchestrator, you can execute the scripts directly in order:

```bash
bash blacklogic-01-env.sh
bash blacklogic-02-format.sh
bash blacklogic-03-install.sh
bash blacklogic-04-aftermath.sh
```

For a manual build flow, use:

```bash
bash black_build.sh
```

## Typical workflow

1. Boot into a live Arch environment as root.
2. Verify that the target disks are correct and writable.
3. Run the orchestrator:

```bash
bash /path/to/blacklogic.sh
```

This runs the install stages in sequence. A format failure stops the pipeline rather than invoking the destructive drive fixer; inspect `/var/log/blacklogic-format.log` before retrying. Choosing `none` at drive selection cancels the pipeline. For a bootstrap transport failure, the orchestrator checks the actual bootstrap URL, tries one restart of an active network service if needed, and retries the bootstrap only if the URL responds. Stage 3 attempts only the scoped remedies below; an unresolved failure does not restart the installer or reach reboot. Logs are diagnostic output, not a source of drive selections or recovery decisions.

## Manual/advanced usage

If you want to run the build process directly instead of using the staged orchestrator, use the build script:

```bash
bash black_build.sh
```

The helper scripts can also be used individually when debugging or recovering from install failures:

```bash
bash blacklogic-fix-drives.sh --wipe-signatures /dev/WHOLE_DISK
bash blacklogic-fix-mount.sh
bash blacklogic-fix-network.sh
```

## Notes on the installation model

This project assumes a custom, Arch-focused layout with:

- GPT partitioning
- EFI System Partition
- Btrfs root volume
- LVM volume groups and thin pools
- boot and recovery separation
- optional `surgery_vg` and `black_vg` layout for resilient recovery workflows

Because the scripts write and modify partition tables, LVM metadata, and boot configuration, they are destructive by design and should only be run against test systems or systems you explicitly intend to reformat.

## New features

- **Pool agent**: Monitors the BlackLogic thin pool and only grows it using free extents already in the verified volume group. It does not partition disks or automatically add new drives.
- **Tool auto-install**: All scripts source `blacklogic-ensure-tools.sh` which automatically installs missing dependencies via network (pacman/apt/dnf/yum). If offline, install dependencies yourself from trusted media; BlackLogic does not mount arbitrary USB disks.
- **Aggressive environment lockdown**: Stage 1 kills desktop environments, display managers, and locks the session for uninterrupted installation.
- **Location-independent**: The orchestrator resolves sibling scripts relative to its own path.
- **Keep-awake lock**: `blacklogic-keep-awake.sh` disables sleep, suspend, hibernate, screen blanking, and auto-dim for the duration of the process.
- **Root enforcement**: All scripts verify root privileges at startup and fail immediately with a clear message if not run as root.

## Prerequisites

- Arch Linux live environment or equivalent bootable installer system
- root privileges
- Python 3 and util-linux available in the live environment before running the installer
- compatible UEFI system
- target disks identified in advance
- understanding that the scripts will erase and recreate partitions and LVM structures

## Disclaimer

Use this project at your own risk. These scripts are intentionally aggressive with disk operations. Always back up important data before running them.

## Current-boot storage protection

`blacklogic.sh` makes a fresh block inventory before starting the stages. The same read-only guard runs when storage stages and manual helpers are invoked directly. It traces the running root, separate boot and core system mounts, and mounted Arch live media through partitions, loop-backed overlay layers, device-mapper/RAID dependencies, and Btrfs membership. An unprovable boot device stops the run; an Arch ISO copied to RAM with its source no longer mounted is not a supported destructive-install environment.

Storage stages recheck physical target ancestry, VG members, and target mounts before write phases. Devices added or replaced after discovery are not used in that run. Raw formatting also excludes mounted devices, active swap, devices with holders, and existing LVM PV signatures. No drives are selected by default. Select disk numbers (or explicitly type `all`), review the proposed erasure, and type `ERASE` to proceed. An unmounted data disk can still be eligible. Every selected disk must pass the capacity preflight before any selected disk is written, including space for the fixed 64 GiB initial pool, planned boot/recovery/swap partitions and GPT reserve. For HDD-only selections, the first selected disk receives the boot and EFI partitions. If a later operation fails, the run stops and warns that prior changes cannot be rolled back automatically. Do not hotplug disks during any destructive operation.

The manual drive fixer accepts only explicit whole-disk arguments and validates the complete set before clearing signatures; it never removes a VG. Installation handoff lives in a private `/run` directory for that invocation, not in logs or previous runs’ state files.

## Installer recovery

| Current-run evidence | Action and success check |
| --- | --- |
| Package download timed out or reported a network transport error | Check the Arch repository endpoint and restore an active live-network service if necessary; allow one download retry per run after the probe passes. |
| A package file download returned HTTP 404 | Allow one refresh and full upgrade including the requested targets (`pacman -Syu`), not a refresh-only followed by a partial upgrade. |
| Required package/group missing after installation | Install the exact missing target and verify the package or all group members. |
| NetworkManager or selected display manager unit is missing | Reinstall the exact owning package once; require the unit file and verify enablement in the target. |
| Boot kernel or GRUB EFI platform files missing | Verify target boot mounts; reinstall `linux` or `grub` once and check the artifact. Generate and verify the initramfs before installing GRUB. |
| GRUB returns success without the removable EFI binary | Verify the EFI mount again, try the named EFI loader without touching NVRAM, and compare the copied removable binary with its source. Check the generated GRUB configuration with `grub-script-check`. |
| Trust/signature checks, transaction locks, dependency conflicts, permission errors, full storage, wrong mounts, failed GRUB commands without a verified remedy, or unknown errors | Stop with the diagnostic. Do not disable signature checking, delete locks, replay a possibly interrupted write, or format storage. |

## Local checks

Run `python3 -m unittest discover -s tests -v` for non-destructive mocked regression tests, including entry-point fallback tests with inert child scripts. Use an Arch live UEFI VM with disposable disks to verify the real installation and boot paths.

## License

This project is licensed under the MIT License. See the [LICENSE](LICENSE) file for details.

## Contributing

Contributions, fixes, and improvements are welcome. If you extend the project, keep the tools conservative, document assumptions, and preserve the recovery-oriented behavior of the installation flow.
