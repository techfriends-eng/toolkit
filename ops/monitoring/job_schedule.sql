-- Порог провалов подряд для задач по расписанию (MON-03). Идемпотентно; ставит install.sh от postgres.
-- Таблицу job_schedule создаёт проект хоста; если её ещё нет — ничего не делаем.
-- null = порог по умолчанию (jobs.sh): 3, для задач с interval_min >= 240 — 1.
alter table if exists job_schedule
  add column if not exists fail_threshold int check (fail_threshold > 0);
do $$ begin
  if to_regclass('job_schedule') is not null then
    comment on column job_schedule.fail_threshold is
      'Провалов подряд до warn по ключу job:<имя> (crit — вдвое больше). null — 3, при interval_min >= 240 — 1';
  end if;
end $$;
