#!/usr/bin/env bash
#
# thinkpad-power-tune.sh
# Tailored, reversible battery-life tuning script for:
#   Lenovo ThinkPad T14 Gen 5 (21MMS87P00) | Intel Core Ultra 5 135H | Fedora 45
#
# Generated from: /home/dsv/power-audit-fedora-20261209-222212.md
# Updated from  : /home/dsv/power-audit-fedora-20261210-074143.md
# Updated from  : /home/dsv/power-audit-fedora-20261210-125946.md
# Updated from  : /home/dsv/work/t14-power-tuning/power-audit-fedora-20261211-182355.md
# Updated from  : /home/dsv/work/t14-power-tuning/power-audit-fedora-20261213-085346.md
#
# Usage:
#   sudo ./thinkpad-power-tune.sh --apply [--with-bios] [--disable-ethernet-bios] [--disable-thunderbolt-bios] [--keep-bluetooth] [--aspm powersupersave|powersave] [--battery-brightness <10-100>]
#   sudo ./thinkpad-power-tune.sh --revert
#   sudo ./thinkpad-power-tune.sh --charge-mode travel|desk
#        ./thinkpad-power-tune.sh --status

set -euo pipefail

BACKUP_DIR="/var/lib/thinkpad-power-tune/backup"
TUNED_BAL_DIR="/etc/tuned/profiles/thinkpad-battery-balanced"
TUNED_PS_DIR="/etc/tuned/profiles/thinkpad-battery-powersave"
MODPROBE_FILE="/etc/modprobe.d/99-thinkpad-power.conf"
UDEV_FILE="/etc/udev/rules.d/99-thinkpad-power.rules"
LPMD_CFG="/etc/intel_lpmd/intel_lpmd_config_F6_M170.xml"
PPD_CONF="/etc/tuned/ppd.conf"

ETHTOOL_BIN="$(command -v ethtool || echo /usr/bin/ethtool)"
IW_BIN="$(command -v iw || echo /usr/bin/iw)"
RFKILL_BIN="$(command -v rfkill || echo /usr/sbin/rfkill)"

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
                              travel -> 95% start / 100% stop (max runtime ~43.3 Wh)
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

# ---------------------------------------------------------------------------
# Status View
# ---------------------------------------------------------------------------
show_status() {
    echo "=== ThinkPad T14 Gen 5 Power Status ==="
    local ac="unknown"
    [[ -r /sys/class/power_supply/AC/online ]] && ac="$(cat /sys/class/power_supply/AC/online)"
    echo "Power source       : $([[ "$ac" == "1" ]] && echo "AC Online" || echo "On Battery")"

    if [[ -r /sys/class/power_supply/BAT0/power_now ]]; then
        local pw cap start end
        pw="$(awk '{printf "%.2f W", $1/1000000}' /sys/class/power_supply/BAT0/power_now)"
        cap="$(cat /sys/class/power_supply/BAT0/capacity 2>/dev/null || echo '?')"
        start="$(cat /sys/class/power_supply/BAT0/charge_control_start_threshold 2>/dev/null || echo '?')"
        end="$(cat /sys/class/power_supply/BAT0/charge_control_end_threshold 2>/dev/null || echo '?')"
        echo "Battery            : ${cap}% | Draw: ${pw} | Thresholds: ${start}%-${end}%"
    fi

    if command -v tuned-adm >/dev/null 2>&1; then
        echo "TuneD profile      : $(tuned-adm active 2>/dev/null | sed 's/Current active profile: //' || echo '(daemon unreachable)')"
    fi
    echo "Platform profile   : $(cat /sys/class/platform-profile/platform-profile-0/profile 2>/dev/null || echo '?')"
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

    if [[ -r /sys/class/backlight/intel_backlight/brightness ]]; then
        local cur max pct
        cur="$(cat /sys/class/backlight/intel_backlight/brightness)"
        max="$(cat /sys/class/backlight/intel_backlight/max_brightness)"
        pct="$(( cur * 100 / (max > 0 ? max : 1) ))"
        echo "Backlight          : ${pct}% (${cur}/${max})"
        if [[ "$ac" != "1" && $pct -gt 70 ]]; then
            echo "  [!] Tip: Backlight at ${pct}% draws ~3.5-4.5W; lowering to 45-60% saves ~2.5-3.5W."
        fi
    fi

    if [[ -r /sys/class/drm/card1/gt/gt0/rps_max_freq_mhz ]]; then
        local g0max g0boost g1max
        g0max="$(cat /sys/class/drm/card1/gt/gt0/rps_max_freq_mhz 2>/dev/null || echo '?')"
        g0boost="$(cat /sys/class/drm/card1/gt/gt0/rps_boost_freq_mhz 2>/dev/null || echo '?')"
        g1max="$(cat /sys/class/drm/card1/gt/gt1/rps_max_freq_mhz 2>/dev/null || echo '?')"
        echo "iGPU Freq Caps     : gt0 max=${g0max} MHz boost=${g0boost} MHz | gt1 max=${g1max} MHz"
    fi

    _pci_active_pct() {
        local d="/sys/bus/pci/devices/$1/power"
        local a s
        a="$(cat "$d/runtime_active_time" 2>/dev/null || echo 0)"
        s="$(cat "$d/runtime_suspended_time" 2>/dev/null || echo 0)"
        awk -v a="$a" -v s="$s" 'BEGIN { if (a+s > 0) printf "%.1f%%", (a*100.0)/(a+s); else printf "?" }'
    }

    echo "Ethernet (00:1f.6) : ctrl=$(cat /sys/bus/pci/devices/0000:00:1f.6/power/control 2>/dev/null || echo '?') status=$(cat /sys/bus/pci/devices/0000:00:1f.6/power/runtime_status 2>/dev/null || echo '?') active=$(_pci_active_pct 0000:00:1f.6) wakeup=$(cat /sys/bus/pci/devices/0000:00:1f.6/power/wakeup 2>/dev/null || echo '?')"
    echo "TBT DMA  (00:0d.2) : ctrl=$(cat /sys/bus/pci/devices/0000:00:0d.2/power/control 2>/dev/null || echo '?') status=$(cat /sys/bus/pci/devices/0000:00:0d.2/power/runtime_status 2>/dev/null || echo '?') active=$(_pci_active_pct 0000:00:0d.2) delay=$(cat /sys/bus/pci/devices/0000:00:0d.2/power/autosuspend_delay_ms 2>/dev/null || echo '?')ms"
    echo "TBT DMA  (00:0d.3) : ctrl=$(cat /sys/bus/pci/devices/0000:00:0d.3/power/control 2>/dev/null || echo '?') status=$(cat /sys/bus/pci/devices/0000:00:0d.3/power/runtime_status 2>/dev/null || echo '?') active=$(_pci_active_pct 0000:00:0d.3) delay=$(cat /sys/bus/pci/devices/0000:00:0d.3/power/autosuspend_delay_ms 2>/dev/null || echo '?')ms"
    echo "NVMe     (04:00.0) : ctrl=$(cat /sys/bus/pci/devices/0000:04:00.0/power/control 2>/dev/null || echo '?') status=$(cat /sys/bus/pci/devices/0000:04:00.0/power/runtime_status 2>/dev/null || echo '?')"
    echo "Wi-Fi    (09:00.0) : ctrl=$(cat /sys/bus/pci/devices/0000:09:00.0/power/control 2>/dev/null || echo '?') iwlwifi.power_save=$(cat /sys/module/iwlwifi/parameters/power_save 2>/dev/null || echo '?') iwlmld.power_scheme=$(cat /sys/module/iwlmld/parameters/power_scheme 2>/dev/null || echo '?')"
    if [[ -x "$RFKILL_BIN" ]]; then
        local bt_rf
        bt_rf="$("$RFKILL_BIN" -n -o TYPE,SOFT 2>/dev/null | awk '$1=="bluetooth"{print $2; exit}' || echo '?')"
        echo "Bluetooth rfkill   : ${bt_rf:-unknown}"
    fi
    if [[ -r "$LPMD_CFG" ]]; then
        local bdef pdef wlt_sum
        bdef="$(grep -oE '<BalancedDef>[^<]+</BalancedDef>' "$LPMD_CFG" 2>/dev/null || echo '?')"
        pdef="$(grep -oE '<PowersaverDef>[^<]+</PowersaverDef>' "$LPMD_CFG" 2>/dev/null || echo '?')"
        wlt_sum="$(awk '
            /<Name>/ { if ($0 ~ /WLT_/) { gsub(/.*<Name>[[:space:]]*|[[:space:]]*<\/Name>.*/, ""); name=$0 } }
            /<EPP>/  { if (name != "") { gsub(/[^0-9-]/, ""); epp=$0 } }
            /<EPB>/  { if (name != "") { gsub(/[^0-9-]/, ""); printf "%s=%s/%s ", name, epp, $0; name="" } }
        ' "$LPMD_CFG" 2>/dev/null || true)"
        echo "intel_lpmd         : ${bdef} ${pdef}"
        [[ -n "$wlt_sum" ]] && echo "intel_lpmd WLT     : ${wlt_sum}"
    fi
    if command -v systemctl >/dev/null 2>&1; then
        local irqb_en irqb_act
        irqb_en="$(systemctl is-enabled irqbalance.service 2>/dev/null || true)"
        irqb_act="$(systemctl is-active irqbalance.service 2>/dev/null || true)"
        echo "irqbalance.service : enabled=${irqb_en:-unknown} active=${irqb_act:-unknown}"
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
    local bat="/sys/class/power_supply/BAT0"
    [[ -d "$bat" ]] || { warn "BAT0 not found."; exit 1; }

    case "$CHARGE_MODE" in
        travel)
            # Raise end threshold first so start <= end invariant holds
            echo 100 > "$bat/charge_control_end_threshold"
            echo 95  > "$bat/charge_control_start_threshold"
            log "Charge mode set to TRAVEL (95% start / 100% stop — full ~43.3 Wh capacity)."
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
# Helper: Generate TuneD battery helper script
# ---------------------------------------------------------------------------
write_tuned_helper_script() {
    local target="$1"
    local pl1_uw="$2"
    local pl2_uw="$3"
    local gt0_cap_mhz="$4"
    local gt1_cap_mhz="$5"
    local bat_bright_pct="$6"
    local enforce_epp="${7:-}"
    local enforce_epb="${8:-}"
    local bt_auto_off="${9:-1}"

    cat > "$target" <<EOF
#!/usr/bin/bash
. /usr/lib/tuned/functions

RAPL_PL1="/sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw"
RAPL_PL2="/sys/class/powercap/intel-rapl:0/constraint_1_power_limit_uw"
GT0_DIR="/sys/class/drm/card1/gt/gt0"
GT1_DIR="/sys/class/drm/card1/gt/gt1"
BL_DIR="/sys/class/backlight/intel_backlight"
BL_STATE="/run/thinkpad-power-tune.prev_brightness"
BT_STATE="/run/thinkpad-power-tune.bt_blocked_by_us"
BAT_BRIGHTNESS_PCT=${bat_bright_pct}
ENFORCE_EPP="${enforce_epp}"
ENFORCE_EPB="${enforce_epb}"
BT_AUTO_OFF=${bt_auto_off}

# Safe PCI devices to allow runtime PM auto on battery
# Notes:
# - 0000:00:16.3 (CSME AMT KT Redirection / serial) is excluded; disabling AMTControl removes it.
# - 0000:00:1f.6 (Intel I219-LM 8086:550a, e1000e) is intentionally excluded: runtime PM auto
#   or wol=d / wakeup=disabled breaks e1000e S0ix power gating (GBE_PGD0_PG_STS=0 / CSE=0),
#   blocking PC10 + S0i2 (~1W sleep drain). SmartPowerDownEnable=1 handles idle PHY power;
#   pass --disable-ethernet-bios if you never use RJ45 Ethernet.
PCI_AUTO_DEVS=(
    "0000:00:00.0"
    "0000:00:04.0"
    "0000:00:0a.0"
    "0000:00:14.2"
    "0000:00:1f.0"
    "0000:00:1f.5"
    "0000:04:00.0"
    "0000:09:00.0"
)

start() {
    # Cap Core Ultra 5 135H package power on battery (prevents 64W spikes & fan spinup)
    [ -w "\$RAPL_PL1" ] && echo ${pl1_uw} > "\$RAPL_PL1" 2>/dev/null || true
    [ -w "\$RAPL_PL2" ] && echo ${pl2_uw} > "\$RAPL_PL2" 2>/dev/null || true

    # Cap Intel Arc iGPU (gt0) and media engine (gt1) boost/max clocks on battery
    [ -w "\${GT0_DIR}/rps_max_freq_mhz" ] && echo ${gt0_cap_mhz} > "\${GT0_DIR}/rps_max_freq_mhz" 2>/dev/null || true
    [ -w "\${GT0_DIR}/rps_boost_freq_mhz" ] && echo ${gt0_cap_mhz} > "\${GT0_DIR}/rps_boost_freq_mhz" 2>/dev/null || true
    [ -w "\${GT1_DIR}/rps_max_freq_mhz" ] && echo ${gt1_cap_mhz} > "\${GT1_DIR}/rps_max_freq_mhz" 2>/dev/null || true
    [ -w "\${GT1_DIR}/rps_boost_freq_mhz" ] && echo ${gt1_cap_mhz} > "\${GT1_DIR}/rps_boost_freq_mhz" 2>/dev/null || true

    # Enable runtime PM on idle PCI endpoints
    for dev in "\${PCI_AUTO_DEVS[@]}"; do
        [ -w "/sys/bus/pci/devices/\${dev}/power/control" ] && echo auto > "/sys/bus/pci/devices/\${dev}/power/control" 2>/dev/null || true
    done

    # Shorten Thunderbolt NHI (TDM0/TDM1) autosuspend delay from 15s to 2s on battery
    for tbt_dev in 0000:00:0d.2 0000:00:0d.3; do
        [ -w "/sys/bus/pci/devices/\${tbt_dev}/power/autosuspend_delay_ms" ] && echo 2000 > "/sys/bus/pci/devices/\${tbt_dev}/power/autosuspend_delay_ms" 2>/dev/null || true
    done

    # Unblock deep Package C-states (PC6/PC8/PC10) if Intel ME asserts a stuck sub-1ms LTR
    # (e.g. PMC0:ME 0x88ff88ff / 261120 ns) while mei_me (0000:00:16.0) is already suspended
    if [ -r /sys/kernel/debug/pmc_core/ltr_show ] && [ -w /sys/kernel/debug/pmc_core/ltr_ignore ]; then
        me_status="\$(cat /sys/bus/pci/devices/0000:00:16.0/power/runtime_status 2>/dev/null || echo active)"
        if [ "\$me_status" = "suspended" ]; then
            read -r me_idx me_ns me_ign <<EOME
\$(awk '\$2 == "PMC0:ME" {
    idx = \$1; ns = 0; ign = 0
    for (i = 3; i <= NF; i++) {
        if (\$i == "Non-Snoop(ns):" || \$i == "Snoop(ns):") {
            v = \$(i+1) + 0
            if (v > 0 && (ns == 0 || v < ns)) ns = v
        }
        if (\$i == "LTR_IGNORE:") ign = \$(i+1) + 0
    }
    printf "%s %d %d\n", idx, ns, ign
}' /sys/kernel/debug/pmc_core/ltr_show 2>/dev/null || true)
EOME
            if [ -n "\${me_idx:-}" ] && [ "\${me_ns:-0}" -gt 0 ] && [ "\${me_ns:-0}" -lt 1000000 ] && [ "\${me_ign:-1}" -eq 0 ]; then
                echo "\$me_idx" > /sys/kernel/debug/pmc_core/ltr_ignore 2>/dev/null || true
            fi
        fi
    fi

    # Optional battery brightness cap (only lowers if brighter than cap; restores on AC)
    if [ "\$BAT_BRIGHTNESS_PCT" -ge 10 ] && [ "\$BAT_BRIGHTNESS_PCT" -le 100 ] && [ -w "\${BL_DIR}/brightness" ] && [ -r "\${BL_DIR}/max_brightness" ]; then
        cur_bl="\$(cat "\${BL_DIR}/brightness" 2>/dev/null || echo 0)"
        max_bl="\$(cat "\${BL_DIR}/max_brightness" 2>/dev/null || echo 0)"
        if [ "\$max_bl" -gt 0 ]; then
            target_bl=\$(( max_bl * BAT_BRIGHTNESS_PCT / 100 ))
            if [ "\$cur_bl" -gt "\$target_bl" ]; then
                [ -f "\$BL_STATE" ] || echo "\$cur_bl" > "\$BL_STATE"
                echo "\$target_bl" > "\${BL_DIR}/brightness" 2>/dev/null || true
            fi
        fi
    fi

    # Note: Do NOT disable wol/wakeup on Intel I219-LM (0000:00:1f.6 / e1000e):
    # On Meteor Lake (8086:550a), 'wol d' / power/wakeup=disabled prevents e1000e from
    # power-gating GBE_PGD0_PG_STS & CSE_PGD0_PG_STS during s2idle, blocking PC10/S0i2.
    # BIOS WakeOnLAN=Disable already prevents actual WoL wakeups.

    # Ensure Wi-Fi power save is active
    enable_wifi_powersave 2>/dev/null || true
    [ -x "${IW_BIN}" ] && [ -d /sys/class/net/wlp9s0f0 ] && "${IW_BIN}" dev wlp9s0f0 set power_save on 2>/dev/null || true

    # Soft-block idle Bluetooth on battery (reduces BE200 combo radio/coex heat)
    # ONLY if currently unblocked AND no Bluetooth device is connected.
    if [ "\$BT_AUTO_OFF" -eq 1 ] && [ -x "${RFKILL_BIN}" ]; then
        if "${RFKILL_BIN}" -n -o TYPE,SOFT 2>/dev/null | grep -q '^bluetooth[[:space:]]\+unblocked'; then
            bt_connected=0
            for conn in /sys/class/bluetooth/hci*/hci*:*; do
                if [ -e "\$conn" ]; then
                    bt_connected=1
                    break
                fi
            done
            if [ "\$bt_connected" -eq 0 ] && command -v bluetoothctl >/dev/null 2>&1; then
                if bluetoothctl devices Connected 2>/dev/null | grep -q '^Device '; then
                    bt_connected=1
                fi
            fi
            if [ "\$bt_connected" -eq 0 ]; then
                "${RFKILL_BIN}" block bluetooth 2>/dev/null && touch "\$BT_STATE" || true
            fi
        fi
    fi

    # Re-assert profile EPP/EPB after intel_lpmd settles out of LPM_AUTO on profile switch
    if [ -n "\$ENFORCE_EPP" ] || [ -n "\$ENFORCE_EPB" ]; then
        sleep 1
        if [ -n "\$ENFORCE_EPP" ]; then
            for f in /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference; do
                [ -w "\$f" ] && echo "\$ENFORCE_EPP" > "\$f" 2>/dev/null || true
            done
        fi
        if [ -n "\$ENFORCE_EPB" ]; then
            for f in /sys/devices/system/cpu/cpu*/power/energy_perf_bias; do
                [ -w "\$f" ] && echo "\$ENFORCE_EPB" > "\$f" 2>/dev/null || true
            done
        fi
    fi

    return 0
}

stop() {
    # Restore stock 64W RAPL limits when leaving battery / switching to AC
    [ -w "\$RAPL_PL1" ] && echo 64000000 > "\$RAPL_PL1" 2>/dev/null || true
    [ -w "\$RAPL_PL2" ] && echo 64000000 > "\$RAPL_PL2" 2>/dev/null || true

    # Restore full iGPU RP0 frequencies
    if [ -r "\${GT0_DIR}/rps_RP0_freq_mhz" ]; then
        gt0_rp0="\$(cat "\${GT0_DIR}/rps_RP0_freq_mhz" 2>/dev/null || echo 2200)"
        [ -w "\${GT0_DIR}/rps_max_freq_mhz" ] && echo "\$gt0_rp0" > "\${GT0_DIR}/rps_max_freq_mhz" 2>/dev/null || true
        [ -w "\${GT0_DIR}/rps_boost_freq_mhz" ] && echo "\$gt0_rp0" > "\${GT0_DIR}/rps_boost_freq_mhz" 2>/dev/null || true
    fi
    if [ -r "\${GT1_DIR}/rps_RP0_freq_mhz" ]; then
        gt1_rp0="\$(cat "\${GT1_DIR}/rps_RP0_freq_mhz" 2>/dev/null || echo 1300)"
        [ -w "\${GT1_DIR}/rps_max_freq_mhz" ] && echo "\$gt1_rp0" > "\${GT1_DIR}/rps_max_freq_mhz" 2>/dev/null || true
        [ -w "\${GT1_DIR}/rps_boost_freq_mhz" ] && echo "\$gt1_rp0" > "\${GT1_DIR}/rps_boost_freq_mhz" 2>/dev/null || true
    fi

    # Restore pre-cap backlight brightness if we lowered it
    if [ -f "\$BL_STATE" ] && [ -w "\${BL_DIR}/brightness" ]; then
        prev_bl="\$(cat "\$BL_STATE" 2>/dev/null || true)"
        [ -n "\$prev_bl" ] && echo "\$prev_bl" > "\${BL_DIR}/brightness" 2>/dev/null || true
        rm -f "\$BL_STATE"
    fi

    # Restore default 15s Thunderbolt NHI autosuspend delay on AC
    for tbt_dev in 0000:00:0d.2 0000:00:0d.3; do
        [ -w "/sys/bus/pci/devices/\${tbt_dev}/power/autosuspend_delay_ms" ] && echo 15000 > "/sys/bus/pci/devices/\${tbt_dev}/power/autosuspend_delay_ms" 2>/dev/null || true
    done

    # Restore Bluetooth if we soft-blocked it when entering battery mode
    if [ -f "\$BT_STATE" ] && [ -x "${RFKILL_BIN}" ]; then
        "${RFKILL_BIN}" unblock bluetooth 2>/dev/null || true
        rm -f "\$BT_STATE"
    fi

    disable_wifi_powersave 2>/dev/null || true
    return 0
}

process "\$@"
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

    # 1. Custom TuneD battery profiles
    log "Creating custom TuneD battery profiles (balanced + powersave)..."
    mkdir -p "$TUNED_BAL_DIR" "$TUNED_PS_DIR"

    cat > "${TUNED_BAL_DIR}/tuned.conf" <<'EOF'
[main]
summary=ThinkPad T14 Gen 5 balanced profile optimized for battery life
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
fs.xfs.xfssyncd_centisecs=6000
kernel.nmi_watchdog=0

[script]
script=${i:PROFILE_DIR}/script.sh
EOF
    # Balanced-on-battery: PL1=15W, PL2=28W, iGPU gt0<=1400MHz, gt1<=800MHz
    write_tuned_helper_script "${TUNED_BAL_DIR}/script.sh" 15000000 28000000 1400 800 "$BAT_BRIGHTNESS_PCT" "" "" "$BT_AUTO_OFF"

    cat > "${TUNED_PS_DIR}/tuned.conf" <<'EOF'
[main]
summary=ThinkPad T14 Gen 5 maximum battery-life profile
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
fs.xfs.xfssyncd_centisecs=6000
kernel.nmi_watchdog=0

[script]
script=${i:PROFILE_DIR}/script.sh
EOF
    # Power-saver: PL1=10W, PL2=18W, iGPU gt0<=1000MHz, gt1<=600MHz, enforce EPP=power / EPB=15
    write_tuned_helper_script "${TUNED_PS_DIR}/script.sh" 10000000 18000000 1000 600 "$BAT_BRIGHTNESS_PCT" "power" "15" "$BT_AUTO_OFF"

    # Wire profiles into /etc/tuned/ppd.conf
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
    log "Updated ${PPD_CONF} (AC profiles untouched; battery uses custom ThinkPad profiles)."

    # 2. Kernel module options (Wi-Fi + Ethernet PHY Smart Power Down + Audio)
    log "Writing ${MODPROBE_FILE}..."
    cat > "$MODPROBE_FILE" <<'EOF'
# ThinkPad T14 Gen 5 battery-life module options
options iwlwifi power_save=1
# Note: iwlmld supports 1=active, 2=balanced (no low-power=3 scheme in iwlmld)
options iwlmld power_scheme=2
options e1000e SmartPowerDownEnable=1
options snd_hda_intel power_save=1 power_save_controller=Y
EOF

    # 3. udev rules (shorten Thunderbolt NHI idle autosuspend delay)
    # Note: 0000:00:1f.6 (e1000e I219-LM 8086:550a) is intentionally kept at stock
    # power/control=on + wol=g + power/wakeup=enabled so s2idle enters S0i2.1 (~99% residency);
    # BIOS WakeOnLAN=Disable already prevents unwanted WoL wakeups.
    log "Writing ${UDEV_FILE}..."
    cat > "$UDEV_FILE" <<EOF
# ThinkPad T14 Gen 5: shorten Thunderbolt NHI (TDM0/TDM1) idle autosuspend delay from 15s to 2s
ACTION=="add", SUBSYSTEM=="pci", KERNEL=="0000:00:0d.2", ATTR{power/control}="auto", ATTR{power/autosuspend_delay_ms}="2000"
ACTION=="add", SUBSYSTEM=="pci", KERNEL=="0000:00:0d.3", ATTR{power/control}="auto", ATTR{power/autosuspend_delay_ms}="2000"
EOF
    udevadm control --reload-rules 2>/dev/null || true
    rm -f /usr/lib/systemd/system-sleep/thinkpad-e1000e-s0ix
    # Ensure live e1000e is in S0ix-compatible stock state immediately
    [[ -w /sys/bus/pci/devices/0000:00:1f.6/power/control ]] && echo on > /sys/bus/pci/devices/0000:00:1f.6/power/control 2>/dev/null || true
    if [[ -d /sys/class/net/enp0s31f6 && -x "$ETHTOOL_BIN" ]]; then
        "$ETHTOOL_BIN" -s enp0s31f6 wol g 2>/dev/null || true
    fi
    [[ -w /sys/bus/pci/devices/0000:00:1f.6/power/wakeup ]] && echo enabled > /sys/bus/pci/devices/0000:00:1f.6/power/wakeup 2>/dev/null || true
    for tbt_dev in 0000:00:0d.2 0000:00:0d.3; do
        [[ -w "/sys/bus/pci/devices/${tbt_dev}/power/autosuspend_delay_ms" ]] && echo 2000 > "/sys/bus/pci/devices/${tbt_dev}/power/autosuspend_delay_ms" 2>/dev/null || true
    done

    # 4. PCIe ASPM kernel parameter
    if command -v grubby >/dev/null 2>&1; then
        log "Setting kernel parameter pcie_aspm.policy=${ASPM_POLICY} via grubby..."
        grubby --update-kernel=ALL --remove-args="pcie_aspm.policy" >/dev/null 2>&1 || true
        grubby --update-kernel=ALL --args="pcie_aspm.policy=${ASPM_POLICY}"
        # Apply live immediately if writable
        if [[ -w /sys/module/pcie_aspm/parameters/policy ]]; then
            echo "$ASPM_POLICY" > /sys/module/pcie_aspm/parameters/policy 2>/dev/null || true
        fi
    else
        warn "grubby not found; add pcie_aspm.policy=${ASPM_POLICY} to kernel cmdline manually."
    fi

    # 5. Intel LPMD (Meteor Lake):
    #   - Balanced   (BalancedDef=0)   : LPM_AUTO with tightened WLT EPP/EPB so bursty/sustained
    #                                    loads stay power-biased instead of dropping to EPP=64/EPB=4
    #   - Power Saver (PowersaverDef=-1): LPM_OFF so intel_lpmd does not override TuneD's
    #                                    EPP=power (255) / EPB=power (15), while keeping all cores
    #                                    available (avoids trapping tasks on 2x 700MHz LP E-cores)
    if [[ -f "$LPMD_CFG" ]]; then
        backup_once "$LPMD_CFG" "${BACKUP_DIR}/intel_lpmd_config_F6_M170.xml"
        log "Tuning ${LPMD_CFG} (BalancedDef=0 with tighter WLT EPP/EPB; PowersaverDef=-1 so Power Saver EPP=power sticks)..."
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
        ' "$LPMD_CFG" > "$lpmd_tmp"
        cat "$lpmd_tmp" > "$LPMD_CFG"
        rm -f "$lpmd_tmp"
        systemctl restart intel_lpmd.service 2>/dev/null || true
    fi

    # 6. Disable unused bare-metal & unused storage services (recording which ones were enabled)
    local disabled_log="${BACKUP_DIR}/disabled_services.txt"
    touch "$disabled_log"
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

    # 8. Reload TuneD & TuneD-PPD so battery rules apply immediately
    log "Restarting tuned and tuned-ppd..."
    systemctl restart tuned.service tuned-ppd.service

    echo ""
    log "Tuning applied successfully!"
    echo "  - Reboot recommended so e1000e SmartPowerDownEnable=1, pcie_aspm.policy=${ASPM_POLICY}, and any BIOS changes take full effect."
    if [[ $WITH_BIOS -eq 0 ]]; then
        echo "  - Strongly recommended: re-run with '--apply --with-bios' to disable AMTControl (fixes PMC0:ME blocking PC6/PC8/PC10), AlwaysOnUSB, and WakeOnLAN."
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

    rm -rf "$TUNED_BAL_DIR" "$TUNED_PS_DIR" "$MODPROBE_FILE" "$UDEV_FILE" /usr/lib/systemd/system-sleep/thinkpad-e1000e-s0ix
    udevadm control --reload-rules 2>/dev/null || true
    log "Removed custom TuneD profiles, modprobe.d, and udev rules."

    if command -v grubby >/dev/null 2>&1; then
        grubby --update-kernel=ALL --remove-args="pcie_aspm.policy" >/dev/null 2>&1 || true
        log "Removed pcie_aspm.policy kernel parameter."
    fi

    if [[ -f "${BACKUP_DIR}/intel_lpmd_config_F6_M170.xml" ]]; then
        cp -a "${BACKUP_DIR}/intel_lpmd_config_F6_M170.xml" "$LPMD_CFG"
        systemctl restart intel_lpmd.service 2>/dev/null || true
        log "Restored original ${LPMD_CFG}."
    fi

    if [[ -f "${BACKUP_DIR}/disabled_services.txt" ]]; then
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

    # Restore stock 64W RAPL limits and full iGPU RP0 frequencies immediately
    [[ -w /sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw ]] && echo 64000000 > /sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw 2>/dev/null || true
    [[ -w /sys/class/powercap/intel-rapl:0/constraint_1_power_limit_uw ]] && echo 64000000 > /sys/class/powercap/intel-rapl:0/constraint_1_power_limit_uw 2>/dev/null || true
    if [[ -r /sys/class/drm/card1/gt/gt0/rps_RP0_freq_mhz ]]; then
        local gt0_rp0
        gt0_rp0="$(cat /sys/class/drm/card1/gt/gt0/rps_RP0_freq_mhz 2>/dev/null || echo 2200)"
        [[ -w /sys/class/drm/card1/gt/gt0/rps_max_freq_mhz ]] && echo "$gt0_rp0" > /sys/class/drm/card1/gt/gt0/rps_max_freq_mhz 2>/dev/null || true
        [[ -w /sys/class/drm/card1/gt/gt0/rps_boost_freq_mhz ]] && echo "$gt0_rp0" > /sys/class/drm/card1/gt/gt0/rps_boost_freq_mhz 2>/dev/null || true
    fi
    if [[ -r /sys/class/drm/card1/gt/gt1/rps_RP0_freq_mhz ]]; then
        local gt1_rp0
        gt1_rp0="$(cat /sys/class/drm/card1/gt/gt1/rps_RP0_freq_mhz 2>/dev/null || echo 1300)"
        [[ -w /sys/class/drm/card1/gt/gt1/rps_max_freq_mhz ]] && echo "$gt1_rp0" > /sys/class/drm/card1/gt/gt1/rps_max_freq_mhz 2>/dev/null || true
        [[ -w /sys/class/drm/card1/gt/gt1/rps_boost_freq_mhz ]] && echo "$gt1_rp0" > /sys/class/drm/card1/gt/gt1/rps_boost_freq_mhz 2>/dev/null || true
    fi
    if [[ -f /run/thinkpad-power-tune.prev_brightness && -w /sys/class/backlight/intel_backlight/brightness ]]; then
        cat /run/thinkpad-power-tune.prev_brightness > /sys/class/backlight/intel_backlight/brightness 2>/dev/null || true
        rm -f /run/thinkpad-power-tune.prev_brightness
    fi
    if [[ -f /run/thinkpad-power-tune.bt_blocked_by_us && -x "$RFKILL_BIN" ]]; then
        "$RFKILL_BIN" unblock bluetooth 2>/dev/null || true
        rm -f /run/thinkpad-power-tune.bt_blocked_by_us
    fi
    for tbt_dev in 0000:00:0d.2 0000:00:0d.3; do
        [[ -w "/sys/bus/pci/devices/${tbt_dev}/power/autosuspend_delay_ms" ]] && echo 15000 > "/sys/bus/pci/devices/${tbt_dev}/power/autosuspend_delay_ms" 2>/dev/null || true
    done

    systemctl restart tuned.service tuned-ppd.service 2>/dev/null || true
    log "Revert complete! Reboot to fully restore default boot parameters and BIOS state."
}

case "$ACTION" in
    apply)  apply_tuning ;;
    revert) revert_tuning ;;
    status) show_status ;;
    charge) set_charge_mode ;;
esac
