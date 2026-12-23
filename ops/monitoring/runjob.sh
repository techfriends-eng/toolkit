#!/usr/bin/env bash
# Обёртка для cron-задач: фиксирует прогон, сообщает о падении.
#
#   /opt/monitoring/runjob.sh <имя> -- <команда...>
#
# Вывод команды идёт как обычно в stdout/stderr, поэтому редиректы
# в crontab продолжают писать те же логи. Дополнительно пишется строка
# в таблицу job_runs базы $MONITORING_DB (по умолчанию stackradar — так исторически на auto08), а при ненулевом коде возврата
# уходит тревога в Telegram с хвостом вывода.
set -uo pipefail

# MONITORING_DB и MONITOR_NAME — из /etc/monitoring.env (ubuntu в группе monitoring, файл ему читаем).
ENV_FILE=${MONITORING_ENV_FILE-/etc/monitoring.env}
# shellcheck source=/dev/null
[ -n "$ENV_FILE" ] && [ -r "$ENV_FILE" ] && . "$ENV_FILE"
# База с job_runs и job_schedule. На auto08 это stackradar; на новом хосте — своя.
DB="${MONITORING_DB:-stackradar}"

NAME="${1:-}"
shift || true
[ "${1:-}" = "--" ] && shift
if [ -z "$NAME" ] || [ $# -eq 0 ]; then
  echo "usage: runjob.sh <имя> -- <команда...>" >&2
  exit 2
fi

TMP=$(mktemp /tmp/runjob.XXXXXX)
trap 'rm -f "$TMP"' EXIT
START=$(date +%s)

# Вывод одновременно наружу (в лог задачи) и в файл — для тревоги.
"$@" > >(tee -a "$TMP") 2> >(tee -a "$TMP" >&2)
CODE=$?
DUR=$(( $(date +%s) - START ))

# С пределом: зависший Postgres не должен ни задержать тревогу, ни копить процессы cron.
psql_db() { timeout -k 5 "${MONITORING_DB_TIMEOUT:-20}" sudo -u postgres psql -qtAX -d "$DB" "$@" 2>/dev/null; }

RUN_ID=$(psql_db <<SQL
create table if not exists job_runs (
  id bigserial primary key,
  job text not null,
  started_at timestamptz not null,
  finished_at timestamptz not null default now(),
  duration_s int not null,
  exit_code int not null
);
create index if not exists job_runs_job_idx on job_runs (job, finished_at desc);
insert into job_runs (job, started_at, duration_s, exit_code)
values ('${NAME//\'/}', to_timestamp($START), $DUR, $CODE)
returning id;
SQL
)
[[ $RUN_ID =~ ^[0-9]+$ ]] || RUN_ID=""

# Повторную тревогу об одной и той же падающей задаче шлём не чаще, чем раз в
# ALERT_REPEAT_HOURS. Ночь из восьми одинаковых сообщений про pick_poll ничего
# не добавила к первому: состояние не менялось, а лента тревог обесценилась.
REPEAT_H="${ALERT_REPEAT_HOURS:-6}"
# Считается доставленная тревога, а не сами провалы: ежечасный провал продлевал бы глушение вечно, и повтора не было бы.
should_alert() {
  [ "$CODE" -eq 0 ] && return 1
  local recent
  # Через to_jsonb: колонки alert_sent_at может ещё не быть (ставит job_schedule.sql) — тогда не глушим.
  recent=$(psql_db -c \
    "select count(*) from job_runs j
      where job = '${NAME//\'/}'
        and (to_jsonb(j) ->> 'alert_sent_at')::timestamptz > now() - interval '${REPEAT_H} hours'" | tr -d ' ')
  [ "${recent:-0}" = 0 ]
}

if should_alert; then
  TAIL=$(tail -c 1200 "$TMP")
  if "${MONITORING_ALERT_CMD:-/opt/monitoring/alert.sh}" "" "🔴 Задача ${NAME} упала (код ${CODE}, ${DUR} с)
хост: ${MONITOR_NAME:-$(hostname)}

${TAIL}

Разбор: sudo -u postgres psql -d ${DB} -c \"select * from job_runs where job='${NAME}' order by id desc limit 5\"
Повторные тревоги по этой задаче заглушены на ${REPEAT_H} ч." && [ -n "$RUN_ID" ]; then
    psql_db >/dev/null <<SQL
set client_min_messages = warning;
set lock_timeout = '5s';
do \$\$ begin
  if not exists (select 1 from pg_attribute where attrelid = 'job_runs'::regclass and attname = 'alert_sent_at') then
    alter table job_runs add column alert_sent_at timestamptz;
  end if;
end \$\$;
update job_runs set alert_sent_at = now() where id = $RUN_ID;
SQL
  fi
fi

exit "$CODE"
