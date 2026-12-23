# shellcheck shell=bash
# Доля упавших лент в последнем такте сборщика (план мониторинга 12.12, MON-12, замечание F-13).
# Такт с 16 упавшими лентами из 18 заканчивается без ошибки (sat.runs.error пуст), и никто этого не видит:
# 17 и 18.12 так прошли два такта bds подряд (503 у источника). Подключается из check.sh; нужен note.
#
# /etc/monitoring.env (пусто — проверка выключена):
#   FEEDS_DB          база с таблицей sat.runs (site, started_at, stats jsonb: feeds, feed_errors, feed_error_codes)
#   FEEDS_WARN_PCT    доля упавших лент, с которой warn (50; строго больше)
#   FEEDS_MAX_AGE_H   такты старше не учитываются (72)
#
# Ключи: feeds_down:<сайт> — по последнему такту сайта, где ленты опрашивались; feeds_down:_db — читается ли sat.runs
# (тоже под шаблоном тени feeds_down:* и возвращается в ok, когда база снова читается).

# Строки «сайт|лент|упало|коды|мин назад». $1 — возраст в часах (целое, проверено вызывающим).
# Отдельной функцией — чтобы тест подменил её.
feeds_rows() {
  # Приведение к int только под CASE: порядок вычисления условий WHERE не гарантирован, а одна строка с мусором
  # в stats не должна ронять весь запрос. timeout и statement_timeout — чтобы зависшая база не держала check.sh.
  timeout 20 sudo -u postgres psql -qtAX -v ON_ERROR_STOP=1 -F'|' -d "$FEEDS_DB" 2>/dev/null <<SQL
set statement_timeout = '15s';
with r as (
  select site, started_at, stats,
         case when stats->>'feeds' ~ '^[0-9]{1,6}\$' then (stats->>'feeds')::int else 0 end as feeds,
         case when stats->>'feed_errors' ~ '^[0-9]{1,6}\$' then (stats->>'feed_errors')::int else 0 end as errs
    from sat.runs
   where stats ? 'feeds' and started_at > now() - make_interval(hours => $1)
)
select distinct on (site) site, feeds, errs, coalesce(stats->>'feed_error_codes', ''),
       round(extract(epoch from now() - started_at) / 60)::int
  from r where feeds > 0
 order by site, started_at desc;
SQL
}

feeds_check() {
  local site feeds errs codes age pct warn_pct max_age rows
  warn_pct=${FEEDS_WARN_PCT:-50}
  [[ $warn_pct =~ ^[0-9]{1,3}$ ]] || warn_pct=50
  warn_pct=$((10#$warn_pct)) # 08 — не восьмеричное число
  max_age=${FEEDS_MAX_AGE_H:-72}
  [[ $max_age =~ ^[0-9]{1,5}$ ]] || max_age=72
  if ! [[ ${FEEDS_DB:-} =~ ^[A-Za-z0-9_-]+$ ]]; then
    note feeds_down:_db warn "имя базы FEEDS_DB не разобрано" "проверить FEEDS_DB в /etc/monitoring.env"
    return 0
  fi
  if ! rows=$(feeds_rows "$max_age"); then
    note feeds_down:_db warn "sat.runs не прочитана в базе $FEEDS_DB" "sudo -u postgres psql -d $FEEDS_DB -c '\\d sat.runs'"
    return 0
  fi
  note feeds_down:_db ok "sat.runs читается"
  while IFS='|' read -r site feeds errs codes age; do
    [[ $site =~ ^[A-Za-z0-9_.-]+$ ]] || continue
    [[ $feeds =~ ^[1-9][0-9]*$ && $errs =~ ^[0-9]+$ ]] || continue
    pct=$((errs * 100 / feeds))
    if [ $((errs * 100)) -gt $((feeds * warn_pct)) ]; then
      note "feeds_down:$site" warn "в последнем такте ($age мин назад) упало $errs из $feeds лент (${pct}%)${codes:+, коды $codes} — сеть/DNS хоста или источник" \
        "sudo -u postgres psql -d $FEEDS_DB -c \"select id, started_at, stats from sat.runs where site = '$site' order by started_at desc limit 3\""
    else
      note "feeds_down:$site" ok "упало $errs из $feeds лент"
    fi
  done <<<"$rows"
}
