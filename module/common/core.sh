#!/system/bin/sh
# Samsung Galaxy FastCharge core library (POSIX sh / Android mksh)

[ -n "$MODDIR" ] || MODDIR="/data/adb/modules/s25u_fastcharge"

S25FC_DATA="/data/adb/s25u_fastcharge"
S25FC_CONFIG="$S25FC_DATA/config"
S25FC_APPS="$S25FC_DATA/bypass_apps.list"
S25FC_STATE="$S25FC_DATA/state"
S25FC_PID="$S25FC_DATA/daemon.pid"
S25FC_LOG="$S25FC_DATA/daemon.log"
S25FC_TH_FLAG="$S25FC_DATA/thermal_overridden"

BAT="/sys/class/power_supply/battery"

# Hard safety ceilings (0.1 C) - cannot be overridden by user config
HARD_MAX_BATT_TEMP=465
HARD_MAX_USB_TEMP=480
HARD_MAX_CHG_TEMP=620
HARD_MAX_DCHG_TEMP=620
HARD_RECOV_USB_TEMP=440
HARD_RECOV_CHG_TEMP=560
HARD_RECOV_DCHG_TEMP=560

s25fc_ensure_dirs() {
    mkdir -p "$S25FC_DATA" 2>/dev/null
    chmod 700 "$S25FC_DATA" 2>/dev/null
}

s25fc_log() {
    s25fc_ensure_dirs
    printf '%s %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$S25FC_LOG" 2>/dev/null
    # Keep log compact (max ~180 lines)
    _cnt=$(wc -l < "$S25FC_LOG" 2>/dev/null || echo 0)
    if [ "${_cnt:-0}" -gt 220 ] 2>/dev/null; then
        tail -n 140 "$S25FC_LOG" > "$S25FC_LOG.tmp" 2>/dev/null && mv "$S25FC_LOG.tmp" "$S25FC_LOG" 2>/dev/null
    fi
}

s25fc_fmt_temp() {
    _t="${1:-0}"
    case "$_t" in
        ''|*[!0-9-]*) echo "0.0"; return ;;
    esac
    _neg=""
    if [ "$_t" -lt 0 ]; then
        _neg="-"
        _t=$((-_t))
    fi
    printf '%s%d.%d' "$_neg" "$((_t / 10))" "$((_t % 10))"
}

s25fc_read_str() {
    if [ -r "$1" ]; then
        IFS= read -r _val < "$1" 2>/dev/null
        printf '%s' "$_val"
    else
        printf '%s' "${2:-}"
    fi
}

s25fc_read_int() {
    _v=""
    if [ -r "$1" ]; then
        read -r _v _ < "$1" 2>/dev/null
    fi
    case "$_v" in
        ''|'-'|*[!0-9-]*|?*-*) printf '%s' "${2:-0}" ;;
        *) printf '%s' "$_v" ;;
    esac
}

s25fc_abs() {
    printf '%s\n' "${1#-}"
}

# Read a thermistor/IC temp (0.1 C), returning empty string if missing or sentinel (-200 / 32767)
s25fc_read_valid_temp() {
    _v="$(s25fc_read_int "$1" "")"
    [ -n "$_v" ] || return 0
    if [ "$_v" -le -100 ] || [ "$_v" -ge 1500 ]; then
        return 0
    fi
    printf '%s' "$_v"
}

s25fc_write() {
    [ -w "$1" ] || return 1
    printf '%s\n' "$2" > "$1" 2>/dev/null
}

s25fc_defaults() {
    ENABLED=1
    HANDOVER_TEMP=450
    RECOVERY_HYST=20
    PREVENT_SYS_THROTTLE=1
    BYPASS_MODE=0
    BYPASS_MIN_SOC=20
    SPOOF_LCD_OFF=1
    SKIP_SWELLING_42C=1
    POLL_CHARGING=2
}

s25fc_clamp_int() {
    _v="$1"; _min="$2"; _max="$3"; _def="$4"
    case "$_v" in ''|*[!0-9]*) echo "$_def"; return ;; esac
    [ "$_v" -lt "$_min" ] && { echo "$_min"; return; }
    [ "$_v" -gt "$_max" ] && { echo "$_max"; return; }
    echo "$_v"
}

s25fc_load_config() {
    s25fc_defaults
    BYPASS_ENABLE=""
    [ -f "$S25FC_CONFIG" ] && . "$S25FC_CONFIG"
    if [ -z "$BYPASS_MODE" ] || [ "$BYPASS_MODE" = "0" ]; then
        [ "$BYPASS_ENABLE" = "1" ] && BYPASS_MODE=1
    fi
    ENABLED=$([ "$ENABLED" = "1" ] && echo 1 || echo 0)
    HANDOVER_TEMP=$(s25fc_clamp_int "$HANDOVER_TEMP" 380 460 450)
    RECOVERY_HYST=$(s25fc_clamp_int "$RECOVERY_HYST" 10 40 20)
    PREVENT_SYS_THROTTLE=$([ "$PREVENT_SYS_THROTTLE" = "1" ] && echo 1 || echo 0)
    BYPASS_MODE=$(s25fc_clamp_int "$BYPASS_MODE" 0 2 0)
    BYPASS_MIN_SOC=$(s25fc_clamp_int "$BYPASS_MIN_SOC" 15 80 20)
    SPOOF_LCD_OFF=$([ "$SPOOF_LCD_OFF" = "1" ] && echo 1 || echo 0)
    SKIP_SWELLING_42C=$([ "$SKIP_SWELLING_42C" = "1" ] && echo 1 || echo 0)
    POLL_CHARGING=$(s25fc_clamp_int "$POLL_CHARGING" 1 10 2)
}

s25fc_save_config() {
    s25fc_ensure_dirs
    _tmp="$S25FC_CONFIG.tmp.$$"
    {
        echo "# Galaxy FastCharge configuration"
        echo "ENABLED='$ENABLED'"
        echo "HANDOVER_TEMP='$HANDOVER_TEMP'"
        echo "RECOVERY_HYST='$RECOVERY_HYST'"
        echo "PREVENT_SYS_THROTTLE='$PREVENT_SYS_THROTTLE'"
        echo "BYPASS_MODE='$BYPASS_MODE'"
        echo "BYPASS_MIN_SOC='$BYPASS_MIN_SOC'"
        echo "SPOOF_LCD_OFF='$SPOOF_LCD_OFF'"
        echo "SKIP_SWELLING_42C='$SKIP_SWELLING_42C'"
        echo "POLL_CHARGING='$POLL_CHARGING'"
    } > "$_tmp" 2>/dev/null || return 1
    mv "$_tmp" "$S25FC_CONFIG" 2>/dev/null || { rm -f "$_tmp"; return 1; }
    chmod 600 "$S25FC_CONFIG" 2>/dev/null
    return 0
}

s25fc_set_kv() {
    s25fc_load_config
    case "$1" in
        ENABLED|HANDOVER_TEMP|RECOVERY_HYST|PREVENT_SYS_THROTTLE|BYPASS_MODE|BYPASS_MIN_SOC|SPOOF_LCD_OFF|SKIP_SWELLING_42C|POLL_CHARGING)
            eval "$1=\$2"
            s25fc_save_config
            s25fc_load_config
            ;;
        *) return 1 ;;
    esac
}

# Real hardware battery temperature (0.1 C) - ALWAYS authentic ADC value
s25fc_real_batt_temp() {
    for _p in "$BAT/batt_temp_raw" "$BAT/batt_temp" "$BAT/temp"; do
        _t="$(s25fc_read_int "$_p" "")"
        if [ -n "$_t" ] && [ "$_t" -gt -300 ] && [ "$_t" -lt 1200 ]; then
            echo "$_t"; return
        fi
    done
    echo 250
}

# Real chassis/LRP thermistor estimate (0.1 C) from Samsung hardware thermistors
s25fc_real_skin_temp() {
    _max="$(s25fc_real_batt_temp)"
    for _tf in /sys/class/sec/sec-*-thermistor/temperature; do
        [ -r "$_tf" ] || continue
        case "$_tf" in */sec-ap-thermistor/*) continue ;; esac
        _v="$(s25fc_read_valid_temp "$_tf")"
        if [ -n "$_v" ] && [ "$_v" -gt "$_max" ] && [ "$_v" -lt 950 ]; then
            _max="$_v"
        fi
    done
    echo "$_max"
}

# Real hardware screen state (1=ON, 0=OFF) independent of battery/lcd
# Checks all active backlights (max_brightness > 0) to handle Qualcomm, Exynos, and Fold/Flip dual panels
s25fc_is_screen_on() {
    _found_bl=0
    for _bd in /sys/class/backlight/*; do
        [ -d "$_bd" ] || continue
        _mb="$(s25fc_read_int "$_bd/max_brightness" 0)"
        [ "$_mb" -gt 0 ] || continue
        _found_bl=1
        _b="$(s25fc_read_int "$_bd/brightness" 0)"
        [ "$_b" -gt 0 ] && { echo 1; return; }
    done
    [ "$_found_bl" = "1" ] && { echo 0; return; }

    _found_drm=0
    for _dp in /sys/class/drm/*DSI*/dpms; do
        [ -r "$_dp" ] || continue
        _found_drm=1
        _d="$(s25fc_read_str "$_dp" Off)"
        [ "$_d" = "On" ] && { echo 1; return; }
    done
    [ "$_found_drm" = "1" ] && { echo 0; return; }
    echo 1
}

# Unit-safe voltage readout in mV (handles both uV and mV)
s25fc_read_voltage_mv() {
    for _vp in "$BAT/voltage_now" "$BAT/batt_voltage_now" "$BAT/batt_inbat_voltage"; do
        _v="$(s25fc_read_int "$_vp" 0)"
        if [ "$_v" -gt 100000 ]; then
            echo $((_v / 1000)); return
        elif [ "$_v" -gt 1000 ]; then
            echo "$_v"; return
        fi
    done
    echo 0
}

# Unit-safe battery current readout in mA:
# Prefer Samsung's explicit microamp node (batt_current_ua_now/avg, universal across S20-S25);
# fallback to standard current_now/avg with automatic uA vs mA detection.
s25fc_read_current_ma() {
    _ua_path="$1"; _std_path="$2"; _peer_path="$3"
    _ua="$(s25fc_read_int "$_ua_path" "")"
    _std="$(s25fc_read_int "$_std_path" "")"
    if [ -n "$_ua" ]; then
        if [ "$_ua" -ne 0 ] || [ -z "$_std" ] || [ "$_std" -eq 0 ]; then
            echo $((_ua / 1000)); return
        fi
    fi
    [ -n "$_std" ] || { echo 0; return; }
    _peer="$(s25fc_read_int "$_peer_path" 0)"
    _abs_std="$(s25fc_abs "$_std")"
    _abs_peer="$(s25fc_abs "$_peer")"
    if [ "$_abs_std" -ge 25000 ] || [ "$_abs_peer" -ge 25000 ]; then
        echo $((_std / 1000))
    else
        echo "$_std"
    fi
}

# Unit-safe direct charging input current in mA (handles both uA and mA)
s25fc_read_dc_iin_ma() {
    _v="$(s25fc_read_int "$BAT/direct_charging_iin" 0)"
    _av="$(s25fc_abs "$_v")"
    if [ "$_av" -ge 25000 ]; then
        echo $((_v / 1000))
    else
        echo "$_v"
    fi
}

s25fc_upper_ic() {
    printf '%s' "$1" | tr -d '\0 \r\n' | sed 's/-charger$//' | tr 'a-z' 'A-Z'
}

s25fc_detect_main_chg_ic() {
    _ic="$(s25fc_read_str "$BAT/charger_ic_name" "")"
    if [ -n "$_ic" ] && [ "$_ic" != "NONE" ] && [ "$_ic" != "Unknown" ]; then
        s25fc_upper_ic "$_ic"; return
    fi
    for _dt in /proc/device-tree/samsung_mobile_device/sec-direct-charger/charger,main_charger \
               /sys/class/power_supply/sec-direct-charger/of_node/charger,main_charger; do
        if [ -r "$_dt" ]; then
            _ic="$(tr '\0' ' ' < "$_dt" 2>/dev/null)"
            _ic="$(s25fc_upper_ic "$_ic")"
            [ -n "$_ic" ] && { echo "$_ic"; return; }
        fi
    done
    echo ""
}

s25fc_detect_direct_chg_ic() {
    for _dt in /proc/device-tree/samsung_mobile_device/sec-direct-charger/charger,direct_charger \
               /sys/class/power_supply/sec-direct-charger/of_node/charger,direct_charger; do
        if [ -r "$_dt" ]; then
            _ic="$(tr '\0' ' ' < "$_dt" 2>/dev/null)"
            _ic="$(s25fc_upper_ic "$_ic")"
            [ -n "$_ic" ] && { echo "$_ic"; return; }
        fi
    done
    _main_lo="$(s25fc_detect_main_chg_ic | tr 'A-Z' 'a-z')"
    for _ps in /sys/class/power_supply/*-charger; do
        [ -e "$_ps" ] || continue
        _n="${_ps##*/}"
        case "$_n" in
            sec-direct-charger|mfc-charger|*-wpc-charger|*-wireless-charger) continue ;;
        esac
        [ -n "$_main_lo" ] && [ "$_n" = "${_main_lo}-charger" ] && continue
        s25fc_upper_ic "$_n"; return
    done
    echo ""
}

s25fc_cpu_clusters_mhz() {
    _out=""
    _idx=0
    while [ "$_idx" -lt 16 ]; do
        _f="/sys/devices/system/cpu/cpufreq/policy${_idx}/scaling_max_freq"
        if [ -r "$_f" ]; then
            _khz="$(s25fc_read_int "$_f" 0)"
            if [ "$_khz" -gt 0 ]; then
                _mhz=$((_khz / 1000))
                _out="${_out:+$_out/}${_mhz}"
            fi
        fi
        _idx=$((_idx + 1))
    done
    echo "$_out"
}

# Detect if external power (AC/USB/Wireless) is physically plugged in
s25fc_is_plugged() {
    _ct="$(s25fc_read_str "$BAT/chg_type" NONE)"
    if [ -n "$_ct" ] && [ "$_ct" != "NONE" ] && [ "$_ct" != "Unknown" ]; then
        echo 1; return
    fi
    _st="$(s25fc_read_str "$BAT/status" Discharging)"
    [ "$_st" = "Charging" ] && { echo 1; return; }
    [ "$(s25fc_read_int "$BAT/online" 1)" -gt 1 ] 2>/dev/null && { echo 1; return; }
    [ "$(s25fc_read_int /sys/class/power_supply/ac/online 0)" = "1" ] && { echo 1; return; }
    [ "$(s25fc_read_int /sys/class/power_supply/usb/online 0)" = "1" ] && { echo 1; return; }
    [ "$(s25fc_read_int /sys/class/power_supply/wireless/online 0)" = "1" ] && { echo 1; return; }
    echo 0
}

# Read current lrp_test (7th field of batt_temp_test)
s25fc_get_lrp_test() {
    _line="$(s25fc_read_str "$BAT/batt_temp_test" "")"
    _last=""
    for _tok in $_line; do _last="$_tok"; done
    case "$_last" in ''|*[!0-9-]*) echo 0 ;; *) echo "$_last" ;; esac
}

s25fc_thermal_override_on() {
    _cur="$(s25fc_read_str "$S25FC_TH_FLAG" 0)"
    if [ "$_cur" != "1" ]; then
        cmd thermalservice override-status 0 >/dev/null 2>&1
        printf '1\n' > "$S25FC_TH_FLAG" 2>/dev/null
        s25fc_log "ThermalService: override-status 0 (保留真实温度，禁止框架降频)"
    fi
}

s25fc_thermal_override_off() {
    _cur="$(s25fc_read_str "$S25FC_TH_FLAG" 0)"
    if [ "$_cur" = "1" ]; then
        cmd thermalservice reset >/dev/null 2>&1
        printf '0\n' > "$S25FC_TH_FLAG" 2>/dev/null
        s25fc_log "ThermalService: reset (已交还原厂框架温控)"
    fi
}

# Hand EVERYTHING cleanly back to stock Samsung thermal & charging control
s25fc_restore_stock() {
    _reason="${1:-restore}"
    _keep_bypass="${2:-0}"

    # 1. Unlock LRP so SDHMS resumes real skin temp control, and seed real skin temp immediately
    if [ -w "$BAT/batt_temp_test" ] && [ "$(s25fc_get_lrp_test)" != "0" ]; then
        s25fc_write "$BAT/batt_temp_test" "r 0"
    fi
    _skin="$(s25fc_real_skin_temp)"
    [ -w "$BAT/lrp" ] && s25fc_write "$BAT/lrp" "$_skin"

    # 2. Re-enable stock 42C swelling thermal protection
    if [ -w "$BAT/batt_swelling_control" ] && [ "$(s25fc_read_int "$BAT/batt_swelling_control" 0)" != "0" ]; then
        s25fc_write "$BAT/batt_swelling_control" "0"
    fi

    # 3. Restore real LCD state to sec_battery
    _scr="$(s25fc_is_screen_on)"
    [ -w "$BAT/lcd" ] && s25fc_write "$BAT/lcd" "$_scr"

    # 4. Restore ThermalService to stock
    s25fc_thermal_override_off

    # 5. Disable pass_through unless explicitly kept (e.g. bypass active while IC/USB safe)
    if [ "$_keep_bypass" != "1" ] && [ -w "$BAT/pass_through" ]; then
        if [ "$(s25fc_read_int "$BAT/pass_through" 0)" != "0" ]; then
            s25fc_write "$BAT/pass_through" "0"
        fi
    fi

    s25fc_log "RESTORE_STOCK: reason=$_reason skin=$(s25fc_fmt_temp "$_skin")C lcd=$_scr keep_bypass=$_keep_bypass"
}

s25fc_sq() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

s25fc_write_state() {
    s25fc_ensure_dirs
    _tmp="$S25FC_STATE.tmp.$$"
    {
        echo "MODE=$(s25fc_sq "$1")"
        echo "REASON=$(s25fc_sq "$2")"
        echo "MATCHED_APP=''"
        echo "UPDATED=$(s25fc_sq "$(date '+%H:%M:%S')")"
    } > "$_tmp" 2>/dev/null && mv "$_tmp" "$S25FC_STATE" 2>/dev/null
}

# Escape Android app freezer cgroup when started from KSU Manager WebUI/Action
s25fc_escape_freezer() {
    [ -w /sys/fs/cgroup/cgroup.procs ] || return 0
    case "$(sed -n 's/^0:://p' /proc/self/cgroup 2>/dev/null)" in
        /apps/*) ;;
        *) return 0 ;;
    esac
    read -r _mypid _ < /proc/self/stat 2>/dev/null || return 0
    [ -n "$_mypid" ] && echo "$_mypid" > /sys/fs/cgroup/cgroup.procs 2>/dev/null
}

s25fc_pid() {
    [ -f "$S25FC_PID" ] || return 0
    read -r _p < "$S25FC_PID" 2>/dev/null
    case "$_p" in ''|*[!0-9]*) return 0 ;; esac
    if [ -d "/proc/$_p" ] && tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null | grep -qE "s25fc_daemon|s25u_fastcharge/common/daemon\.sh"; then
        echo "$_p"
    fi
}

s25fc_stop() {
    _p="$(s25fc_pid)"
    if [ -n "$_p" ]; then
        kill "$_p" 2>/dev/null
        _i=0
        while [ "$_i" -lt 15 ] && [ -d "/proc/$_p" ]; do
            _i=$((_i + 1))
            /system/bin/toybox sleep 0.2 2>/dev/null || sleep 1
        done
        [ -d "/proc/$_p" ] && kill -9 "$_p" 2>/dev/null
    fi
    rm -f "$S25FC_PID"
}

s25fc_start() {
    s25fc_ensure_dirs
    s25fc_load_config
    s25fc_stop
    if [ "$ENABLED" != "1" ]; then
        s25fc_restore_stock "disabled"
        s25fc_write_state "DISABLED" "模块已暂停（原厂温控接管中）"
        return 0
    fi
    s25fc_escape_freezer
    /system/bin/toybox setsid "$MODDIR/bin/s25fc_daemon" </dev/null >/dev/null 2>&1 &
    _i=0
    while [ "$_i" -lt 15 ] && [ -z "$(s25fc_pid)" ]; do
        _i=$((_i + 1))
        /system/bin/toybox sleep 0.1 2>/dev/null || sleep 1
    done
}

s25fc_restart() {
    s25fc_start
}
