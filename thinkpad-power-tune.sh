#!/usr/bin/env bash
#
# thinkpad-power-tune.sh
# Portable, reversible battery-life tuning script for Intel ThinkPad laptops
# (tuned and verified on Lenovo ThinkPad T14 Gen 5 / Intel Core Ultra 5 135H).
#
# Supported distros:
#   Fedora / RHEL / Alma / Rocky, Ubuntu / Debian / Pop!_OS,
#   Arch / CachyOS / EndeavourOS / Manjaro, openSUSE, and other systemd Linux distros.
#
# Supported bootloaders (for pcie_aspm.policy):
#   grubby, kernelstub, systemd-boot, and GRUB2 (update-grub / grub-mkconfig / grub2-mkconfig).
#
# Supported power stacks:
#   - tuned + tuned-ppd (Fedora 41+, RHEL, or installed on any distro)
#   - tuned standalone
#   - power-profiles-daemon (Ubuntu/Debian/Arch/openSUSE GNOME/KDE) or bare systemd
#     via udev AC/battery hook + systemd oneshot + sysctl.d
#
# Usage:
#   sudo ./thinkpad-power-tune.sh --apply [--with-bios] [--disable-ethernet-bios] [--disable-thunderbolt-bios] [--keep-bluetooth] [--aspm powersupersave|powersave] [--battery-brightness <10-100>]
#   sudo ./thinkpad-power-tune.sh --revert
#   sudo ./thinkpad-power-tune.sh --charge-mode travel|desk
#        ./thinkpad-power-tune.sh --status

set -euo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

BACKUP_DIR="/var/lib/thinkpad-power-tune/backup"
HELPER_BIN="/usr/local/libexec/thinkpad-power-profile"
HELPER_CONF="/etc/thinkpad-power-tune.conf"
TUNED_BAL_DIR="/etc/tuned/profiles/thinkpad-battery-balanced"
TUNED_PS_DIR="/etc/tuned/profiles/thinkpad-battery-powersave"
MODPROBE_FILE="/etc/modprobe.d/99-thinkpad-power.conf"
UDEV_FILE="/etc/udev/rules.d/99-thinkpad-power.rules"
SYSCTL_FILE="/etc/sysctl.d/99-thinkpad-power.conf"
SYSTEMD_SVC="/etc/systemd/system/thinkpad-power-tune.service"
PPD_CONF="/etc/tuned/ppd.conf"

ETHTOOL_BIN="$(command -v ethtool || true)"
IW_BIN="$(command -v iw || true)"
RFKILL_BIN="$(command -v rfkill || true)"

ACTION=""
WITH_BIOS=0
DISABLE_ETH_BIOS=0
DISABLE_TBT_BIOS=0
BT_AUTO_OFF=1
ASPM_POLICY="powersupersave"
CHARGE_MODE=""
BAT_BRIGHTNESS_PCT=0

# Bare-metal unnecessary services detected as enabled in audit reports
# Note: irqbalance spreads IRQs across P/E compute cores on single-socket laptops,
# working against LP E-core consolidation; backed up & restored on --revert.
UNUSED_SERVICES=(
    ModemManager.service
    vmtoolsd.service
    vboxservice.service
    qemu-guest-agent.service
    vgauthd.service
    iscsi-onboot.service
    iscsi-starter.service
    irqbalance.service
)

# Storage daemons disabled only when no corresponding pools/volumes/arrays exist
CONDITIONAL_STORAGE_SERVICES=(
    stratisd.service
    lvm2-monitor.service
    mdmonitor.service
)

# Optional BIOS (thinklmi) attributes to optimize when --with-bios is passed
declare -A BIOS_TARGETS=(
    [AlwaysOnUSB]="Disable"
    [WakeOnLAN]="Disable"
    [WakeOnLANDock]="Disable"
    [AMTControl]="Disable"
)

usage() {
    cat <<'EOF'
Usage: thinkpad-power-tune.sh <ACTION> [OPTIONS]

Actions:
  --apply                   Apply battery-life optimizations (reversible)
  --revert                  Restore all backed-up configs, services, and kernel args
  --status                  Show current live power & tuning state (no root required)
  --charge-mode <mode>      Switch battery charge thresholds:
                              travel -> 95% start / 100% stop (max runtime)
                              desk   -> 75% start / 80% stop  (battery longevity)

Options for --apply:
  --with-bios               Also disable AlwaysOnUSB, WakeOnLAN, WakeOnLANDock,
                            and AMTControl in ThinkPad BIOS via thinklmi
                            (recommended: AMTControl=Disable prevents PMC0:ME
                            LTR from blocking Package C6/C8/C10)
  --disable-ethernet-bios   Opt-in BIOS EthernetLANAccess=Disable via thinklmi
                            (only if you never use wired RJ45 Ethernet)
  --disable-thunderbolt-bios
                            Opt-in BIOS ThunderboltAccess=Disable via thinklmi
                            (only if you never use Thunderbolt/USB4 PCIe docks)
  --keep-bluetooth          Do not auto-soft-block idle Bluetooth on battery
                            (default: soft-blocks BT on battery only if no BT
                            device is connected, and restores on AC)
  --aspm <policy>           PCIe ASPM kernel policy: powersupersave (default) or powersave
  --battery-brightness <%>  Optional brightness cap (10-100%) on battery; restores on AC
  -h, --help                Show this help
EOF
}

ORIG_ARGS=("$@")
while [[ $# -gt 0 ]]; do
    case "$1" in
        --apply)
            ACTION="apply"
            shift
            ;;
        --revert)
            ACTION="revert"
            shift
            ;;
        --status)
            ACTION="status"
            shift
            ;;
        --charge-mode)
            ACTION="charge"
            CHARGE_MODE="${2:-}"
            shift 2
            ;;
        --with-bios)
            WITH_BIOS=1
            shift
            ;;
        --disable-ethernet-bios)
            DISABLE_ETH_BIOS=1
            shift
            ;;
        --disable-thunderbolt-bios)
            DISABLE_TBT_BIOS=1
            shift
            ;;
        --keep-bluetooth)
            BT_AUTO_OFF=0
            shift
            ;;
        --aspm)
            ASPM_POLICY="${2:-powersupersave}"
            shift 2
            ;;
        --battery-brightness)
            BAT_BRIGHTNESS_PCT="${2:-}"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if [[ -z "$ACTION" ]]; then
    usage
    exit 1
fi

log()  { printf '[+] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }

require_root() {
    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        exec sudo -- "$0" "${ORIG_ARGS[@]}"
    fi
}

backup_once() {
    local src="$1"
    local dst="$2"
    mkdir -p "$(dirname "$dst")"
    if [[ -f "$src" && ! -f "$dst" ]]; then
        cp -a "$src" "$dst"
    fi
}

restorecon_if_available() {
    if command -v restorecon >/dev/null 2>&1; then
        restorecon -RF "$@" 2>/dev/null || true
    fi
}

# ---------------------------------------------------------------------------
# Dynamic Hardware & Environment Discovery Helpers
# ---------------------------------------------------------------------------
detect_ac_online() {
    local ps
    for ps in /sys/class/power_supply/*; do
        [[ -r "$ps/type" && -r "$ps/online" ]] || continue
        if [[ "$(cat "$ps/type" 2>/dev/null)" == "Mains" ]]; then
            cat "$ps/online" 2>/dev/null
            return 0
        fi
    done
    echo "unknown"
}

detect_battery_dir() {
    local bat
    for bat in /sys/class/power_supply/BAT*; do
        [[ -d "$bat" ]] || continue
        if [[ -r "$bat/charge_control_start_threshold" || -r "$bat/energy_now" || -r "$bat/charge_now" ]]; then
            echo "$bat"
            return 0
        fi
    done
    echo "/sys/class/power_supply/BAT0"
}

detect_intel_drm_card() {
    local card
    for card in /sys/class/drm/card[0-9]; do
        [[ -d "$card/gt/gt0" ]] || continue
        if [[ "$(cat "$card/device/vendor" 2>/dev/null || true)" == "0x8086" ]]; then
            echo "$card"
            return 0
        fi
    done
    echo ""
}

detect_backlight_dir() {
    local bl
    for bl in /sys/class/backlight/intel_backlight /sys/class/backlight/*; do
        [[ -d "$bl" && -r "$bl/brightness" && -r "$bl/max_brightness" ]] || continue
        echo "$bl"
        return 0
    done
    echo ""
}

detect_e1000e_bdf() {
    local d
    for d in /sys/bus/pci/drivers/e1000e/*:*:*.*; do
        [[ -d "$d" ]] || continue
        basename "$d"
        return 0
    done
    [[ -d /sys/bus/pci/devices/0000:00:1f.6 ]] && echo "0000:00:1f.6" || echo ""
}

detect_e1000e_netdev() {
    local bdf
    bdf="$(detect_e1000e_bdf)"
    [[ -n "$bdf" ]] || return 0
    local n
    for n in "/sys/bus/pci/devices/${bdf}/net/"*; do
        [[ -d "$n" ]] || continue
        basename "$n"
        return 0
    done
}

detect_tbt_nhi_bdfs() {
    local d found=0
    for d in /sys/bus/pci/drivers/thunderbolt/*:*:*.*; do
        [[ -d "$d" ]] || continue
        basename "$d"
        found=1
    done
    if [[ $found -eq 0 ]]; then
        for d in 0000:00:0d.2 0000:00:0d.3; do
            [[ -d "/sys/bus/pci/devices/${d}" ]] && echo "$d"
        done
    fi
}

detect_wifi_bdfs() {
    local net dev
    for net in /sys/class/net/*; do
        [[ -d "$net/wireless" && -L "$net/device" ]] || continue
        dev="$(basename "$(readlink -f "$net/device")")"
        [[ "$dev" == *:*:*.* ]] && echo "$dev"
    done | sort -u
}

detect_lpmd_cfg() {
    local fam mod cfg
    fam="$(awk -F: '/^cpu family/{gsub(/ /,"",$2); print $2; exit}' /proc/cpuinfo 2>/dev/null || true)"
    mod="$(awk -F: '/^model[[:space:]]*:/{gsub(/ /,"",$2); print $2; exit}' /proc/cpuinfo 2>/dev/null || true)"
    if [[ -n "$fam" && -n "$mod" && -f "/etc/intel_lpmd/intel_lpmd_config_F${fam}_M${mod}.xml" ]]; then
        echo "/etc/intel_lpmd/intel_lpmd_config_F${fam}_M${mod}.xml"
    elif [[ -f /etc/intel_lpmd/intel_lpmd_config.xml ]]; then
        echo "/etc/intel_lpmd/intel_lpmd_config.xml"
    else
        echo ""
    fi
}

detect_power_stack() {
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl list-unit-files tuned.service 2>/dev/null | grep -q 'tuned.service' && \
           systemctl list-unit-files tuned-ppd.service 2>/dev/null | grep -q 'tuned-ppd.service'; then
            echo "tuned-ppd"
            return 0
        elif systemctl list-unit-files tuned.service 2>/dev/null | grep -q 'tuned.service'; then
            echo "tuned-only"
            return 0
        elif systemctl list-unit-files power-profiles-daemon.service 2>/dev/null | grep -q 'power-profiles-daemon.service'; then
            echo "ppd"
            return 0
        fi
    fi
    echo "standalone"
}

# ---------------------------------------------------------------------------
# Portable Kernel Command Line Management
# Supports: grubby, kernelstub, systemd-boot, GRUB2 (Debian/Ubuntu/Arch/openSUSE)
# ---------------------------------------------------------------------------
set_kernel_arg() {
    local key="$1"
    local val="$2"
    local arg="${key}=${val}"
    local updated=0

    if command -v grubby >/dev/null 2>&1; then
        log "Setting kernel parameter ${arg} via grubby..."
        grubby --update-kernel=ALL --remove-args="$key" >/dev/null 2>&1 || true
        grubby --update-kernel=ALL --args="$arg"
        updated=1
    elif command -v kernelstub >/dev/null 2>&1; then
        log "Setting kernel parameter ${arg} via kernelstub..."
        kernelstub -d "${key}=powersupersave" >/dev/null 2>&1 || true
        kernelstub -d "${key}=powersave" >/dev/null 2>&1 || true
        kernelstub -d "${key}=default" >/dev/null 2>&1 || true
        kernelstub -a "$arg"
        updated=1
    else
        # Check systemd-boot loader entries / /etc/kernel/cmdline
        local entry_dir=""
        for d in /boot/loader/entries /efi/loader/entries /boot/efi/loader/entries; do
            if [[ -d "$d" ]] && compgen -G "${d}/*.conf" >/dev/null 2>&1; then
                entry_dir="$d"
                break
            fi
        done

        if [[ -n "$entry_dir" ]]; then
            log "Setting kernel parameter ${arg} in systemd-boot entries (${entry_dir})..."
            local f
            for f in "${entry_dir}"/*.conf; do
                [[ -f "$f" ]] || continue
                backup_once "$f" "${BACKUP_DIR}/sdboot/$(basename "$f")"
                sed -i -E "s/[[:space:]]+${key}=[^[:space:]]+//g" "$f"
                if grep -q '^options[[:space:]]' "$f"; then
                    sed -i -E "/^options[[:space:]]/ s|\$| ${arg}|" "$f"
                fi
            done
            if [[ -f /etc/kernel/cmdline ]]; then
                backup_once /etc/kernel/cmdline "${BACKUP_DIR}/kernel_cmdline"
                sed -i -E "s/[[:space:]]*${key}=[^[:space:]]+//g; s/[[:space:]]+$//" /etc/kernel/cmdline
                sed -i -E "1 s|\$| ${arg}|" /etc/kernel/cmdline
            fi
            updated=1
        fi

        if [[ -f /etc/default/grub ]]; then
            log "Setting kernel parameter ${arg} in /etc/default/grub..."
            backup_once /etc/default/grub "${BACKUP_DIR}/grub.default"
            local grub_tmp
            grub_tmp="$(mktemp)"
            awk -v key="$key" -v arg="$arg" '
                BEGIN { found = 0 }
                /^GRUB_CMDLINE_LINUX_DEFAULT=/ {
                    found = 1
                    line = $0
                    sub(/^GRUB_CMDLINE_LINUX_DEFAULT=/, "", line)
                    q = substr(line, 1, 1)
                    if (q == "\"" || q == "\047") {
                        body = substr(line, 2)
                        sub(q "[[:space:]]*$", "", body)
                    } else {
                        q = "\""
                        body = line
                    }
                    gsub("(^|[[:space:]]+)" key "=[^[:space:]]+", "", body)
                    gsub(/^[[:space:]]+|[[:space:]]+$/, "", body)
                    if (body != "") body = body " " arg; else body = arg
                    print "GRUB_CMDLINE_LINUX_DEFAULT=" q body q
                    next
                }
                { print }
                END { if (!found) print "GRUB_CMDLINE_LINUX_DEFAULT=\"" arg "\"" }
            ' /etc/default/grub > "$grub_tmp"
            cat "$grub_tmp" > /etc/default/grub
            rm -f "$grub_tmp"
            if command -v update-grub >/dev/null 2>&1; then
                update-grub >/dev/null 2>&1 || warn "update-grub reported an error; verify GRUB config."
            elif command -v grub-mkconfig >/dev/null 2>&1 && [[ -d /boot/grub ]]; then
                grub-mkconfig -o /boot/grub/grub.cfg >/dev/null 2>&1 || warn "grub-mkconfig reported an error."
            elif command -v grub2-mkconfig >/dev/null 2>&1 && [[ -d /boot/grub2 ]]; then
                grub2-mkconfig -o /boot/grub2/grub.cfg >/dev/null 2>&1 || warn "grub2-mkconfig reported an error."
            else
                warn "Updated /etc/default/grub, but could not find update-grub/grub-mkconfig; regenerate GRUB config manually."
            fi
            updated=1
        fi
    fi

    if [[ $updated -eq 0 ]]; then
        warn "No supported bootloader tool (grubby/kernelstub/systemd-boot/GRUB) detected; add ${arg} to your kernel cmdline manually."
    fi

    # Apply live immediately if writable
    if [[ "$key" == "pcie_aspm.policy" && -w /sys/module/pcie_aspm/parameters/policy ]]; then
        echo "$val" > /sys/module/pcie_aspm/parameters/policy 2>/dev/null || true
    fi
}

remove_kernel_arg() {
    local key="$1"

    if command -v grubby >/dev/null 2>&1; then
        grubby --update-kernel=ALL --remove-args="$key" >/dev/null 2>&1 || true
        log "Removed ${key} via grubby."
    elif command -v kernelstub >/dev/null 2>&1; then
        kernelstub -d "${key}=powersupersave" >/dev/null 2>&1 || true
        kernelstub -d "${key}=powersave" >/dev/null 2>&1 || true
        kernelstub -d "${key}=default" >/dev/null 2>&1 || true
        log "Removed ${key} via kernelstub."
    else
        local entry_dir=""
        for d in /boot/loader/entries /efi/loader/entries /boot/efi/loader/entries; do
            if [[ -d "$d" ]] && compgen -G "${d}/*.conf" >/dev/null 2>&1; then
                entry_dir="$d"
                break
            fi
        done
        if [[ -n "$entry_dir" ]]; then
            local f
            for f in "${entry_dir}"/*.conf; do
                [[ -f "$f" ]] || continue
                sed -i -E "s/[[:space:]]+${key}=[^[:space:]]+//g" "$f"
            done
            if [[ -f "${BACKUP_DIR}/kernel_cmdline" && -f /etc/kernel/cmdline ]]; then
                cp -a "${BACKUP_DIR}/kernel_cmdline" /etc/kernel/cmdline
            elif [[ -f /etc/kernel/cmdline ]]; then
                sed -i -E "s/[[:space:]]*${key}=[^[:space:]]+//g; s/[[:space:]]+$//" /etc/kernel/cmdline
            fi
            log "Removed ${key} from systemd-boot entries."
        fi
        if [[ -f "${BACKUP_DIR}/grub.default" && -f /etc/default/grub ]]; then
            cp -a "${BACKUP_DIR}/grub.default" /etc/default/grub
            if command -v update-grub >/dev/null 2>&1; then
                update-grub >/dev/null 2>&1 || true
            elif command -v grub-mkconfig >/dev/null 2>&1 && [[ -d /boot/grub ]]; then
                grub-mkconfig -o /boot/grub/grub.cfg >/dev/null 2>&1 || true
            elif command -v grub2-mkconfig >/dev/null 2>&1 && [[ -d /boot/grub2 ]]; then
                grub2-mkconfig -o /boot/grub2/grub.cfg >/dev/null 2>&1 || true
            fi
            log "Restored original /etc/default/grub."
        fi
    fi
}

# ---------------------------------------------------------------------------
# Status View
# ---------------------------------------------------------------------------
show_status() {
    echo "=== ThinkPad Power Status ==="
    local ac bat_dir drm_card bl_dir eth_bdf lpmd_cfg stack
    ac="$(detect_ac_online)"
    bat_dir="$(detect_battery_dir)"
    drm_card="$(detect_intel_drm_card)"
    bl_dir="$(detect_backlight_dir)"
    eth_bdf="$(detect_e1000e_bdf)"
    lpmd_cfg="$(detect_lpmd_cfg)"
    stack="$(detect_power_stack)"

    echo "Power stack        : ${stack}"
    echo "Power source       : $([[ "$ac" == "1" ]] && echo "AC Online" || echo "On Battery")"

    if [[ -d "$bat_dir" ]]; then
        local pw="?" cap start end
        if [[ -r "$bat_dir/power_now" ]]; then
            pw="$(awk '{printf "%.2f W", $1/1000000}' "$bat_dir/power_now")"
        elif [[ -r "$bat_dir/current_now" && -r "$bat_dir/voltage_now" ]]; then
            pw="$(awk -v c="$(cat "$bat_dir/current_now")" -v v="$(cat "$bat_dir/voltage_now")" 'BEGIN {printf "%.2f W", (c*v)/1e12}')"
        fi
        cap="$(cat "$bat_dir/capacity" 2>/dev/null || echo '?')"
        start="$(cat "$bat_dir/charge_control_start_threshold" 2>/dev/null || echo '?')"
        end="$(cat "$bat_dir/charge_control_end_threshold" 2>/dev/null || echo '?')"
        echo "Battery ($(basename "$bat_dir"))     : ${cap}% | Draw: ${pw} | Thresholds: ${start}%-${end}%"
    fi

    if command -v tuned-adm >/dev/null 2>&1; then
        echo "TuneD profile      : $(tuned-adm active 2>/dev/null | sed 's/Current active profile: //' || echo '(daemon unreachable)')"
    elif command -v powerprofilesctl >/dev/null 2>&1; then
        echo "PPD profile        : $(powerprofilesctl get 2>/dev/null || echo '(daemon unreachable)')"
    fi
    if [[ -r /sys/class/platform-profile/platform-profile-0/profile ]]; then
        echo "Platform profile   : $(cat /sys/class/platform-profile/platform-profile-0/profile 2>/dev/null || echo '?')"
    elif [[ -r /sys/firmware/acpi/platform_profile ]]; then
        echo "Platform profile   : $(cat /sys/firmware/acpi/platform_profile 2>/dev/null || echo '?')"
    fi
    echo "CPU EPP / EPB      : $(cat /sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference 2>/dev/null || echo '?') / $(cat /sys/devices/system/cpu/cpu0/power/energy_perf_bias 2>/dev/null || echo '?')"
    echo "CPU no_turbo       : $(cat /sys/devices/system/cpu/intel_pstate/no_turbo 2>/dev/null || echo '?')"

    if [[ -r /sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw ]]; then
        local pl1 pl2
        pl1="$(awk '{printf "%.1f W", $1/1000000}' /sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw)"
        pl2="$(awk '{printf "%.1f W", $1/1000000}' /sys/class/powercap/intel-rapl:0/constraint_1_power_limit_uw)"
        echo "RAPL Limits        : PL1=${pl1} | PL2=${pl2}"
    fi

    echo "PCIe ASPM policy   : $(cat /sys/module/pcie_aspm/parameters/policy 2>/dev/null || echo '?')"
    echo "nmi_watchdog       : $(cat /proc/sys/kernel/nmi_watchdog 2>/dev/null || echo '?')"
    echo "dirty_writeback    : $(cat /proc/sys/vm/dirty_writeback_centisecs 2>/dev/null || echo '?') cs"
    if [[ -r /proc/sys/fs/xfs/xfssyncd_centisecs ]]; then
        echo "XFS xfssyncd       : $(cat /proc/sys/fs/xfs/xfssyncd_centisecs 2>/dev/null || echo '?') cs"
    fi

    if [[ -n "$bl_dir" ]]; then
        local cur max pct
        cur="$(cat "$bl_dir/brightness")"
        max="$(cat "$bl_dir/max_brightness")"
        pct="$(( cur * 100 / (max > 0 ? max : 1) ))"
        echo "Backlight          : ${pct}% (${cur}/${max})"
        if [[ "$ac" != "1" && $pct -gt 70 ]]; then
            echo "  [!] Tip: Backlight at ${pct}% draws ~3.5-4.5W; lowering to 45-60% saves ~2.5-3.5W."
        fi
    fi

    if [[ -n "$drm_card" && -r "${drm_card}/gt/gt0/rps_max_freq_mhz" ]]; then
        local g0max g0boost g1max
        g0max="$(cat "${drm_card}/gt/gt0/rps_max_freq_mhz" 2>/dev/null || echo '?')"
        g0boost="$(cat "${drm_card}/gt/gt0/rps_boost_freq_mhz" 2>/dev/null || echo '?')"
        g1max="$(cat "${drm_card}/gt/gt1/rps_max_freq_mhz" 2>/dev/null || echo '?')"
        echo "iGPU Freq Caps     : $(basename "$drm_card") gt0 max=${g0max} MHz boost=${g0boost} MHz | gt1 max=${g1max} MHz"
    fi

    _pci_active_pct() {
        local d="/sys/bus/pci/devices/$1/power"
        local a s
        a="$(cat "$d/runtime_active_time" 2>/dev/null || echo 0)"
        s="$(cat "$d/runtime_suspended_time" 2>/dev/null || echo 0)"
        awk -v a="$a" -v s="$s" 'BEGIN { if (a+s > 0) printf "%.1f%%", (a*100.0)/(a+s); else printf "?" }'
    }

    if [[ -n "$eth_bdf" && -d "/sys/bus/pci/devices/${eth_bdf}" ]]; then
        echo "Ethernet (${eth_bdf#0000:}) : ctrl=$(cat /sys/bus/pci/devices/${eth_bdf}/power/control 2>/dev/null || echo '?') status=$(cat /sys/bus/pci/devices/${eth_bdf}/power/runtime_status 2>/dev/null || echo '?') active=$(_pci_active_pct "$eth_bdf") wakeup=$(cat /sys/bus/pci/devices/${eth_bdf}/power/wakeup 2>/dev/null || echo '?')"
    fi
    local tbt
    while IFS= read -r tbt; do
        [[ -n "$tbt" ]] || continue
        echo "TBT DMA  (${tbt#0000:}) : ctrl=$(cat /sys/bus/pci/devices/${tbt}/power/control 2>/dev/null || echo '?') status=$(cat /sys/bus/pci/devices/${tbt}/power/runtime_status 2>/dev/null || echo '?') active=$(_pci_active_pct "$tbt") delay=$(cat /sys/bus/pci/devices/${tbt}/power/autosuspend_delay_ms 2>/dev/null || echo '?')ms"
    done < <(detect_tbt_nhi_bdfs)
    local wifi_bdf
    while IFS= read -r wifi_bdf; do
        [[ -n "$wifi_bdf" ]] || continue
        local ps_param=""
        [[ -r /sys/module/iwlmld/parameters/power_scheme ]] && ps_param="iwlmld.power_scheme=$(cat /sys/module/iwlmld/parameters/power_scheme 2>/dev/null)"
        [[ -z "$ps_param" && -r /sys/module/iwlmvm/parameters/power_scheme ]] && ps_param="iwlmvm.power_scheme=$(cat /sys/module/iwlmvm/parameters/power_scheme 2>/dev/null)"
        echo "Wi-Fi    (${wifi_bdf#0000:}) : ctrl=$(cat /sys/bus/pci/devices/${wifi_bdf}/power/control 2>/dev/null || echo '?') iwlwifi.power_save=$(cat /sys/module/iwlwifi/parameters/power_save 2>/dev/null || echo '?') ${ps_param}"
    done < <(detect_wifi_bdfs)
    if [[ -n "$RFKILL_BIN" && -x "$RFKILL_BIN" ]]; then
        local bt_rf
        bt_rf="$("$RFKILL_BIN" -n -o TYPE,SOFT 2>/dev/null | awk '$1=="bluetooth"{print $2; exit}' || echo '?')"
        echo "Bluetooth rfkill   : ${bt_rf:-unknown}"
    fi
    if [[ -n "$lpmd_cfg" && -r "$lpmd_cfg" ]]; then
        local bdef pdef wlt_sum
        bdef="$(grep -oE '<BalancedDef>[^<]+</BalancedDef>' "$lpmd_cfg" 2>/dev/null || echo '?')"
        pdef="$(grep -oE '<PowersaverDef>[^<]+</PowersaverDef>' "$lpmd_cfg" 2>/dev/null || echo '?')"
        wlt_sum="$(awk '
            /<Name>/ { if ($0 ~ /WLT_/) { gsub(/.*<Name>[[:space:]]*|[[:space:]]*<\/Name>.*/, ""); name=$0 } }
            /<EPP>/  { if (name != "") { gsub(/[^0-9-]/, ""); epp=$0 } }
            /<EPB>/  { if (name != "") { gsub(/[^0-9-]/, ""); printf "%s=%s/%s ", name, epp, $0; name="" } }
        ' "$lpmd_cfg" 2>/dev/null || true)"
        echo "intel_lpmd         : ${bdef} ${pdef}"
        [[ -n "$wlt_sum" ]] && echo "intel_lpmd WLT     : ${wlt_sum}"
    fi
    if command -v systemctl >/dev/null 2>&1; then
        local irqb_en irqb_act
        irqb_en="$(systemctl is-enabled irqbalance.service 2>/dev/null || true)"
        irqb_act="$(systemctl is-active irqbalance.service 2>/dev/null || true)"
        echo "irqbalance.service : enabled=${irqb_en:-not-found} active=${irqb_act:-inactive}"
    fi
    if [[ -r /sys/kernel/debug/pmc_core/slp_s0_residency_usec ]]; then
        echo "S0ix slp_s0_usec   : $(cat /sys/kernel/debug/pmc_core/slp_s0_residency_usec 2>/dev/null || echo '?')"
    fi
    if [[ -r /sys/class/firmware-attributes/thinklmi/attributes/AMTControl/current_value ]]; then
        echo "BIOS AMTControl    : $(cat /sys/class/firmware-attributes/thinklmi/attributes/AMTControl/current_value 2>/dev/null || echo '?')"
    fi
    if [[ -r /sys/kernel/debug/pmc_core/package_cstate_show ]]; then
        local pcs
        pcs="$(awk -F: '/Package C(2|6|8|10) / {gsub(/ /,"",$1); gsub(/ /,"",$2); printf "%s=%s ", $1, $2}' /sys/kernel/debug/pmc_core/package_cstate_show 2>/dev/null || true)"
        echo "Package C-States   : ${pcs:-?}"
    fi
    if [[ -r /sys/kernel/debug/pmc_core/ltr_show ]]; then
        local blockers
        blockers="$(awk '{
            ns = 0; ign = 0
            for (i = 3; i <= NF; i++) {
                if ($i == "Non-Snoop(ns):" || $i == "Snoop(ns):") {
                    v = $(i+1) + 0
                    if (v > 0 && (ns == 0 || v < ns)) ns = v
                }
                if ($i == "LTR_IGNORE:") ign = $(i+1) + 0
            }
            if (ns > 0 && ns < 1000000 && ign == 0) {
                printf "%s(idx=%s,%dns) ", $2, $1, ns
            }
        }' /sys/kernel/debug/pmc_core/ltr_show 2>/dev/null || true)"
        if [[ -n "$blockers" ]]; then
            echo "LTR PC10 Blockers  : [!] ${blockers}"
        else
            echo "LTR PC10 Blockers  : none"
        fi
    fi
    echo "Kernel cmdline     : $(grep -oE 'pcie_aspm\.policy=[^ ]+' /proc/cmdline 2>/dev/null || echo '(default)')"
}

# ---------------------------------------------------------------------------
# Battery Charge Threshold Switcher
# ---------------------------------------------------------------------------
set_charge_mode() {
    require_root
    local bat
    bat="$(detect_battery_dir)"
    [[ -d "$bat" ]] || { warn "Battery sysfs directory not found."; exit 1; }
    [[ -w "$bat/charge_control_start_threshold" ]] || { warn "Battery charge thresholds not writable on ${bat}."; exit 1; }

    case "$CHARGE_MODE" in
        travel)
            # Raise end threshold first so start <= end invariant holds
            echo 100 > "$bat/charge_control_end_threshold"
            echo 95  > "$bat/charge_control_start_threshold"
            log "Charge mode set to TRAVEL (95% start / 100% stop — full capacity)."
            ;;
        desk)
            # Lower start threshold first so start <= end invariant holds
            echo 75 > "$bat/charge_control_start_threshold"
            echo 80 > "$bat/charge_control_end_threshold"
            log "Charge mode set to DESK (75% start / 80% stop — battery longevity)."
            ;;
        *)
            warn "Invalid charge mode '$CHARGE_MODE'. Use 'travel' or 'desk'."
            exit 1
            ;;
    esac
}

# ---------------------------------------------------------------------------
# Install Shared Distro-Independent Runtime Helper (/usr/local/libexec/thinkpad-power-profile)
# ---------------------------------------------------------------------------
install_runtime_helper() {
    mkdir -p "$(dirname "$HELPER_BIN")"

    cat > "$HELPER_CONF" <<EOF
# Managed by thinkpad-power-tune.sh
BAT_BRIGHTNESS_PCT=${BAT_BRIGHTNESS_PCT}
BT_AUTO_OFF=${BT_AUTO_OFF}
EOF

    cat > "$HELPER_BIN" <<'EOF'
#!/usr/bin/env bash
# Distro-independent runtime power helper for Intel ThinkPad laptops
# Usage: thinkpad-power-profile start [balanced|powersave] | stop | auto
set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

BAT_BRIGHTNESS_PCT=0
BT_AUTO_OFF=1
[ -r /etc/thinkpad-power-tune.conf ] && . /etc/thinkpad-power-tune.conf

RAPL_PL1="/sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw"
RAPL_PL2="/sys/class/powercap/intel-rapl:0/constraint_1_power_limit_uw"
BL_STATE="/run/thinkpad-power-tune.prev_brightness"
BT_STATE="/run/thinkpad-power-tune.bt_blocked_by_us"

find_intel_drm_card() {
    local c
    for c in /sys/class/drm/card[0-9]; do
        [ -d "$c/gt/gt0" ] || continue
        if [ "$(cat "$c/device/vendor" 2>/dev/null || true)" = "0x8086" ]; then
            echo "$c"
            return 0
        fi
    done
    echo ""
}

find_backlight_dir() {
    local bl
    for bl in /sys/class/backlight/intel_backlight /sys/class/backlight/*; do
        [ -d "$bl" ] && [ -w "$bl/brightness" ] && [ -r "$bl/max_brightness" ] && { echo "$bl"; return 0; }
    done
    echo ""
}

is_ac_online() {
    local ps
    for ps in /sys/class/power_supply/*; do
        [ -r "$ps/type" ] && [ -r "$ps/online" ] || continue
        if [ "$(cat "$ps/type" 2>/dev/null)" = "Mains" ]; then
            [ "$(cat "$ps/online" 2>/dev/null)" = "1" ] && return 0 || return 1
        fi
    done
    return 1
}

set_wifi_powersave() {
    local state="$1" # on | off
    command -v iw >/dev/null 2>&1 || return 0
    local net iface
    for net in /sys/class/net/*; do
        [ -d "$net/wireless" ] || continue
        iface="$(basename "$net")"
        iw dev "$iface" set power_save "$state" 2>/dev/null || true
    done
}

# Enable runtime PM on safe PCI devices, explicitly skipping:
# - e1000e (Intel I219-LM 8086:550a): runtime PM auto breaks S0ix (GBE_PGD0_PG_STS=0)
# - serial / AMT KT Redirection (class 0x0700*): does not support runtime suspend
# - display (class 0x03*) and audio (class 0x0403*): managed by i915/xe and SOF/HDA drivers
enable_safe_pci_runtime_pm() {
    local d drv cls
    for d in /sys/bus/pci/devices/*:*:*.*; do
        [ -w "$d/power/control" ] || continue
        drv=""
        [ -L "$d/driver" ] && drv="$(basename "$(readlink -f "$d/driver" 2>/dev/null)" 2>/dev/null || true)"
        cls="$(cat "$d/class" 2>/dev/null || true)"
        case "$drv" in
            e1000e|serial|8250_pci) continue ;;
        esac
        case "$cls" in
            0x0700*) continue ;;
        esac
        echo auto > "$d/power/control" 2>/dev/null || true
    done
}

start_battery() {
    local mode="${1:-balanced}"
    local pl1 pl2 gt0_cap gt1_cap enforce_epp enforce_epb

    if [ "$mode" = "powersave" ]; then
        pl1=10000000; pl2=18000000
        gt0_cap=1000; gt1_cap=600
        enforce_epp="power"; enforce_epb="15"
    else
        pl1=15000000; pl2=28000000
        gt0_cap=1400; gt1_cap=800
        enforce_epp=""; enforce_epb=""
    fi

    # Cap Intel package power on battery (prevents 64W spikes & fan spinup)
    [ -w "$RAPL_PL1" ] && echo "$pl1" > "$RAPL_PL1" 2>/dev/null || true
    [ -w "$RAPL_PL2" ] && echo "$pl2" > "$RAPL_PL2" 2>/dev/null || true

    # Cap Intel iGPU (gt0) and media engine (gt1) boost/max clocks on battery
    local drm_card gt0_dir gt1_dir
    drm_card="$(find_intel_drm_card)"
    if [ -n "$drm_card" ]; then
        gt0_dir="${drm_card}/gt/gt0"
        gt1_dir="${drm_card}/gt/gt1"
        [ -w "${gt0_dir}/rps_max_freq_mhz" ]   && echo "$gt0_cap" > "${gt0_dir}/rps_max_freq_mhz" 2>/dev/null || true
        [ -w "${gt0_dir}/rps_boost_freq_mhz" ] && echo "$gt0_cap" > "${gt0_dir}/rps_boost_freq_mhz" 2>/dev/null || true
        [ -w "${gt1_dir}/rps_max_freq_mhz" ]   && echo "$gt1_cap" > "${gt1_dir}/rps_max_freq_mhz" 2>/dev/null || true
        [ -w "${gt1_dir}/rps_boost_freq_mhz" ] && echo "$gt1_cap" > "${gt1_dir}/rps_boost_freq_mhz" 2>/dev/null || true
    fi

    # Enable runtime PM on safe PCI endpoints (skips e1000e & serial/AMT)
    enable_safe_pci_runtime_pm

    # Shorten Thunderbolt NHI autosuspend delay from 15s to 2s on battery
    local tbt
    for tbt in /sys/bus/pci/drivers/thunderbolt/*:*:*.*; do
        [ -w "${tbt}/power/autosuspend_delay_ms" ] && echo 2000 > "${tbt}/power/autosuspend_delay_ms" 2>/dev/null || true
    done

    # Unblock deep Package C-states (PC6/PC8/PC10) if Intel ME asserts a stuck sub-1ms LTR
    # while mei_me is already runtime-suspended
    if [ -r /sys/kernel/debug/pmc_core/ltr_show ] && [ -w /sys/kernel/debug/pmc_core/ltr_ignore ]; then
        local me_dev me_status="active"
        for me_dev in /sys/bus/pci/drivers/mei_me/*:*:*.*; do
            [ -r "${me_dev}/power/runtime_status" ] && me_status="$(cat "${me_dev}/power/runtime_status" 2>/dev/null || echo active)"
        done
        if [ "$me_status" = "suspended" ]; then
            read -r me_idx me_ns me_ign <<EOME
$(awk '$2 == "PMC0:ME" {
    idx = $1; ns = 0; ign = 0
    for (i = 3; i <= NF; i++) {
        if ($i == "Non-Snoop(ns):" || $i == "Snoop(ns):") {
            v = $(i+1) + 0
            if (v > 0 && (ns == 0 || v < ns)) ns = v
        }
        if ($i == "LTR_IGNORE:") ign = $(i+1) + 0
    }
    printf "%s %d %d\n", idx, ns, ign
}' /sys/kernel/debug/pmc_core/ltr_show 2>/dev/null || true)
EOME
            if [ -n "${me_idx:-}" ] && [ "${me_ns:-0}" -gt 0 ] && [ "${me_ns:-0}" -lt 1000000 ] && [ "${me_ign:-1}" -eq 0 ]; then
                echo "$me_idx" > /sys/kernel/debug/pmc_core/ltr_ignore 2>/dev/null || true
            fi
        fi
    fi

    # Optional battery brightness cap (only lowers if brighter than cap; restores on AC)
    local bl_dir
    bl_dir="$(find_backlight_dir)"
    if [ "${BAT_BRIGHTNESS_PCT:-0}" -ge 10 ] && [ "${BAT_BRIGHTNESS_PCT:-0}" -le 100 ] && [ -n "$bl_dir" ]; then
        local cur_bl max_bl target_bl
        cur_bl="$(cat "${bl_dir}/brightness" 2>/dev/null || echo 0)"
        max_bl="$(cat "${bl_dir}/max_brightness" 2>/dev/null || echo 0)"
        if [ "$max_bl" -gt 0 ]; then
            target_bl=$(( max_bl * BAT_BRIGHTNESS_PCT / 100 ))
            if [ "$cur_bl" -gt "$target_bl" ]; then
                [ -f "$BL_STATE" ] || echo "$cur_bl" > "$BL_STATE"
                echo "$target_bl" > "${bl_dir}/brightness" 2>/dev/null || true
            fi
        fi
    fi

    # Ensure Wi-Fi power save is active on battery
    set_wifi_powersave on

    # Soft-block idle Bluetooth on battery ONLY if unblocked AND no BT device is connected
    if [ "${BT_AUTO_OFF:-1}" -eq 1 ] && command -v rfkill >/dev/null 2>&1; then
        if rfkill -n -o TYPE,SOFT 2>/dev/null | grep -q '^bluetooth[[:space:]]\+unblocked'; then
            local bt_connected=0 conn
            for conn in /sys/class/bluetooth/hci*/hci*:*; do
                if [ -e "$conn" ]; then
                    bt_connected=1
                    break
                fi
            done
            if [ "$bt_connected" -eq 0 ] && command -v bluetoothctl >/dev/null 2>&1; then
                if bluetoothctl devices Connected 2>/dev/null | grep -q '^Device '; then
                    bt_connected=1
                fi
            fi
            if [ "$bt_connected" -eq 0 ]; then
                rfkill block bluetooth 2>/dev/null && touch "$BT_STATE" || true
            fi
        fi
    fi

    # Re-assert powersave EPP/EPB after intel_lpmd settles on profile switch
    if [ -n "$enforce_epp" ] || [ -n "$enforce_epb" ]; then
        sleep 1
        local f
        if [ -n "$enforce_epp" ]; then
            for f in /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference; do
                [ -w "$f" ] && echo "$enforce_epp" > "$f" 2>/dev/null || true
            done
        fi
        if [ -n "$enforce_epb" ]; then
            for f in /sys/devices/system/cpu/cpu*/power/energy_perf_bias; do
                [ -w "$f" ] && echo "$enforce_epb" > "$f" 2>/dev/null || true
            done
        fi
    fi
}

stop_battery() {
    # Restore stock 64W RAPL limits on AC
    [ -w "$RAPL_PL1" ] && echo 64000000 > "$RAPL_PL1" 2>/dev/null || true
    [ -w "$RAPL_PL2" ] && echo 64000000 > "$RAPL_PL2" 2>/dev/null || true

    # Restore full Intel iGPU RP0 clocks
    local drm_card gt0_dir gt1_dir gt0_rp0 gt1_rp0
    drm_card="$(find_intel_drm_card)"
    if [ -n "$drm_card" ]; then
        gt0_dir="${drm_card}/gt/gt0"
        gt1_dir="${drm_card}/gt/gt1"
        if [ -r "${gt0_dir}/rps_RP0_freq_mhz" ]; then
            gt0_rp0="$(cat "${gt0_dir}/rps_RP0_freq_mhz" 2>/dev/null || echo 2200)"
            [ -w "${gt0_dir}/rps_max_freq_mhz" ]   && echo "$gt0_rp0" > "${gt0_dir}/rps_max_freq_mhz" 2>/dev/null || true
            [ -w "${gt0_dir}/rps_boost_freq_mhz" ] && echo "$gt0_rp0" > "${gt0_dir}/rps_boost_freq_mhz" 2>/dev/null || true
        fi
        if [ -r "${gt1_dir}/rps_RP0_freq_mhz" ]; then
            gt1_rp0="$(cat "${gt1_dir}/rps_RP0_freq_mhz" 2>/dev/null || echo 1300)"
            [ -w "${gt1_dir}/rps_max_freq_mhz" ]   && echo "$gt1_rp0" > "${gt1_dir}/rps_max_freq_mhz" 2>/dev/null || true
            [ -w "${gt1_dir}/rps_boost_freq_mhz" ] && echo "$gt1_rp0" > "${gt1_dir}/rps_boost_freq_mhz" 2>/dev/null || true
        fi
    fi

    # Restore pre-cap backlight brightness if we lowered it
    local bl_dir prev_bl
    bl_dir="$(find_backlight_dir)"
    if [ -f "$BL_STATE" ] && [ -n "$bl_dir" ]; then
        prev_bl="$(cat "$BL_STATE" 2>/dev/null || true)"
        [ -n "$prev_bl" ] && echo "$prev_bl" > "${bl_dir}/brightness" 2>/dev/null || true
        rm -f "$BL_STATE"
    fi

    # Restore default 15s Thunderbolt NHI autosuspend delay on AC
    local tbt
    for tbt in /sys/bus/pci/drivers/thunderbolt/*:*:*.*; do
        [ -w "${tbt}/power/autosuspend_delay_ms" ] && echo 15000 > "${tbt}/power/autosuspend_delay_ms" 2>/dev/null || true
    done

    # Restore Bluetooth if we soft-blocked it when entering battery mode
    if [ -f "$BT_STATE" ] && command -v rfkill >/dev/null 2>&1; then
        rfkill unblock bluetooth 2>/dev/null || true
        rm -f "$BT_STATE"
    fi

    set_wifi_powersave off
}

case "${1:-auto}" in
    start)
        start_battery "${2:-balanced}"
        ;;
    stop)
        stop_battery
        ;;
    auto)
        if is_ac_online; then
            stop_battery
        else
            mode="balanced"
            if command -v powerprofilesctl >/dev/null 2>&1; then
                [ "$(powerprofilesctl get 2>/dev/null || true)" = "power-saver" ] && mode="powersave"
            fi
            start_battery "$mode"
        fi
        ;;
    *)
        echo "Usage: $0 {start [balanced|powersave]|stop|auto}" >&2
        exit 1
        ;;
esac
exit 0
EOF
    chmod 755 "$HELPER_BIN"
    restorecon_if_available "$HELPER_BIN" "$HELPER_CONF"
}

write_tuned_wrapper_script() {
    local target="$1"
    local mode="$2"
    cat > "$target" <<EOF
#!/usr/bin/env bash
if [ -r /usr/lib/tuned/functions ]; then
    . /usr/lib/tuned/functions
fi

start() {
    "${HELPER_BIN}" start "${mode}"
    return 0
}

stop() {
    "${HELPER_BIN}" stop
    return 0
}

if declare -F process >/dev/null 2>&1; then
    process "\$@"
else
    case "\${1:-}" in
        start) start ;;
        stop)  stop ;;
    esac
fi
EOF
    chmod 755 "$target"
}

# ---------------------------------------------------------------------------
# Apply Optimizations
# ---------------------------------------------------------------------------
apply_tuning() {
    require_root
    mkdir -p "$BACKUP_DIR"

    if [[ "$ASPM_POLICY" != "powersupersave" && "$ASPM_POLICY" != "powersave" ]]; then
        warn "Invalid --aspm policy '$ASPM_POLICY'. Use 'powersupersave' or 'powersave'."
        exit 1
    fi

    if [[ "$BAT_BRIGHTNESS_PCT" != "0" ]]; then
        if ! [[ "$BAT_BRIGHTNESS_PCT" =~ ^[0-9]+$ ]] || (( BAT_BRIGHTNESS_PCT < 10 || BAT_BRIGHTNESS_PCT > 100 )); then
            warn "Invalid --battery-brightness '$BAT_BRIGHTNESS_PCT'. Use an integer between 10 and 100."
            exit 1
        fi
    fi

    local power_stack
    power_stack="$(detect_power_stack)"
    log "Detected power management stack: ${power_stack}"

    if command -v systemctl >/dev/null 2>&1 && systemctl is-active tlp.service >/dev/null 2>&1; then
        warn "tlp.service is active. TLP manages RAPL/PCI/sysctls itself; consider disabling TLP or reviewing overlap."
    fi

    # 1. Install shared distro-independent runtime battery helper
    log "Installing portable runtime helper (${HELPER_BIN})..."
    install_runtime_helper

    # Conditional XFS sysctl line (only if XFS is present on this distro)
    local xfs_sysctl_line=""
    if [[ -w /proc/sys/fs/xfs/xfssyncd_centisecs ]]; then
        xfs_sysctl_line="fs.xfs.xfssyncd_centisecs=6000"
    fi

    # Wire into detected power stack
    if [[ "$power_stack" == "tuned-ppd" || "$power_stack" == "tuned-only" ]]; then
        log "Creating custom TuneD battery profiles (balanced + powersave)..."
        mkdir -p "$TUNED_BAL_DIR" "$TUNED_PS_DIR"

        cat > "${TUNED_BAL_DIR}/tuned.conf" <<EOF
[main]
summary=ThinkPad balanced profile optimized for battery life
include=balanced

[acpi]
platform_profile=low-power

[cpu]
energy_performance_preference=balance_power
energy_perf_bias=balance_power
boost=1

[audio]
timeout=1

[sysctl]
vm.dirty_writeback_centisecs=1500
vm.dirty_expire_centisecs=6000
vm.laptop_mode=5
${xfs_sysctl_line}
kernel.nmi_watchdog=0

[script]
script=\${i:PROFILE_DIR}/script.sh
EOF
        write_tuned_wrapper_script "${TUNED_BAL_DIR}/script.sh" "balanced"

        cat > "${TUNED_PS_DIR}/tuned.conf" <<EOF
[main]
summary=ThinkPad maximum battery-life profile
include=powersave

[acpi]
platform_profile=low-power

[cpu]
governor=powersave
energy_performance_preference=power
energy_perf_bias=power
boost=0

[audio]
timeout=1

[sysctl]
vm.dirty_writeback_centisecs=1500
vm.dirty_expire_centisecs=6000
vm.laptop_mode=5
${xfs_sysctl_line}
kernel.nmi_watchdog=0

[script]
script=\${i:PROFILE_DIR}/script.sh
EOF
        write_tuned_wrapper_script "${TUNED_PS_DIR}/script.sh" "powersave"
        restorecon_if_available "$TUNED_BAL_DIR" "$TUNED_PS_DIR"

        if [[ "$power_stack" == "tuned-ppd" ]]; then
            backup_once "$PPD_CONF" "${BACKUP_DIR}/ppd.conf"
            cat > "$PPD_CONF" <<'EOF'
[main]
# The default PPD profile
default=balanced
battery_detection=true
sysfs_acpi_monitor=true

[profiles]
# PPD = TuneD
power-saver=thinkpad-battery-powersave
balanced=balanced
performance=throughput-performance

[battery]
# PPD = TuneD
balanced=thinkpad-battery-balanced
EOF
            restorecon_if_available "$PPD_CONF"
            log "Updated ${PPD_CONF} (AC profiles untouched; battery uses custom ThinkPad profiles)."
            # Clean up standalone artifacts if switching from non-tuned mode
            rm -f "$SYSCTL_FILE" "$SYSTEMD_SVC"
        fi
    fi

    if [[ "$power_stack" != "tuned-ppd" ]]; then
        log "Configuring standalone sysctl + systemd/udev AC-battery automation (${power_stack})..."
        cat > "$SYSCTL_FILE" <<EOF
# ThinkPad battery-life sysctls (managed by thinkpad-power-tune.sh)
vm.dirty_writeback_centisecs = 1500
vm.dirty_expire_centisecs = 6000
vm.laptop_mode = 5
${xfs_sysctl_line}
kernel.nmi_watchdog = 0
EOF
        sysctl --system >/dev/null 2>&1 || true

        if command -v systemctl >/dev/null 2>&1; then
            cat > "$SYSTEMD_SVC" <<EOF
[Unit]
Description=Apply ThinkPad battery power tuning based on AC/battery state
After=multi-user.target

[Service]
Type=oneshot
ExecStart=${HELPER_BIN} auto

[Install]
WantedBy=multi-user.target
EOF
            restorecon_if_available "$SYSCTL_FILE" "$SYSTEMD_SVC"
            systemctl daemon-reload >/dev/null 2>&1 || true
            systemctl enable --now thinkpad-power-tune.service >/dev/null 2>&1 || true
        else
            "$HELPER_BIN" auto || true
        fi
    fi

    # 2. Kernel module options (Wi-Fi + Ethernet PHY Smart Power Down + Audio)
    log "Writing ${MODPROBE_FILE}..."
    local wifi_scheme_line=""
    if [[ -d /sys/module/iwlmld ]] || modinfo iwlmld >/dev/null 2>&1; then
        wifi_scheme_line="# iwlmld supports 1=active, 2=balanced
options iwlmld power_scheme=2"
    elif [[ -d /sys/module/iwlmvm ]] || modinfo iwlmvm >/dev/null 2>&1; then
        wifi_scheme_line="# iwlmvm supports 1=active, 2=balanced, 3=low-power
options iwlmvm power_scheme=3"
    fi

    cat > "$MODPROBE_FILE" <<EOF
# ThinkPad battery-life module options
options iwlwifi power_save=1
${wifi_scheme_line}
options e1000e SmartPowerDownEnable=1
options snd_hda_intel power_save=1 power_save_controller=Y
EOF
    restorecon_if_available "$MODPROBE_FILE"

    # 3. udev rules (portable Thunderbolt NHI autosuspend + optional AC/battery trigger)
    # Note: Intel I219-LM (e1000e, 8086:550a) is intentionally kept at stock
    # power/control=on + wol=g + power/wakeup=enabled so s2idle enters S0i2.1 (~99% residency);
    # BIOS WakeOnLAN=Disable already prevents unwanted WoL wakeups.
    log "Writing ${UDEV_FILE}..."
    cat > "$UDEV_FILE" <<'EOF'
# ThinkPad: shorten Thunderbolt NHI idle autosuspend delay from 15s to 2s
ACTION=="add", SUBSYSTEM=="pci", DRIVER=="thunderbolt", ATTR{power/control}="auto", ATTR{power/autosuspend_delay_ms}="2000"
EOF
    if [[ "$power_stack" != "tuned-ppd" ]]; then
        cat >> "$UDEV_FILE" <<EOF
# Auto-apply battery/AC power profile when AC adapter is plugged or unplugged
ACTION=="change", SUBSYSTEM=="power_supply", ATTR{type}=="Mains", RUN+="${HELPER_BIN} auto"
EOF
    fi
    restorecon_if_available "$UDEV_FILE"
    udevadm control --reload-rules 2>/dev/null || true
    rm -f /usr/lib/systemd/system-sleep/thinkpad-e1000e-s0ix

    # Ensure live e1000e is in S0ix-compatible stock state immediately
    local eth_bdf eth_net tbt
    eth_bdf="$(detect_e1000e_bdf)"
    eth_net="$(detect_e1000e_netdev)"
    if [[ -n "$eth_bdf" ]]; then
        [[ -w "/sys/bus/pci/devices/${eth_bdf}/power/control" ]] && echo on > "/sys/bus/pci/devices/${eth_bdf}/power/control" 2>/dev/null || true
        if [[ -n "$eth_net" && -n "$ETHTOOL_BIN" && -x "$ETHTOOL_BIN" ]]; then
            "$ETHTOOL_BIN" -s "$eth_net" wol g 2>/dev/null || true
        fi
        [[ -w "/sys/bus/pci/devices/${eth_bdf}/power/wakeup" ]] && echo enabled > "/sys/bus/pci/devices/${eth_bdf}/power/wakeup" 2>/dev/null || true
    fi
    while IFS= read -r tbt; do
        [[ -n "$tbt" && -w "/sys/bus/pci/devices/${tbt}/power/autosuspend_delay_ms" ]] && echo 2000 > "/sys/bus/pci/devices/${tbt}/power/autosuspend_delay_ms" 2>/dev/null || true
    done < <(detect_tbt_nhi_bdfs)

    # 4. PCIe ASPM kernel parameter (universal bootloader support)
    set_kernel_arg "pcie_aspm.policy" "$ASPM_POLICY"

    # 5. Intel LPMD (if installed on this distro)
    local lpmd_cfg
    lpmd_cfg="$(detect_lpmd_cfg)"
    if [[ -n "$lpmd_cfg" && -f "$lpmd_cfg" ]]; then
        backup_once "$lpmd_cfg" "${BACKUP_DIR}/$(basename "$lpmd_cfg")"
        log "Tuning ${lpmd_cfg} (BalancedDef=0 with tighter WLT EPP/EPB; PowersaverDef=-1 so Power Saver EPP=power sticks)..."
        local lpmd_tmp
        lpmd_tmp="$(mktemp)"
        awk '
            /<BalancedDef>/   { sub(/<BalancedDef>[^<]*<\/BalancedDef>/, "<BalancedDef>0</BalancedDef>") }
            /<PowersaverDef>/ { sub(/<PowersaverDef>[^<]*<\/PowersaverDef>/, "<PowersaverDef>-1</PowersaverDef>") }
            /<State>/         { state = "" }
            /<\/State>/       { state = "" }
            /<Name>/ {
                if ($0 ~ /WLT_BATTERY_LIFE/) state = "WLT_BATTERY_LIFE"
                else if ($0 ~ /WLT_SUSTAINED/) state = "WLT_SUSTAINED"
                else if ($0 ~ /WLT_BURSTY/) state = "WLT_BURSTY"
                else if ($0 ~ /WLT_IDLE/) state = "WLT_IDLE"
            }
            /<EPP>/ {
                if (state == "WLT_BATTERY_LIFE") sub(/<EPP>[^<]*<\/EPP>/, "<EPP> 192 </EPP>")
                else if (state == "WLT_SUSTAINED") sub(/<EPP>[^<]*<\/EPP>/, "<EPP> 178 </EPP>")
                else if (state == "WLT_BURSTY") sub(/<EPP>[^<]*<\/EPP>/, "<EPP> 160 </EPP>")
            }
            /<EPB>/ {
                if (state == "WLT_BATTERY_LIFE") sub(/<EPB>[^<]*<\/EPB>/, "<EPB> 8 </EPB>")
                else if (state == "WLT_SUSTAINED") sub(/<EPB>[^<]*<\/EPB>/, "<EPB> 8 </EPB>")
                else if (state == "WLT_BURSTY") sub(/<EPB>[^<]*<\/EPB>/, "<EPB> 8 </EPB>")
            }
            { print }
        ' "$lpmd_cfg" > "$lpmd_tmp"
        cat "$lpmd_tmp" > "$lpmd_cfg"
        rm -f "$lpmd_tmp"
        command -v systemctl >/dev/null 2>&1 && systemctl restart intel_lpmd.service 2>/dev/null || true
    fi

    # 6. Disable unused bare-metal & unused storage services (recording which ones were enabled)
    if command -v systemctl >/dev/null 2>&1; then
        local disabled_log="${BACKUP_DIR}/disabled_services.txt"
        touch "$disabled_log"
        local svc
        for svc in "${UNUSED_SERVICES[@]}"; do
            if systemctl is-enabled "$svc" >/dev/null 2>&1; then
                log "Disabling unused service: ${svc}"
                systemctl disable --now "$svc" >/dev/null 2>&1 || true
                grep -qxF "$svc" "$disabled_log" || echo "$svc" >> "$disabled_log"
            fi
        done

        for svc in "${CONDITIONAL_STORAGE_SERVICES[@]}"; do
            systemctl is-enabled "$svc" >/dev/null 2>&1 || continue
            local in_use=0
            case "$svc" in
                stratisd.service)
                    [[ -d /dev/stratis ]] && [[ -n "$(ls -A /dev/stratis 2>/dev/null)" ]] && in_use=1
                    ;;
                lvm2-monitor.service)
                    if command -v lvs >/dev/null 2>&1 && [[ -n "$(lvs --noheadings 2>/dev/null)" ]]; then
                        in_use=1
                    fi
                    ;;
                mdmonitor.service)
                    grep -qE '^md[0-9]+ :' /proc/mdstat 2>/dev/null && in_use=1
                    ;;
            esac
            if [[ $in_use -eq 0 ]]; then
                log "Disabling unused storage daemon: ${svc}"
                systemctl disable --now "$svc" >/dev/null 2>&1 || true
                grep -qxF "$svc" "$disabled_log" || echo "$svc" >> "$disabled_log"
            else
                log "Keeping ${svc} (active storage volumes detected)."
            fi
        done

        # Switch Docker to on-demand socket activation when idle (eliminates ~16 wakeups/s from containerd)
        if systemctl is-enabled docker.service >/dev/null 2>&1 && systemctl list-unit-files docker.socket 2>/dev/null | grep -q docker.socket; then
            if ! pgrep -x containerd-shim >/dev/null 2>&1 && ! pgrep -f 'containerd-shim-runc' >/dev/null 2>&1; then
                log "Switching docker.service to on-demand docker.socket activation (no running containers)..."
                systemctl enable --now docker.socket >/dev/null 2>&1 || true
                systemctl disable --now docker.service containerd.service >/dev/null 2>&1 || true
                grep -qxF "docker.service" "$disabled_log" || echo "docker.service" >> "$disabled_log"
            else
                log "Keeping docker.service active (running containers detected)."
            fi
        fi
    fi

    # 7. Optional ThinkPad BIOS (thinklmi) changes
    if [[ $WITH_BIOS -eq 1 || $DISABLE_ETH_BIOS -eq 1 || $DISABLE_TBT_BIOS -eq 1 ]]; then
        declare -A effective_bios=()
        if [[ $WITH_BIOS -eq 1 ]]; then
            for attr in "${!BIOS_TARGETS[@]}"; do
                effective_bios[$attr]="${BIOS_TARGETS[$attr]}"
            done
        fi
        [[ $DISABLE_ETH_BIOS -eq 1 ]] && effective_bios[EthernetLANAccess]="Disable"
        [[ $DISABLE_TBT_BIOS -eq 1 ]] && effective_bios[ThunderboltAccess]="Disable"

        if [[ -d /sys/class/firmware-attributes/thinklmi/attributes ]]; then
            local bios_backup="${BACKUP_DIR}/thinklmi_orig.txt"
            local attr
            for attr in "${!effective_bios[@]}"; do
                local attr_path="/sys/class/firmware-attributes/thinklmi/attributes/${attr}/current_value"
                [[ -w "$attr_path" ]] || { warn "Cannot write BIOS attribute ${attr} (skipped)."; continue; }
                local cur target_val
                cur="$(cat "$attr_path" 2>/dev/null || true)"
                target_val="${effective_bios[$attr]}"
                if [[ "$cur" != "$target_val" ]]; then
                    if ! grep -q "^${attr}=" "$bios_backup" 2>/dev/null; then
                        echo "${attr}=${cur}" >> "$bios_backup"
                    fi
                    if echo "$target_val" > "$attr_path" 2>/dev/null; then
                        log "BIOS thinklmi: ${attr} (${cur} -> ${target_val})"
                    else
                        warn "Failed to set BIOS ${attr}=${target_val} (BIOS password may be set)."
                    fi
                else
                    log "BIOS thinklmi: ${attr} already ${target_val}"
                fi
            done
        else
            warn "thinklmi sysfs not available; configure BIOS manually."
        fi
    fi

    # 8. Reload active power daemon so battery rules apply immediately
    if [[ "$power_stack" == "tuned-ppd" ]]; then
        log "Restarting tuned and tuned-ppd..."
        systemctl restart tuned.service tuned-ppd.service
    elif [[ "$power_stack" == "tuned-only" ]]; then
        log "Restarting tuned..."
        systemctl restart tuned.service || true
    fi

    echo ""
    log "Tuning applied successfully (power stack: ${power_stack})!"
    echo "  - Reboot recommended so module options, pcie_aspm.policy=${ASPM_POLICY}, and any BIOS changes take full effect."
    if [[ $WITH_BIOS -eq 0 ]]; then
        echo "  - Strongly recommended: re-run with '--apply --with-bios' to disable AMTControl, AlwaysOnUSB, and WakeOnLAN."
    fi
    if [[ "$BAT_BRIGHTNESS_PCT" == "0" ]]; then
        echo "  - Tip: Lower screen brightness to 45-60% on battery (saves ~3-4W), or pass '--battery-brightness 50'."
    fi
    echo "  - Tip: Run 'sudo $0 --charge-mode travel' before long unplugged days for +25% usable Wh."
    echo "  - Verify after reboot (unplugged) with: sudo ./power-audit.sh"
    echo ""
    show_status
}

# ---------------------------------------------------------------------------
# Revert All Changes
# ---------------------------------------------------------------------------
revert_tuning() {
    require_root
    log "Reverting ThinkPad power tuning..."

    if [[ -f "${BACKUP_DIR}/ppd.conf" ]]; then
        cp -a "${BACKUP_DIR}/ppd.conf" "$PPD_CONF"
        log "Restored original ${PPD_CONF}."
    fi

    if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files thinkpad-power-tune.service 2>/dev/null | grep -q thinkpad-power-tune.service; then
        systemctl disable --now thinkpad-power-tune.service >/dev/null 2>&1 || true
    fi

    # Restore runtime state before removing helper
    if [[ -x "$HELPER_BIN" ]]; then
        "$HELPER_BIN" stop 2>/dev/null || true
    else
        [[ -w /sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw ]] && echo 64000000 > /sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw 2>/dev/null || true
        [[ -w /sys/class/powercap/intel-rapl:0/constraint_1_power_limit_uw ]] && echo 64000000 > /sys/class/powercap/intel-rapl:0/constraint_1_power_limit_uw 2>/dev/null || true
        local drm_card
        drm_card="$(detect_intel_drm_card)"
        if [[ -n "$drm_card" ]]; then
            local gt rp0
            for gt in gt0 gt1; do
                [[ -r "${drm_card}/gt/${gt}/rps_RP0_freq_mhz" ]] || continue
                rp0="$(cat "${drm_card}/gt/${gt}/rps_RP0_freq_mhz" 2>/dev/null || true)"
                [[ -n "$rp0" ]] && echo "$rp0" > "${drm_card}/gt/${gt}/rps_max_freq_mhz" 2>/dev/null || true
                [[ -n "$rp0" ]] && echo "$rp0" > "${drm_card}/gt/${gt}/rps_boost_freq_mhz" 2>/dev/null || true
            done
        fi
    fi

    rm -rf "$TUNED_BAL_DIR" "$TUNED_PS_DIR" "$MODPROBE_FILE" "$UDEV_FILE" \
           "$SYSCTL_FILE" "$SYSTEMD_SVC" "$HELPER_BIN" "$HELPER_CONF" \
           /usr/lib/systemd/system-sleep/thinkpad-e1000e-s0ix
    udevadm control --reload-rules 2>/dev/null || true
    command -v systemctl >/dev/null 2>&1 && systemctl daemon-reload >/dev/null 2>&1 || true
    sysctl --system >/dev/null 2>&1 || true
    log "Removed custom profiles, helper script, modprobe.d, sysctl.d, systemd unit, and udev rules."

    remove_kernel_arg "pcie_aspm.policy"

    local lpmd_cfg
    lpmd_cfg="$(detect_lpmd_cfg)"
    if [[ -n "$lpmd_cfg" && -f "${BACKUP_DIR}/$(basename "$lpmd_cfg")" ]]; then
        cp -a "${BACKUP_DIR}/$(basename "$lpmd_cfg")" "$lpmd_cfg"
        command -v systemctl >/dev/null 2>&1 && systemctl restart intel_lpmd.service 2>/dev/null || true
        log "Restored original ${lpmd_cfg}."
    fi

    if command -v systemctl >/dev/null 2>&1 && [[ -f "${BACKUP_DIR}/disabled_services.txt" ]]; then
        while IFS= read -r svc; do
            [[ -n "$svc" ]] || continue
            systemctl enable "$svc" >/dev/null 2>&1 || true
            log "Re-enabled service: ${svc}"
        done < "${BACKUP_DIR}/disabled_services.txt"
        rm -f "${BACKUP_DIR}/disabled_services.txt"
    fi

    if [[ -f "${BACKUP_DIR}/thinklmi_orig.txt" ]]; then
        while IFS='=' read -r attr orig_val; do
            [[ -n "$attr" && -n "$orig_val" ]] || continue
            local attr_path="/sys/class/firmware-attributes/thinklmi/attributes/${attr}/current_value"
            if [[ -w "$attr_path" ]]; then
                echo "$orig_val" > "$attr_path" 2>/dev/null && log "Restored BIOS ${attr}=${orig_val}" || true
            fi
        done < "${BACKUP_DIR}/thinklmi_orig.txt"
        rm -f "${BACKUP_DIR}/thinklmi_orig.txt"
    fi

    if command -v systemctl >/dev/null 2>&1; then
        systemctl is-active tuned.service >/dev/null 2>&1 && systemctl restart tuned.service 2>/dev/null || true
        systemctl is-active tuned-ppd.service >/dev/null 2>&1 && systemctl restart tuned-ppd.service 2>/dev/null || true
    fi
    log "Revert complete! Reboot to fully restore default boot parameters and BIOS state."
}

case "$ACTION" in
    apply)  apply_tuning ;;
    revert) revert_tuning ;;
    status) show_status ;;
    charge) set_charge_mode ;;
esac
