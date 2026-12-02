#!/usr/bin/env bash
# Проверка гипотезы: поля FNS1 (EC 0x4B) и FNS2 (EC 0x4F) из DSDT задают скорость вентиляторов.
# ВНИМАНИЕ: скрипт ПИШЕТ в EC. Он ставит одно значение на 10 секунд, следит за оборотами
# и температурой и всегда возвращает исходное значение, в том числе при Ctrl+C и ошибке.
#   sudo bash fan_probe_fns.sh 1 [значение]    проверить FNS1 (по умолчанию значение 100)
#   sudo bash fan_probe_fns.sh 2 [значение]    проверить FNS2
# Перед запуском дайте ноутбуку остыть, чтобы вентилятор крутился ровно.
set -u
usage() { sed -n '2,7p' "$0"; exit 2; }
[ "$(id -u)" -eq 0 ] || { echo "Нужен root: sudo bash $0 $*"; exit 1; }
case "${1:-}" in
  1) REG=$((0x4B)); NAME=FNS1 ;;
  2) REG=$((0x4F)); NAME=FNS2 ;;
  *) usage ;;
esac
VAL=${2:-100}
{ [[ $VAL =~ ^[0-9]+$ ]] && [ "$VAL" -le 255 ]; } || { echo "Значение должно быть от 0 до 255"; exit 2; }
HOLD=10      # секунд удержания
TMAX=85      # аварийный возврат при такой Tctl
EC=/sys/kernel/debug/ec/ec0/io
LOG="/tmp/fan_probe_${NAME}_${VAL}_$(date +%H%M%S).log"
exec > >(tee "$LOG") 2>&1

ld=$(cat /sys/kernel/security/lockdown 2>/dev/null || true)
if [[ $ld =~ \[(integrity|confidentiality)\] ]]; then
  echo "Ядро в режиме lockdown ($ld), обычно из-за Secure Boot."
  echo "В этом режиме запись в EC через ec_sys запрещена. Для теста отключите Secure Boot в BIOS."
  exit 1
fi

mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
RELOAD_RO=0
if [ "$(cat /sys/module/ec_sys/parameters/write_support 2>/dev/null)" != Y ]; then
  modprobe -r ec_sys 2>/dev/null
  modprobe ec_sys write_support=1 || { echo "Не удалось загрузить ec_sys с write_support=1"; exit 1; }
  RELOAD_RO=1
fi
[ -w "$EC" ] || { echo "Нет доступа на запись к $EC"; exit 1; }

TCTL=""
for h in /sys/class/hwmon/hwmon*; do
  [ "$(cat "$h/name" 2>/dev/null)" = k10temp ] && TCTL=$h/temp1_input
done
[ -n "$TCTL" ] || { echo "Не найден датчик k10temp"; exit 1; }

snap() { read -ra B <<< "$(od -An -v -tu1 "$EC" | tr '\n' ' ')"; }
tctl() { echo $(( $(cat "$TCTL") / 1000 )); }
rpm1() { echo $(( B[0x76] * 256 + B[0x77] )); }
rpm2() { echo $(( B[0x78] * 256 + B[0x79] )); }
wr()   { printf "\\x$(printf %02x "$1")" | dd of="$EC" bs=1 seek="$REG" count=1 conv=notrunc status=none; }
line() {
  snap
  printf '%-6s %2ss  Tctl %3s°C  вент.1 %4d  вент.2 %4d  %s=%d\n' \
    "$1" "$2" "$(tctl)" "$(rpm1)" "$(rpm2)" "$NAME" "${B[REG]}"
}

snap
ORIG=${B[REG]}
echo "$NAME (EC 0x$(printf %02X $REG)) сейчас = $ORIG. Запишу $VAL на $HOLD с. Лог: $LOG"
[ "$ORIG" -eq 0 ] || echo "Внимание: ожидалось 0, сейчас $ORIG. Именно оно и будет восстановлено."
[ "$(tctl)" -lt 75 ] || { echo "Процессор горячий ($(tctl)°C). Дайте остыть и запустите снова."; exit 1; }

RESTORED=0
restore() {
  [ $RESTORED -eq 1 ] && return
  wr "$ORIG"; sleep 0.3; snap
  if [ "${B[REG]}" -eq "$ORIG" ]; then
    echo ">>> $NAME возвращён к $ORIG"
  else
    echo ">>> ВНИМАНИЕ: $NAME = ${B[REG]}, а должно быть $ORIG. Выключите ноутбук и включите снова."
  fi
  RESTORED=1
}
cleanup() {
  restore
  if [ $RELOAD_RO -eq 1 ]; then modprobe -r ec_sys 2>/dev/null && modprobe ec_sys 2>/dev/null; fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

echo "--- исходное состояние"
s1=0; s2=0
for i in 1 2 3 4; do line base "$i"; s1=$((s1 + $(rpm1))); s2=$((s2 + $(rpm2))); sleep 1; done
b1=$((s1 / 4)); b2=$((s2 / 4))

echo "--- пишу $NAME = $VAL"
wr "$VAL" || { echo "Запись не удалась"; exit 1; }
w1=0; w2=0; n=0; low=0; STOP=""
for i in $(seq $HOLD); do
  sleep 1; line write "$i"
  t=$(tctl); r1=$(rpm1); r2=$(rpm2)
  if [ "$t" -ge $TMAX ]; then STOP="Tctl $t°C"; break; fi
  if [ "$r1" -lt 300 ] && [ "$r2" -lt 300 ]; then low=$((low + 1)); else low=0; fi
  if [ $low -ge 3 ]; then STOP="вентиляторы почти остановились"; break; fi
  if [ "$i" -gt $((HOLD / 2)) ]; then w1=$((w1 + r1)); w2=$((w2 + r2)); n=$((n + 1)); fi
done
HELD=${B[REG]}
restore
[ -n "$STOP" ] && echo ">>> Досрочный возврат: $STOP"

echo "--- после возврата"
for i in 1 2 3 4 5 6; do sleep 1; line after "$i"; done

echo
echo "=== Итог: $NAME = $VAL ==="
echo "До записи:      вент.1 ≈ $b1, вент.2 ≈ $b2 об/мин"
if [ $n -gt 0 ]; then
  a1=$((w1 / n)); a2=$((w2 / n)); d1=$((a1 - b1)); d2=$((a2 - b2))
  echo "Во время записи: вент.1 ≈ $a1, вент.2 ≈ $a2 об/мин (вторая половина удержания)"
  if [ ${d1#-} -gt 400 ] || [ ${d2#-} -gt 400 ]; then
    echo "РЕАКЦИЯ ЕСТЬ: $NAME влияет на вентилятор."
  else
    echo "Заметной реакции нет."
  fi
fi
[ -n "$STOP" ] && echo "РЕАКЦИЯ ЕСТЬ (резкая): $STOP."
if [ "$HELD" -eq "$VAL" ]; then
  echo "EC держал записанное значение до конца удержания."
else
  echo "EC сам перезаписал $NAME на $HELD."
fi
echo "Лог: $LOG"
