# shellcheck shell=bash
# Задачи по расписанию: пропуск запуска и провалы подряд (план мониторинга 12.12, MON-03, замечание F-02).
# Подключается из check.sh; нужны note, psql_db и $DB.
#
# Три беды одной задачи, в ключ job:<имя> идёт худшая:
#   просрочка  нет удачного прогона дольше двух интервалов job_schedule — warn, четырёх — crit;
#   провалы    подряд идущих неудач после последнего успеха не меньше порога — warn, двух порогов — crit.
#   длительность  последние три успешных прогона все дольше 1,5 обычного — warn, все дольше интервала — crit. Обычное —
#              медиана до 20 успешных перед ними; warn — если их не меньше 10 и разница больше 60 с. Три подряд, а не один:
#              ожидание замка и случайная задержка старта (TICK_JITTER_SEC) растягивают отдельный прогон без поломки.
# Порог — job_schedule.fail_threshold; пусто — 3, а для задач с ритмом от 240 минут — 1: редкая задача,
# упавшая один раз, иначе видна только разовой тревогой runjob и ждёт просрочки двое суток.
# Зачем: разовая тревога runjob не меняет ключ, поэтому сбой не попадал в check_events, Watcher и «Сломалось».
# Колонку добавляет job_schedule.sql (ставит install.sh); без неё работает порог по умолчанию.

# Строки «задача|интервал|минут с успеха (99999 — успеха не было)|провалов подряд|порог|код последнего провала|
# кратчайший из трёх последних успешных, с (0 — их меньше трёх)|медиана перед ними, с|сколько прогонов в медиане».
jobs_rows() {
  psql_db -F'|' -c "
  select s.job, s.interval_min,
         coalesce(round(extract(epoch from now() - ok.at)/60)::int, 99999),
         f.n,
         coalesce(nullif(to_jsonb(s)->>'fail_threshold', '')::int,
                  case when s.interval_min >= 240 then 1 else 3 end),
         coalesce(f.code, 0), coalesce(d.cur, 0), coalesce(d.med, 0), coalesce(d.n, 0)
    from job_schedule s
    left join lateral (select max(r.finished_at) as at, max(r.id) as id
                         from job_runs r where r.job = s.job and r.exit_code = 0) ok on true
    left join lateral (select count(*) as n, (array_agg(r.exit_code order by r.id desc))[1] as code
                         from job_runs r
                        where r.job = s.job and r.exit_code <> 0 and r.id > coalesce(ok.id, 0)) f on true
    left join lateral (select case when count(*) >= 3 then min(x.s) filter (where x.k <= 3) end as cur,
                              round(percentile_cont(0.5) within group (order by x.s) filter (where x.k > 3))::int as med,
                              count(*) filter (where x.k > 3) as n
                         from (select r.duration_s as s, row_number() over (order by r.finished_at desc, r.id desc) as k
                                 from job_runs r where r.job = s.job and r.exit_code = 0
                                order by r.finished_at desc, r.id desc limit 23) x) d on true
   where s.enabled" 2>/dev/null
}

# Таблиц ещё нет (проект хоста их не создал) — проверять нечего, это не сбой.
jobs_absent() {
  [ "$(psql_db -c "select to_regclass('job_schedule') is null or to_regclass('job_runs') is null" 2>/dev/null)" = t ]
}

jobs_dur() { if [ "$1" -lt 600 ]; then echo "$1 с"; else echo "$(($1 / 60)) мин"; fi; }

jobs_check() {
  local job mins ago_min fails thr code cur med n sv fv val rows
  # Сбой запроса — не «задач нет»: с пустым списком все job:* молча исчезли бы. JOBS_UNREAD читает check.sh.
  JOBS_UNREAD=""
  if ! rows=$(jobs_rows); then
    jobs_absent && return 0
    # shellcheck disable=SC2034  # читает check.sh
    JOBS_UNREAD=1
    # База лежит целиком — об этом уже есть ключ pg.
    [ -n "${PG_DOWN:-}" ] || note jobs_db warn "расписание задач не прочитано из базы $DB" \
      "sudo -u postgres psql -d $DB -c '\\d job_schedule' -c '\\d job_runs'"
    return 0
  fi
  note jobs_db ok "расписание читается"
  while IFS='|' read -r job mins ago_min fails thr code cur med n; do
    [ -z "$job" ] && continue
    ago_min=${ago_min:-99999}
    fails=${fails:-0}
    thr=${thr:-3}
    [ "$thr" -ge 1 ] 2>/dev/null || thr=1

    # Просрочка. Задача без единого успеха — отдельный статус, а не «ok» (gotchas/monitoring.md#never-ran).
    if [ "$ago_min" = 99999 ]; then
      sv=ok
      val="прогонов ещё не было"
      [ "$fails" -gt 0 ] 2>/dev/null && val="успешных прогонов ещё не было"
    else
      if [ "$ago_min" -ge $((mins * 4)) ] 2>/dev/null; then
        sv=crit
      elif [ "$ago_min" -ge $((mins * 2)) ] 2>/dev/null; then
        sv=warn
      else sv=ok; fi
      val="успех $((ago_min / 60)) ч $((ago_min % 60)) мин назад (ждём каждые ${mins} мин)"
    fi

    # Провалы подряд.
    fv=ok
    if [ "$fails" -ge $((thr * 2)) ] 2>/dev/null; then
      fv=crit
    elif [ "$fails" -ge "$thr" ] 2>/dev/null; then fv=warn; fi
    if [ "$fv" != ok ]; then
      val="провалов подряд: ${fails} (порог ${thr}, код ${code:-?}); $val"
      { [ "$fv" = crit ] || [ "$sv" = ok ]; } && sv=$fv
    fi

    # Длительность.
    fv=ok
    if [ "${cur:-0}" -gt $((mins * 60)) ] 2>/dev/null; then
      fv=crit
    elif [ "${n:-0}" -ge 10 ] && [ $((cur * 2)) -gt $((med * 3)) ] && [ $((cur - med)) -gt 60 ]; then fv=warn; fi
    if [ "$fv" != ok ]; then
      val="$val; три последних прогона идут от $(jobs_dur "$cur")"
      [ "${n:-0}" -ge 10 ] && val="$val, обычно $(jobs_dur "$med")"
      { [ "$fv" = crit ] || [ "$sv" = ok ]; } && sv=$fv
    fi

    note "job:$job" "$sv" "$val" \
      "sudo -u postgres psql -d $DB -c \"select * from job_runs where job='$job' order by id desc limit 5\""
  done <<<"$rows"
}
