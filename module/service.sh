#!/system/bin/sh
MODDIR=${0%/*}

# Wait until Android boot completes so SDHMS and ThermalService are up
i=0
while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ] && [ "$i" -lt 120 ]; do
    sleep 1
    i=$((i + 1))
done
sleep 3

. "$MODDIR/common/core.sh"
s25fc_start
