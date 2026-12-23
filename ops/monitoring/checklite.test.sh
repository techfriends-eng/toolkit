#!/usr/bin/env bash
# A && ok || bad безопасно: ok и bad не падают.
# shellcheck disable=SC2015
# Сквозной тест check.sh в профиле без Postgres (MONITORING_NO_DB=1) и «тени» MONITOR_SHADOW: без root,
# без /etc/monitoring.env и без Telegram. Запуск: bash ops/monitoring/checklite.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
fails=0
ok() { echo "ok   $1"; }
bad() {
  echo "FAIL $1 — получено: $2"
  fails=$((fails + 1))
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/alert" <<ALERT
#!/usr/bin/env bash
printf '%s\n' "\$2" >>"$tmp/sent"
ALERT
chmod +x "$tmp/alert"
# Файл, в имя которого раскрылся бы шаблон «a*» при globbing по рабочему каталогу.
mkdir "$tmp/run" "$tmp/cwd" && touch "$tmp/cwd/abc"

run() { # доп. переменные окружения передаются через env
  # Изоляция от хоста с установленным мониторингом: без /etc/monitoring.env, боевых плагинов и унаследованных переменных.
  (cd "$tmp/cwd" && env -u MONITOR_SHADOW -u HC_PING_URL -u MONITOR_UNITS -u MONITOR_REPOS -u CONSOLE_URL -u CERT_PATH \
    -u OPENROUTER_KEY_FILE -u MONITORING_HOST -u MONITOR_ENV_SKIP -u AGENT_QUEUE_CRON_USERS -u AGENT_TASKS_CHECKOUTS -u CHECK_DRY \
    MONITORING_ENV_FILE="" CHECKS_DIR="$tmp/checks" MONITOR_ENV_FILES="" MONITORING_NO_DB=1 MONITOR_NAME=testhost MONITORING_STATE_DIR="$tmp/state" MONITORING_RUN_DIR="$tmp/run" \
    MONITORING_ALERT_CMD="$tmp/alert" AGENT_RUNS_DIRS="$tmp/nope" MONITORING_STATE_SINK="cat >'$tmp/sql'" \
    "$@" bash "$HERE/check.sh" ${CHECK_ARG:+"$CHECK_ARG"} 2>"$tmp/err")
}

out=$(run MONITOR_SHADOW="a* nomatch")
[[ $out =~ ^worst=(warn|crit)\  ]] && ok "прогон без Postgres доходит до итоговой строки" || bad "итог" "$out $(cat "$tmp/err")"
grep -q 'psql\|unbound' "$tmp/err" && bad "без обращений к Postgres и unbound" "$(cat "$tmp/err")" || ok "без обращений к Postgres и unbound variable"
grep -q '^agent:orphaned=warn$' "$tmp/state/state" && ok "ключ в тени попал в state" || bad "state" "$(cat "$tmp/state/state" 2>/dev/null)"
grep -qs 'agent:orphaned' "$tmp/sent" && bad "ключ в тени ушёл в Telegram" "$(cat "$tmp/sent")" || ok "ключ в тени не ушёл в Telegram (шаблон не раскрыт именами файлов)"
grep -q "('agent:orphaned', 'warn')" "$tmp/sql" && grep -q "'testhost'" "$tmp/sql" && ok "состояние отдано приёмнику с host" || bad "приёмник" "$(cat "$tmp/sql" 2>/dev/null)"
grep -q '^pg=\|^job:' "$tmp/state/state" && bad "ключи pg/job в профиле без БД" "$(cat "$tmp/state/state")" || ok "ключей pg и job нет"

rm -rf "$tmp/state" "$tmp/sent"
run >/dev/null
grep -qs 'agent:orphaned' "$tmp/sent" && ok "без тени тот же ключ уходит тревогой" || bad "без тени" "$(cat "$tmp/sent" 2>/dev/null)"

# Недоставленная тревога повторяется следующим тактом, хотя уровень не менялся; доставленная больше не идёт.
rm -rf "$tmp/state" "$tmp/sent"
run MONITORING_ALERT_CMD=false >/dev/null
[ ! -e "$tmp/sent" ] && run >/dev/null
grep -qs 'не было доставлено' "$tmp/sent" && grep -qs 'agent:orphaned' "$tmp/sent" && ok "недоставленная тревога ушла следующим тактом" || bad "повтор недоставленной" "$(cat "$tmp/sent" 2>/dev/null)"
rm -f "$tmp/sent"
run >/dev/null
[ ! -e "$tmp/sent" ] && ok "после доставки повтора нет" || bad "лишний повтор" "$(cat "$tmp/sent")"

rm -f "$tmp/sent"
seq -f 'строка %g' 25 >"$tmp/state/unsent"
run >/dev/null
grep -q 'ещё строк: 5,' "$tmp/sent" && grep -q '^строка 6$' "$tmp/sent" && ! grep -q '^строка 5$' "$tmp/sent" && ok "длинный остаток: пропуск назван" || bad "длинный остаток" "$(cat "$tmp/sent")"

rm -f "$tmp/sent"
for i in $(seq 10); do printf 'запись %s %s\n' "$i" "$(printf 'x%.0s' $(seq 500))"; done >"$tmp/state/unsent"
run >/dev/null
grep -q 'ещё строк: 7,' "$tmp/sent" && grep -q '^запись 10 ' "$tmp/sent" && ! grep -q '^запись 7 ' "$tmp/sent" && ok "длинные строки: новые на месте, пропуск назван" || bad "длинные строки" "$(cut -c1-60 "$tmp/sent")"

rm -f "$tmp/sent"
printf 'старая\nновая %s\n' "$(printf 'я%.0s' $(seq 2000))" >"$tmp/state/unsent"
run >/dev/null
grep -qa '^новая яя.*(обрезано)' "$tmp/sent" && grep -qa '^старая$' "$tmp/sent" && ok "очень длинная новая строка входит обрезанной" || bad "очень длинная строка" "$(cut -b1-60 "$tmp/sent")"

# Зависший сбор нагрузки (sadf, удалённый хост) тревогу не задерживает: он идёт после неё.
rm -rf "$tmp/state" "$tmp/sent"
mkdir -p "$tmp/hang" "$tmp/sa"
printf '#!/usr/bin/env bash\nexec sleep 5\n' >"$tmp/hang/sadf"
chmod +x "$tmp/hang/sadf"
: >"$tmp/sa/sa$(date +%d)"
run PATH="$tmp/hang:$PATH" HOSTLOAD_SA_DIR="$tmp/sa" HOSTLOAD_REMOTE="x=sleep 5" >"$tmp/out" &
pid=$!
for _ in $(seq 100); do
  grep -qs '^worst=' "$tmp/out" && break
  sleep 0.1
done
kill -0 "$pid" 2>/dev/null && grep -qs 'agent:orphaned' "$tmp/sent" && ok "зависший сбор нагрузки тревогу не задерживает" || bad "зависший сбор" "$(cat "$tmp/sent" "$tmp/out" 2>/dev/null)"
pkill -P "$pid" 2>/dev/null
kill "$pid" 2>/dev/null
wait "$pid" 2>/dev/null

# Время state-файла — отметка записанного такта: по нему надзор судит, жив ли мониторинг. Такт, сорванный до записи,
# и такт, который не смог записать, прежний файл не освежают и не обрезают, приёмнику старое состояние не отдают.
rm -rf "$tmp/state" "$tmp/sent" "$tmp/sql"
mkdir -p "$tmp/state" "$tmp/nologger" "$tmp/nosort"
stale() { printf 'disk=ok\n' >"$tmp/state/state" && touch -d '3 days ago' "$tmp/state/state" && rm -f "$tmp/sent" "$tmp/sql"; }
untouched() { [ "$(cat "$tmp/state/state")" = disk=ok ] && [ $(($(date +%s) - $(stat -c %Y "$tmp/state/state"))) -gt 86400 ]; }
# shellcheck disable=SC2016
printf '#!/usr/bin/env bash\nkill -9 "$PPID"\n' >"$tmp/nologger/logger"
printf '#!/usr/bin/env bash\necho "sort: write failed: No space left on device" >&2\nexit 2\n' >"$tmp/nosort/sort"
chmod +x "$tmp/nologger/logger" "$tmp/nosort/sort"
stale
run PATH="$tmp/nologger:$PATH" MONITOR_SHADOW="*" >/dev/null 2>&1
untouched && ok "такт, убитый до записи state, время файла не обновил" || bad "убитый такт" "$(ls -l "$tmp/state") $(cat "$tmp/state/state")"
# Telegram не принял, а очередь недоставленного не пишется (каталог вместо файла): отметки «сообщили» нет. Сводка её тоже не ставит.
stale
mkdir "$tmp/state/unsent"
run PATH="$tmp/nosort:$PATH" MONITORING_ALERT_CMD=false >/dev/null 2>&1
rmdir "$tmp/state/unsent"
CHECK_ARG=--summary run PATH="$tmp/nosort:$PATH" >/dev/null
[ ! -e "$tmp/run/monitoring-state-failed" ] && ok "state не записан, тревога не доставлена: следующий такт её повторит" || bad "отметка без доставки" "$(ls "$tmp/run")"
stale
out=$(run PATH="$tmp/nosort:$PATH")
untouched && ok "state не записан: прежний файл цел, время старое" || bad "запись state" "$(ls -l "$tmp/state") $(cat "$tmp/state/state")"
[ ! -e "$tmp/sql" ] && ok "state не записан: приёмнику не отдан" || bad "приёмник без записи" "$(cat "$tmp/sql")"
[[ $out == worst=crit* ]] && grep -qs 'состояние проверок не записано' "$tmp/sent" && ok "state не записан: тревога" || bad "тревога о записи" "$out $(cat "$tmp/sent" 2>/dev/null)"
stale
run PATH="$tmp/nosort:$PATH" >/dev/null
! grep -qs 'состояние проверок не записано' "$tmp/sent" && ok "state не записан: второй такт об этом молчит" || bad "повтор тревоги о записи" "$(cat "$tmp/sent")"
stale
(umask 077 && run >/dev/null)
[ "$(stat -c %a "$tmp/state/state")" = 644 ] && [ ! -e "$tmp/run/monitoring-state-failed" ] && ok "umask 077: state читается другим пользователем, отметка сбоя снята" || bad "права state" "$(ls -l "$tmp/state" "$tmp/run")"
! untouched && [ $(($(date +%s) - $(stat -c %Y "$tmp/state/state"))) -lt 60 ] && ok "удачный такт время файла обновляет" || bad "удачный такт" "$(ls -l "$tmp/state")"

rm -rf "$tmp/state"
(umask 077 && run >/dev/null)
[ "$(stat -c %a "$tmp/state")" = 755 ] && ok "umask 077: новый каталог состояния открыт для чтения" || bad "права каталога" "$(ls -ld "$tmp/state")"

[ "$fails" = 0 ] && echo "все тесты прошли" || { echo "провалов: $fails"; exit 1; }
