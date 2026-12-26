#!/usr/bin/env bash
# A && ok || bad безопасно: ok и bad не падают.
# shellcheck disable=SC2015,SC1091,SC2329,SC2034  # note и jobs_rows зовёт jobs.sh; VAL, HINT — как в check.sh
# Тесты сторожа задач без БД: jobs_rows подменяется. Запуск: bash ops/monitoring/jobs.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/jobs.sh"

fails_n=0
ok() { echo "ok   $1"; }
bad() {
  echo "FAIL $1 — получено: $2"
  fails_n=$((fails_n + 1))
}

DB=testdb
declare -A SEV VAL HINT
note() {
  SEV[$1]=$2
  VAL[$1]=$3
  HINT[$1]=${4:-}
}
is() { # ключ уровень название
  [ "${SEV[job:$1]:-}" = "$2" ] && ok "$3" || bad "$3" "${SEV[job:$1]:-} | ${VAL[job:$1]:-}"
}

# задача|интервал|минут с успеха|провалов подряд|порог|код|кратчайший из трёх|медиана|прогонов в медиане
jobs_rows() {
  cat <<'ROWS'
fresh|60|10|0|3|0
late2|60|130|0|3|0
late4|60|250|0|3|0
never|60|99999|0|3|0
f2of3|60|10|2|3|1
f3of3|60|10|3|3|1
f6of3|60|10|6|3|1
rare1|480|300|1|1|1
rare2|480|700|2|1|7
neverok|480|99999|1|1|2
late4f3|60|250|3|3|1
late2f6|60|130|6|3|1
own5|60|10|4|5|1
badthr|60|10|1|0|1
slow|60|10|0|3|0|700|400|20
slowedge|60|10|0|3|0|600|400|20
slowshort|60|10|0|3|0|70|10|20
slownew|60|10|0|3|0|700|400|9
overlap|5|3|0|3|0|301|0|0
slowlate4|60|250|0|3|0|700|400|20
slowf3|60|10|3|3|1|4000|400|20

ROWS
}
jobs_check

is fresh ok "свежий успех → ok"
is late2 warn "два интервала без успеха → warn"
is late4 crit "четыре интервала без успеха → crit"
is never ok "прогонов не было → ok"
[ "${VAL[job:never]}" = "прогонов ещё не было" ] && ok "текст «прогонов ещё не было»" || bad "текст never" "${VAL[job:never]}"
is f2of3 ok "2 провала при пороге 3 → ok"
is f3of3 warn "3 провала при пороге 3 → warn"
is f6of3 crit "6 провалов при пороге 3 → crit"
is rare1 warn "редкая задача (480), первый провал → warn"
is rare2 crit "редкая задача, второй провал подряд → crit"
is neverok warn "успеха не было, но есть провал → warn, а не ok"
[[ "${VAL[job:neverok]}" == *"успешных прогонов ещё не было"* ]] && ok "текст без успехов" || bad "текст neverok" "${VAL[job:neverok]}"
is late4f3 crit "просрочка crit не понижается провалами warn"
is late2f6 crit "провалы crit поднимают просрочку warn"
is own5 ok "свой порог 5: 4 провала → ok"
is badthr warn "порог 0 читается как 1"
[[ "${VAL[job:rare2]}" == "провалов подряд: 2 (порог 1, код 7); успех 11 ч 40 мин назад (ждём каждые 480 мин)" ]] &&
  ok "текст значения" || bad "текст значения" "${VAL[job:rare2]}"
[[ "${HINT[job:rare1]}" == *"job_runs where job='rare1'"* ]] && ok "подсказка" || bad "подсказка" "${HINT[job:rare1]}"
is slow warn "три прогона дольше 1,5 обычного → warn"
[[ "${VAL[job:slow]}" == *"; три последних прогона идут от 11 мин, обычно 6 мин" ]] && ok "текст длительности" || bad "текст длительности" "${VAL[job:slow]}"
is slowedge ok "ровно 1,5 обычного → ok"
is slowshort ok "разница не больше 60 с → ok"
is slownew ok "меньше 10 прогонов для сравнения → ok"
is overlap crit "дольше интервала → crit без истории"
[[ "${VAL[job:overlap]}" == *"идут от 5 мин" ]] && ok "нет истории — без «обычно»" || bad "текст overlap" "${VAL[job:overlap]}"
is slowlate4 crit "просрочка crit не понижается длительностью warn"
is slowf3 crit "дольше интервала поднимает провалы warn"
[ -z "${SEV[job:]:-}" ] && ok "пустая строка пропущена" || bad "пустая строка" "${SEV[job:]:-}"

[ "${SEV[jobs_db]:-}" = ok ] && ok "расписание читается" || bad "jobs_db" "${SEV[jobs_db]:-}"

# Сбой запроса — не «задач нет»; таблиц ещё нет — молчим.
SEV=() VAL=()
jobs_rows() { return 1; }
psql_db() { return 1; }
jobs_check
[ "${SEV[jobs_db]:-}" = warn ] && [ "$JOBS_UNREAD" = 1 ] && ok "сбой запроса — warn" || bad "сбой запроса" "${SEV[jobs_db]:-}"
SEV=()
psql_db() { echo t; }
jobs_check
[ -z "${SEV[jobs_db]:-}" ] && [ -z "$JOBS_UNREAD" ] && ok "таблиц нет — без ключа" || bad "таблиц нет" "${SEV[jobs_db]:-}"

[ "$fails_n" = 0 ] && echo "все тесты jobs прошли" || echo "провалов: $fails_n"
exit "$fails_n"
