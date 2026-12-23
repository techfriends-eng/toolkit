# Changelog

Формат: [Keep a Changelog](https://keepachangelog.com/ru/1.1.0/), версии по [SemVer](https://semver.org/lang/ru/).

## [Unreleased]

## [0.28.0] — 2026-12-23

### Исправлено
- `fetchText` и `downloadArticle` не открывают внутренние адреса (localhost, частные сети, Tailscale, метаданные облака):
  ссылку даёт чужая страница или лента. Адрес проверяется при соединении, поэтому закрыты и редирект, и имя, за которым
  DNS отдаёт внутренний адрес. Отказ — исключение «внутренний адрес запрещён». В тексте ошибки сети теперь видна причина,
  а не только «fetch failed». Новая зависимость — `undici` 6, та же ветка, что внутри Node 22.

### Добавлено
- `createChat({ onEmpty })`: расход оплаченного пустого ответа (рассуждение съело `maxTokens`). Вызов, как и раньше, даёт
  `null`; без обработчика расход виден только в логе. Потребителю: передать `onEmpty`, который пишет строку в журнал с
  `ok: false`.
- `ops/diskclean/`: еженедельная очистка диска хоста от восстановимого (журнал systemd сверх 100 МБ, пакеты apt,
  кэш npm сверх 150 МБ, отключённые версии snap). Без `--apply` только показывает. Ставится отдельно от мониторинга:
  `sudo ops/diskclean/install.sh`, таймер включает `--enable`.

## [0.27.1] — 2026-12-22

### Исправлено
- `job_runs.alert_failed` ставит `install.sh` (`job_schedule.sql`), а не первый отказ доставки: ALTER мог не дождаться
  чужой блокировки, и следующая тревога глушилась.
- Недоставленный остаток `check.sh` ограничен и по длине, самые новые записи не теряются; обрезку текста `alert.sh`
  помечает «… (обрезано)».

## [0.27.0] — 2026-12-22

### Исправлено
- `ops/monitoring/alert.sh` проверяет ответ Telegram: сбой сети, 5xx и 429 — до трёх попыток, удалённая тема — отправка
  в General, итоговый отказ — код 1, stderr и строка в `journalctl -t monitoring`. Метка повтора при отказе снимается,
  следующая тревога того же юнита не глушится. Раньше любой отказ пропадал молча.
- Недоставленное не теряется: `check.sh` держит его в `/var/lib/monitoring/unsent` и повторяет следующим тактом,
  `runjob.sh` помечает прогон `job_runs.alert_failed` и не считает его доставленной тревогой (колонка создаётся сама
  при первом отказе).
- `alert.sh`: текст чистится от половин букв (`tail -c` в `runjob.sh` режет кириллицу, Telegram такой текст отвергает) и
  укорачивается до 3900 знаков.
- `ops/monitoring/check.sh`: непринятый пинг `HC_PING_URL` пишется в журнал.

## [0.26.0] — 2026-12-22

### Добавлено
- `ops/monitoring/hostload-cloudwatch.sh`: нагрузка сервера AWS по часам из CloudWatch для `HOSTLOAD_REMOTE` (progon
  бывает выключен, ssh к нему держал бы сторожа простоя). Ожидания диска в CloudWatch нет, колонка `iowait` в базу
  уходит пустой: сначала схема bds-overseer 0.29.1 (`iowait` может быть null), потом строка в `/etc/monitoring.env`.

## [0.25.0] — 2026-12-22

### Добавлено
- `ops/monitoring/hostload.sh`: нагрузка хоста по часам (процессор, ожидание диска, память, подкачка) в
  `health.host_load` общей базы — для графика равномерности нагрузки в утреннем отчёте. Раньше отчёт брал sar по ssh
  с Mac владельца: Mac спит — данных нет. Читаются готовые файлы sysstat, SQL уходит вместе с состоянием проверок.
  Хосты без своего `check.sh` — `HOSTLOAD_REMOTE`. Сначала схема bds-overseer 0.28.0 (`health.host_load`), потом код:
  без таблицы состояние проверок пишется, а в журнал идёт строка о сбое выгрузки.

### Изменено
- `ops/selfcheck.sh` запускает `pressure.test.sh`.

## [0.24.1] — 2026-12-22

### Исправлено
- `ops/monitoring/statesink.sh`: проверка, впервые появившаяся сразу не в норме, пишет строку в
  `health.check_events` (с пустым `prev`), и надзор шлёт по ней тревогу. Раньше новый ключ сменой не считался:
  22.12 на wsa100 `psi_mem=crit`, `psi_io=warn` и `load=warn` появились уже не в норме и промолчали. Новый ключ
  в норме по-прежнему молчит. Парное исправление для auto08 и ключей агентов — bds-overseer 0.25.1.

## [0.24.0] — 2026-12-22

### Добавлено
- `ops/monitoring/pressure.sh`: проверка перегрузки хоста, ключи `psi_mem`, `psi_io`, `swap`, `load`. 22.12 wsa100
  (3,8 ГБ памяти, десяток сессий агентов) работал с нагрузкой 12, давлением памяти 25 % и подкачкой, а `mem` был
  ok: свободные мегабайты были. Значения — средние за 5–15 минут, пороги в `/etc/monitoring.env` (README).
  Включена по умолчанию на всех хостах, `PRESSURE_OFF=1` выключает.

### Исправлено
- `ops/monitoring/agenthost.sh`: `agent:tasks_fresh` понимает голый клон (`FETCH_HEAD` в самом каталоге): очередь
  агентов с `AGENT_OS_USERS` обновляет `~/.agent-queue/git/<репо>.git`, прежний рабочий клон больше не обновляется.

## [0.23.1] — 2026-12-22

### Исправлено
- `ops/monitoring/ec2idle.sh`: ключ `ec2:<имя>` не мигает при работающем стенде. После ответа «занят» хост ещё
  `EC2_IDLE_GRACE_MIN` минут (45) считается занятым: прогоны идут с паузами, ssh открывается и закрывается, и
  22.12 ключ `ec2:progon` семь раз за утро уходил в warn «сторож простоя не сработал». Отметка последней
  занятости — `/var/lib/monitoring/ec2idle/<имя>.busy`, снимается при выключении инстанса; `CHECK_DRY` её не трогает.
- `ops/monitoring/agenthost.sh`: сбой копии ответа команды версий CLI (`head` вернул не 0) считается неполным
  ответом: в кэш он не идёт, проверка повторится на следующем такте (minor из ревью волны 3 мониторинга).

## [0.23.0] — 2026-12-19

### Добавлено
- `ops/monitoring/ec2idle.sh`: `EC2_IDLE_HARD_MAX_MIN` — потолок непрерывной работы инстанса. Включён дольше — warn
  по ключу `ec2:<имя>`, даже если команда занятости отвечает «занят» (сломанная проверка аренды или ssh держат
  хост включённым молча). Пусто или 0 — потолка нет, поведение прежнее.

## [0.22.0] — 2026-12-19

### Добавлено
- `ops/monitoring/agenthost.sh`, волна 3 плана мониторинга 12.12. Обе проверки включаются переменными в
  `/etc/monitoring.env`, без них `check.sh` работает как раньше; ключи идут под шаблон тени `agent:*`.
- `agent:cli` (MON-18): версии CLI агентов против закреплённых. Сверку делает команда хоста
  (`AGENT_CLI_CHECK_CMD`, bds-overseer `agent-run versions`), проверка читает статусы: расхождение — warn, команда
  не ответила — ok с пометкой. Ответ хранится в `AGENT_CLI_CACHE` и обновляется раз в `AGENT_CLI_CHECK_EVERY_MIN`
  (360 мин). Строки ответа не того вида в текст проверки не попадают.
- По ревью Codex (19.12, RUN 20261219T094412-wsa100-cc40): команда версий идёт под `timeout -k 5` с выводом в файл
  (не больше 4 КБ), а не в подстановку; в кэш попадает только полный ответ — код 0 или 1 и хотя бы одна строка
  нужного вида, обрыв и мусор повторяются на следующем такте; не больше 20 строк, поля до 24 знаков, текст проверки
  ограничен; кэш пишется через `mktemp` с правами 600, каталог создаётся; файл «из будущего» обновляется; пути
  отметок очереди разбираются без раскрытия шаблонов.
- `agent:queue_tick`: отметка прохода очереди заданий (`AGENT_QUEUE_TICK_FILES`) не обновлялась дольше
  `AGENT_QUEUE_TICK_MAX_MIN` (20 мин) — warn. Строка в crontab (`agent:queue_cron`) есть и тогда, когда очередь не
  проходит: сломано окружение, завис замок, остановлен cron.

## [0.21.0] — 2026-12-18

### Добавлено
- `ops/monitoring`: пробы волны 2 плана мониторинга 12.12. Все включаются переменными в `/etc/monitoring.env`, без них
  `check.sh` работает как раньше.
- `netprobe.sh` (MON-09, MON-13): `ports:<имя>` — порты соседнего хоста против эталона (`PORT_PROBES`, открыты или
  закрыты), `pgremote:<имя>` — `pg_isready` чужого Postgres (`PG_PROBES`), `mcp:<имя>` — MCP-шлюз снаружи
  (`MCP_PROBES`): код ответа без секрета и, если задан файл секрета, `initialize` с ним. Секрет в текст проверки и
  подсказку не попадает.
- `ec2idle.sh` (MON-09): `ec2:<имя>` — инстанс EC2 включён дольше `EC2_IDLE_MAX_MIN` (120) и не занят. Только
  `describe-instances`: хост проверка не останавливает и не будит.
- `tgpoll.sh` (MON-11): `tg_poll_errors:<бот>` — ошибки опроса Telegram за час по журналу юнита или логу, Conflict —
  crit; `tg_poll_age:<бот>` — возраст файла-отметки удачного опроса. Сам `getUpdates` проверка не зовёт.
- `feeds.sh` (MON-12): `feeds_down:<сайт>` — в последнем такте сборщика упало больше половины лент (`sat.runs.stats`).

- По ревью Antigravity (18.12, круг 1): секрет MCP-шлюза идёт в `curl` со stdin (`-K -`), а не в argv; ошибка DNS или
  маршрута в `ports:` — warn в обоих режимах, адрес из конфига не подставляется в текст команды; Conflict считается
  только по ошибке опроса Telegram; запрос `feeds.sh` с таймаутом и приведением типов под `CASE`, служебный ключ
  `feeds_down:_db` попадает под шаблон тени и возвращается в ok; записи конфигурации разбираются без globbing, с
  IPv6 в скобках и предупреждением о кривой записи.
- По ревью, круг 2: многострочные значения переменных читаются целиком; «закрыт» в `ports:` — только отказ и таймаут
  соединения, имя сначала разрешается отдельно, текст ошибки не зависит от локали; перевод строки в адресе шлюза не
  становится опцией `curl`, файл секрета с CRLF читается; пустые скобки адреса и нечисловой таймаут — не ошибка.

## [0.20.0] — 2026-12-18

### Добавлено
- `ops/monitoring`: профиль хоста агентов без Postgres — `install.sh --lite` и `MONITORING_NO_DB=1` (план
  мониторинга 12.12, MON-08, F-03). `check.sh` пропускает проверку `pg`, сторож задач и `host_checks`; такт 7 минут,
  чтобы остановленный юнит был виден быстрее 620 с. Для wsa100 и gate02.
- `agenthost.sh`: ключи `agent:orphaned` (запуск `agent-run` с `.running`, а процесса нет), `agent:pending`
  (`.pending` старше часа — запись не дослана в журнал), `agent:queue_cron` (строка `agent-queue` в crontab),
  `agent:tasks_fresh` (последний fetch checkout `agent-tasks`). Включаются переменными `AGENT_*`.
- `statesink.sh`: состояние хоста без надзора уходит в `health.check_state` с `host` — `check.sh` собирает SQL и
  отдаёт его команде `MONITORING_STATE_SINK`. Смены уровня пишутся в `health.check_events`, как у надзора.
- `MONITOR_SHADOW`: шаблоны ключей «в тени» — смена состояния пишется в журнал и state, в Telegram не уходит.

- По ревью Antigravity (18.12): в drop-in таймера сброс `OnUnitActiveSec=` стоит первой строкой (пустое значение
  стирает весь список таймеров, `OnBootSec` пропадал); шаблоны `MONITOR_SHADOW` не раскрываются именами файлов
  рабочего каталога; `.running` считается обрывом только с целым PID > 0 и возрастом от 2 минут
  (`AGENT_ORPHAN_GRACE_MIN`); пропавший каталог из `AGENT_RUNS_DIRS` виден, `agent:pending` пишется всегда;
  crontab читается без SIGPIPE под `pipefail`. Сквозной тест профиля без БД и тени — `checklite.test.sh`.

### Отменено
- Коммит 1dce00a «общая база на несколько хостов и сторож чужой тишины» (`MON_DB_URL`, `MONITOR_REMOTE_HOSTS`,
  `remote_writer_setup.sh`) попал в main прямым пушем без PR и ревью и в 0.20.0 не входит. Ревью Antigravity (18.12,
  запуск `20261218T102406-gate02-bd1b`): `alter table` с `AccessExclusiveLock` на каждом запуске `runjob.sh` на auto08,
  `jobs.sh` без фильтра по `host`, общий пароль роли и правка `pg_hba.conf` без проверок, пароль в argv. Исходный
  коммит сохранён в ветке `chore/monitoring-env-template` (d648209); возвращать — отдельным PR с исправлениями.

### Изменено
- Полный профиль (auto08) не меняется: новые ветки включаются только переменными в `/etc/monitoring.env`.

## [0.19.0] — 2026-12-17

### Добавлено
- `ops/monitoring/jobs.sh`: ключ `job:<имя>` учитывает провалы подряд после последнего успеха. Не меньше порога —
  warn, вдвое больше — crit; в ключ идёт худшее из просрочки и провалов. Порог — новая колонка
  `job_schedule.fail_threshold` (`job_schedule.sql`, ставит `install.sh`); пусто — 3, для задач с ритмом от
  240 минут — 1. Зачем: разовая тревога `runjob` не меняла состояние, и упавшая задача не попадала в
  `check_events`, Watcher и «Сломалось», пока не наступала просрочка (план мониторинга 12.12, MON-03, F-02).
  Без колонки (SQL не применён) действует порог по умолчанию. Тесты без БД — `jobs.test.sh`, в selfcheck и CI.
- По ревью Antigravity (17.12): `install.sh` применяет `job_schedule.sql` из `/opt/monitoring` (клон в домашнем
  каталоге пользователю postgres не виден, миграция молча не ставилась), печатает причину сбоя и отличает
  «таблицы нет» от «применено»; ограничение `fail_threshold > 0` именованное и ставится отдельно от колонки.
  Миграция и запрос `jobs_rows` проверены на PostgreSQL 16: пустая база, повторная установка, провалы подряд.

### Изменено
- Задача без единого успеха, но с провалами, больше не «ok — прогонов ещё не было»: считается по порогу провалов.
- Число сообщений не растёт: `runjob` по-прежнему шлёт одну тревогу на падение, `check.sh` — одну при смене
  уровня ключа. После раскатки ключи уже падающих задач сменят уровень один раз.

## [0.18.0] — 2026-12-12

### Добавлено
- `toolkit-wp update --type T --id N --content-file F|- [--title X] [--featured-media N] [--meta-json '{}']
  [--only-accepted-meta]` → `id`, `link`. Поверх `updateEntry`: тело, обложка и meta живой записи; slug и статус
  не трогает, без `--title` заголовок остаётся как есть. Нужно режиму rewrite Wiki: переписанная статья уходит в
  тот же пост, URL не меняется.
- `toolkit-wp trash --type T --id N` → `id` и `wp.trashEntry(id, creds)`: DELETE без `force`, запись уходит в
  корзину и восстанавливается из админки. Ответ не со статусом `trash` — ошибка. Для черновика-превью rewrite.

### Изменено
- `toolkit-wp create`: `--featured-media` не целое число — код 2 (раньше уходил `NaN`).

## [0.17.0] — 2026-12-12

### Добавлено
- `ops/monitoring/envread.sh`: ключ `env:<пользователь>` — `/etc/<имя>.env` читается пользователем `<имя>`
  (`runuser -u <имя> -- test -r`), иначе crit с подсказкой про `640 root:<имя>`. Файлы находятся сами: env, для
  которых в системе есть одноимённый пользователь; `MONITOR_ENV_FILES` задаёт список явно, `MONITOR_ENV_SKIP`
  исключает. Зачем: 11.12 18:45 bds-offers упал на `Permission denied` после ручной правки env, и сбой висел до
  следующего такта (план мониторинга 12.12, MON-02, F-01). Не от root проверка не идёт (warn `env`, без ложных
  crit); crit по одному файлу пользователя не перекрывается ok по другому. Перед раскаткой — `sudo CHECK_DRY=1
  /opt/monitoring/check.sh | grep ^env`, лишние системные env — в `MONITOR_ENV_SKIP`. Тесты без root —
  `envread.test.sh`, в selfcheck и CI.

## [0.16.1] — 2026-12-01

### Изменено
- `wp`: `updateEntry` — `title` необязателен. Не задан — заголовок записи не отправляется и остаётся как есть.
  Нужно bds-satellites для замены ссылок на курсы в опубликованных постах: заголовок мог поправить автор в WP.

## [0.16.0] — 2026-11-26

### Добавлено
- `llm`: `createChat({ throwOn })` — коды, на которых вызов бросает `ChatHttpError` (`status`, `body` — текст
  провайдера до 500 символов) вместо `null`, без повторов. Для `[401, 402, 403]`: 24–26.11 у OpenRouter кончился
  баланс, а bds-satellites видел только «модель не ответила после повторов» — код 402 терялся. Без `throwOn`
  поведение прежнее.
- `llm`: в логе отказа теперь код и текст провайдера (`HTTP 402: This request requires more credits…`), а не
  только код. `providerMessage(body)` — `error.message` из JSON OpenRouter/OpenAI, иначе тело как есть.
- `ops/monitoring/openrouter.sh`: сторож `openrouter_credits` — остаток баланса OpenRouter по `GET /api/v1/credits`,
  warn меньше $5, crit меньше $1 (`OPENROUTER_WARN_USD`, `OPENROUTER_CRIT_USD`). Включается `OPENROUTER_KEY_FILE`
  в `/etc/monitoring.env`; ключ уходит в curl через stdin. 401/403 — warn: по документации нужен management-ключ.
  Тесты без сети — `ops/monitoring/openrouter.test.sh`, в selfcheck и CI.

## [0.15.0] — 2026-11-23

### Добавлено
- `llm`: `ChatRequest.user` принимает части сообщения `ChatContentPart[]` (`text`, `image_url`, `video_url`)
  в формате OpenAI/OpenRouter. Нужно bds-satellites: Gemini через OpenRouter читает видео YouTube по ссылке,
  когда сам YouTube отвечает серверам в AWS «Sign in to confirm you're not a bot». Строка работает как раньше.

## [0.14.1] — 2026-11-17

### Исправлено
- `ops/monitoring/check.sh`: владелец базы `$MONITORING_DB` получает `select` на `host_checks`. Таблицу создаёт
  `postgres`, и недельный отчёт stack-radar (роль `stackradar`) падал в разделе «Хост»: `permission denied for
  table host_checks` (17.11). Выдача идёт на каждом запуске, отдельной миграции нет.

## [0.14.0] — 2026-11-16

### Добавлено
- `llm`: `ChatResult.model` — модель из ответа провайдера (у OpenRouter с fallback бывает не та, что запрошена);
  при попадании в кэш — запрошенная. Нужна журналу расхода (bds-content ADR 0001, шаг 5c).
- `llm`: `usageCostUsd(usage)` — стоимость запроса в $: `usage.cost` (OpenRouter), `cost_in_usd_ticks`
  (xAI, 1e10 тиков в долларе) или `cost_in_nano_usd`. Раньше у xAI `costUsd` всегда был 0.

## [0.13.0] — 2026-11-16

### Добавлено
- Журнал расхода LLM (bds-content ADR 0001, п. 5, шаг 5b; таблица `llm.calls` — bds-content `sql/llm_ledger.sql`):
  - `llm`: `createLedger({ project, query, warn })` — `record({ stage, model, provider, site, ref, usage, cached, ok,
    modelsVersion })`. Запрос к БД передаётся параметром (`pool.query`), драйвер не нужен. Без `query` журнал
    выключен; сбой базы — предупреждение, не исключение. Ответ из кэша пишется с cost 0.
  - `ops/lib/llm_ledger.sh` для bash: `llm_ledger_log <stage> <model> [key=value ...]` и
    `llm_ledger_from_openrouter <stage> <ответ.json>` (модель, токены и cost из ответа OpenRouter). DSN —
    `LLM_LEDGER_DB_URL` или `LLM_LEDGER_DB_URL_FILE`; значения уходят в psql переменными, не склейкой SQL.
    Всегда код 0. Тесты без базы — `ops/lib/llm_ledger.test.sh`, в selfcheck и CI.

## [0.12.0] — 2026-11-16

### Добавлено
- Модуль `@techfriends-eng/toolkit/visuals` (bds-content ADR 0001, п. 4c), перенесён из bds-satellites
  `src/lib/visuals` вместе с тестами: `renderScheme` (Mermaid → JPG или PNG по расширению, R5 — перерисовка LR
  для вертикальной схемы), `finalizePreview`, `forceLR`, `generatePreview` (OpenRouter, fallback моделей,
  расход), `parseVisuals` (превью и схемы из `_meta.md`). Команды выполняет `Runner`: `dockerRunner` (контейнер
  с uid хоста, спутники) или `localRunner` (образ wiki_visualizer). Палитра сайта остаётся в проекте: приходит
  готовыми `decorate` и `config`. Новые опции: `width` (`-w` mmdc 11.x), `scale`, `size`, `stripMeta`.
- CLI `toolkit-visuals render` для bash (wiki_visualizer): предупреждение R5 в stderr, если схема осталась
  выше, чем шире.

## [0.11.0] — 2026-11-16

### Добавлено
- CLI `toolkit-wp` (`bin`, `src/cli/wp.ts`) над модулем `wp` для bash-проектов (handbook ADR 0002; bds-content
  ADR 0001, п. 4b): `find`, `status`, `create` (всегда draft, `--only-accepted-meta` сверяет meta со схемой
  REST), `publish [--date-gmt]`, `dates`, `upload-media`, `meta-keys`, `categories`, `raw-content`, `count`.
  Вывод построчный, как у `wordpress.sh` wiki_visualizer. Креды — только файлами, тело — файлом или stdin.
  Коды выхода: 1 — ошибка WP или «не найдено», 2 — аргументы.
- `wp`: `publishEntry(id, creds, { dateGmt })` — публикация с датой, `future` принимается; `entryDates(after,
  creds)` — даты publish и future постранично; `matchCategories(text, { rootId, linkPattern, max })` — рубрики
  по словам текста; `rawContent(id, creds)` — `content.raw`; `countEntries(status, creds)` — число из
  `X-WP-Total`. Название рубрики сравнивается без учёта регистра и для кириллицы (в jq-версии
  `ascii_downcase` кириллицу не понижал).

## [0.10.0] — 2026-11-16

### Добавлено
- `ops/pin_lag.sh [package.json] [max]` — проверка, что пин `@techfriends-eng/toolkit#vX.Y.Z` потребителя отстаёт
  от последнего тега не больше чем на `max` (по умолчанию 2; правило bds-content ADR 0001, п. 7). Теги — через
  `git ls-remote`, без npm и токена: репо публичный. Выход 1 — отставание больше допуска, 2 — пин не найден или
  теги недоступны. Тесты без сети — `ops/pin_lag.test.sh`, в selfcheck и CI.

## [0.9.1] — 2026-11-16

### Исправлено
- `alert.sh`: `ALERT_PROXY` из `/etc/monitoring.env` — тревога идёт через HTTP-прокси. С supan8n (Yandex Cloud)
  `api.telegram.org` напрямую не отвечает (таймаут), тестовая тревога 0.9.0 не дошла; через прокси gate01 по
  Tailscale (`100.64.199.60:8888`, им же пользуется n8n) `getMe` отвечает.

## [0.9.0] — 2026-11-16

### Добавлено
- `install.sh --alert-only`: только тревога об отказе юнита (`alert.sh`, `alert@.service`), без проверок и `runjob`,
  которым нужен Postgres на хосте. Для supan8n, где Postgres живёт в Docker Supabase (вариант А автора 2026-11-16).

## [0.8.0] — 2026-11-16

### Изменено
- Мониторинг: тишина = норма (bds-content ADR 0001 п. 9, решения автора 2026-11-15). В Telegram уходит
  только смена проверки на warn/crit. Возврат в норму пишется в журнал (`logger -t monitoring`) и в
  `host_checks`, человеку не шлётся.

### Удалено
- Ежедневная сводка `host-summary.service`/`.timer` (09:00 МСК) на всех хостах. `install.sh` отключает и
  удаляет её при переустановке. Сводка по запросу осталась: `check.sh --summary`.

## [0.7.0] — 2026-11-03

### Добавлено
- `wp`: `ensureTags(names)` — id меток по именам, недостающие создаются (`term_exists` тоже даёт id).
- `wp`: необязательные `tags` у `createEntry` и `updateEntry`.
- `wp`: `restMetaKeys()` — ключи `meta`, которые тип записи принимает через REST. Без mu-плагина с
  `register_post_meta` поля Yoast WordPress молча выбрасывает, и по этому списку это видно до записи.

### Миграция
- Не требуется: без новых параметров запросы не меняются.

## [0.6.2] — 2026-11-02

### Добавлено
- `wp`: необязательный `featuredMedia` у `updateEntry`. Раньше обложка ставилась только при создании записи,
  и повторная публикация не могла её добавить.

### Миграция
- Не требуется: без параметра обложка записи не меняется.

## [0.6.1] — 2026-11-02

### Добавлено
- `ingest`: необязательный параметр `maxChars` у `htmlToArticleText`. Длинная статья больше не режется
  на 24 000 знаков, если вызывающему нужен весь текст.

### Миграция
- Не требуется: без параметра лимит прежний.

## [0.6.0] — 2026-10-31

### Добавлено
- `llm`: `ChatRequest.body` — дополнительные поля тела запроса провайдера (например,
  `reasoning: {effort}` у OpenRouter: рассуждение Claude 5 выключить нельзя, а `reasoning.max_tokens`
  модель не соблюдает, см. handbook `gotchas/llm.md#claude5-reasoning`).
- `llm`: `completeDetailed(req)` — текст, `finishReason` (`length` — ответ обрезан) и расход: токены,
  токены рассуждения, стоимость `usage.cost`. Обрезанный ответ в кэш не пишется.

### Миграция
- Не требуется: `complete()` работает как раньше.

## [0.5.0] — 2026-10-20

### Изменено
- `ops/monitoring`: утренняя сводка сгруппирована по категориям (`summary.sh`). Проблемы — целиком с
  подсказкой, остальное — одной строкой на группу, задачи cron — «N/M в срок», итог «🟢 N/N в норме»
  или «🔴 x · 🟡 y · 🟢 z». Группы проверок проектов — `MONITOR_GROUPS`, без них — «Прочее».
  Короткое «ок» для малоинформативных проверок — `MONITOR_QUIET`.
- `CHECK_DRY=1 check.sh --summary` печатает сводку вместо отправки.
- `install.sh` ставит `summary.sh`; `selfcheck.sh` гоняет bash-тесты `ops/`.

### Миграция
- Переустановить комплект: `sudo ops/monitoring/install.sh` (без `summary.sh` рядом `check.sh` не стартует).
- По желанию — `MONITOR_GROUPS` и `MONITOR_QUIET` в `/etc/monitoring.env` (пример в README).

## [0.4.1] — 2026-10-05

### Добавлено
- `TgUpdate.channel_post`; `fromChat` проверяет и посты канала (нужно командному поллеру stack-radar).

## [0.4.0] — 2026-10-05

### Добавлено
- `ops/lib/tg.sh` — Telegram для bash-проектов с тестами без сети (`ops/lib/tg.test.sh`): тема только если
  задана, подписи через `--form-string`, ошибка Telegram — код 1, а не «null».
- `ops/monitoring`: `check.sh` с подключаемыми проверками проектов (`checks.d/*.sh`), списки юнитов и репо
  в `MONITOR_UNITS`/`MONITOR_REPOS`, режим `CHECK_DRY=1`; юниты таймеров; `install.sh`.

### Изменено
- `runjob.sh`, `alert.sh`: имя хоста в сообщениях — `MONITOR_NAME` (по умолчанию `hostname`).


## [0.3.0] — 2026-10-04

### Добавлено
- `wp`: `createWp` — клиент WordPress REST с типом записи параметром (posts, encyclopedia).
- `filter`: `createTopicMatcher` — механизм профильного фильтра тем; темы и бизнес-правила — в проекте.
- `llm`: `createChat` — OpenAI-совместимый вызов с повторами (429/5xx/сеть, пауза 15 с × n) и
  подключаемым кэшем; окончательный отказ — `null`.
- `telegram`: карточки (`callbackData`, `parseCallback`, `inlineKeyboard`, `markedText`, `closeCard`) и
  ядро поллера (`createPoller`, `fromChat`).

### Добавлено
- RUNBOOK (выпуск версии, установка в проекте), `ops/selfcheck.sh` (гейт одной командой),
  `deploy/toolkit.env.example` — переменные, которые читают модули.

## [0.2.0] — 2026-10-04

### Изменено
- `ops/monitoring`: имя БД задаётся `MONITORING_DB` (по умолчанию `stackradar`, как на auto08); убраны имя
  и IP хоста, домен консоли — комплект годится для любого хоста. Репо стал публичным.
- CI: gitleaks бинарником вместо `gitleaks-action` (тому для репо организации нужна лицензия).

## [0.1.0] — 2026-10-03

### Добавлено
- `telegram`: `createTelegram` (новый, с темами и нарезкой), `splitTelegram`, `escapeHtml`,
  `verdictOf`/`verdictForCard` — из stack-radar.
- `ingest`: разбор RSS/Atom и t.me/s, загрузка с лимитами, свежесть, дедуп URL — из stack-radar.
- `llm`: ключ кэша с версией промпта. Переменная переименована: `XAI_PROMPT_VERSION` → `LLM_PROMPT_VERSION`.
- `db`: мигратор и план миграций — из stack-radar.
- `config`: `readSecret`.
- `async`: `singleFlight`.
- `ops/monitoring`: `runjob.sh`, `alert.sh`, `alert@.service`, `req_mon.md` — копия из stack-radar.
