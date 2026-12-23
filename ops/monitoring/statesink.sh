# shellcheck shell=bash
# Выгрузка состояния проверок в health.check_state надзора (план мониторинга 12.12, MON-08).
# Подключается из check.sh, когда задан MONITORING_STATE_SINK.
#
# Зачем: на auto08 state-файл читает надзор (overseer health) и пишет его в health.check_state со своим host.
# На wsa100 и gate02 надзора нет, поэтому check.sh сам собирает SQL и отдаёт его команде-приёмнику на stdin.
# Транспорт и доступ к базе — дело хоста, секретов в toolkit нет. /etc/monitoring.env:
#   MONITORING_HOST         имя хоста в health.check_state (по умолчанию MONITOR_NAME)
#   MONITORING_STATE_SINK   команда, читающая SQL со stdin, например
#                           sudo -u ubuntu ssh supan8n 'docker exec -i supabase-db psql -qX -v ON_ERROR_STOP=1 -U postgres -d postgres'
#
# Семантика та же, что у надзора (bds-overseer src/lib/health/store.ts): состояние и смены считаются в пределах
# хоста; новая проверка в норме в check_events не попадает, новая проверка сразу не в норме попадает с пустым
# prev (0.24.1: иначе тревоги по ней нет вовсе); ключи, которых в state больше нет, не удаляются.

# SQL одной командой: смены уровня в check_events и upsert в check_state. $1 — host, $2 — state-файл.
# Строки не вида «ключ=ok|warn|crit» и ключи с символами вне [A-Za-z0-9_.:@/-] пропускаются: значения идут в SQL текстом.
state_sink_sql() {
  local host=$1 file=$2 k l line rows=""
  [[ $host =~ ^[A-Za-z0-9_.-]+$ ]] || {
    echo "statesink: недопустимое имя хоста «$host»" >&2
    return 2
  }
  while IFS= read -r line || [ -n "$line" ]; do
    k=${line%=*}
    l=${line##*=}
    [[ $line == *=* && $k =~ ^[A-Za-z0-9_.:@/-]+$ && $l =~ ^(ok|warn|crit)$ ]] || continue
    rows="${rows:+$rows, }('$k', '$l')"
  done <"$file"
  [ -n "$rows" ] || return 1
  cat <<SQL
with cur (key, level) as (values $rows),
ev as (
  insert into health.check_events (host, key, prev, level)
  select '$host', c.key, p.level, c.level
    from cur c left join health.check_state p on p.host = '$host' and p.key = c.key
   where (p.key is null and c.level <> 'ok') or p.level <> c.level
)
insert into health.check_state (host, key, level, seen_at)
select '$host', key, level, now() from cur
on conflict (host, key) do update set level = excluded.level, seen_at = excluded.seen_at;
SQL
}

# Отдать SQL приёмнику. $3 — необязательный SQL следом (нагрузка по часам, hostload.sh): второй вход по ssh не нужен,
# а состояние к его началу уже записано (команды идут отдельными транзакциями). Не дольше 30 с: зависший ssh не должен держать проверку до следующего такта.
state_sink_push() {
  local sql err rc
  sql=$(state_sink_sql "$1" "$2") || return $?
  sql="$sql${3:+
$3}"
  # stderr в файл, а не в канал вызывающего: фоновый потомок (мастер ssh ControlPersist) держал бы канал открытым и
  # после выхода команды. -k — для команды, которая не слушает TERM.
  err=$(mktemp 2>/dev/null) || err=/dev/null
  timeout -k 5 "${MONITORING_STATE_SINK_TIMEOUT:-30}" bash -c "$MONITORING_STATE_SINK" <<<"$sql" >/dev/null 2>"$err"
  rc=$?
  [ "$err" = /dev/null ] || { cat "$err" >&2; rm -f "$err"; }
  return "$rc"
}
