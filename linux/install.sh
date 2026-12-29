#!/bin/sh
set -eu

MIN_PCT=80
MIN_KHZ=""
GUARD_S2IDLE=1
OFFLINE_CORE=""
ACTION="install"

CONF_FILE="/etc/default/legion-power-floor"
HELPER_BIN="/usr/local/sbin/legion-power-floor"
UDEV_RULE="/etc/udev/rules.d/99-legion-power-floor.rules"
SYSTEMD_UNIT="/etc/systemd/system/legion-power-floor.service"
SYSTEMD_SLEEP_CONF="/etc/systemd/sleep.conf.d/99-legion-no-s2idle.conf"
SYSTEMD_LOGIND_CONF="/etc/systemd/logind.conf.d/99-legion-no-s2idle.conf"
ELOGIND_SLEEP_CONF="/etc/elogind/sleep.conf.d/99-legion-no-s2idle.conf"
OPENRC_LOCAL="/etc/local.d/99-legion-power-floor.start"
RC_LOCAL="/etc/rc.local"
CRON_FILE="/etc/cron.d/legion-power-floor"
SLEEP_TAG="99-legion-power-floor"

usage() {
    cat <<'EOF'
Usage: install.sh [OPTIONS]
  --min-pct <50..100>   Minimum frequency as % of base_frequency (default: 80)
  --min-khz <kHz>       Explicit minimum scaling frequency in kHz (overrides --min-pct)
  --no-sleep-guard      Do not block s2idle suspend (default: block s2idle, allow Hibernate)
  --offline-core <N>    Optional physical core ID to offline (e.g. 3 -> cpu6/cpu7). N >= 1.
  --status              Show current CPU min frequencies, hooks, sleep guard, and BIOS C-state status
  --uninstall           Remove all installed hooks, drop-ins, and helper scripts (re-onlines offlined core)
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
        --no-sleep-guard)
            GUARD_S2IDLE=0
            shift
            ;;
        --offline-core)
            [ $# -ge 2 ] || { echo "Missing value for --offline-core" >&2; exit 2; }
            OFFLINE_CORE="$2"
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
if [ -n "$OFFLINE_CORE" ]; then
    case "$OFFLINE_CORE" in
        ''|*[!0-9]*) echo "Invalid --offline-core: $OFFLINE_CORE" >&2; exit 2 ;;
    esac
    if [ "$OFFLINE_CORE" -lt 1 ]; then
        echo "--offline-core must be >= 1 (cannot offline core 0)" >&2
        exit 2
    fi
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

    sleep_guard_present=0
    if [ -f "$SYSTEMD_SLEEP_CONF" ] || [ -f "$ELOGIND_SLEEP_CONF" ]; then
        sleep_guard_present=1
        echo "SleepGrd : enabled (s2idle blocked via sleep.conf.d; Hibernate allowed)"
    else
        echo "SleepGrd : not installed"
    fi

    offline_list=""
    for cpu in /sys/devices/system/cpu/cpu[0-9]*; do
        [ -f "$cpu/online" ] || continue
        if [ "$(cat "$cpu/online" 2>/dev/null || echo 1)" = "0" ]; then
            offline_list="$offline_list $(basename "$cpu")"
        fi
    done
    cfg_offline=""
    if [ -f "$CONF_FILE" ]; then
        cfg_offline="$(sed -n 's/^OFFLINE_CORE=//p' "$CONF_FILE" 2>/dev/null | head -n 1)"
    fi
    if [ -n "$cfg_offline" ] || [ -n "$offline_list" ]; then
        echo "OfflCore : configured=${cfg_offline:-none} | offline_cpus:${offline_list:- none}"
    else
        echo "OfflCore : none (all cores online)"
    fi

    if [ -r /sys/power/mem_sleep ]; then
        ms="$(cat /sys/power/mem_sleep 2>/dev/null || echo '')"
        echo "mem_sleep: $ms"
        case "$ms" in
            *'[s2idle]'*)
                if [ "$sleep_guard_present" -eq 0 ] && [ -z "$offline_list" ]; then
                    echo "[WARN] s2idle (S0ix) is active and unguarded. Like Windows S0 Modern Standby, s2idle can drop Core 3 voltage below safe levels; re-run install.sh without --no-sleep-guard or use --offline-core 3."
                else
                    echo "[OK] s2idle risk mitigated (sleep guard=$sleep_guard_present, offline_cpus:${offline_list:- none})."
                fi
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

install_s2idle_guard() {
    if [ -d /etc/systemd ]; then
        mkdir -p /etc/systemd/sleep.conf.d /etc/systemd/logind.conf.d
        cat > "$SYSTEMD_SLEEP_CONF" <<'EOF'
# Managed by legion-6800h-stability: block s2idle (S0ix), allow Hibernate
[Sleep]
AllowSuspend=no
AllowHybridSleep=no
AllowSuspendThenHibernate=no
AllowHibernation=yes
EOF
        chmod 0644 "$SYSTEMD_SLEEP_CONF"
        cat > "$SYSTEMD_LOGIND_CONF" <<'EOF'
# Managed by legion-6800h-stability: prevent lid/idle from entering s2idle
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
IdleAction=ignore
EOF
        chmod 0644 "$SYSTEMD_LOGIND_CONF"
        echo "[INFO] Installed systemd sleep/logind drop-ins (sleep.conf.d applies immediately; logind.conf.d applies after reboot)."
    fi
    if [ -d /etc/elogind ]; then
        mkdir -p /etc/elogind/sleep.conf.d
        cat > "$ELOGIND_SLEEP_CONF" <<'EOF'
# Managed by legion-6800h-stability: block s2idle (S0ix), allow Hibernate
[Sleep]
AllowSuspend=no
AllowHybridSleep=no
AllowSuspendThenHibernate=no
AllowHibernation=yes
EOF
        chmod 0644 "$ELOGIND_SLEEP_CONF"
    fi
}

remove_s2idle_guard() {
    rm -f "$SYSTEMD_SLEEP_CONF" "$SYSTEMD_LOGIND_CONF" "$ELOGIND_SLEEP_CONF"
}

reonline_saved_core() {
    saved_core=""
    if [ -f "$CONF_FILE" ]; then
        saved_core="$(sed -n 's/^OFFLINE_CORE=//p' "$CONF_FILE" 2>/dev/null | head -n 1)"
    fi
    if [ -n "$saved_core" ]; then
        for cpu in /sys/devices/system/cpu/cpu[0-9]*; do
            bn="$(basename "$cpu")"
            [ "$bn" = "cpu0" ] && continue
            [ -f "$cpu/online" ] || continue
            [ "$(cat "$cpu/online" 2>/dev/null || echo 1)" = "0" ] || continue
            # Note: offline CPUs may omit topology/core_id, so re-online any matching siblings or fallback to bringing all offline CPUs back on uninstall
            echo 1 > "$cpu/online" 2>/dev/null || true
        done
        echo "[INFO] Re-onlined CPU(s) after removing OFFLINE_CORE=$saved_core."
    fi
}

do_uninstall() {
    require_root
    echo "=== Uninstalling Legion 6800H Linux Stability Guard ==="
    if command -v systemctl >/dev/null 2>&1 && [ -f "$SYSTEMD_UNIT" ]; then
        systemctl disable --now legion-power-floor.service >/dev/null 2>&1 || true
    fi
    reonline_saved_core
    remove_s2idle_guard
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
GUARD_S2IDLE=$GUARD_S2IDLE
OFFLINE_CORE=$OFFLINE_CORE
EOF
    chmod 0644 "$CONF_FILE"

    cat > "$HELPER_BIN" <<'EOF'
#!/bin/sh
set -eu

MIN_PCT=80
MIN_KHZ=""
GUARD_S2IDLE=1
OFFLINE_CORE=""
[ -f /etc/default/legion-power-floor ] && . /etc/default/legion-power-floor

# Optional: offline a specific defective physical core (never cpu0)
if [ -n "$OFFLINE_CORE" ]; then
    for cpu in /sys/devices/system/cpu/cpu[0-9]*; do
        [ -d "$cpu" ] || continue
        bn="$(basename "$cpu")"
        [ "$bn" = "cpu0" ] && continue
        [ -r "$cpu/topology/core_id" ] || continue
        [ -w "$cpu/online" ] || continue
        cid="$(cat "$cpu/topology/core_id" 2>/dev/null || echo '')"
        if [ "$cid" = "$OFFLINE_CORE" ]; then
            if [ "$(cat "$cpu/online" 2>/dev/null || echo 1)" = "1" ]; then
                printf '0\n' > "$cpu/online" 2>/dev/null || true
            fi
        fi
    done
fi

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

    if [ "$GUARD_S2IDLE" -eq 1 ]; then
        install_s2idle_guard
    else
        remove_s2idle_guard
    fi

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
