#!/bin/sh
set -eu

MIN_PCT=80
MIN_KHZ=""
ACTION="install"

CONF_FILE="/etc/default/legion-power-floor"
HELPER_BIN="/usr/local/sbin/legion-power-floor"
UDEV_RULE="/etc/udev/rules.d/99-legion-power-floor.rules"
SYSTEMD_UNIT="/etc/systemd/system/legion-power-floor.service"
OPENRC_LOCAL="/etc/local.d/99-legion-power-floor.start"
RC_LOCAL="/etc/rc.local"
CRON_FILE="/etc/cron.d/legion-power-floor"
SLEEP_TAG="99-legion-power-floor"

usage() {
    cat <<'EOF'
Usage: install.sh [OPTIONS]
  --min-pct <50..100>   Minimum frequency as % of base_frequency (default: 80)
  --min-khz <kHz>       Explicit minimum scaling frequency in kHz (overrides --min-pct)
  --status              Show current CPU min frequencies, hooks, and BIOS C-state status
  --uninstall           Remove all installed hooks and helper scripts
  -h, --help            Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --min-pct)
            [ $# -ge 2 ] || { echo "Missing value for --min-pct" >&2; exit 2; }
            MIN_PCT="$2"
            shift 2
            ;;
        --min-khz)
            [ $# -ge 2 ] || { echo "Missing value for --min-khz" >&2; exit 2; }
            MIN_KHZ="$2"
            shift 2
            ;;
        --status)
            ACTION="status"
            shift
            ;;
        --uninstall)
            ACTION="uninstall"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

case "$MIN_PCT" in
    ''|*[!0-9]*) echo "Invalid --min-pct: $MIN_PCT" >&2; exit 2 ;;
esac
if [ "$MIN_PCT" -lt 50 ] || [ "$MIN_PCT" -gt 100 ]; then
    echo "--min-pct must be between 50 and 100" >&2
    exit 2
fi
if [ -n "$MIN_KHZ" ]; then
    case "$MIN_KHZ" in
        ''|*[!0-9]*) echo "Invalid --min-khz: $MIN_KHZ" >&2; exit 2 ;;
    esac
fi

detect_init() {
    if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
        echo "systemd"
    elif [ -d /run/openrc ] || command -v rc-service >/dev/null 2>&1; then
        echo "openrc"
    elif [ -d /etc/runit ] || command -v sv >/dev/null 2>&1; then
        echo "runit"
    else
        echo "generic"
    fi
}

check_cpuidle_cstates() {
    if [ ! -d /sys/devices/system/cpu/cpu0/cpuidle ]; then
        echo "cpuidle  : unavailable in sysfs (Global C-state Disabled likely active, or driver not loaded)"
        return 0
    fi
    deep_found=0
    states_summary=""
    for st in /sys/devices/system/cpu/cpu0/cpuidle/state*; do
        [ -d "$st" ] || continue
        name="$(cat "$st/name" 2>/dev/null || echo unknown)"
        dis="$(cat "$st/disable" 2>/dev/null || echo 0)"
        use="$(cat "$st/usage" 2>/dev/null || echo 0)"
        states_summary="$states_summary ${name}(dis=${dis},use=${use})"
        case "$name" in
            C2*|C3*|C4*|C6*)
                if [ "$dis" = "0" ] && [ "$use" -gt 0 ] 2>/dev/null; then
                    deep_found=1
                fi
                ;;
        esac
    done
    echo "cpuidle  :${states_summary:- none}"
    if [ "$deep_found" -eq 1 ]; then
        echo "[WARN] Deep CPU C-states (C2/C3+) have nonzero usage. Verify BIOS Global C-state Control = Disabled."
    else
        echo "[OK] No active deep C2/C3+ usage detected."
    fi
}

show_status() {
    echo "=== Legion 6800H Linux Stability Status ==="
    echo "Init     : $(detect_init)"
    if [ -f "$CONF_FILE" ]; then
        echo "Config   : $CONF_FILE ($(tr '\n' ' ' < "$CONF_FILE"))"
    else
        echo "Config   : not installed"
    fi
    echo "Helper   : $( [ -x "$HELPER_BIN" ] && echo "$HELPER_BIN (present)" || echo "not installed" )"
    echo "udev     : $( [ -f "$UDEV_RULE" ] && echo "$UDEV_RULE (present)" || echo "not installed" )"

    if [ -d /sys/devices/system/cpu/cpufreq ]; then
        echo "--- cpufreq policies ---"
        for pol in /sys/devices/system/cpu/cpufreq/policy*; do
            [ -d "$pol" ] || continue
            bn="$(basename "$pol")"
            smin="$(cat "$pol/scaling_min_freq" 2>/dev/null || echo '?')"
            smax="$(cat "$pol/scaling_max_freq" 2>/dev/null || echo '?')"
            base="$(cat "$pol/base_frequency" 2>/dev/null || echo '-')"
            drv="$(cat "$pol/scaling_driver" 2>/dev/null || echo '?')"
            echo "  $bn: driver=$drv scaling_min=${smin}kHz scaling_max=${smax}kHz base=${base}"
        done
    else
        echo "cpufreq  : /sys/devices/system/cpu/cpufreq not present"
    fi

    check_cpuidle_cstates

    if [ -r /sys/power/mem_sleep ]; then
        ms="$(cat /sys/power/mem_sleep 2>/dev/null || echo '')"
        echo "mem_sleep: $ms"
        case "$ms" in
            *'[s2idle]'*)
                echo "[WARN] s2idle (S0ix) is active. Like Windows S0 Modern Standby, s2idle can drop Core 3 voltage below safe levels; use Hibernate or offline the defective core (cpu6/cpu7) if suspend is needed."
                ;;
        esac
    fi
}

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "Please run as root (e.g. sudo sh $0)" >&2
        exit 1
    fi
}

install_sleep_hooks() {
    for sleep_dir in /usr/lib/systemd/system-sleep /lib/systemd/system-sleep /etc/elogind/system-sleep; do
        if [ -d "$sleep_dir" ]; then
            cat > "$sleep_dir/$SLEEP_TAG" <<EOF
#!/bin/sh
case "\$1" in
    post|thaw) exec "$HELPER_BIN" ;;
esac
EOF
            chmod 0755 "$sleep_dir/$SLEEP_TAG"
        fi
    done
}

remove_sleep_hooks() {
    for sleep_dir in /usr/lib/systemd/system-sleep /lib/systemd/system-sleep /etc/elogind/system-sleep; do
        rm -f "$sleep_dir/$SLEEP_TAG"
    done
}

do_uninstall() {
    require_root
    echo "=== Uninstalling Legion 6800H Linux Stability Guard ==="
    if command -v systemctl >/dev/null 2>&1 && [ -f "$SYSTEMD_UNIT" ]; then
        systemctl disable --now legion-power-floor.service >/dev/null 2>&1 || true
    fi
    rm -f "$SYSTEMD_UNIT" "$OPENRC_LOCAL" "$CRON_FILE" "$UDEV_RULE" "$HELPER_BIN" "$CONF_FILE"
    remove_sleep_hooks
    if [ -f "$RC_LOCAL" ]; then
        tmp_rc="$(mktemp)"
        grep -v "legion-power-floor" "$RC_LOCAL" > "$tmp_rc" || true
        cat "$tmp_rc" > "$RC_LOCAL"
        rm -f "$tmp_rc"
    fi
    if command -v udevadm >/dev/null 2>&1; then
        udevadm control --reload-rules >/dev/null 2>&1 || true
    fi
    echo "[DONE] Uninstalled."
}

do_install() {
    require_root
    echo "=== Installing Legion 6800H Linux Stability Guard ==="

    mkdir -p /etc/default /usr/local/sbin /etc/udev/rules.d
    cat > "$CONF_FILE" <<EOF
MIN_PCT=$MIN_PCT
MIN_KHZ=$MIN_KHZ
EOF
    chmod 0644 "$CONF_FILE"

    cat > "$HELPER_BIN" <<'EOF'
#!/bin/sh
set -eu

MIN_PCT=80
MIN_KHZ=""
[ -f /etc/default/legion-power-floor ] && . /etc/default/legion-power-floor

for pol in /sys/devices/system/cpu/cpufreq/policy*; do
    [ -d "$pol" ] || continue
    [ -w "$pol/scaling_min_freq" ] || continue

    cmin="$(cat "$pol/cpuinfo_min_freq" 2>/dev/null || echo 400000)"
    cmax="$(cat "$pol/cpuinfo_max_freq" 2>/dev/null || echo 4700000)"
    smax="$(cat "$pol/scaling_max_freq" 2>/dev/null || echo "$cmax")"

    if [ -n "$MIN_KHZ" ]; then
        target="$MIN_KHZ"
    elif [ -r "$pol/base_frequency" ]; then
        base="$(cat "$pol/base_frequency")"
        target=$(( base * MIN_PCT / 100 ))
    else
        # Fallback for 3.2 GHz base clock on Ryzen 7 6800H
        target=$(( 3200000 * MIN_PCT / 100 ))
    fi

    [ "$target" -lt "$cmin" ] && target="$cmin"
    [ "$target" -gt "$smax" ] && target="$smax"

    cur="$(cat "$pol/scaling_min_freq" 2>/dev/null || echo 0)"
    if [ "$cur" -lt "$target" ]; then
        printf '%s\n' "$target" > "$pol/scaling_min_freq" 2>/dev/null || true
    fi
done
EOF
    chmod 0755 "$HELPER_BIN"

    cat > "$UDEV_RULE" <<EOF
# Re-apply CPU minimum frequency floor on AC/battery switch or CPU hotplug
ACTION=="change|add|online", SUBSYSTEM=="power_supply", RUN+="$HELPER_BIN"
ACTION=="add|online", SUBSYSTEM=="cpu", RUN+="$HELPER_BIN"
EOF
    chmod 0644 "$UDEV_RULE"

    init_sys="$(detect_init)"
    case "$init_sys" in
        systemd)
            cat > "$SYSTEMD_UNIT" <<EOF
[Unit]
Description=Legion 6800H CPU Minimum Frequency Floor
After=multi-user.target power-profiles-daemon.service tuned.service tlp.service

[Service]
Type=oneshot
ExecStart=$HELPER_BIN

[Install]
WantedBy=multi-user.target
EOF
            chmod 0644 "$SYSTEMD_UNIT"
            systemctl daemon-reload
            systemctl enable --now legion-power-floor.service >/dev/null 2>&1 || true
            ;;
        openrc)
            mkdir -p /etc/local.d
            cat > "$OPENRC_LOCAL" <<EOF
#!/bin/sh
$HELPER_BIN
EOF
            chmod 0755 "$OPENRC_LOCAL"
            ;;
        *)
            if [ ! -f "$RC_LOCAL" ]; then
                printf '#!/bin/sh\n%s\nexit 0\n' "$HELPER_BIN" > "$RC_LOCAL"
                chmod 0755 "$RC_LOCAL"
            elif ! grep -q "$HELPER_BIN" "$RC_LOCAL"; then
                tmp_rc="$(mktemp)"
                awk -v cmd="$HELPER_BIN" '/^exit 0$/ && !done { print cmd; done=1 } { print } END { if (!done) print cmd }' "$RC_LOCAL" > "$tmp_rc"
                cat "$tmp_rc" > "$RC_LOCAL"
                rm -f "$tmp_rc"
                chmod 0755 "$RC_LOCAL"
            fi
            if [ -d /etc/cron.d ]; then
                printf '@reboot root %s\n' "$HELPER_BIN" > "$CRON_FILE"
                chmod 0644 "$CRON_FILE"
            fi
            ;;
    esac

    install_sleep_hooks

    if command -v udevadm >/dev/null 2>&1; then
        udevadm control --reload-rules >/dev/null 2>&1 || true
    fi

    "$HELPER_BIN"
    echo "[OK] Applied frequency floor (init=$init_sys)."
    show_status
}

case "$ACTION" in
    status) show_status ;;
    uninstall) do_uninstall ;;
    install) do_install ;;
esac
