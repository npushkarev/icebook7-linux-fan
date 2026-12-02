#!/usr/bin/env bash
# Обороты вентиляторов MCD iceBook 7 из EC. Только чтение.
# Адреса найдены по 48 снимкам EC: 0x76-0x77 и 0x78-0x79, 16 бит, старший байт первым.
#   sudo bash fan_rpm.sh          обновлять каждые 2 с (Ctrl+C — выход)
#   sudo bash fan_rpm.sh once     один замер
set -u
[ "$(id -u)" -eq 0 ] || { echo "Нужен root: sudo bash $0 $*"; exit 1; }
EC=/sys/kernel/debug/ec/ec0/io
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
[ -r "$EC" ] || modprobe ec_sys 2>/dev/null
[ -r "$EC" ] || { echo "Нет доступа к $EC (не загрузился ec_sys?)"; exit 1; }
TCTL=""
for h in /sys/class/hwmon/hwmon*; do
  [ "$(cat "$h/name" 2>/dev/null)" = k10temp ] && TCTL=$h/temp1_input
done

show() {
  local B
  read -ra B <<< "$(od -An -v -tu1 "$EC" | tr '\n' ' ')"
  [ ${#B[@]} -ge 256 ] || { echo "EC вернул ${#B[@]} байт вместо 256"; return 1; }
  printf '%s  Tctl %3s°C  CPU(EC) %3s°C  вент.1 %4d об/мин  вент.2 %4d об/мин\n' \
    "$(date +%T)" "$(( $(cat "$TCTL" 2>/dev/null || echo 0) / 1000 ))" "${B[0x72]}" \
    "$(( B[0x76] * 256 + B[0x77] ))" "$(( B[0x78] * 256 + B[0x79] ))"
}

case "${1:-}" in
  once) show ;;
  *) while show; do sleep 2; done ;;
esac
