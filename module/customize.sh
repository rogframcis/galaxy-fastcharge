#!/system/bin/sh
SKIPUNZIP=0

ui_print "========================================"
ui_print "  Galaxy 亮屏快充 & 真实温控接管 (v1.4.0)"
ui_print "========================================"

MODEL="$(getprop ro.product.model 2>/dev/null)"
DEVICE="$(getprop ro.product.device 2>/dev/null)"
ui_print "- 设备: ${MODEL:-unknown} (${DEVICE:-unknown})"

if [ ! -d /sys/class/power_supply/battery ] || [ ! -f /sys/class/power_supply/battery/siop_level ]; then
    ui_print "! 警告: 未检测到三星 sec_battery 节点，模块可能不适用此设备"
else
    ui_print "- 已检测到三星 sec_battery 充电接口"
    if [ -r "$MODPATH/common/core.sh" ]; then
        . "$MODPATH/common/core.sh"
        _mic="$(s25fc_detect_main_chg_ic)"
        _dic="$(s25fc_detect_direct_chg_ic)"
        [ -n "$_mic" ] && ui_print "- 主充 IC: $_mic"
        [ -n "$_dic" ] && ui_print "- 直充 IC: $_dic"
        if [ -r /sys/class/power_supply/battery/batt_current_ua_now ]; then
            ui_print "- 电流遥测: 自动高精度微安通道 (batt_current_ua_now)"
        else
            ui_print "- 电流遥测: 自动量程适配 (mA/µA)"
        fi
    fi
fi

DATA_DIR="/data/adb/s25u_fastcharge"
mkdir -p "$DATA_DIR" 2>/dev/null
chmod 700 "$DATA_DIR" 2>/dev/null

if [ ! -f "$DATA_DIR/config" ]; then
    cp "$MODPATH/common/config.default" "$DATA_DIR/config"
    chmod 600 "$DATA_DIR/config"
    ui_print "- 已初始化默认配置: $DATA_DIR/config"
else
    ui_print "- 已保留现有用户配置: $DATA_DIR/config"
fi

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/common/core.sh" 0 0 0755
set_perm "$MODPATH/common/webui.sh" 0 0 0755
set_perm "$MODPATH/bin/s25fc_daemon" 0 0 0755

ui_print "- 安装完成！可在 KernelSU 管理器打开本模块 WebUI 进行实时监控与调参。"
