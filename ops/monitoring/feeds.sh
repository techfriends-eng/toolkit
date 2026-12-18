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
# Ключ feeds_down:<сайт> — по последнему такту сайта, где ленты опрашивались.

# Строки «сайт|лент|упало|коды|мин назад». Отдельной функцией — чтобы тест подменил её.
feeds_rows() {
  sudo -u postgres psql -qtAX -F'|' -d "$FEEDS_DB" -c "
    select distinct on (site) site, (stats->>'feeds')::int, coalesce((stats->>'feed_errors')::int, 0),
           coalesce(stats->>'feed_error_codes', ''), round(extract(epoch from now() - started_at) / 60)::int
      from sat.runs
     where stats ? 'feeds' and (stats->>'feeds') ~ '^[0-9]+\$' and (stats->>'feeds')::int > 0
       and started_at > now() - interval '${FEEDS_MAX_AGE_H:-72} hours'
     order by site, started_at desc" 2>/dev/null
}

feeds_check() {
  local site feeds errs codes age pct warn_pct rows
  warn_pct=${FEEDS_WARN_PCT:-50}
  if ! rows=$(feeds_rows); then
    note feeds_down warn "sat.runs не прочитана в базе $FEEDS_DB" "sudo -u postgres psql -d $FEEDS_DB -c '\\d sat.runs'"
    return 0
  fi
  while IFS='|' read -r site feeds errs codes age; do
    [ -n "$site" ] || continue
    [[ $feeds =~ ^[0-9]+$ && $errs =~ ^[0-9]+$ ]] || continue
    pct=$((errs * 100 / feeds))
    if [ $((errs * 100)) -gt $((feeds * warn_pct)) ]; then
      note "feeds_down:$site" warn "в последнем такте ($age мин назад) упало $errs из $feeds лент (${pct}%)${codes:+, коды $codes} — сеть/DNS хоста или источник" \
        "sudo -u postgres psql -d $FEEDS_DB -c \"select id, started_at, stats from sat.runs where site = '$site' order by started_at desc limit 3\""
    else
      note "feeds_down:$site" ok "упало $errs из $feeds лент"
    fi
  done <<<"$rows"
}
