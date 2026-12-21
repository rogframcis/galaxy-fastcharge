#!/system/bin/sh
MODDIR=${0%/*}
if [ -f "$MODDIR/common/core.sh" ]; then
    . "$MODDIR/common/core.sh"
    s25fc_stop
    s25fc_restore_stock "uninstall"
fi
rm -rf /data/adb/s25u_fastcharge
