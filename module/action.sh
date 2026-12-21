#!/system/bin/sh
MODDIR=${0%/*}
. "$MODDIR/common/core.sh"
s25fc_load_config

if [ "$ENABLED" = "1" ]; then
    s25fc_set_kv ENABLED 0
    s25fc_stop
    s25fc_restore_stock "action_disable"
    s25fc_write_state "DISABLED" "模块已暂停（原厂温控接管）"
    echo "Galaxy 亮屏快充已暂停，已全部交还原厂温控。"
else
    s25fc_set_kv ENABLED 1
    s25fc_start
    echo "Galaxy 亮屏快充已启动（交还原厂阈值: $(s25fc_fmt_temp "$HANDOVER_TEMP")°C）。"
fi
