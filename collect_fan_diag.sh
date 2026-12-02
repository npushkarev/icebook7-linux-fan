#!/usr/bin/env bash
# Диагностика управления вентилятором: MCD iceBook 7 / Kali.
# ТОЛЬКО ЧТЕНИЕ: в EC, BIOS и ACPI ничего не пишется.
# Займёт около 2,5 минуты. Из них 60 секунд процессор будет под полной нагрузкой,
# чтобы зафиксировать, какие регистры EC меняются вместе с температурой и вентилятором.
# Запуск: sudo bash collect_fan_diag.sh
set -u
shopt -s nullglob
[ "$(id -u)" -eq 0 ] || { echo "Нужен root: sudo bash $0"; exit 1; }

TS=$(date +%Y%m%d_%H%M%S)
OUT=/tmp/fan_diag_$TS
mkdir -p "$OUT/acpi"
cd "$OUT" || exit 1
log() { echo "[*] $*"; }
pids=()
trap 'kill "${pids[@]}" 2>/dev/null' EXIT INT TERM

# ---------- пакеты ----------
missing=()
command -v iasl    >/dev/null || missing+=(acpica-tools)
command -v sensors >/dev/null || missing+=(lm-sensors)
command -v python3 >/dev/null || missing+=(python3)
if [ ${#missing[@]} -gt 0 ]; then
  log "Устанавливаю: ${missing[*]}"
  apt-get install -y "${missing[@]}" >apt.log 2>&1 || log "apt не смог, продолжаю без них (см. apt.log)"
fi

# ---------- система (без серийных номеров) ----------
log "Система"
{
  uname -a; echo; cat /etc/os-release; echo
  for f in sys_vendor product_name product_version product_family product_sku \
           board_vendor board_name board_version bios_vendor bios_version bios_date \
           bios_release ec_firmware_release chassis_type; do
    printf '%-20s %s\n' "$f" "$(cat /sys/class/dmi/id/$f 2>/dev/null)"
  done
  echo
  echo "lockdown: $(cat /sys/kernel/security/lockdown 2>/dev/null)"
  command -v mokutil >/dev/null && mokutil --sb-state 2>&1
} > system.txt

# ---------- ACPI ----------
log "ACPI-таблицы"
cp /sys/firmware/acpi/tables/DSDT acpi/dsdt.dat
for t in /sys/firmware/acpi/tables/SSDT*; do
  cp "$t" "acpi/$(basename "$t" | tr 'A-Z' 'a-z').dat"
done
ls -la /sys/firmware/acpi/tables/ > acpi/tables_list.txt
if command -v iasl >/dev/null; then
  ( cd acpi && for f in *.dat; do iasl -d "$f" >/dev/null 2>&1; done )
fi
grep -nE 'FAN|RPM|PWM|DUTY|TACH|FSPD|FTGT|_FST|_FSL|_FPS|_FIF|PNP0C0B|INOU|EmbeddedControl' \
  acpi/*.dsl > acpi_fan_grep.txt 2>/dev/null

cat > parse_ec.py <<'PYEOF'
# Карта полей EC из DSDT/SSDT: имя поля -> адрес байта в EC.
import re, sys, glob, os
def num(s):
    s = s.strip()
    if s in ('Zero', 'One'):
        return 0 if s == 'Zero' else 1
    return int(s, 0)
def seg(s):
    return s.split('.')[-1].lstrip('\\^')
files = sorted(glob.glob(os.path.join(sys.argv[1], '*.dsl')))
texts = {f: open(f, errors='replace').read() for f in files}
regions = {}
for f, t in texts.items():
    for m in re.finditer(r'OperationRegion\s*\(\s*([\\^A-Z0-9_.]+)\s*,\s*EmbeddedControl\s*,\s*([^,]+?)\s*,\s*([^)]+?)\s*\)', t):
        try:
            regions[seg(m.group(1))] = num(m.group(2))
        except ValueError:
            regions[seg(m.group(1))] = 0
rows = []
for f, t in texts.items():
    for m in re.finditer(r'\bField\s*\(\s*([\\^A-Z0-9_.]+)\s*,[^)]*\)\s*\{', t):
        reg = seg(m.group(1))
        if reg not in regions:
            continue
        i = j = m.end(); depth = 1
        while depth and j < len(t):
            depth += {'{': 1, '}': -1}.get(t[j], 0); j += 1
        bit = 0
        for line in t[i:j - 1].split('\n'):
            line = re.sub(r'//.*', '', line).strip().rstrip(',').strip()
            if not line or line.startswith('AccessAs'):
                continue
            mo = re.match(r'Offset\s*\(\s*(0x[0-9A-Fa-f]+|\d+)\s*\)', line)
            if mo:
                bit = int(mo.group(1), 0) * 8; continue
            mf = re.match(r'([A-Z0-9_]{0,4})\s*,\s*(\d+)$', line)
            if mf:
                name, size = mf.group(1), int(mf.group(2))
                if name:
                    rows.append((regions[reg] + bit // 8, bit % 8, size, name, reg, os.path.basename(f)))
                bit += size
print('# addr.bit  bits  name  region  file')
for a, b, s, n, r, f in sorted(set(rows)):
    print('0x%03X.%d  %3d  %-4s  %s  %s' % (a, b, s, n, r, f))
print('# EC regions:', regions)
PYEOF
command -v python3 >/dev/null && python3 parse_ec.py acpi > ec_fields.txt 2>ec_fields.err

# ---------- устройства ----------
log "WMI / ACPI-устройства / термозоны / hwmon"
for d in /sys/bus/acpi/devices/*; do
  printf '%s %s %s\n' "$(basename "$d")" "$(cat "$d/hid" 2>/dev/null)" "$(cat "$d/status" 2>/dev/null)"
done > acpi_devices.txt

for d in /sys/bus/wmi/devices/*; do
  drv=none; [ -L "$d/driver" ] && drv=$(basename "$(readlink "$d/driver")")
  echo "$(basename "$d") driver=$drv object_id=$(cat "$d/object_id" 2>/dev/null) setable=$(cat "$d/setable" 2>/dev/null)"
  [ -r "$d/bmof" ] && cp "$d/bmof" "wmi_bmof_$(basename "$d").bin"
done > wmi.txt

{
  for z in /sys/class/thermal/thermal_zone*; do
    echo "$(basename "$z") type=$(cat "$z/type") temp=$(cat "$z/temp" 2>/dev/null) policy=$(cat "$z/policy" 2>/dev/null)"
    for tp in "$z"/trip_point_*_temp; do
      echo "    $(basename "$tp")=$(cat "$tp" 2>/dev/null) $(cat "${tp%_temp}_type" 2>/dev/null)"
    done
  done
  for c in /sys/class/thermal/cooling_device*; do
    echo "$(basename "$c") type=$(cat "$c/type") cur=$(cat "$c/cur_state" 2>/dev/null) max=$(cat "$c/max_state" 2>/dev/null) dev=$(basename "$(readlink -f "$c/device" 2>/dev/null)")"
  done
} > thermal.txt

for h in /sys/class/hwmon/hwmon*; do
  echo "== $(basename "$h"): $(cat "$h/name" 2>/dev/null)"
  for f in "$h"/*; do
    [ -f "$f" ] && [ -r "$f" ] && [ "$(basename "$f")" != uevent ] && echo "  $(basename "$f") = $(head -c 200 "$f" 2>/dev/null)"
  done
done > hwmon.txt
command -v sensors >/dev/null && sensors > sensors.txt 2>&1

C=/sys/devices/system/cpu/cpu0/cpufreq
{
  echo "platform_profile: $(cat /sys/firmware/acpi/platform_profile 2>/dev/null)"
  echo "platform_profile_choices: $(cat /sys/firmware/acpi/platform_profile_choices 2>/dev/null)"
  for p in /sys/class/platform-profile/*; do
    echo "$(basename "$p"): name=$(cat "$p/name" 2>/dev/null) profile=$(cat "$p/profile" 2>/dev/null) choices=$(cat "$p/choices" 2>/dev/null)"
  done
  echo "cpufreq driver: $(cat $C/scaling_driver 2>/dev/null)  governor: $(cat $C/scaling_governor 2>/dev/null)"
  echo "amd_pstate: $(cat /sys/devices/system/cpu/amd_pstate/status 2>/dev/null)"
  echo "EPP: $(cat $C/energy_performance_preference 2>/dev/null)  [$(cat $C/energy_performance_available_preferences 2>/dev/null)]"
  echo "boost global: $(cat /sys/devices/system/cpu/cpufreq/boost 2>/dev/null)  policy0: $(cat $C/boost 2>/dev/null)"
  command -v powerprofilesctl >/dev/null && powerprofilesctl 2>&1
} > power.txt

{
  lsmod | grep -Ei 'ec_sys|wmi|pmf|uniwill|qc71|tuxedo|clevo|k10temp|it87|nct|fan|thermal|amd_pmc|platform_profile'
  echo
  for m in uniwill_laptop ec_sys amd_pmf qc71_laptop; do echo "== $m: $(modinfo -F filename "$m" 2>&1)"; done
} > modules.txt
dmesg 2>/dev/null | grep -iE 'ACPI.*(EC|fan|thermal)|wmi|pmf|uniwill|fan|thermal' | tail -300 > dmesg_fan.txt

# ---------- EC: снимки и лог под нагрузкой (только чтение) ----------
log "EC: загружаю ec_sys в режиме только для чтения"
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
lsmod | grep -q '^ec_sys' || modprobe ec_sys 2>ec_sys.err
cat /sys/module/ec_sys/parameters/write_support > ec_sys_write_support.txt 2>/dev/null
EC=/sys/kernel/debug/ec/ec0/io
TEMP=""
for h in /sys/class/hwmon/hwmon*; do [ "$(cat "$h/name" 2>/dev/null)" = k10temp ] && TEMP=$h/temp1_input; done
sample() {
  printf '%s %s %s %s\n' "$(date +%s)" "$1" "$(cat "$TEMP" 2>/dev/null || echo -1)" \
    "$(od -An -tx1 -v "$EC" | tr -s ' \n' ' ')"
}
if [ -r "$EC" ]; then
  od -Ax -tx1 -v "$EC" > ec_dump_start.txt
  log "Лог EC: 20 с покоя, 60 с нагрузки на все ядра, 60 с остывания. Ноутбук не трогай."
  : > ec_timeseries.txt
  for i in $(seq 10); do sample idle >> ec_timeseries.txt; sleep 2; done
  for i in $(seq "$(nproc)"); do timeout 60 sh -c 'while :; do :; done' & pids+=($!); done
  for i in $(seq 30); do sample load >> ec_timeseries.txt; sleep 2; done
  wait "${pids[@]}" 2>/dev/null; pids=()
  for i in $(seq 30); do sample cool >> ec_timeseries.txt; sleep 2; done
  od -Ax -tx1 -v "$EC" > ec_dump_end.txt
else
  log "EC через debugfs недоступен (см. ec_sys.err и lockdown в system.txt)"
fi

# ---------- итог ----------
{
  echo "========== КРАТКИЙ ИТОГ =========="
  grep -E 'product_name|board_name|bios_version|ec_firmware' system.txt
  grep lockdown system.txt
  echo "--- профили питания / платформы:"; head -6 power.txt
  echo "--- ACPI-вентилятор PNP0C0B:"; grep -i PNP0C0B acpi_devices.txt || echo "  нет"
  echo "--- Uniwill INOU0000:"; grep -i INOU acpi_devices.txt || echo "  нет"
  echo "--- устройства охлаждения:"; grep cooling_device thermal.txt || echo "  нет"
  echo "--- fan/pwm в hwmon:"; grep -E '^  (fan|pwm)[0-9]' hwmon.txt || echo "  нет"
  echo "--- поля EC с «вентиляторными» именами:"
  grep -E 'FAN|FN[0-9]|RPM|PWM|DUT|TAC|SPD|FSP|FTG|FSL' ec_fields.txt || echo "  не найдено (см. ec_fields.txt)"
  echo "--- всего именованных полей EC: $(grep -c '^0x' ec_fields.txt 2>/dev/null)"
  echo "--- WMI GUID:"; cut -d' ' -f1-2 wmi.txt
  echo "--- снимков EC в логе: $(wc -l < ec_timeseries.txt 2>/dev/null || echo 0)"
} > SUMMARY.txt
cat SUMMARY.txt

cd /tmp && tar czf "fan_diag_$TS.tar.gz" "fan_diag_$TS"
DEST=/tmp/fan_diag_$TS.tar.gz
if [ -n "${SUDO_USER:-}" ]; then
  H=$(getent passwd "$SUDO_USER" | cut -d: -f6)
  cp "$DEST" "$H/" && chown "$SUDO_USER": "$H/fan_diag_$TS.tar.gz" && DEST=$H/fan_diag_$TS.tar.gz
fi
echo
log "Готово. Архив: $DEST"
