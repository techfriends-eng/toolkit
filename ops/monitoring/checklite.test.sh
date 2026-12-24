#!/usr/bin/env bash
# A && ok || bad безопасно: ok и bad не падают.
# shellcheck disable=SC2015,SC2016  # тело заглушек раскрывается при их запуске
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
# Отказывает только запись нового state; остальные sort такта (порядок ключей, сводка) работают.
cat >"$tmp/nosort/sort" <<STUB
#!/usr/bin/env bash
case "\$(readlink "/proc/\$\$/fd/1" 2>/dev/null)" in
  */state.new.*) echo "sort: write failed: No space left on device" >&2; exit 2 ;;
esac
exec "$(command -v sort)" "\$@"
STUB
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
! grep -qs 'agent:orphaned' "$tmp/sent" && ok "state не записан: второй такт те же уровни не повторяет" || bad "повтор уровней" "$(cat "$tmp/sent")"
# Уровень, который сменился при незаписанном state, — новость, и ровно одна.
rm -f "$tmp/sent"
for _ in 1 2; do run PATH="$tmp/nosort:$PATH" CONSOLE_URL=http://127.0.0.1:9/ >/dev/null; done
[ "$(grep -c '🔴 console' "$tmp/sent")" = 1 ] && ! grep -q 'agent:orphaned' "$tmp/sent" && ok "state не записан: новая смена уходит один раз" || bad "новая смена" "$(cat "$tmp/sent" 2>/dev/null)"
# Telegram лежит: в unsent одна копия, а не по копии с каждого такта.
stale
rm -f "$tmp/run/monitoring-state-told"
for _ in 1 2 3; do run PATH="$tmp/nosort:$PATH" MONITORING_ALERT_CMD=false >/dev/null 2>&1; done
[ "$(grep -c 'agent:orphaned' "$tmp/state/unsent")" = 1 ] && ok "state не записан, Telegram лежит: дублей в unsent нет" || bad "дубли в unsent" "$(cat "$tmp/state/unsent")"
rm -f "$tmp/state/unsent"
CHECK_ARG=--summary run PATH="$tmp/nosort:$PATH" >/dev/null
grep -qs '🔴 state: состояние проверок не записано' "$tmp/sent" && ok "сводка говорит о сбое записи state" || bad "сводка о state" "$(cat "$tmp/sent" 2>/dev/null)"
stale
(umask 077 && run >/dev/null)
[ ! -e "$tmp/run/monitoring-state-told" ] && ok "state записан: временные уровни сняты" || bad "временные уровни" "$(ls "$tmp/run")"
[ "$(stat -c %a "$tmp/state/state")" = 644 ] && [ ! -e "$tmp/run/monitoring-state-failed" ] && ok "umask 077: state читается другим пользователем, отметка сбоя снята" || bad "права state" "$(ls -l "$tmp/state" "$tmp/run")"
! untouched && [ $(($(date +%s) - $(stat -c %Y "$tmp/state/state"))) -lt 60 ] && ok "удачный такт время файла обновляет" || bad "удачный такт" "$(ls -l "$tmp/state")"

rm -rf "$tmp/state"
(umask 077 && run >/dev/null)
[ "$(stat -c %a "$tmp/state")" = 755 ] && ok "umask 077: новый каталог состояния открыт для чтения" || bad "права каталога" "$(ls -ld "$tmp/state")"

# --- сбой не читается как норма, а зависание не глушит тревогу ---
fresh() { rm -rf "$tmp/state" "$tmp/sent" "$tmp/sql" "$tmp/stub" "$tmp/checks"; mkdir -p "$tmp/stub" "$tmp/checks"; }
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$tmp/stub/$1"; chmod +x "$tmp/stub/$1"; }
dry() { run CHECK_DRY=1 PATH="$tmp/stub:$PATH" "$@"; }

fresh
stub sudo 'exec sleep 60'
SECONDS=0
out=$(run PATH="$tmp/stub:$PATH" MONITORING_NO_DB= MONITORING_DB_TIMEOUT=1 CERT_PATH=)
[ "$SECONDS" -lt 20 ] && grep -qs '🔴 pg: нет соединения' "$tmp/sent" && ok "зависший Postgres: тревога ушла" || bad "зависший Postgres" "$SECONDS с $(cat "$tmp/sent" 2>/dev/null)"
grep -q '^TimeoutStartSec=' "$HERE/host-check.service" && ok "у такта есть предел systemd" || bad "TimeoutStartSec" "нет"
grep -q '^OnFailure=alert@%n.service$' "$HERE/host-check.service" && ok "отказ самого такта — тревога" || bad "OnFailure" "нет"

# Ключ в warn снят с тени: тревога приходит, хотя уровень прежний, и один раз. Остальные ключи не повторяются.
fresh
echo 'note new:a warn беда; note new:b warn беда; note old:c warn беда' >"$tmp/checks/s.sh"
run MONITOR_SHADOW="new:*" >/dev/null
grep -qs 'new:' "$tmp/sent" && bad "тень" "$(cat "$tmp/sent")" || ok "в тени: только журнал"
rm -f "$tmp/sent"
run MONITOR_SHADOW="new:b" >/dev/null
grep -qs '🟡 new:a: беда' "$tmp/sent" && ! grep -q 'new:b\|old:c' "$tmp/sent" && ok "снятый с тени ключ сообщает о себе" || bad "снят с тени" "$(cat "$tmp/sent" 2>/dev/null)"
rm -f "$tmp/sent"
run MONITOR_SHADOW="new:b" >/dev/null
[ ! -e "$tmp/sent" ] && ok "снятый с тени ключ второй раз молчит" || bad "повтор снятого с тени" "$(cat "$tmp/sent")"

# Место кончилось между записью state и списка тени: прежний список цел, ключ после снятия тени сообщает о себе.
fresh
echo 'note new:a warn беда' >"$tmp/checks/s.sh"
run MONITOR_SHADOW="new:*" >/dev/null
cat >"$tmp/stub/mv" <<STUB
#!/usr/bin/env bash
[[ "\${!#}" == */shadowed ]] && { echo "mv: No space left on device" >&2; exit 1; }
exec "$(command -v mv)" "\$@"
STUB
chmod +x "$tmp/stub/mv"
stub logger 'printf "%s\n" "$*" >>"$LOGGED"'
run PATH="$tmp/stub:$PATH" LOGGED="$tmp/logged" MONITOR_SHADOW="new:*" >/dev/null
rm -f "$tmp/sent"
run >/dev/null
grep -qs '🟡 new:a: беда' "$tmp/sent" && grep -qs 'в тени не записан' "$tmp/logged" && ! compgen -G "$tmp/state/state.new*" >/dev/null && ok "список тени не записался: прежний цел, сбой в журнале" || bad "запись списка тени" "$(cat "$tmp/sent" "$tmp/logged" 2>/dev/null) $(ls "$tmp/state")"

# Первый раз в тени, а список тени не записался: уровни и список ждут парой в /run, и снятый с тени ключ не молчит.
fresh
rm -f "${tmp:?}/run/"*
echo 'note new:a warn беда' >"$tmp/checks/s.sh"
printf '#!/usr/bin/env bash\n[[ "${!#}" == */shadowed ]] && exit 1\nexec "%s" "$@"\n' "$(command -v mv)" >"$tmp/stub/mv"
chmod +x "$tmp/stub/mv"
run PATH="$tmp/stub:$PATH" MONITOR_SHADOW="new:*" >/dev/null
[ ! -e "$tmp/state/shadowed" ] || bad "подготовка: список тени" "записан"
# Часы файловой системы грубые: пара и state с одним временем, верна пара.
touch -r "$tmp/state/state" "$tmp/run/monitoring-state-told"
rm -f "$tmp/sent"
for _ in 1 2; do run PATH="$tmp/stub:$PATH" >/dev/null; done
[ "$(grep -c '🟡 new:a: беда' "$tmp/sent" 2>/dev/null)" = 1 ] && ok "список тени не пишется: снятый с тени ключ сообщает о себе один раз" || bad "пара уровней и тени" "$(cat "$tmp/sent" 2>/dev/null)"
rm -f "$tmp/sent"
run >/dev/null
[ ! -e "$tmp/sent" ] && [ ! -e "$tmp/run/monitoring-state-told" ] && ok "запись вернулась: пара в /run снята, повтора нет" || bad "пара после восстановления" "$(cat "$tmp/sent" 2>/dev/null) $(ls "$tmp/run")"

# Задача в тени, база не ответила, тень сняли: после возврата базы приходит одна тревога.
fresh
echo 'note job:a crit провал' >"$tmp/checks/s.sh"
run MONITOR_SHADOW="job:*" >/dev/null
echo 'JOBS_UNREAD=1' >"$tmp/checks/s.sh"
for _ in 1 2; do run MONITOR_SHADOW="job:*" >/dev/null; done
run >/dev/null
rm -f "$tmp/sent"
echo 'note job:a crit провал' >"$tmp/checks/s.sh"
for _ in 1 2; do run >/dev/null; done
[ "$(grep -c '🔴 job:a: провал' "$tmp/sent" 2>/dev/null)" = 1 ] && ok "тень непрочитанной задачи помнится: после снятия одна тревога" || bad "тень непрочитанной задачи" "$(cat "$tmp/sent" 2>/dev/null)"

# Диск стал только для чтения: доставленная очередь не удаляется, но второй раз не уходит. Дописанное позже уходит.
fresh
run MONITORING_ALERT_CMD=false >/dev/null
printf '#!/usr/bin/env bash\n[[ "${!#}" == */unsent ]] && exit 1\nexec "%s" "$@"\n' "$(command -v rm)" >"$tmp/stub/rm"
chmod +x "$tmp/stub/rm"
rm -f "$tmp/sent"
for _ in 1 2 3; do run PATH="$tmp/stub:$PATH" >/dev/null; done
[ "$(grep -c 'не было доставлено' "$tmp/sent")" = 1 ] && [ -s "$tmp/state/unsent" ] && ok "очередь не удаляется: доставленное не повторяется" || bad "повтор доставленной очереди" "$(cat "$tmp/sent")"
printf '\n[24.12 10:00]\n🔴 поздняя: беда' >>"$tmp/state/unsent"
rm -f "$tmp/sent"
run PATH="$tmp/stub:$PATH" >/dev/null
grep -qs 'поздняя' "$tmp/sent" && ! grep -q 'agent:orphaned' "$tmp/sent" && ok "очередь не удаляется: дописанное уходит без доставленного" || bad "дописанное в очередь" "$(cat "$tmp/sent" 2>/dev/null)"
run >/dev/null
[ ! -e "$tmp/run/monitoring-unsent-told" ] || run >/dev/null

# Уровни в /run пережили откат: state с тех пор писала прежняя версия, верен он.
fresh
echo 'note a crit беда' >"$tmp/checks/s.sh"
mkdir -p "$tmp/state"
echo 'a=crit' >"$tmp/run/monitoring-state-told" && touch -d '1 hour ago' "$tmp/run/monitoring-state-told"
echo 'a=ok' >"$tmp/state/state"
run >/dev/null
grep -qs '🔴 a: беда' "$tmp/sent" && ok "устаревшие уровни в /run смену не глушат" || bad "устаревшие уровни" "$(cat "$tmp/sent" 2>/dev/null)"

# Сбор нагрузки идёт после тревоги: его отказ не должен делать такт отказавшим, иначе OnFailure шлёт вторую.
cp -r "$HERE/.." "$tmp/ops"
echo 'hostload_check() { return 3; }' >"$tmp/ops/monitoring/hostload.sh"
HERE="$tmp/ops/monitoring" run >/dev/null
rc=$?
[ "$rc" = 0 ] && ok "отказ сбора нагрузки: такт выходит с 0" || bad "код такта" "$rc $(cat "$tmp/err")"

# Журнал: записи, а не строки; пустой журнал — ноль; фон sshd не считается.
fresh
stub journalctl '[[ " $* " == *" -o json "* ]] || { echo "-- No entries --"; exit 0; }; cat "$JOURNAL"'
export JOURNAL="$tmp/journal"
: >"$JOURNAL"
out=$(dry)
grep -q '^journal=ok|0 ошибок' <<<"$out" && ok "пустой журнал — 0 ошибок" || bad "пустой журнал" "$(grep '^journal' <<<"$out")"
printf '%s\n' '{"SYSLOG_IDENTIFIER":"app","MESSAGE":"раз\nдва\nтри"}' '{"SYSLOG_IDENTIFIER":"sshd","MESSAGE":"скан"}' '{"SYSLOG_IDENTIFIER":"app","MESSAGE":"ещё"}' >"$JOURNAL"
out=$(dry)
grep -q '^journal=ok|2 ошибок' <<<"$out" && ok "журнал считает записи, без фона" || bad "записи журнала" "$(grep '^journal' <<<"$out")"
stub journalctl 'echo "No journal files were found." >&2; echo "-- No entries --"'
out=$(dry)
grep -q '^journal=warn|журнал не прочитан' <<<"$out" && ok "файлов журнала нет — warn, а не «0 ошибок»" || bad "нет файлов журнала" "$(grep '^journal' <<<"$out")"
stub journalctl 'exit 1'
out=$(dry)
grep -q '^journal=warn|журнал не прочитан' <<<"$out" && ok "журнал не прочитан — warn, а не «0 ошибок»" || bad "нечитаемый журнал" "$(grep '^journal' <<<"$out")"
stub sudo '[[ " $* " == *" -c "* ]] || cat >>"$HOST_CHECKS_SQL"'
export HOST_CHECKS_SQL="$tmp/host_checks.sql"
out=$(run PATH="$tmp/stub:$PATH" MONITORING_NO_DB=)
grep -q '^values (.*, null);$' "$HOST_CHECKS_SQL" && [[ $out == *" errs=?" ]] && ok "журнал не прочитан: в истории null, в итоге «?»" || bad "история при нечитаемом журнале" "$out $(grep '^values' "$HOST_CHECKS_SQL")"

fresh
out=$(dry CONSOLE_URL=http://127.0.0.1:9/)
grep -q '^console=crit|нет ответа' <<<"$out" && ok "консоль лежит — crit" || bad "консоль" "$(grep '^console' <<<"$out")"

fresh
git init -q "$tmp/repo" 2>/dev/null
stub git 'exit 128'
out=$(dry MONITOR_REPOS="$tmp/repo")
grep -q "^git_unpushed=warn|git не прочитал: $tmp/repo" <<<"$out" && ok "git отказал — не «чисто»" || bad "git отказал" "$(grep '^git_' <<<"$out")"
fresh
out=$(dry MONITOR_REPOS="$tmp/repo /нет/такого")
grep -q '^git_unpushed=warn|git не прочитал: /нет/такого$' <<<"$out" && ok "пути нет — warn" || bad "пути нет" "$(grep '^git_' <<<"$out")"
out=$(dry MONITOR_REPOS="$tmp/repo")
grep -q '^git_unpushed=ok' <<<"$out" && ok "чистое дерево — ok" || bad "чистое дерево" "$(grep '^git_' <<<"$out")"
if [ "$(id -u)" = 0 ] && command -v runuser >/dev/null; then
  chmod 755 "$tmp"
  touch "$tmp/repo/new" && chown -R nobody "$tmp/repo"
  out=$(dry MONITOR_REPOS="$tmp/repo")
  grep -q '^git_unpushed=warn|1 файлов вне коммита' <<<"$out" && ok "root видит правки в чужом дереве" || bad "чужое дерево" "$(grep '^git_' <<<"$out")"
  # Команда из настроек чужого репо видит только своё: ни токенов, ни другого содержимого monitoring.env.
  # shellcheck disable=SC2016
  printf '#!/usr/bin/env bash\nenv >"%s"\n' "$tmp/leak/env" >"$tmp/fsm.sh" && chmod 755 "$tmp/fsm.sh"
  mkdir -m 777 "$tmp/leak"
  runuser -u nobody -- git -C "$tmp/repo" config core.fsmonitor "$tmp/fsm.sh"
  dry MONITOR_REPOS="$tmp/repo" TELEGRAM_BOT_TOKEN=SECRETMARK >/dev/null
  [ -s "$tmp/leak/env" ] && ! grep -q SECRETMARK "$tmp/leak/env" && ok "git чужого дерева не видит секретов" || bad "секреты в git" "$(cat "$tmp/leak/env" 2>&1)"
fi

fresh
stub df 'echo Use%'
stub free 'exit 1'
out=$(dry)
grep -q '^disk=warn|?%' <<<"$out" && grep -q '^mem=warn|?' <<<"$out" && ok "замера нет — warn, а не ok" || bad "пустой замер" "$(grep -E '^(disk|mem)' <<<"$out")"
stub sudo 'exec "$@"'
echo мусор >"$tmp/cert"
out=$(dry CERT_PATH="$tmp/cert")
grep -q '^cert=warn|срок сертификата не разобран' <<<"$out" && ok "мусор вместо сертификата — не «0 дн.»" || bad "сертификат" "$(grep '^cert' <<<"$out")"

fresh
echo 'x=$NOPE_VAR; note after ok жив' >"$tmp/checks/a.sh"
echo 'if then' >"$tmp/checks/b.sh"
out=$(dry)
grep -q '^after=ok' <<<"$out" && grep -q '^plugin:b=warn' <<<"$out" && grep -q '^journal=' <<<"$out" && ok "ошибка в проверке проекта видна и такт не рвёт" || bad "плагины" "$out $(cat "$tmp/err")"

# Такт убит во время отправки: уровень уже в state, тревога ждёт в unsent.
fresh
stub alert 'kill -9 "$PPID"'
run MONITORING_ALERT_CMD="$tmp/stub/alert" >/dev/null 2>&1
run >/dev/null
grep -qs 'agent:orphaned' "$tmp/sent" && ok "тревога прерванного такта ушла следующим" || bad "прерванный такт" "$(cat "$tmp/sent" 2>/dev/null)"
fresh
(cd "$tmp/cwd" && MONITORING_ENV_FILE="" CHECKS_DIR="$tmp/checks" MONITOR_ENV_FILES="" MONITORING_NO_DB=1 MONITORING_STATE_DIR="$tmp/state" \
  MONITORING_ALERT_CMD=false AGENT_RUNS_DIRS="$tmp/nope" bash "$HERE/check.sh" --summary >/dev/null 2>&1)
run >/dev/null
grep -qs 'agent:orphaned' "$tmp/sent" && ok "недоставленная сводка смену не теряет" || bad "сводка" "$(cat "$tmp/sent" 2>/dev/null)"

fresh
cat >"$tmp/checks/many.sh" <<'PLUGIN'
for i in $(seq 40); do note "w$i" warn "длинное значение проверки номер $i, чтобы сообщение не влезло" "команда для разбора номер $i"; done
for i in $(seq 4); do note "zcrit$i" crit "беда $i"; done
PLUGIN
run >/dev/null
miss=""
for i in $(seq 40); do grep -qw "w$i" "$tmp/sent" || miss="$miss w$i"; done
for i in 1 2 3 4; do grep -q "🔴 zcrit$i: беда" "$tmp/sent" || miss="$miss zcrit$i"; done
[ -z "$miss" ] && [ "$(LC_ALL=C.UTF-8; s=$(cat "$tmp/sent"); echo ${#s})" -le 3900 ] && ok "массовая тревога: crit целиком, остальные названы" || bad "массовая тревога" "нет:$miss"

# Приёмник оставил фонового потомка со своим stderr — такт его не ждёт.
fresh
SECONDS=0
run MONITORING_STATE_SINK='cat >/dev/null; setsid sleep 25 & exit 0' >/dev/null
[ "$SECONDS" -lt 15 ] && [ -s "$tmp/sent" ] && ok "фоновый потомок приёмника такт не держит" || bad "потомок приёмника" "$SECONDS с"

# Postgres лежит — прежние уровни задач остаются в state, после возврата базы старый провал не новость.
fresh
mkdir -p "$tmp/state"
echo 'job:a=crit' >"$tmp/state/state"
stub sudo 'exit 2'
run PATH="$tmp/stub:$PATH" MONITORING_NO_DB= >/dev/null
grep -q '^job:a=crit$' "$tmp/state/state" && grep -q '^pg=crit$' "$tmp/state/state" && ! grep -q '^jobs_db=' "$tmp/state/state" && ok "база лежит: уровни задач сохранены" || bad "уровни задач" "$(cat "$tmp/state/state")"

fresh
mkdir -p "$tmp/state"
SECONDS=0
exec 8>"$tmp/state/.lock" && flock 8
run MONITORING_LOCK_WAIT=2 >/dev/null
[ "$SECONDS" -ge 2 ] && [ -s "$tmp/sent" ] && ok "второй запуск ждёт замок, но тревогу не теряет" || bad "замок" "$SECONDS с"
exec 8>&-

# Мастер ssh, оставленный приёмником, не держит замок следующего такта.
fresh
run MONITORING_STATE_SINK="cat >/dev/null; setsid sleep 30 &" >/dev/null
SECONDS=0
run MONITORING_LOCK_WAIT=10 >/dev/null
[ "$SECONDS" -lt 8 ] && ok "потомок приёмника не держит замок" || bad "замок у потомка" "$SECONDS с"

printf '#!/usr/bin/env bash\necho 1000\n' >"$tmp/stub/id" && chmod +x "$tmp/stub/id"
PATH="$tmp/stub:$PATH" bash "$HERE/install.sh" --light >/dev/null 2>&1
rc=$?
[ "$rc" = 2 ] && ok "install.sh: опечатка в аргументе — отказ" || bad "install.sh --light" "$rc"

[ "$fails" = 0 ] && echo "все тесты прошли" || { echo "провалов: $fails"; exit 1; }
