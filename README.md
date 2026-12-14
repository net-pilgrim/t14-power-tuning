# t14-power-tuning

Portable, reversible Linux battery-life auditing and tuning toolkit for Intel ThinkPad laptops — tuned and verified on a **Lenovo ThinkPad T14 Gen 5 (Intel Core Ultra 5 135H)**.

## Scripts

| Script | Purpose |
| --- | --- |
| [`thinkpad-power-tune.sh`](thinkpad-power-tune.sh) | Applies and reverts battery-life optimizations across CPU/RAPL, Intel iGPU, PCIe ASPM, Wi-Fi/Bluetooth, Intel LPMD, systemd services, and optional ThinkPad BIOS (`thinklmi`) settings. |
| [`power-audit.sh`](power-audit.sh) | Collects hardware, BIOS, kernel, C-state/S0ix, GPU, NVMe, PCIe ASPM, power daemon, and live `turbostat`/`powertop` telemetry into a Markdown report. |

## Compatibility

- **Distributions:** Fedora / RHEL / Alma / Rocky, Ubuntu / Debian / Pop!_OS, Arch / CachyOS / EndeavourOS / Manjaro, openSUSE, and other systemd-based Linux distros.
- **Bootloaders** (for `pcie_aspm.policy`): `grubby`, `kernelstub`, `systemd-boot`, and GRUB2 (`update-grub` / `grub-mkconfig` / `grub2-mkconfig`).
- **Power stacks:** `tuned` + `tuned-ppd`, standalone `tuned`, `power-profiles-daemon`, or bare systemd (falls back to a `udev` AC/battery hook + systemd oneshot + `sysctl.d`).

## Quick Start

### 1. Capture a baseline audit (unplugged)

```bash
sudo ./power-audit.sh
```

This writes a Markdown report to `./power-audit-<hostname>-<timestamp>.md`.

### 2. Apply power tuning

```bash
sudo ./thinkpad-power-tune.sh --apply --with-bios
```

Reboot after applying so module options, `pcie_aspm.policy`, and any BIOS changes take full effect, then re-run `sudo ./power-audit.sh` on battery to verify.

### 3. Check live status (no root required)

```bash
./thinkpad-power-tune.sh --status
```

### 4. Switch battery charge thresholds

```bash
# Max runtime before travel (95% start / 100% stop)
sudo ./thinkpad-power-tune.sh --charge-mode travel

# Battery longevity for desk use (75% start / 80% stop)
sudo ./thinkpad-power-tune.sh --charge-mode desk
```

### 5. Revert all changes

```bash
sudo ./thinkpad-power-tune.sh --revert
```

Restores backed-up configuration files, kernel parameters, re-enables disabled services, restores BIOS attributes recorded during `--apply`, and removes all files installed by the script.

## Usage Reference

### `thinkpad-power-tune.sh`

```text
Usage: thinkpad-power-tune.sh <ACTION> [OPTIONS]

Actions:
  --apply                     Apply battery-life optimizations (reversible)
  --revert                    Restore all backed-up configs, services, and kernel args
  --status                    Show current live power & tuning state (no root required)
  --charge-mode <mode>        Switch battery charge thresholds (travel | desk)

Options for --apply:
  --with-bios                 Disable AlwaysOnUSB, WakeOnLAN, WakeOnLANDock, and
                              AMTControl via thinklmi (recommended: AMTControl=Disable
                              prevents PMC0:ME LTR from blocking Package C6/C8/C10)
  --disable-ethernet-bios     Set BIOS EthernetLANAccess=Disable (only if never using RJ45)
  --disable-thunderbolt-bios  Set BIOS ThunderboltAccess=Disable (only if never using TB/USB4 docks)
  --keep-bluetooth            Keep idle Bluetooth unblocked on battery (default soft-blocks
                              only when no device is connected, and restores on AC)
  --aspm <policy>             PCIe ASPM policy: powersupersave (default) or powersave
  --battery-brightness <%>    Optional brightness cap (10-100%) on battery; restores on AC
  -h, --help                  Show help
```

### `power-audit.sh`

```text
Usage: power-audit.sh [OPTIONS]

Options:
  -o, --output <file>         Output report path (default: ./power-audit-<host>-<timestamp>.md)
  -t, --time <seconds>        Live sampling duration for powertop (default: 15)
      --no-install            Do not auto-install missing diagnostic packages
      --no-sudo               Run without root privileges (partial telemetry)
      --non-interactive       Do not pause/prompt if AC power is connected
  -h, --help                  Show help
```

## What `thinkpad-power-tune.sh` Tunes

- **AC/Battery runtime helper** (`/usr/local/libexec/thinkpad-power-profile`):
  - Caps Intel RAPL package power on battery (`15W` PL1 / `28W` PL2 on balanced, `10W` / `18W` on power-saver) and restores stock `64W` on AC.
  - Caps Intel iGPU (`gt0`) and media engine (`gt1`) max/boost frequencies on battery (`1400/800 MHz` balanced, `1000/600 MHz` power-saver) and restores RP0 on AC.
  - Enables PCI runtime PM on safe endpoints while keeping `e1000e` (Intel I219-LM) in its S0ix-compatible state so `s2idle` achieves deep S0i2.1 residency.
  - Shortens Thunderbolt NHI autosuspend delay from `15s` to `2s` on battery.
  - Clears stuck sub-1ms `PMC0:ME` LTR via `pmc_core/ltr_ignore` when `mei_me` is runtime-suspended to unblock deep Package C-states (PC6/PC8/PC10).
  - Enables Wi-Fi power save on battery, optionally soft-blocks idle Bluetooth when nothing is connected, and optionally caps screen brightness on battery.
- **Kernel modules & sysctls:** Configures `iwlwifi`/`iwlmld`/`iwlmvm`, `e1000e` Smart Power Down, `snd_hda_intel` power saving, disables `kernel.nmi_watchdog`, and relaxes dirty page writeback intervals (`vm.dirty_writeback_centisecs=1500`, `vm.dirty_expire_centisecs=6000`, `vm.laptop_mode=5`).
- **PCIe ASPM:** Sets `pcie_aspm.policy=powersupersave` (or `powersave`) via the active bootloader.
- **Intel LPMD:** Tunes `intel_lpmd_config.xml` (if installed) with tighter WLT EPP/EPB targets on balanced mode and `PowersaverDef=-1` so `power-saver` EPP persists.
- **Service cleanup:** Disables unused bare-metal/guest services (`ModemManager`, `vmtoolsd`, `vboxservice`, `qemu-guest-agent`, `vgauthd`, `iscsi-*`, `irqbalance`), unused storage daemons (`stratisd`, `lvm2-monitor`, `mdmonitor` — only when no active volumes exist), and switches `docker.service` to on-demand `docker.socket` activation when no containers are running.
- **Backups:** All modified configs, disabled services, and original BIOS values are recorded under `/var/lib/thinkpad-power-tune/backup` for clean `--revert`.

## License

This project is licensed under the **GNU Affero General Public License v3.0** (AGPL-3.0). See the [`LICENSE`](LICENSE) file for the full license text.
