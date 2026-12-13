#!/usr/bin/env bash
#
# power-audit.sh - Comprehensive Linux / ThinkPad Hardware & Power Management Audit
# Collects hardware, BIOS, kernel, C-state, GPU/display, NVMe, PCIe ASPM, Wi-Fi,
# power daemon, and live powertop/turbostat telemetry into a compact Markdown report
# designed to be fed directly into an AI agent to generate a tailored tuning script.

set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

# ---------------------------------------------------------------------------
# Defaults & Argument Parsing
# ---------------------------------------------------------------------------
NO_INSTALL=0
NO_SUDO=0
NON_INTERACTIVE=0
SAMPLE_SECONDS=15
OUTPUT_FILE=""

usage() {
    cat <<'EOF'
Usage: power-audit.sh [OPTIONS]

Collects comprehensive hardware and power management telemetry into a Markdown
report suitable for feeding into an agent to generate a custom tuning script.

Options:
  -o, --output <file>      Output report path (default: ./power-audit-<host>-<timestamp>.md)
  -t, --time <seconds>     Live sampling duration for powertop (default: 15)
      --no-install         Do not install missing diagnostic packages
      --no-sudo            Run without root privileges (some telemetry will be omitted)
      --non-interactive    Do not pause/prompt if AC power is connected
  -h, --help               Show this help message
EOF
}

ORIG_ARGS=("$@")
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o|--output)
            OUTPUT_FILE="${2:-}"
            shift 2
            ;;
        -t|--time)
            SAMPLE_SECONDS="${2:-15}"
            shift 2
            ;;
        --no-install)
            NO_INSTALL=1
            shift
            ;;
        --no-sudo)
            NO_SUDO=1
            shift
            ;;
        --non-interactive)
            NON_INTERACTIVE=1
            shift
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

# Re-exec via sudo if not root (unless --no-sudo)
if [[ ${EUID:-$(id -u)} -ne 0 && $NO_SUDO -eq 0 ]]; then
    if command -v sudo >/dev/null 2>&1; then
        echo "[*] Root privileges are required for full telemetry (powertop, turbostat, BIOS attributes, NVMe, debugfs)."
        echo "[*] Re-launching with sudo..."
        exec sudo -- "$0" "${ORIG_ARGS[@]}"
    else
        echo "[!] sudo not found; continuing without root (some sections will be incomplete)." >&2
    fi
fi

HOSTNAME_SHORT="$(hostname -s 2>/dev/null || uname -n 2>/dev/null | cut -d. -f1 || echo linux)"
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
if [[ -z "$OUTPUT_FILE" ]]; then
    OUTPUT_FILE="$(pwd)/power-audit-${HOSTNAME_SHORT}-${TIMESTAMP}.md"
fi

TMP_DIR="$(mktemp -d /tmp/power-audit.XXXXXX)"
cleanup() {
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log() {
    printf '[*] %s\n' "$*" >&2
}

section() {
    printf '\n## %s\n\n' "$1" >> "$OUTPUT_FILE"
}

subsection() {
    printf '### %s\n\n' "$1" >> "$OUTPUT_FILE"
}

code_block() {
    local lang="${1:-text}"
    printf '```%s\n' "$lang" >> "$OUTPUT_FILE"
    cat >> "$OUTPUT_FILE"
    printf '\n```\n\n' >> "$OUTPUT_FILE"
}

run_block() {
    local lang="$1"
    shift
    {
        "$@" 2>&1 || true
    } | code_block "$lang"
}

# Run a command as the original desktop user (for gsettings, etc.)
run_as_user() {
    if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
        local uid
        uid="$(id -u "$SUDO_USER" 2>/dev/null || true)"
        if [[ -n "$uid" && -S "/run/user/${uid}/bus" ]]; then
            sudo -u "$SUDO_USER" XDG_RUNTIME_DIR="/run/user/${uid}" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus" "$@"
        elif [[ -n "$uid" && -d "/run/user/${uid}" ]]; then
            sudo -u "$SUDO_USER" XDG_RUNTIME_DIR="/run/user/${uid}" "$@"
        else
            sudo -u "$SUDO_USER" "$@"
        fi
    else
        "$@"
    fi
}

# ---------------------------------------------------------------------------
# Dependency Installation
# ---------------------------------------------------------------------------
install_dependencies() {
    [[ $NO_INSTALL -eq 1 ]] && return 0
    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        log "Skipping dependency installation (not running as root)."
        return 0
    fi

    # Map: command -> Fedora | Debian/Ubuntu | Arch | openSUSE package name
    local -A CMD_FEDORA=(
        [lspci]="pciutils"
        [lsusb]="usbutils"
        [iw]="iw"
        [ethtool]="ethtool"
        [nvme]="nvme-cli"
        [dmidecode]="dmidecode"
        [edid-decode]="edid-decode"
        [cpupower]="kernel-tools"
        [turbostat]="kernel-tools"
        [powertop]="powertop"
        [sensors]="lm_sensors"
        [upower]="upower"
        [rfkill]="util-linux"
    )
    local -A CMD_APT=(
        [lspci]="pciutils"
        [lsusb]="usbutils"
        [iw]="iw"
        [ethtool]="ethtool"
        [nvme]="nvme-cli"
        [dmidecode]="dmidecode"
        [edid-decode]="edid-decode"
        [cpupower]="linux-cpupower"
        [turbostat]="linux-cpupower"
        [powertop]="powertop"
        [sensors]="lm-sensors"
        [upower]="upower"
        [rfkill]="util-linux"
    )
    local -A CMD_PACMAN=(
        [lspci]="pciutils"
        [lsusb]="usbutils"
        [iw]="iw"
        [ethtool]="ethtool"
        [nvme]="nvme-cli"
        [dmidecode]="dmidecode"
        [edid-decode]="v4l-utils"
        [cpupower]="cpupower"
        [turbostat]="turbostat"
        [powertop]="powertop"
        [sensors]="lm_sensors"
        [upower]="upower"
        [rfkill]="util-linux"
    )
    local -A CMD_ZYPPER=(
        [lspci]="pciutils"
        [lsusb]="usbutils"
        [iw]="iw"
        [ethtool]="ethtool"
        [nvme]="nvme-cli"
        [dmidecode]="dmidecode"
        [edid-decode]="edid-decode"
        [cpupower]="cpupower"
        [turbostat]="turbostat"
        [powertop]="powertop"
        [sensors]="sensors"
        [upower]="upower"
        [rfkill]="util-linux"
    )

    # Skip auto-install on immutable / declarative OSes
    if [[ -f /run/ostree-booted ]] || [[ -d /nix/store && ! -x /usr/bin/apt-get && ! -x /usr/bin/dnf && ! -x /usr/bin/pacman && ! -x /usr/bin/zypper ]]; then
        log "Immutable/declarative OS detected; skipping automatic package installation."
        return 0
    fi

    local pkg_mgr=""
    if command -v dnf >/dev/null 2>&1; then
        pkg_mgr="dnf"
    elif command -v apt-get >/dev/null 2>&1; then
        pkg_mgr="apt"
        # Ubuntu packages cpupower/turbostat under linux-tools-common + linux-tools-<kver>
        if grep -qiE '^(ID|ID_LIKE)=.*ubuntu' /etc/os-release 2>/dev/null; then
            CMD_APT[cpupower]="linux-tools-common"
            CMD_APT[turbostat]="linux-tools-common"
        fi
    elif command -v pacman >/dev/null 2>&1; then
        pkg_mgr="pacman"
    elif command -v zypper >/dev/null 2>&1; then
        pkg_mgr="zypper"
    else
        log "No supported package manager (dnf/apt/pacman/zypper) found; continuing with installed tools."
        return 0
    fi

    local -A MISSING_PKGS=()
    local cmd pkg
    for cmd in "${!CMD_FEDORA[@]}"; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            case "$pkg_mgr" in
                dnf)    pkg="${CMD_FEDORA[$cmd]}" ;;
                apt)    pkg="${CMD_APT[$cmd]}" ;;
                pacman) pkg="${CMD_PACMAN[$cmd]}" ;;
                zypper) pkg="${CMD_ZYPPER[$cmd]}" ;;
            esac
            MISSING_PKGS["$pkg"]=1
        fi
    done

    # On Ubuntu, if linux-tools-common is needed, also pull kernel-matching linux-tools
    if [[ "$pkg_mgr" == "apt" && -n "${MISSING_PKGS[linux-tools-common]:-}" ]]; then
        local krel
        krel="$(uname -r)"
        if apt-cache show "linux-tools-${krel}" >/dev/null 2>&1; then
            MISSING_PKGS["linux-tools-${krel}"]=1
        elif apt-cache show linux-tools-generic >/dev/null 2>&1; then
            MISSING_PKGS["linux-tools-generic"]=1
        fi
    fi

    if [[ ${#MISSING_PKGS[@]} -eq 0 ]]; then
        log "All diagnostic dependencies are already installed."
        return 0
    fi

    local pkgs=("${!MISSING_PKGS[@]}")
    log "Installing missing diagnostic packages via ${pkg_mgr}: ${pkgs[*]}"
    case "$pkg_mgr" in
        dnf)
            dnf install -y "${pkgs[@]}" >&2 || log "Warning: some packages could not be installed."
            ;;
        apt)
            apt-get update -qq >&2 || true
            DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkgs[@]}" >&2 || log "Warning: some packages could not be installed."
            ;;
        pacman)
            pacman -Sy --noconfirm --needed "${pkgs[@]}" >&2 || log "Warning: some packages could not be installed."
            ;;
        zypper)
            zypper --non-interactive install --no-recommends "${pkgs[@]}" >&2 || log "Warning: some packages could not be installed."
            ;;
    esac
}

# ---------------------------------------------------------------------------
# Power Source Check
# ---------------------------------------------------------------------------
detect_ac_online() {
    local ps
    for ps in /sys/class/power_supply/*; do
        [[ -f "$ps/type" ]] || continue
        if [[ "$(cat "$ps/type" 2>/dev/null)" == "Mains" && -f "$ps/online" ]]; then
            cat "$ps/online" 2>/dev/null
            return 0
        fi
    done
    echo "unknown"
}

check_power_state_prompt() {
    local ac_online
    ac_online="$(detect_ac_online)"
    if [[ "$ac_online" == "1" ]]; then
        echo "" >&2
        echo "[!] AC power is currently CONNECTED." >&2
        echo "    For accurate battery wattage (BAT0/power_now), powertop discharge rate," >&2
        echo "    and on-battery C-state/profile behavior, unplug AC and leave the laptop" >&2
        echo "    mostly idle during the ${SAMPLE_SECONDS}s sampling window." >&2
        if [[ $NON_INTERACTIVE -eq 0 && -t 0 ]]; then
            read -r -p "    Unplug AC now if desired, then press Enter to start audit... " _
        fi
    else
        log "Running on BATTERY power (ideal for accurate discharge & C-state sampling)."
    fi
}

# ---------------------------------------------------------------------------
# Audit Execution
# ---------------------------------------------------------------------------
install_dependencies
check_power_state_prompt

AC_STATE="$(detect_ac_online)"
AC_LABEL="Unknown"
[[ "$AC_STATE" == "1" ]] && AC_LABEL="AC Connected (Online)"
[[ "$AC_STATE" == "0" ]] && AC_LABEL="On Battery (Discharging)"

log "Writing report to: $OUTPUT_FILE"

cat > "$OUTPUT_FILE" <<EOF
# Linux Hardware & Power Management Audit Report

> **Agent Prompt Context**: This report was generated by \`power-audit.sh\`. Use the
> hardware inventory, firmware/BIOS settings, kernel parameters, power daemon
> configs, PCI/USB/ASPM/NVMe/Wi-Fi/GPU state, and live \`turbostat\`/\`powertop\`
> telemetry below to diagnose power drains and generate a safe, reversible,
> hardware-specific battery tuning script for this machine.

- **Generated**: $(date -Iseconds)
- **Hostname**: ${HOSTNAME_SHORT}
- **Power State at Collection**: ${AC_LABEL}
- **Effective UID**: ${EUID:-$(id -u)} (invoking user: ${SUDO_USER:-$(whoami)})
- **Sampling Window**: ${SAMPLE_SECONDS}s
EOF

# ---------------------------------------------------------------------------
# 1. System, OS, Kernel & DMI
# ---------------------------------------------------------------------------
log "Collecting system, kernel, DMI, and memory info..."
section "1. System, OS, Kernel & Hardware Identity"
{
    echo "=== uname ==="
    uname -a
    echo
    echo "=== os-release ==="
    grep -E '^(PRETTY_NAME|ID|VERSION_ID|VARIANT_ID)=' /etc/os-release 2>/dev/null || true
    echo
    echo "=== DMI / BIOS ==="
    for f in sys_vendor product_name product_version product_family bios_vendor bios_version bios_date board_name; do
        [[ -r "/sys/devices/virtual/dmi/id/$f" ]] && printf "%-18s: %s\n" "$f" "$(cat "/sys/devices/virtual/dmi/id/$f" 2>/dev/null)"
    done
    echo
    echo "=== Kernel Command Line ==="
    cat /proc/cmdline 2>/dev/null || true
    echo
    echo "=== Bootloader Detection ==="
    if command -v grubby >/dev/null 2>&1; then
        echo "grubby: present"
    fi
    if command -v kernelstub >/dev/null 2>&1; then
        echo "kernelstub: present"
    fi
    for d in /boot/loader/entries /efi/loader/entries /boot/efi/loader/entries; do
        [[ -d "$d" ]] && echo "systemd-boot entries: $d"
    done
    [[ -f /etc/default/grub ]] && echo "grub config: /etc/default/grub"
    echo
    echo "=== Uptime & Load ==="
    uptime 2>/dev/null || true
    echo
    echo "=== Memory ==="
    free -h 2>/dev/null || true
    if command -v dmidecode >/dev/null 2>&1 && [[ ${EUID:-$(id -u)} -eq 0 ]]; then
        echo
        echo "=== RAM Modules (dmidecode) ==="
        dmidecode -t memory 2>/dev/null | grep -E 'Size:|Type:|Speed:|Configured Memory Speed:|Manufacturer:|Form Factor:|Locator:' | grep -v 'No Module Installed' | head -n 40 || true
    fi
} | code_block

# ---------------------------------------------------------------------------
# 2. Battery & Power Supply
# ---------------------------------------------------------------------------
log "Collecting battery & power supply details..."
section "2. Battery Health, Power Draw & Charge Thresholds"
{
    for bat in /sys/class/power_supply/BAT*; do
        [[ -d "$bat" ]] || continue
        echo "=== $(basename "$bat") sysfs ==="
        for attr in manufacturer model_name technology status capacity capacity_level cycle_count \
                    energy_full_design energy_full energy_now power_now \
                    charge_full_design charge_full charge_now current_now \
                    voltage_min_design voltage_now \
                    charge_control_start_threshold charge_control_end_threshold charge_behaviour; do
            [[ -r "$bat/$attr" ]] && printf "%-32s: %s\n" "$attr" "$(cat "$bat/$attr" 2>/dev/null)"
        done
        if [[ -r "$bat/energy_full" || -r "$bat/charge_full" ]]; then
            python3 - "$bat" <<'PY' 2>/dev/null || true
import os, sys
bat = sys.argv[1]
def rd(name):
    try: return int(open(os.path.join(bat, name)).read().strip())
    except Exception: return None
ef, ed, pw = rd("energy_full"), rd("energy_full_design"), rd("power_now")
cf, cd, cur, vn = rd("charge_full"), rd("charge_full_design"), rd("current_now"), rd("voltage_now")
if ef and ed:
    print(f"Computed Health                 : {ef/ed*100:.1f}% ({ef/1e6:.2f} Wh / {ed/1e6:.2f} Wh)")
elif cf and cd:
    print(f"Computed Health                 : {cf/cd*100:.1f}% ({cf/1e6:.2f} Ah / {cd/1e6:.2f} Ah)")
if pw is not None:
    print(f"Instantaneous Discharge         : {pw/1e6:.2f} W")
elif cur is not None and vn is not None:
    print(f"Instantaneous Discharge         : {(cur * vn) / 1e12:.2f} W")
PY
        fi
    done

    if command -v upower >/dev/null 2>&1; then
        echo
        echo "=== upower (BAT) ==="
        for dev in $(upower -e 2>/dev/null | grep -i battery || true); do
            upower -i "$dev" 2>/dev/null || true
        done
    fi
} | code_block

# ---------------------------------------------------------------------------
# 3. CPU, Scaling, Idle States, RAPL & Platform Profile
# ---------------------------------------------------------------------------
log "Collecting CPU, scaling, cpuidle, RAPL, and platform profile..."
section "3. CPU, Frequency Scaling, Idle States & RAPL Limits"
{
    echo "=== lscpu (summary) ==="
    lscpu 2>/dev/null | grep -Ev '^Flags:|Vulnerability' || true
    echo
    echo "=== Platform Profile ==="
    if [[ -d /sys/class/platform-profile ]]; then
        for pp in /sys/class/platform-profile/*; do
            [[ -d "$pp" ]] || continue
            echo "$(basename "$pp"): name=$(cat "$pp/name" 2>/dev/null) profile=$(cat "$pp/profile" 2>/dev/null) choices=[$(cat "$pp/choices" 2>/dev/null)]"
        done
    fi
    [[ -r /sys/firmware/acpi/platform_profile ]] && echo "acpi/platform_profile: $(cat /sys/firmware/acpi/platform_profile) choices=[$(cat /sys/firmware/acpi/platform_profile_choices 2>/dev/null)]"
    echo
    echo "=== CPUFreq & intel_pstate ==="
    for f in scaling_driver scaling_governor energy_performance_preference energy_performance_available_preferences scaling_min_freq scaling_max_freq; do
        [[ -r "/sys/devices/system/cpu/cpu0/cpufreq/$f" ]] && printf "%-40s: %s\n" "$f" "$(cat "/sys/devices/system/cpu/cpu0/cpufreq/$f" 2>/dev/null)"
    done
    if [[ -d /sys/devices/system/cpu/intel_pstate ]]; then
        for f in status no_turbo hwp_dynamic_boost min_perf_pct max_perf_pct turbo_pct; do
            [[ -r "/sys/devices/system/cpu/intel_pstate/$f" ]] && printf "intel_pstate/%-27s: %s\n" "$f" "$(cat "/sys/devices/system/cpu/intel_pstate/$f" 2>/dev/null)"
        done
    fi
    if command -v cpupower >/dev/null 2>&1; then
        echo
        echo "=== cpupower info (EPB) ==="
        cpupower info 2>/dev/null || true
    fi
    echo
    echo "=== CPUIdle & LPI Residency ==="
    for f in current_driver current_governor low_power_idle_cpu_residency_us low_power_idle_system_residency_us; do
        [[ -r "/sys/devices/system/cpu/cpuidle/$f" ]] && printf "%-40s: %s\n" "$f" "$(cat "/sys/devices/system/cpu/cpuidle/$f" 2>/dev/null)"
    done
    for st in /sys/devices/system/cpu/cpu0/cpuidle/state*; do
        [[ -d "$st" ]] || continue
        printf "  %s: name=%-6s disable=%s latency=%s residency=%s\n" \
            "$(basename "$st")" \
            "$(cat "$st/name" 2>/dev/null)" \
            "$(cat "$st/disable" 2>/dev/null)" \
            "$(cat "$st/latency" 2>/dev/null)" \
            "$(cat "$st/residency" 2>/dev/null)"
    done
    echo
    echo "=== Intel RAPL Powercap ==="
    for dom in /sys/class/powercap/intel-rapl:*; do
        [[ -d "$dom" && -r "$dom/name" ]] || continue
        echo "Domain $(basename "$dom"): $(cat "$dom/name" 2>/dev/null)"
        for c in 0 1 2; do
            [[ -r "$dom/constraint_${c}_name" ]] || continue
            printf "  constraint_%d (%s): limit=%s uW, window=%s us\n" \
                "$c" \
                "$(cat "$dom/constraint_${c}_name" 2>/dev/null)" \
                "$(cat "$dom/constraint_${c}_power_limit_uw" 2>/dev/null)" \
                "$(cat "$dom/constraint_${c}_time_window_us" 2>/dev/null)"
        done
    done
} | code_block

# ---------------------------------------------------------------------------
# 4. Live Power, C-State & Wakeup Telemetry (turbostat + powertop + pmc_core)
# ---------------------------------------------------------------------------
log "Running live idle telemetry (turbostat + powertop for ~${SAMPLE_SECONDS}s) — try not to touch keyboard/mouse..."
section "4. Live Power, Package C-States & Powertop Telemetry"

subsection "4.1 turbostat (2 x 5s intervals)"
if command -v turbostat >/dev/null 2>&1 && [[ ${EUID:-$(id -u)} -eq 0 ]]; then
    TS_INTERVAL=5
    [[ $SAMPLE_SECONDS -lt 5 ]] && TS_INTERVAL="$SAMPLE_SECONDS"
    run_block text turbostat --Summary --quiet --interval "$TS_INTERVAL" --num_iterations 2
else
    echo "turbostat unavailable or not running as root." | code_block
fi

subsection "4.2 powertop Summary & Tunables (${SAMPLE_SECONDS}s sample)"
if command -v powertop >/dev/null 2>&1 && [[ ${EUID:-$(id -u)} -eq 0 ]]; then
    PT_CSV="${TMP_DIR}/powertop.csv"
    powertop --csv="$PT_CSV" --time="$SAMPLE_SECONDS" >/dev/null 2>&1 || true
    if [[ -s "$PT_CSV" ]]; then
        python3 - "$PT_CSV" <<'PY' | code_block
import sys, re

lines = open(sys.argv[1], errors="replace").read().splitlines()

# Parse powertop CSV into sections (headers appear either as "* * * Title * * *" or right after "_____")
sections = []
cur_title = "HEADER"
cur_rows = []
i = 0
while i < len(lines):
    line = lines[i]
    s = line.strip()
    if s.startswith("_____") and len(s) >= 10:
        if i + 1 < len(lines) and lines[i + 1].strip():
            sections.append((cur_title, cur_rows))
            cur_title = lines[i + 1].strip(" *_;\t")
            cur_rows = []
            i += 2
            continue
    elif s.startswith("*  *  *") and s.endswith("*  *  *"):
        sections.append((cur_title, cur_rows))
        cur_title = s.strip("* ").strip()
        cur_rows = []
        i += 1
        continue
    cur_rows.append(line)
    i += 1
sections.append((cur_title, cur_rows))

for line in lines:
    if any(tok in line for tok in ("battery reports a discharge rate", "power est.", "Power est.", "Estimated remaining time", "System baseline power")):
        print(line)
print()

wanted = [
    ("Processor Idle State Report", 30),
    ("Top 10 Power Consumers", 20),
    ("Overview of Software Power Consumers", 25),
    ("Device Power Report", 25),
    ("Software Settings in Need of Tuning", 60),
    ("Untunable Software Issues", 30),
]

matched_any = False
for target, max_lines in wanted:
    for title, rows in sections:
        if target.lower() in title.lower():
            matched_any = True
            clean = [r for r in rows if r.strip() and not set(r.strip()) <= {'_', ';', ' ', '*'}]
            print(f"=== {title} ===")
            for r in clean[:max_lines]:
                print(r)
            if len(clean) > max_lines:
                print(f"... ({len(clean) - max_lines} more lines omitted)")
            print()
            break

for title, rows in sections:
    if "optimal tuned" in title.lower():
        clean = [r for r in rows if r.strip() and not r.startswith("Description") and not set(r.strip()) <= {'_', ';', ' '}]
        print(f"=== {title} ===\n({len(clean)} settings already Good)\n")

if not matched_any:
    print("=== Raw powertop CSV excerpt (first 120 non-empty lines) ===")
    for r in [l for l in lines if l.strip()][:120]:
        print(r)
PY
    else
        echo "powertop ran but produced an empty CSV." | code_block
    fi
else
    echo "powertop unavailable or not running as root." | code_block
fi

subsection "4.3 S0ix / PMC Core Debugfs & Sleep States"
{
    echo "=== /sys/power ==="
    for f in state mem_sleep disk; do
        [[ -r "/sys/power/$f" ]] && printf "%-12s: %s\n" "$f" "$(cat "/sys/power/$f" 2>/dev/null)"
    done
    if [[ -d /sys/power/suspend_stats ]]; then
        echo
        echo "=== /sys/power/suspend_stats ==="
        for f in /sys/power/suspend_stats/*; do
            [[ -r "$f" ]] && printf "%-24s: %s\n" "$(basename "$f")" "$(cat "$f" 2>/dev/null)"
        done
    fi
    if [[ -d /sys/kernel/debug/pmc_core ]]; then
        for f in slp_s0_residency_usec package_cstate_show substate_residencies substate_requirements substate_live_status_registers substate_status_registers ltr_show; do
            if [[ -r "/sys/kernel/debug/pmc_core/$f" ]]; then
                echo
                echo "=== pmc_core/$f ==="
                cat "/sys/kernel/debug/pmc_core/$f" 2>/dev/null || true
            fi
        done
    else
        echo "pmc_core debugfs not accessible (requires root + debugfs)."
    fi
} | code_block

# ---------------------------------------------------------------------------
# 5. Power Management Daemons & Existing Configurations
# ---------------------------------------------------------------------------
log "Collecting power management services, tuned, intel_lpmd, and desktop settings..."
section "5. Power Daemons, Profiles & Existing Customizations"
{
    echo "=== Relevant Services ==="
    if command -v systemctl >/dev/null 2>&1; then
        for svc in tuned tuned-ppd thermald intel_lpmd power-profiles-daemon tlp auto-cpufreq upower ModemManager bluetooth vmtoolsd vboxservice irqbalance docker containerd; do
            if systemctl list-unit-files "${svc}.service" 2>/dev/null | grep -q "${svc}.service"; then
                printf "%-28s enabled=%-10s active=%s\n" \
                    "${svc}.service" \
                    "$(systemctl is-enabled "${svc}.service" 2>/dev/null || true)" \
                    "$(systemctl is-active "${svc}.service" 2>/dev/null || true)"
            fi
        done
    else
        echo "(systemd not detected)"
    fi

    if command -v tuned-adm >/dev/null 2>&1; then
        echo
        echo "=== tuned-adm active ==="
        tuned-adm active 2>&1 || true
        echo
        echo "=== /etc/tuned/ppd.conf ==="
        cat /etc/tuned/ppd.conf 2>/dev/null || true
        echo
        echo "=== Custom /etc/tuned/profiles ==="
        find /etc/tuned/profiles -type f 2>/dev/null | while read -r f; do
            echo "--- $f ---"
            cat "$f" 2>/dev/null || true
        done
    fi

    if command -v powerprofilesctl >/dev/null 2>&1; then
        echo
        echo "=== powerprofilesctl ==="
        powerprofilesctl list 2>&1 || true
    fi

    if command -v tlp-stat >/dev/null 2>&1; then
        echo
        echo "=== tlp-stat -s ==="
        tlp-stat -s 2>&1 || true
    fi

    if [[ -r /etc/auto-cpufreq.conf ]]; then
        echo
        echo "=== /etc/auto-cpufreq.conf ==="
        cat /etc/auto-cpufreq.conf 2>/dev/null || true
    fi

    echo
    echo "=== intel_lpmd Config ==="
    CPU_FAM="$(awk -F: '/^cpu family/{gsub(/ /,"",$2); print $2; exit}' /proc/cpuinfo)"
    CPU_MOD="$(awk -F: '/^model[[:space:]]*:/{gsub(/ /,"",$2); print $2; exit}' /proc/cpuinfo)"
    LPMD_CFG="/etc/intel_lpmd/intel_lpmd_config_F${CPU_FAM}_M${CPU_MOD}.xml"
    [[ ! -r "$LPMD_CFG" ]] && LPMD_CFG="/etc/intel_lpmd/intel_lpmd_config.xml"
    if [[ -r "$LPMD_CFG" ]]; then
        echo "Matched config: $LPMD_CFG"
        grep -E '<(Mode|PerformanceDef|BalancedDef|PowersaverDef|HfiLpmEnable|WLTHintEnable|WLTProxyEnable|util_entry_threshold|util_exit_threshold|lp_mode_cpus)' "$LPMD_CFG" 2>/dev/null || true
    else
        echo "No intel_lpmd config found."
    fi

    echo
    echo "=== Custom /etc/modprobe.d, /etc/udev/rules.d, /etc/sysctl.d ==="
    ls -1 /etc/modprobe.d/ 2>/dev/null | sed 's/^/modprobe.d: /'
    ls -1 /etc/udev/rules.d/ 2>/dev/null | sed 's/^/udev: /'
    ls -1 /etc/sysctl.d/ 2>/dev/null | sed 's/^/sysctl.d: /'

    if command -v gsettings >/dev/null 2>&1; then
        echo
        echo "=== GNOME Power Settings ==="
        run_as_user gsettings list-recursively org.gnome.settings-daemon.plugins.power 2>/dev/null || echo "(unavailable)"
    fi
} | code_block

# ---------------------------------------------------------------------------
# 6. GPU, Display, Panel & Backlight
# ---------------------------------------------------------------------------
log "Collecting GPU, display, PSR/FBC/DMC, and backlight telemetry..."
section "6. GPU, Display Panel & Backlight"
{
    echo "=== Display/GPU PCI Devices ==="
    lspci -nnk 2>/dev/null | grep -E 'VGA|3D|Display' -A 3 || true

    echo
    echo "=== DRM Connectors & Modes ==="
    for conn in /sys/class/drm/card*-*; do
        [[ -r "$conn/status" ]] || continue
        st="$(cat "$conn/status" 2>/dev/null)"
        [[ "$st" == "connected" ]] || continue
        echo "Connector $(basename "$conn"): $st"
        [[ -r "$conn/modes" ]] && echo "  Modes: $(head -n 5 "$conn/modes" | tr '\n' ' ')"
        [[ -r "$conn/panel_power_savings" ]] && echo "  panel_power_savings: $(cat "$conn/panel_power_savings" 2>/dev/null)"
        if [[ -r "$conn/edid" ]] && command -v edid-decode >/dev/null 2>&1; then
            echo "  EDID summary:"
            edid-decode "$conn/edid" 2>/dev/null | grep -E 'Manufacturer|Display Product|DTD|Detailed Timing|Display Range|Alphanumeric' | head -n 12 | sed 's/^/    /' || true
        fi
    done

    echo
    echo "=== Backlight ==="
    for bl in /sys/class/backlight/*; do
        [[ -d "$bl" ]] || continue
        cur="$(cat "$bl/brightness" 2>/dev/null || echo 0)"
        max="$(cat "$bl/max_brightness" 2>/dev/null || echo 1)"
        pct="$(( cur * 100 / (max > 0 ? max : 1) ))"
        echo "$(basename "$bl"): ${cur} / ${max} (${pct}%)"
    done

    echo
    echo "=== Intel GPU Freq & RC6 ==="
    for card in /sys/class/drm/card[0-9]; do
        [[ -d "$card" ]] || continue
        for f in gt_min_freq_mhz gt_cur_freq_mhz gt_max_freq_mhz gt_boost_freq_mhz; do
            [[ -r "$card/$f" ]] && printf "%s/%-20s: %s\n" "$(basename "$card")" "$f" "$(cat "$card/$f" 2>/dev/null)"
        done
        for gt in "$card"/gt/gt*; do
            [[ -d "$gt" ]] || continue
            echo "  $(basename "$gt"): act=$(cat "$gt/rps_act_freq_mhz" 2>/dev/null) cur=$(cat "$gt/rps_cur_freq_mhz" 2>/dev/null) min=$(cat "$gt/rps_min_freq_mhz" 2>/dev/null) max=$(cat "$gt/rps_max_freq_mhz" 2>/dev/null) rc6_ms=$(cat "$gt/rc6_residency_ms" 2>/dev/null)"
        done
    done

    echo
    echo "=== i915 / xe Module Parameters ==="
    for mod in i915 xe; do
        [[ -d "/sys/module/$mod/parameters" ]] || continue
        for p in enable_psr enable_psr2_sel_fetch enable_fbc enable_dc enable_guc enable_rc6 fastboot psr_safest_params; do
            [[ -r "/sys/module/$mod/parameters/$p" ]] && printf "%s.%-24s: %s\n" "$mod" "$p" "$(cat "/sys/module/$mod/parameters/$p" 2>/dev/null)"
        done
    done

    echo
    echo "=== i915 Debugfs (PSR / FBC / DMC) ==="
    for dri in /sys/kernel/debug/dri/*; do
        [[ -d "$dri" ]] || continue
        for f in i915_edp_psr_status i915_fbc_status i915_dmc_info; do
            if [[ -r "$dri/$f" ]]; then
                echo "--- $(basename "$dri")/$f ---"
                head -n 20 "$dri/$f" 2>/dev/null || true
            fi
        done
    done
} | code_block

# ---------------------------------------------------------------------------
# 7. PCIe ASPM, PCI Runtime PM & USB Autosuspend
# ---------------------------------------------------------------------------
log "Collecting PCIe ASPM, PCI runtime PM, and USB autosuspend states..."
section "7. PCIe ASPM, PCI Runtime PM & USB Autosuspend"
{
    echo "=== PCIe ASPM Policy ==="
    cat /sys/module/pcie_aspm/parameters/policy 2>/dev/null || echo "(unavailable)"

    echo
    echo "=== PCI Runtime PM (All Devices; focus on control=on) ==="
    # Snapshot sysfs runtime PM counters BEFORE running lspci -vv so extended
    # config space reads do not wake suspended devices (e.g. e1000e, TDM0/1).
    python3 -c '
import glob, os, subprocess

rows = []
for d in sorted(glob.glob("/sys/bus/pci/devices/*")):
    bdf = os.path.basename(d)
    def r(p, default="?"):
        try:
            with open(p) as fh:
                return fh.read().strip()
        except OSError:
            return default
    ctrl = r(f"{d}/power/control")
    st = r(f"{d}/power/runtime_status")
    act = r(f"{d}/power/runtime_active_time", "0")
    sus = r(f"{d}/power/runtime_suspended_time", "0")
    try:
        a, s = int(act), int(sus)
        pct = f"{(a / (a + s) * 100.0):5.1f}%" if (a + s) > 0 else "   ?%"
    except ValueError:
        pct = "   ?%"
    rows.append((bdf, ctrl, st, pct))

descs = {}
try:
    out = subprocess.check_output(["lspci", "-D"], text=True, stderr=subprocess.DEVNULL)
    for line in out.splitlines():
        parts = line.split(" ", 1)
        if len(parts) == 2:
            descs[parts[0]] = parts[1]
except Exception:
    pass

for bdf, ctrl, st, pct in rows:
    desc = descs.get(bdf, "")
    print(f"{bdf:<12} ctrl={ctrl:<4} status={st:<9} active={pct}  {desc}")
' 2>/dev/null || true

    echo
    echo "=== PCIe Link ASPM Capabilities vs Active State ==="
    if command -v lspci >/dev/null 2>&1 && [[ ${EUID:-$(id -u)} -eq 0 ]]; then
        lspci -vv 2>/dev/null | python3 -c '
import sys, re

dev = None
cap = ctl = l1cap = l1ctl = None

def emit():
    if dev and (cap or ctl or l1cap or l1ctl):
        print(dev)
        if cap or ctl:
            cap_s = cap or "?"
            ctl_s = ctl or "?"
            print(f"  ASPM : Cap={cap_s} | Ctl={ctl_s}")
        if l1cap or l1ctl:
            l1cap_s = l1cap or "?"
            l1ctl_s = l1ctl or "?"
            print(f"  L1SS : Cap={l1cap_s} | Ctl={l1ctl_s}")

for line in sys.stdin:
    if line and not line[0].isspace():
        emit()
        dev = line.strip()
        cap = ctl = l1cap = l1ctl = None
    elif "LnkCap:" in line:
        m = re.search(r"ASPM [^,\n]+", line)
        if m:
            cap = m.group(0).strip()
    elif "LnkCtl:" in line:
        parts = []
        m = re.search(r"ASPM [^;,\n]+", line)
        if m:
            parts.append(m.group(0).strip())
        m2 = re.search(r"ClockPM[+-]", line)
        if m2:
            parts.append(m2.group(0))
        if parts:
            ctl = ", ".join(parts)
    elif "L1SubCap:" in line:
        l1cap = line.split("L1SubCap:", 1)[1].strip()
    elif "L1SubCtl1:" in line:
        l1ctl = line.split("L1SubCtl1:", 1)[1].strip()
emit()
' || true
    else
        echo "(requires root for lspci -vv LnkCtl)"
    fi

    echo
    echo "=== USB Devices & Autosuspend ==="
    lsusb 2>/dev/null || true
    echo
    for d in /sys/bus/usb/devices/*; do
        [[ -f "$d/power/control" && -f "$d/idVendor" ]] || continue
        printf "%-8s %s:%s ctrl=%-4s status=%-9s delay=%sms %s\n" \
            "$(basename "$d")" \
            "$(cat "$d/idVendor" 2>/dev/null)" \
            "$(cat "$d/idProduct" 2>/dev/null)" \
            "$(cat "$d/power/control" 2>/dev/null)" \
            "$(cat "$d/power/runtime_status" 2>/dev/null)" \
            "$(cat "$d/power/autosuspend_delay_ms" 2>/dev/null || echo '?')" \
            "$(cat "$d/product" 2>/dev/null || true)"
    done
} | code_block

# ---------------------------------------------------------------------------
# 8. Storage (NVMe APST / Power States)
# ---------------------------------------------------------------------------
log "Collecting storage and NVMe APST power states..."
section "8. Storage & NVMe Power States (APST)"
{
    echo "=== Block Devices ==="
    lsblk -o NAME,SIZE,TYPE,TRAN,MODEL,DISC-MAX,MOUNTPOINTS 2>/dev/null || true
    echo
    echo "=== nvme_core.default_ps_max_latency_us ==="
    cat /sys/module/nvme_core/parameters/default_ps_max_latency_us 2>/dev/null || echo "(unavailable)"

    if command -v nvme >/dev/null 2>&1 && [[ ${EUID:-$(id -u)} -eq 0 ]]; then
        for ctrl in /dev/nvme[0-9]; do
            [[ -e "$ctrl" ]] || continue
            echo
            echo "=== nvme id-ctrl Power States ($ctrl) ==="
            nvme id-ctrl "$ctrl" 2>/dev/null | grep -E '^(mn |fr |ps |apsta)' || true
            echo
            echo "=== nvme APST Table ($ctrl, feature 0x0c) ==="
            nvme get-feature "$ctrl" -f 0x0c -H 2>/dev/null || true
        done
    fi
} | code_block

# ---------------------------------------------------------------------------
# 9. Networking, Bluetooth & Audio
# ---------------------------------------------------------------------------
log "Collecting Wi-Fi, Ethernet, Bluetooth, and Audio power settings..."
section "9. Networking, Bluetooth & Audio"
{
    echo "=== rfkill ==="
    rfkill list 2>/dev/null || true

    echo
    echo "=== Wi-Fi Interfaces & Power Save ==="
    for iface in /sys/class/net/*; do
        name="$(basename "$iface")"
        [[ -d "$iface/wireless" ]] || continue
        echo "Interface $name: state=$(cat "$iface/operstate" 2>/dev/null)"
        command -v iw >/dev/null 2>&1 && iw dev "$name" get power_save 2>&1 || true
    done
    echo
    echo "=== Wi-Fi Module Parameters ==="
    for mod in iwlwifi iwlmvm iwlmld mt7921e ath11k ath12k rtw89_core; do
        [[ -d "/sys/module/$mod/parameters" ]] || continue
        for p in power_save power_level uapsd_disable power_scheme bt_coex_active disable_aspm; do
            [[ -r "/sys/module/$mod/parameters/$p" ]] && printf "%s.%-18s: %s\n" "$mod" "$p" "$(cat "/sys/module/$mod/parameters/$p" 2>/dev/null)"
        done
    done

    echo
    echo "=== Ethernet Interfaces & Wake-on-LAN / EEE ==="
    for iface in /sys/class/net/*; do
        name="$(basename "$iface")"
        [[ "$name" == "lo" || -d "$iface/wireless" || ! -d "$iface/device" ]] && continue
        echo "Interface $name: state=$(cat "$iface/operstate" 2>/dev/null)"
        if command -v ethtool >/dev/null 2>&1; then
            ethtool "$name" 2>/dev/null | grep -E 'Link detected:|Wake-on:|Supports Wake-on:' | sed 's/^/  /' || true
            ethtool --show-eee "$name" 2>/dev/null | grep -E 'EEE status:' | sed 's/^/  /' || true
        fi
    done

    echo
    echo "=== Audio Power Save ==="
    for p in /sys/module/snd_hda_intel/parameters/power_save /sys/module/snd_hda_intel/parameters/power_save_controller /sys/module/snd_sof_pci/parameters/*; do
        [[ -r "$p" ]] && printf "%-55s: %s\n" "$p" "$(cat "$p" 2>/dev/null)"
    done

    echo
    echo "=== Active ALSA PCM Streams ==="
    active_pcm=0
    for pcm in /proc/asound/card*/pcm*/sub*/status; do
        [[ -r "$pcm" ]] || continue
        if ! grep -qx 'closed' "$pcm" 2>/dev/null; then
            active_pcm=1
            echo "--- $pcm ---"
            cat "$pcm" 2>/dev/null || true
        fi
    done
    [[ $active_pcm -eq 0 ]] && echo "(all PCM streams closed)"

    if command -v pw-top >/dev/null 2>&1; then
        echo
        echo "=== Active PipeWire Nodes (pw-top) ==="
        pw_out="$(run_as_user pw-top -b -n 2 2>/dev/null | awk '/^S[[:space:]]+ID/{blk++; next} blk==2 && ($1=="R" || $1=="I")' || true)"
        if [[ -n "$pw_out" ]]; then
            echo "$pw_out"
        else
            echo "(no active PipeWire nodes or PipeWire unreachable)"
        fi
    fi

    if command -v wpctl >/dev/null 2>&1; then
        echo
        echo "=== PipeWire Audio Streams (wpctl) ==="
        wp_streams="$(run_as_user wpctl status 2>/dev/null | awk '/^Audio$/,/^Video$/' | awk '/Streams:/,/^$/' || true)"
        if [[ -n "$wp_streams" ]]; then
            echo "$wp_streams"
            while IFS= read -r sid; do
                [[ -n "$sid" ]] || continue
                echo "--- wpctl inspect $sid ---"
                run_as_user wpctl inspect "$sid" 2>/dev/null | grep -E 'application\.name|application\.process\.id|media\.name|node\.latency|node\.name|client\.api|stream\.is-live' || true
            done < <(echo "$wp_streams" | grep -v '>' | grep -oE '^[[:space:]]+[0-9]+\.' | grep -oE '[0-9]+')
        else
            echo "(no PipeWire streams or WirePlumber unreachable)"
        fi
    fi
} | code_block

# ---------------------------------------------------------------------------
# 10. ThinkPad BIOS / Firmware Attributes (thinklmi) & ACPI
# ---------------------------------------------------------------------------
log "Collecting ThinkPad BIOS / firmware attributes..."
section "10. BIOS / Firmware Attributes (thinklmi) & ThinkPad ACPI"
{
    if [[ -d /sys/class/firmware-attributes/thinklmi/attributes ]]; then
        echo "=== thinklmi Power / Sleep / Thermal / Radio / Wake Attributes ==="
        for attr_dir in /sys/class/firmware-attributes/thinklmi/attributes/*; do
            name="$(basename "$attr_dir")"
            if echo "$name" | grep -qiE 'power|sleep|thermal|cool|fan|batt|cpu|turbo|speed|hyper|usb|charge|wake|amt|pcie|aspm|thunderbolt|bluetooth|wlan|lan|wwan|camera|mic|finger|perf|s3|s0'; then
                cur="$(cat "$attr_dir/current_value" 2>/dev/null || echo '(unreadable)')"
                pos="$(cat "$attr_dir/possible_values" 2>/dev/null || true)"
                printf "%-36s = %-22s [%s]\n" "$name" "$cur" "$pos"
            fi
        done
    else
        echo "No thinklmi firmware-attributes found."
    fi

    if [[ -d /sys/devices/platform/thinkpad_acpi ]]; then
        echo
        echo "=== thinkpad_acpi ==="
        for f in dytc_lapmode bluetooth_enable wwan_enable; do
            [[ -r "/sys/devices/platform/thinkpad_acpi/$f" ]] && printf "%-20s: %s\n" "$f" "$(cat "/sys/devices/platform/thinkpad_acpi/$f" 2>/dev/null)"
        done
    fi
} | code_block

# ---------------------------------------------------------------------------
# 11. Kernel Sysctls, Wakeup Sources, Thermals & Enabled Services
# ---------------------------------------------------------------------------
log "Collecting kernel sysctls, wakeup sources, thermals, and enabled services..."
section "11. Kernel Sysctls, Wakeup Sources, Thermals & Enabled Services"
{
    echo "=== Power-related Sysctls ==="
    for k in vm.dirty_writeback_centisecs vm.dirty_expire_centisecs vm.laptop_mode kernel.nmi_watchdog; do
        sysctl "$k" 2>/dev/null || true
    done

    echo
    echo "=== Enabled ACPI Wakeup Sources (/proc/acpi/wakeup) ==="
    grep -E 'Device|enabled' /proc/acpi/wakeup 2>/dev/null || true

    echo
    echo "=== Thermals (sensors) ==="
    if command -v sensors >/dev/null 2>&1; then
        sensors 2>/dev/null || true
    else
        echo "(lm_sensors not installed)"
    fi

    echo
    echo "=== Enabled Systemd Services ==="
    if command -v systemctl >/dev/null 2>&1; then
        systemctl list-unit-files --type=service --state=enabled --no-pager --no-legend 2>/dev/null | awk '{print $1}' | sort || true
    else
        echo "(systemd not detected)"
    fi
} | code_block

# Fix file ownership when run under sudo
if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
    chown "${SUDO_USER}:$(id -gn "$SUDO_USER" 2>/dev/null || echo "$SUDO_USER")" "$OUTPUT_FILE" 2>/dev/null || true
fi

log "Audit complete!"
echo "" >&2
echo "Report saved to: $OUTPUT_FILE" >&2
echo "Next step: share this file with your agent to analyze the live metrics and generate a tailored tuning script." >&2
