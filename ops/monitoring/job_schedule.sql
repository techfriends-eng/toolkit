-- Порог провалов подряд для задач по расписанию (MON-03). Идемпотентно; ставит install.sh от postgres.
-- Таблицу job_schedule создаёт проект хоста; если её ещё нет — ничего не делаем.
-- null = порог по умолчанию (jobs.sh): 3, для задач с interval_min >= 240 — 1.
-- Колонка и именованное ограничение ставятся раздельно: повторная установка второе ограничение не добавляет.
do $$ begin
  if to_regclass('job_schedule') is null then
    return;
  end if;
  alter table job_schedule add column if not exists fail_threshold int;
  if not exists (select 1 from pg_constraint
                  where conrelid = 'job_schedule'::regclass and contype = 'c'
                    and pg_get_constraintdef(oid) like '%fail_threshold%') then
    alter table job_schedule add constraint job_schedule_fail_threshold_positive check (fail_threshold > 0);
  end if;
  comment on column job_schedule.fail_threshold is
    'Провалов подряд до warn по ключу job:<имя> (crit — вдвое больше). null — 3, при interval_min >= 240 — 1';
end $$;

-- Когда доставлена тревога о прогоне (runjob.sh): от неё считается глушение повторов. Ставится заранее: в момент
-- отправки ALTER может не дождаться чужой блокировки, и следующий провал прислал бы повтор.
-- Колонка есть — таблица не блокируется; занята дольше 5 с — отказ, а не очередь из всех задач хоста за ALTER.
-- Прежняя alert_failed (0.27.1) больше не читается; данные в ней не трогаем.
set lock_timeout = '5s';
do $$ begin
  if to_regclass('job_runs') is not null and not exists (
    select 1 from pg_attribute where attrelid = to_regclass('job_runs') and attname = 'alert_sent_at') then
    alter table job_runs add column alert_sent_at timestamptz;
  end if;
end $$;
