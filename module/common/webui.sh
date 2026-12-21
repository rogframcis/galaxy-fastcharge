#!/system/bin/sh
# Samsung Galaxy FastCharge KSU WebUI backend API (v1.4.0)

MODDIR=${0%/*/*}
. "$MODDIR/common/core.sh"
s25fc_load_config

die() { echo "err: $1"; exit 1; }
unb64() { base64 -d 2>/dev/null; }

parse_active_voters() {
    awk '
        /^(FCC|ICL|IV|CHGEN|DCFV|FV): voter=/ {
            sub(/: voter=/, "=")
            gsub(/ type=[A-Za-z]+/, "")
            out = out (out ? " | " : "") $0
        }
        END { print out }
    ' "$BAT/voter_status" 2>/dev/null
}

notify_daemon() {
    _p="$(s25fc_pid)"
    if [ "$ENABLED" = "1" ]; then
        if [ -n "$_p" ]; then
            kill -USR1 "$_p" 2>/dev/null
        else
            s25fc_start
        fi
    fi
}

valid_pkg() {
    case "$1" in
        ''|*[!a-zA-Z0-9._-]*) return 1 ;;
        *.*) return 0 ;;
        *) return 1 ;;
    esac
}

case "$1" in
  telemetry)
    _pid="$(s25fc_pid)"
    _running=0; [ -n "$_pid" ] && _running=1
    MODE="IDLE"; REASON=""; MATCHED_APP=""; UPDATED=""
    [ -f "$S25FC_STATE" ] && . "$S25FC_STATE"
    [ "$_running" = "0" ] && [ "$ENABLED" = "1" ] && MODE="STOPPED"
    [ "$ENABLED" = "0" ] && MODE="DISABLED"

    _tbat_raw="$(s25fc_real_batt_temp)"
    _tbat="$(s25fc_read_int "$BAT/batt_temp" "$_tbat_raw")"
    _tskin="$(s25fc_real_skin_temp)"
    _tlrp_k="$(s25fc_read_valid_temp "$BAT/lrp")"
    _lrp_test="$(s25fc_get_lrp_test)"
    _tdchg="$(s25fc_read_valid_temp "$BAT/dchg_temp")"
    _tchg="$(s25fc_read_valid_temp "$BAT/chg_temp")"
    _tusb="$(s25fc_read_valid_temp "$BAT/usb_temp")"
    _tap="$(s25fc_read_valid_temp /sys/class/sec/sec-ap-thermistor/temperature)"

    _vmv="$(s25fc_read_voltage_mv)"
    _ima="$(s25fc_read_current_ma "$BAT/batt_current_ua_now" "$BAT/current_now" "$BAT/current_avg")"
    _iavg_ma="$(s25fc_read_current_ma "$BAT/batt_current_ua_avg" "$BAT/current_avg" "$BAT/current_now")"
    _pmw=$(( (_vmv * _ima) / 1000 ))

    _plugged="$(s25fc_is_plugged)"
    _dc_st="$(s25fc_read_int "$BAT/direct_charging_status" 0)"
    _dc_chg="$(s25fc_read_str "$BAT/direct_charging_chg_status" NO_CHARGING)"
    _dc_step="$(s25fc_read_int "$BAT/direct_charging_step" -1)"
    _dc_ratio=0
    _dc_op=0
    _dc_iin_ma=0
    if [ "$_plugged" = "1" ] && { [ "$_dc_st" = "1" ] || [ "$_dc_chg" != "NO_CHARGING" ]; }; then
        _dc_ratio="$(s25fc_read_int "$BAT/direct_charging_ratio" 0)"
        _dc_op="$(s25fc_read_int "$BAT/dc_op_mode" 0)"
        _dc_iin_ma="$(s25fc_read_dc_iin_ma)"
    fi

    _chg_type="$(s25fc_read_str "$BAT/chg_type" NONE)"
    _charging_type="$(s25fc_read_str "$BAT/charging_type" NONE)"
    _hv_chg="$(s25fc_read_int "$BAT/hv_charger_status" 0)"
    _hv_wc="$(s25fc_read_int "$BAT/hv_wc_charger_status" 0)"
    _typec_mode="$(s25fc_read_str /sys/class/typec/port0/power_operation_mode "")"
    _pd_rev="$(s25fc_read_str /sys/class/typec/port0/usb_power_delivery_revision "")"
    _status="$(s25fc_read_str "$BAT/status" Unknown)"
    _soc="$(s25fc_read_int "$BAT/capacity" 0)"
    _siop="$(s25fc_read_int "$BAT/siop_level" 100)"
    _swell="$(s25fc_read_int "$BAT/batt_swelling_control" 0)"
    _has_pt=0; [ -w "$BAT/pass_through" ] && _has_pt=1
    _pt="$(s25fc_read_int "$BAT/pass_through" 0)"
    _full_cap="$(s25fc_read_int "$BAT/batt_full_capacity" 100)"
    _scr="$(s25fc_is_screen_on)"
    _th_ovr="$(s25fc_read_str "$S25FC_TH_FLAG" 0)"
    _sys_siop="$(getprop sys.siop.level 2>/dev/null)"
    _cpu_clusters="$(s25fc_cpu_clusters_mhz)"
    _main_ic="$(s25fc_detect_main_chg_ic)"
    _direct_ic="$(s25fc_detect_direct_chg_ic)"
    _voters="$(parse_active_voters)"
    _model="$(getprop ro.product.model 2>/dev/null)"
    _ver="$(grep '^version=' "$MODDIR/module.prop" 2>/dev/null | cut -d= -f2-)"

    _pss_kb=0
    _cpu_ticks=0
    if [ -n "$_pid" ]; then
        if [ -r "/proc/$_pid/smaps_rollup" ]; then
            _pss_kb=$(awk '/^Pss:/ {print $2; exit}' "/proc/$_pid/smaps_rollup" 2>/dev/null || echo 0)
        elif [ -r "/proc/$_pid/status" ]; then
            _pss_kb=$(awk '/^VmRSS:/ {print $2; exit}' "/proc/$_pid/status" 2>/dev/null || echo 0)
        fi
        if [ -r "/proc/$_pid/stat" ]; then
            _cpu_ticks=$(awk '{print $14 + $15}' "/proc/$_pid/stat" 2>/dev/null || echo 0)
        fi
    fi
    _app_cnt=0
    if [ -f "$S25FC_APPS" ]; then
        _app_cnt=$(grep -cE '^[a-zA-Z0-9._-]+$' "$S25FC_APPS" 2>/dev/null)
        case "$_app_cnt" in ''|*[!0-9]*) _app_cnt=0 ;; esac
    fi

    echo "running=$_running"
    echo "pid=${_pid:-}"
    echo "mode=$MODE"
    echo "reason=$REASON"
    echo "matched_app=$MATCHED_APP"
    echo "updated=$UPDATED"
    echo "enabled=$ENABLED"
    echo "handover_temp=$HANDOVER_TEMP"
    echo "recovery_hyst=$RECOVERY_HYST"
    echo "prevent_sys_throttle=$PREVENT_SYS_THROTTLE"
    echo "bypass_mode=$BYPASS_MODE"
    echo "bypass_min_soc=$BYPASS_MIN_SOC"
    echo "bypass_app_count=$_app_cnt"
    echo "spoof_lcd_off=$SPOOF_LCD_OFF"
    echo "skip_swelling_42c=$SKIP_SWELLING_42C"
    echo "tbat_raw=$_tbat_raw"
    echo "tbat=$_tbat"
    echo "tskin=$_tskin"
    echo "tlrp_k=$_tlrp_k"
    echo "lrp_test=$_lrp_test"
    echo "tdchg=$_tdchg"
    echo "tchg=$_tchg"
    echo "tusb=$_tusb"
    echo "tap=$_tap"
    echo "voltage_mv=$_vmv"
    echo "current_ma=$_ima"
    echo "current_avg_ma=$_iavg_ma"
    echo "power_mw=$_pmw"
    echo "dc_status=$_dc_st"
    echo "dc_chg_status=$_dc_chg"
    echo "dc_step=$_dc_step"
    echo "dc_ratio=$_dc_ratio"
    echo "dc_op_mode=$_dc_op"
    echo "dc_iin_ma=$_dc_iin_ma"
    echo "chg_type=$_chg_type"
    echo "charging_type=$_charging_type"
    echo "hv_charger_status=$_hv_chg"
    echo "hv_wc_status=$_hv_wc"
    echo "typec_mode=$_typec_mode"
    echo "pd_rev=$_pd_rev"
    echo "status=$_status"
    echo "soc=$_soc"
    echo "siop_level=$_siop"
    echo "swelling_ctrl=$_swell"
    echo "pass_through=$_pt"
    echo "has_pass_through=$_has_pt"
    echo "batt_full_capacity=$_full_cap"
    echo "plugged=$_plugged"
    echo "screen_on=$_scr"
    echo "thermal_override=$_th_ovr"
    echo "sys_siop=$_sys_siop"
    echo "cpu_clusters_mhz=$_cpu_clusters"
    echo "main_chg_ic=$_main_ic"
    echo "direct_chg_ic=$_direct_ic"
    echo "voters=$_voters"
    echo "model=$_model"
    echo "version=$_ver"
    echo "daemon_pss_kb=${_pss_kb:-0}"
    echo "daemon_cpu_ticks=${_cpu_ticks:-0}"
    ;;

  get-config)
    echo "ENABLED=$ENABLED"
    echo "HANDOVER_TEMP=$HANDOVER_TEMP"
    echo "RECOVERY_HYST=$RECOVERY_HYST"
    echo "PREVENT_SYS_THROTTLE=$PREVENT_SYS_THROTTLE"
    echo "BYPASS_MODE=$BYPASS_MODE"
    echo "BYPASS_MIN_SOC=$BYPASS_MIN_SOC"
    echo "SPOOF_LCD_OFF=$SPOOF_LCD_OFF"
    echo "SKIP_SWELLING_42C=$SKIP_SWELLING_42C"
    echo "POLL_CHARGING=$POLL_CHARGING"
    ;;

  set-config)
    [ -n "$2" ] || die "missing payload"
    _payload="$(printf '%s' "$2" | unb64)"
    [ -n "$_payload" ] || die "bad base64"
    _old_ifs="$IFS"
    IFS='
'
    for _line in $_payload; do
        _line="$(printf '%s' "$_line" | tr -d '\r')"
        case "$_line" in *=*) ;; *) continue ;; esac
        _k="${_line%%=*}"
        _v="${_line#*=}"
        case "$_k" in
            ENABLED|HANDOVER_TEMP|RECOVERY_HYST|PREVENT_SYS_THROTTLE|BYPASS_MODE|BYPASS_MIN_SOC|SPOOF_LCD_OFF|SKIP_SWELLING_42C|POLL_CHARGING)
                case "$_v" in ''|*[!0-9]*) continue ;; esac
                eval "$_k=\$_v"
                ;;
        esac
    done
    IFS="$_old_ifs"
    s25fc_save_config || die "save failed"
    s25fc_load_config
    if [ "$ENABLED" = "1" ]; then
        notify_daemon
    else
        s25fc_stop
        s25fc_restore_stock "webui_disable"
        s25fc_write_state "DISABLED" "模块已暂停（原厂温控接管）"
    fi
    echo "ok"
    ;;

  set-bypass-mode)
    _mode=$(s25fc_clamp_int "${2:-0}" 0 2 0)
    s25fc_set_kv BYPASS_MODE "$_mode" || die "save failed"
    if [ "$_mode" = "0" ]; then
        s25fc_write "$BAT/pass_through" "0"
    elif [ "$_mode" = "1" ] && [ "$(s25fc_is_plugged)" = "1" ] && [ "$(s25fc_read_int "$BAT/capacity" 0)" -ge "$BYPASS_MIN_SOC" ]; then
        s25fc_write "$BAT/pass_through" "1"
    fi
    notify_daemon
    s25fc_log "WEBUI_BYPASS_MODE: mode=$_mode"
    echo "ok"
    ;;

  set-bypass-soc)
    _soc_lim=$(s25fc_clamp_int "${2:-20}" 15 80 20)
    s25fc_set_kv BYPASS_MIN_SOC "$_soc_lim" || die "save failed"
    notify_daemon
    s25fc_log "WEBUI_BYPASS_SOC: min_soc=$_soc_lim%"
    echo "ok"
    ;;

  get-bypass-apps)
    if [ -f "$S25FC_APPS" ]; then
        grep -E '^[a-zA-Z0-9._-]+$' "$S25FC_APPS" 2>/dev/null | sort -u
    fi
    ;;

  add-bypass-app)
    _pkg="$(printf '%s' "$2" | tr -d ' \r\n\t')"
    valid_pkg "$_pkg" || die "包名格式无效"
    s25fc_ensure_dirs
    touch "$S25FC_APPS" 2>/dev/null
    chmod 600 "$S25FC_APPS" 2>/dev/null
    if ! grep -qxF "$_pkg" "$S25FC_APPS" 2>/dev/null; then
        printf '%s\n' "$_pkg" >> "$S25FC_APPS" || die "写入失败"
    fi
    notify_daemon
    s25fc_log "BYPASS_APP_ADD: $_pkg"
    echo "ok"
    ;;

  del-bypass-app)
    _pkg="$(printf '%s' "$2" | tr -d ' \r\n\t')"
    valid_pkg "$_pkg" || die "包名格式无效"
    if [ -f "$S25FC_APPS" ]; then
        grep -vxF "$_pkg" "$S25FC_APPS" > "$S25FC_APPS.tmp.$$" 2>/dev/null || true
        mv "$S25FC_APPS.tmp.$$" "$S25FC_APPS" 2>/dev/null
        chmod 600 "$S25FC_APPS" 2>/dev/null
    fi
    notify_daemon
    s25fc_log "BYPASS_APP_DEL: $_pkg"
    echo "ok"
    ;;

  list-apps)
    pm list packages -3 2>/dev/null | sed 's/^package://' | sort
    ;;

  toggle)
    if [ "$ENABLED" = "1" ]; then
        s25fc_set_kv ENABLED 0
        s25fc_stop
        s25fc_restore_stock "webui_toggle_off"
        s25fc_write_state "DISABLED" "模块已暂停（原厂温控接管）"
    else
        s25fc_set_kv ENABLED 1
        s25fc_start
    fi
    echo "ok"
    ;;

  preset)
    case "$2" in
        balanced)
            HANDOVER_TEMP=420; RECOVERY_HYST=20; PREVENT_SYS_THROTTLE=1; SKIP_SWELLING_42C=0; SPOOF_LCD_OFF=1
            ;;
        full)
            HANDOVER_TEMP=450; RECOVERY_HYST=20; PREVENT_SYS_THROTTLE=1; SKIP_SWELLING_42C=1; SPOOF_LCD_OFF=1
            ;;
        extreme)
            HANDOVER_TEMP=460; RECOVERY_HYST=25; PREVENT_SYS_THROTTLE=1; SKIP_SWELLING_42C=1; SPOOF_LCD_OFF=1
            ;;
        *) die "unknown preset" ;;
    esac
    s25fc_save_config || die "save failed"
    notify_daemon
    s25fc_log "WEBUI_PRESET: $2 (handover=$(s25fc_fmt_temp "$HANDOVER_TEMP")C)"
    echo "ok"
    ;;

  restore-now)
    s25fc_set_kv ENABLED 0
    s25fc_set_kv BYPASS_MODE 0
    s25fc_stop
    s25fc_restore_stock "webui_emergency_restore"
    s25fc_write_state "DISABLED" "已手动交还原厂温控"
    echo "ok"
    ;;

  restart)
    s25fc_restart
    echo "ok"
    ;;

  voters)
    cat "$BAT/voter_status" 2>/dev/null || echo "(无法读取 voter_status)"
    ;;

  logs)
    if [ -f "$S25FC_LOG" ]; then
        tail -n 60 "$S25FC_LOG"
    else
        echo "(暂无运行日志)"
    fi
    ;;

  clear-logs)
    : > "$S25FC_LOG" 2>/dev/null
    s25fc_log "日志已清空"
    echo "ok"
    ;;

  *)
    die "unknown verb: ${1:-}"
    ;;
esac
