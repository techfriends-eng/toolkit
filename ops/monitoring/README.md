# Мониторинг хоста

Требования к подключению новых сервисов и задач — **`req_mon.md`**. Этот файл описывает
устройство и установку.

## Три слоя

1. **`alert@.service`** — systemd сам сообщает об отказе юнита через `OnFailure=`.
2. **`check.sh` + `host-check.timer`** — проверки состояния раз в 15 минут; тревога
   только при смене состояния. Сюда же входит просрочка cron-задач.
3. **Пинг healthchecks.io** из `check.sh` — молчание дольше периода означает, что лёг
   весь хост и первые два слоя сообщить уже не могут.

## Состав

| Файл | Назначение |
|---|---|
| `alert.sh` | Отправка тревоги в Telegram. Общая для всех слоёв. Код 1 — Telegram не принял, причина в `journalctl -t monitoring`. |
| `check.sh` | Общие проверки: юниты (`MONITOR_UNITS`), диск, память, Postgres, задачи по расписанию (`jobs.sh`), сертификат, консоль, незапушенные коммиты (`MONITOR_REPOS`), журнал. Проверки проектов — `checks.d/*.sh`. `CHECK_DRY=1` — только напечатать результаты. |
| `openrouter.sh` | Баланс OpenRouter (`openrouter_credits`): warn при остатке меньше `OPENROUTER_WARN_USD` ($5), crit — меньше `OPENROUTER_CRIT_USD` ($1). Включается `OPENROUTER_KEY_FILE`. Тесты — `openrouter.test.sh`. |
| `envread.sh` | Env сервиса читается его пользователем (`env:<пользователь>`, crit): `/etc/<имя>.env` для каждого существующего пользователя `<имя>`. `MONITOR_ENV_FILES` — явный список `пользователь:файл`, `MONITOR_ENV_SKIP` — исключения. Тесты — `envread.test.sh`. |
| `jobs.sh` | Задачи по расписанию, ключ `job:<имя>`: просрочка (нет успеха два интервала — warn, четыре — crit) и провалы подряд после последнего успеха (не меньше `job_schedule.fail_threshold` — warn, вдвое больше — crit), длительность (три последних успешных прогона все дольше 1,5 медианы предыдущих 20 — warn, если их не меньше 10 и разница больше 60 с, все дольше интервала — crit). Порог провалов по умолчанию 3, для задач с ритмом от 240 минут — 1. Колонку ставит `job_schedule.sql` (из `install.sh`). Расписание не прочитано — `jobs_db` warn, прежние уровни задач сохраняются. Тесты — `jobs.test.sh`. |
| `summary.sh` | Утренняя сводка по категориям: проблемы целиком, остальное одной строкой на группу, задачи — «N/M в срок». Группы проверок проектов — `MONITOR_GROUPS`, короткое «ок» — `MONITOR_QUIET`. Тесты — `summary.test.sh`. |
| `agenthost.sh` | Хост агентов (MON-08): оборванные запуски `agent-run`, `.pending` старше часа, строка `agent-queue` в crontab, свежесть checkout `agent-tasks`; отметка прохода очереди (`agent:queue_tick`) и версии CLI против закреплённых (`agent:cli`, MON-18). Включается переменными `AGENT_*`. Тесты — `agenthost.test.sh`. |
| `pressure.sh` | Перегрузка хоста, средние за 5–15 минут: `psi_mem` и `psi_io` (доля времени, когда все задачи ждали память или диск, PSI `full avg300`), `swap` (занято подкачки, %), `load` (нагрузка за 15 мин на ядро). Пороги — `PSI_MEM_*` (10/30), `PSI_IO_*` (50, crit выключен), `SWAP_*` (60/90), `LOAD_*` в десятых (30/80); 0 выключает уровень, `PRESSURE_OFF=1` — всё. Проверка `mem` по свободным мегабайтам перегрузку не видит (wsa100, 22.12). Тесты — `pressure.test.sh`. |
| `hostload.sh` | Нагрузка по часам для графика: процессор (среднее и максимум), ожидание диска, память, подкачка, % → `health.host_load` общей базы (схема — bds-overseer `sql/health.sql`, ставится раньше кода). Читает готовые файлы sysstat, своих замеров не делает; каждый такт отдаёт часы за сутки заново, пропуски закрываются сами. Тревог не даёт. `HOSTLOAD_REMOTE` — хосты без своего `check.sh`, `HOSTLOAD_OFF=1` — выключить. Тесты — `hostload.test.sh`. |
| `hostload-cloudwatch.sh` | Те же часы для сервера AWS, который бывает выключен (progon): процессор из CloudWatch, право `cloudwatch:GetMetricStatistics`. Подключается записью в `HOSTLOAD_REMOTE`, пример в шапке файла. Ожидания диска, памяти и подкачки там нет |
| `statesink.sh` | Выгрузка состояния в `health.check_state` с `host` для хоста без надзора (`MONITORING_STATE_SINK`). Тесты — `statesink.test.sh`. |
| `checks.d/` | Подключаемые проверки проектов; лежат в репо своих проектов (`ops/checks.d/`), ставятся копированием. |
| `runjob.sh` | Обёртка cron-задач: запись прогона в `job_runs`, тревога при ненулевом коде. Тесты — `runjob.test.sh`. |
| `alert@.service` | Шаблон-алертер для `OnFailure`. |
| `host-check.service` / `.timer` | Проверки каждые 15 минут. |
| `install.sh` | Установка всего перечисленного, идемпотентно. |

## Установка

    sudo ops/monitoring/install.sh

Хост без Postgres на самом хосте (supan8n: Postgres внутри Docker Supabase) получает только первый слой:

    sudo ops/monitoring/install.sh --alert-only

Ставятся `alert.sh` и `alert@.service`; в `/etc/monitoring.env` достаточно `TELEGRAM_BOT_TOKEN`, `ALERT_CHAT_ID`,
`ALERT_THREAD_ID`, `MONITOR_NAME`. Юниты проекта подключаются строкой `OnFailure=alert@%n.service`.
Если Telegram с хоста напрямую недоступен (supan8n), `ALERT_PROXY=http://<прокси>:<порт>` — `alert.sh` пойдёт через него.
    sudo install -m 640 -g monitoring <репо проекта>/ops/checks.d/<проект>.sh /opt/monitoring/checks.d/
    cat <репо проекта>/ops/job_schedule.sql | sudo -u postgres psql -d "$MONITORING_DB"

`/etc/monitoring.env` (640, `root:monitoring`) — не в git, все переменные с умолчаниями — в `deploy/monitoring.env.example`:

    TELEGRAM_BOT_TOKEN=...
    ALERT_CHAT_ID=...
    ALERT_THREAD_ID=...           # тема «Логи»
    MONITORING_DB=stackradar
    MONITOR_NAME=auto08
    MONITOR_UNITS="stack-radar nginx postgresql@16-main"
    MONITOR_REPOS="/opt/stack-radar /home/ubuntu/telegram_bds"
    CONSOLE_URL=https://console.example.com/
    CONSOLE_EXPECT=401
    CERT_PATH=/etc/letsencrypt/live/console.example.com/cert.pem
    HC_PING_URL=https://hc-ping.com/...
    MONITOR_GROUPS="📥 Сбор=ingest,sources;🎯 Отбор=pick_*,tg_poll_*;📢 Публикация=tg_queue"
    MONITOR_QUIET="pick_stuck tg_poll_conflict"
    OPENROUTER_KEY_FILE=/etc/stack-radar.env   # строка OPENROUTER_API_KEY=… или файл с одним ключом

## Хост агентов без Postgres (wsa100, gate02)

    sudo ops/monitoring/install.sh --lite

Ставятся тревоги и `check.sh` с тактом 7 минут; `runjob.sh` и `job_schedule` не ставятся. В `/etc/monitoring.env`:

    TELEGRAM_BOT_TOKEN=...  ALERT_CHAT_ID=...  ALERT_THREAD_ID=...
    MONITOR_NAME=wsa100
    MONITORING_NO_DB=1                      # без проверки pg, сторожа задач и host_checks
    MONITOR_UNITS="mcp-wsa-ro tailscaled cron"
    AGENT_RUNS_DIRS="/home/ubuntu/.agent-runs"
    AGENT_QUEUE_CRON_USERS="ubuntu"
    AGENT_TASKS_CHECKOUTS="/home/ubuntu/work/bds-content-grok-agent-tasks"
    AGENT_QUEUE_TICK_FILES="/home/ubuntu/.agent-queue/.tick"
    AGENT_CLI_CHECK_CMD="sudo -n -u ubuntu -H /usr/local/bin/agent-run versions"
    MONITOR_SHADOW="agent:*"                # новые проверки неделю в тени: журнал и state, без Telegram
    MONITORING_HOST=wsa100
    MONITORING_STATE_SINK="sudo -u ubuntu ssh supan8n 'docker exec -i supabase-db psql -qX -v ON_ERROR_STOP=1 -U postgres -d postgres'"
    HC_PING_URL=https://hc-ping.com/...     # свой чек хоста, период 7 минут

Ключи `agent:orphaned`, `agent:pending`, `agent:queue_cron`, `agent:tasks_fresh` — `agenthost.sh`. Состояние уходит в
`health.check_state` надзора со своим `host` (`statesink.sh`): `check.sh` собирает SQL и отдаёт его команде
`MONITORING_STATE_SINK` на stdin, доступ к базе — дело хоста. Сбой выгрузки пишется в журнал и тревогой не считается.
`MONITOR_SHADOW` глушит только Telegram: crit в тени по-прежнему даёт `worst=crit` и `/fail` в healthchecks.io.
Ключ, снятый с тени в warn или crit, присылает тревогу следующим тактом.
Приёмка: `sudo systemctl stop mcp-wsa-ro` — тревога `unit:mcp-wsa-ro` в «Логи» не позже чем через 620 с.

## Пробы соседей, шлюзов и сборщиков (волна 2)

Все выключены, пока переменная пуста. Новые ключи неделю держат в тени: `MONITOR_SHADOW="ports:* pgremote:* mcp:* ec2:* tg_poll_errors:* tg_poll_age:* feeds_down:*"`.

    PORT_PROBES="supan8n=100.78.10.70:open:5432,6543,8000,5678,11434 supan8n-pub=<внешний адрес>:closed:5432,6543,8000,5678,11434"
    PG_PROBES="supan8n=100.78.10.70:5432"
    MCP_PROBES="wsa100 pg"
    MCP_PROBE_WSA100_URL=https://<хост>/  MCP_PROBE_WSA100_EXPECT=404  MCP_PROBE_WSA100_AUTH_FILE=/etc/monitoring/mcp-wsa100.auth
    EC2_IDLE_WATCH="progon=<instance-id>@eu-north-1"
    EC2_IDLE_AWS_CREDENTIALS_FILE=/etc/monitoring/aws-ec2-readonly   # ключ IAM только с ec2:DescribeInstances, 600 root
    TG_POLLERS="overseer=unit:bds-overseer-bot visualwiki=log:/home/ubuntu/wiki_visualizer/logs/approve.log,beat=/home/ubuntu/wiki_visualizer/logs/approve.log:130:250"
    FEEDS_DB=sat

- `ports:<имя>`, `pgremote:<имя>`, `mcp:<имя>` — `netprobe.sh`. В режиме `closed` отказ и таймаут соединения — норма,
  ошибка DNS или маршрута — warn. Файл секрета шлюза (600 root) — одна строка
  `bearer=<токен>` или `url=<адрес с секретом в пути>`; без файла проверяется только код ответа без секрета.
- `ec2:<имя>` — `ec2idle.sh`. Инстанс не останавливается: проверка только сообщает. Команда занятости —
  `EC2_IDLE_BUSY_CMD_<ИМЯ>` (код 0 — идёт прогон или открыт ssh).
  `EC2_IDLE_HARD_MAX_MIN` — потолок непрерывной работы в минутах (пусто или 0 — нет): включён дольше — warn, даже
  если команда занятости отвечает «занят». Нужен там, где сторож простоя при сбое своей проверки хост не гасит.
  Действует не раньше `EC2_IDLE_MAX_MIN`: потолок меньше порога равен порогу.
  `EC2_IDLE_GRACE_MIN` — сколько минут после последнего ответа «занят» хост ещё считается занятым (45; 0 — без
  отсрочки): прогоны идут с паузами, без отсрочки ключ мигал ok/warn каждый такт. Потолок действует и в отсрочке.
- `tg_poll_errors:<бот>`, `tg_poll_age:<бот>` — `tgpoll.sh`. Ручной `getUpdates` запрещён: второй поллер на том же
  токене даёт Conflict.
- `feeds_down:<сайт>` — `feeds.sh`, по последнему такту сайта в `sat.runs` моложе `FEEDS_MAX_AGE_H` (72);
  `feeds_down:_db` — читается ли сама таблица.

## Повторные тревоги

Повторную тревогу об одной и той же падающей задаче `runjob.sh` шлёт не чаще, чем раз в
`ALERT_REPEAT_HOURS` (по умолчанию 6) от последней доставленной (`job_runs.alert_sent_at`): задача, которая
падает каждый час, напоминает о себе каждые 6 часов. Прогон всё равно пишется в `job_runs` — заглушается
только сообщение.

Разовая тревога `runjob.sh` не меняет состояние проверок. Его меняет `check.sh`: когда провалов подряд набралось
до порога `fail_threshold`, ключ `job:<имя>` уходит в warn (вдвое больше — crit) и попадает в `check_events`,
Watcher и блок «Сломалось» надзора. Первый успешный прогон возвращает ключ в норму.

**Задача из cron, которой нужен `/etc/<app>.env`, обязана запускаться от `<app>`:**
файл имеет права `640 root:<app>`, и строка crontab пользователя `ubuntu` без
`sudo -u <app>` падает на `Permission denied`, а следом на `unauthorized` — без
`CRON_SECRET` роуты отказывают.

## Подключение нового сервиса

    sudo mkdir -p /etc/systemd/system/<юнит>.service.d
    printf '[Unit]\nOnFailure=alert@%%n.service\n' \
      | sudo tee /etc/systemd/system/<юнит>.service.d/onfailure.conf
    sudo systemctl daemon-reload

## Подключение новой задачи по расписанию

    <расписание> /opt/monitoring/runjob.sh <имя> -- <команда> >> <лог> 2>&1

плюс строка в `job_schedule` с ожидаемым интервалом (и при необходимости своим `fail_threshold`) и фрагмент в `logrotate-bds`.
Полный список требований и чек-лист приёмки — `req_mon.md`.

## Проверка

    sudo /opt/monitoring/check.sh            # разовый прогон, печатает итог
    sudo /opt/monitoring/check.sh --summary  # прислать сводку сейчас (ежедневной нет с 0.8.0)
    sudo CHECK_DRY=1 /opt/monitoring/check.sh --summary   # напечатать сводку, не отправляя
    sudo cat /var/lib/monitoring/state       # текущее состояние всех проверок
    sudo -u postgres psql -d "${MONITORING_DB:-stackradar}" -c "select * from job_runs order by id desc limit 10"
