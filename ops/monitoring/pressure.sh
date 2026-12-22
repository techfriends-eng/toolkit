# shellcheck shell=bash
# Перегрузка хоста: давление памяти и ввода-вывода (PSI), подкачка, нагрузка на ядро.
# Зачем: 22.12 wsa100 (3,8 ГБ памяти, десяток сессий агентов) работал с нагрузкой 12, давлением памяти 25 % и
# подкачкой, а проверка mem была ok: свободные мегабайты были. Занятость диска тут ни при чём — её меряет disk.
# Подключается из check.sh; нужны note и grade. Ключи: psi_mem, psi_io, swap, load.
#
# Все значения — средние за 5–15 минут (avg300, load15): короткий всплеск не тревога.
# /etc/monitoring.env (порог 0 — уровень выключен):
#   PSI_MEM_WARN, PSI_MEM_CRIT  доля времени, когда ВСЕ задачи ждали память, %, за 5 мин (10 и 30)
#   PSI_IO_WARN, PSI_IO_CRIT    то же для ввода-вывода (50 и 0: пакетные задания законно упираются в диск)
#   SWAP_WARN, SWAP_CRIT        занято подкачки, % (60 и 90); подкачки нет — ключа нет
#   LOAD_WARN, LOAD_CRIT        нагрузка за 15 мин на одно ядро, в десятых: 30 — это 3.0 (30 и 80)
#   PRESSURE_OFF=1              выключить все четыре проверки
# Ядро без PSI (нет /proc/pressure) — ключей psi_* нет.

PRESSURE_PROC=${PRESSURE_PROC:-/proc} # переопределяется только в тестах

# Порог: целое ≥ 0, иначе значение по умолчанию.
pressure_num() { [[ ${1:-} =~ ^[0-9]+$ ]] && echo "$1" || echo "$2"; }

# grade с выключаемыми уровнями: порог 0 — уровня нет.
pressure_grade() { # значение warn crit
  if [ "$3" -gt 0 ] && [ "$1" -ge "$3" ]; then
    echo crit
  elif [ "$2" -gt 0 ] && [ "$1" -ge "$2" ]; then
    echo warn
  else echo ok; fi
}

# Целая часть avg300 строки «full» файла PSI; файла или строки нет — пусто.
pressure_psi_full() {
  [ -r "$1" ] || return 0
  awk '$1 == "full" { for (i = 2; i <= NF; i++) if ($i ~ /^avg300=/) { sub(/^avg300=/, "", $i); printf "%d\n", $i } }' "$1" 2>/dev/null
}

pressure_check() {
  local v w c total free used cpus load per
  [ -z "${PRESSURE_OFF:-}" ] || return 0

  v=$(pressure_psi_full "$PRESSURE_PROC/pressure/memory")
  if [ -n "$v" ]; then
    w=$(pressure_num "${PSI_MEM_WARN:-}" 10)
    c=$(pressure_num "${PSI_MEM_CRIT:-}" 30)
    note psi_mem "$(pressure_grade "$v" "$w" "$c")" "задачи ждали память ${v}% времени за 5 мин" \
      "ps aux --sort=-%mem | head; free -m"
  fi

  v=$(pressure_psi_full "$PRESSURE_PROC/pressure/io")
  if [ -n "$v" ]; then
    w=$(pressure_num "${PSI_IO_WARN:-}" 50)
    c=$(pressure_num "${PSI_IO_CRIT:-}" 0)
    note psi_io "$(pressure_grade "$v" "$w" "$c")" "задачи ждали диск ${v}% времени за 5 мин" \
      "sudo iotop -obn 3 | head -20; free -m"
  fi

  total=$(awk '$1 == "SwapTotal:" { print $2 }' "$PRESSURE_PROC/meminfo" 2>/dev/null)
  free=$(awk '$1 == "SwapFree:" { print $2 }' "$PRESSURE_PROC/meminfo" 2>/dev/null)
  if [[ ${total:-} =~ ^[0-9]+$ && ${free:-} =~ ^[0-9]+$ ]] && [ "$total" -gt 0 ]; then
    used=$(((total - free) * 100 / total))
    w=$(pressure_num "${SWAP_WARN:-}" 60)
    c=$(pressure_num "${SWAP_CRIT:-}" 90)
    note swap "$(pressure_grade "$used" "$w" "$c")" "подкачка занята на ${used}% ($(((total - free) / 1024)) из $((total / 1024)) МБ)" \
      "ps aux --sort=-%mem | head; free -m"
  fi

  # Третье поле loadavg — среднее за 15 минут; в десятых на ядро, чтобы обойтись целыми числами.
  load=$(awk '{ printf "%d\n", $3 * 10 }' "$PRESSURE_PROC/loadavg" 2>/dev/null)
  cpus=$(grep -c '^processor' "$PRESSURE_PROC/cpuinfo" 2>/dev/null)
  if [[ ${load:-} =~ ^[0-9]+$ && ${cpus:-} =~ ^[0-9]+$ ]] && [ "$cpus" -gt 0 ]; then
    per=$((load / cpus))
    w=$(pressure_num "${LOAD_WARN:-}" 30)
    c=$(pressure_num "${LOAD_CRIT:-}" 80)
    note load "$(pressure_grade "$per" "$w" "$c")" "нагрузка за 15 мин $((load / 10)).$((load % 10)) на ${cpus} ядр. ($((per / 10)).$((per % 10)) на ядро)" \
      "uptime; ps aux --sort=-%cpu | head"
  fi
}
