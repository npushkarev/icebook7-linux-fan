#!/usr/bin/env bash
# Тихий режим без записи в EC: процессор греется меньше, и штатный EC сам
# снижает обороты вентилятора. Отключает турбобуст, ставит EPP=power и,
# если прошивка предлагает, тихий platform_profile. Действует до перезагрузки.
#   sudo bash fan_quiet.sh on      включить (исходные значения запоминаются)
#   sudo bash fan_quiet.sh off     вернуть исходные
#   bash fan_quiet.sh status       показать текущие значения и температуру
set -u
shopt -s nullglob
STATE=/var/lib/fan_quiet.state
CPU=/sys/devices/system/cpu
PP=/sys/firmware/acpi/platform_profile

need_root() { [ "$(id -u)" -eq 0 ] || { echo "Нужен root: sudo bash $0 $1"; exit 1; }; }

targets() {   # строки "путь значение"
  [ -f $CPU/cpufreq/boost ] && echo "$CPU/cpufreq/boost 0"
  for p in $CPU/cpufreq/policy*; do
    [ -f "$p/boost" ] && echo "$p/boost 0"
    [ -f "$p/energy_performance_preference" ] && echo "$p/energy_performance_preference power"
  done
  if [ -f ${PP}_choices ]; then
    for want in quiet low-power cool; do
      grep -qw -- "$want" ${PP}_choices && { echo "$PP $want"; break; }
    done
  fi
}

show() {
  echo "platform_profile: $(cat $PP 2>/dev/null || echo нет)  [$(cat ${PP}_choices 2>/dev/null)]"
  echo "boost: $(cat $CPU/cpufreq/boost 2>/dev/null || cat $CPU/cpufreq/policy0/boost 2>/dev/null || echo нет)"
  echo "EPP: $(cat $CPU/cpufreq/policy0/energy_performance_preference 2>/dev/null || echo нет)"
  echo "макс. частота сейчас: $(cat $CPU/cpufreq/policy0/scaling_max_freq 2>/dev/null) кГц"
  for h in /sys/class/hwmon/hwmon*; do
    [ "$(cat "$h/name" 2>/dev/null)" = k10temp ] && echo "Tctl: $(( $(cat "$h/temp1_input") / 1000 )) °C"
  done
  [ -f $STATE ] && echo "(тихий режим включён)"
  return 0
}

case "${1:-status}" in
  on)
    need_root on
    [ -f $STATE ] || targets | while read -r path _; do echo "$path $(cat "$path")"; done > $STATE
    targets | while read -r path val; do
      if echo "$val" > "$path" 2>/dev/null; then echo "ok    $path = $val"
      else echo "skip  $path (не принимает $val)"; fi
    done
    show ;;
  off)
    need_root off
    [ -f $STATE ] || { echo "Тихий режим не включён, возвращать нечего"; exit 0; }
    while read -r path val; do
      if echo "$val" > "$path" 2>/dev/null; then echo "ok    $path = $val"; else echo "skip  $path"; fi
    done < $STATE
    rm -f $STATE
    show ;;
  status) show ;;
  *) echo "Использование: sudo bash $0 on|off|status"; exit 1 ;;
esac
