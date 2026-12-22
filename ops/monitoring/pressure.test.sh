#!/usr/bin/env bash
# A && ok || bad безопасно: ok и bad не падают.
# shellcheck disable=SC2015,SC1091,SC2329,SC2034  # note зовёт модуль; VAL — как в check.sh
# Тесты проверки перегрузки (pressure.sh) на подставном /proc. Запуск: bash ops/monitoring/pressure.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/pressure.sh"

fails=0
ok() { echo "ok   $1"; }
bad() {
  echo "FAIL $1 — получено: $2"
  fails=$((fails + 1))
}
declare -A SEV VAL HINT
note() {
  SEV[$1]=$2
  VAL[$1]=$3
  HINT[$1]=${4:-}
}
reset() {
  SEV=()
  VAL=()
  HINT=()
}
is() { [ "${SEV[$2]:-нет}" = "$3" ] && ok "$1" || bad "$1" "${SEV[$2]:-нет} (${VAL[$2]:-})"; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
PRESSURE_PROC=$tmp
mkdir "$tmp/pressure"
proc() { # mem_full io_full swap_total_kb swap_free_kb load15 cpus
  printf 'some avg10=40.00 avg60=38.00 avg300=36.00 total=1\nfull avg10=99.00 avg60=50.00 avg300=%s total=1\n' "$1" >"$tmp/pressure/memory"
  printf 'some avg10=99.00 avg60=99.00 avg300=99.00 total=1\nfull avg10=1.00 avg60=1.00 avg300=%s total=1\n' "$2" >"$tmp/pressure/io"
  printf 'MemTotal: 3900000 kB\nSwapTotal: %s kB\nSwapFree: %s kB\n' "$3" "$4" >"$tmp/meminfo"
  printf '1.00 2.00 %s 3/400 12345\n' "$5" >"$tmp/loadavg"
  : >"$tmp/cpuinfo"
  for _ in $(seq "$6"); do printf 'processor\t: 0\n' >>"$tmp/cpuinfo"; done
}

# Спокойный хост.
proc 0.50 3.20 2097152 2097152 0.40 2
reset
pressure_check
is "норма: память" psi_mem ok
is "норма: диск" psi_io ok
is "норма: подкачка" swap ok
is "норма: нагрузка" load ok

# wsa100 22.12: память full 25 %, диск full 77 %, подкачка 547 из 2048 МБ, нагрузка 12 на 2 ядра.
proc 25.40 77.10 2097152 1537024 12.30 2
reset
pressure_check
is "перегрузка: память 25 % — warn" psi_mem warn
[[ ${VAL[psi_mem]} == *"25%"* ]] && ok "берётся avg300 строки full, а не avg10 и не some" || bad "avg300 full" "${VAL[psi_mem]}"
is "перегрузка: диск 77 % — warn" psi_io warn
is "подкачка 26 % — ещё ok" swap ok
[[ ${VAL[swap]} == *"547 из 2048 МБ"* ]] && ok "подкачка: мегабайты в тексте" || bad "подкачка: текст" "${VAL[swap]}"
is "нагрузка 6.1 на ядро — warn" load warn
[[ ${VAL[load]} == *"12.3 на 2 ядр. (6.1 на ядро)"* ]] && ok "нагрузка: текст" || bad "нагрузка: текст" "${VAL[load]}"

# Критичные уровни; у диска crit по умолчанию выключен.
proc 30.00 99.00 1000 50 16.00 2
reset
pressure_check
is "память 30 % — crit" psi_mem crit
is "диск 99 % — warn, crit выключен" psi_io warn
is "подкачка 95 % — crit" swap crit
is "нагрузка 8.0 на ядро — crit" load crit

# Те же цифры на 8 ядрах — нагрузка в норме.
proc 0 0 0 0 16.00 8
reset
pressure_check
is "нагрузка 16 на 8 ядрах — ok" load ok
[ -z "${SEV[swap]:-}" ] && ok "подкачки нет — ключа нет" || bad "подкачки нет" "${SEV[swap]}"

# Пороги из env: 0 выключает уровень, мусор — значение по умолчанию.
proc 25.00 77.00 1000 50 12.00 2
reset
PSI_MEM_WARN=0 PSI_MEM_CRIT=0 PSI_IO_WARN=80 SWAP_CRIT=мусор LOAD_WARN=70 LOAD_CRIT=0 pressure_check
is "порог 0 выключает уровень" psi_mem ok
is "свой порог диска" psi_io ok
is "мусор в пороге — значение по умолчанию" swap crit
is "свой порог нагрузки" load ok

# Ядро без PSI и битые файлы: ключей нет, ошибок нет.
rm -rf "$tmp/pressure"
: >"$tmp/loadavg"
: >"$tmp/meminfo"
reset
pressure_check
[ -z "${SEV[psi_mem]:-}${SEV[psi_io]:-}${SEV[swap]:-}${SEV[load]:-}" ] && ok "нет PSI и данных — ключей нет" || bad "нет данных" "${!SEV[*]}"

# Выключатель.
mkdir "$tmp/pressure"
proc 99 99 1000 0 99 1
reset
PRESSURE_OFF=1 pressure_check
[ "${#SEV[@]}" = 0 ] && ok "PRESSURE_OFF=1 — проверок нет" || bad "PRESSURE_OFF" "${!SEV[*]}"

[ "$fails" = 0 ] && echo "все тесты прошли" || { echo "провалов: $fails"; exit 1; }
