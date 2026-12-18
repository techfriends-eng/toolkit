#!/usr/bin/env bash
# Проверка состояния хоста. Запускается таймером раз в 15 минут (host-check.timer).
# Тревога уходит в Telegram только при СМЕНЕ состояния проверки на warn/crit (handbook gotchas/monitoring.md#state-change);
# возврат в норму пишется в журнал (logger -t monitoring) и host_checks.
#   --summary      сводка по всем проверкам независимо от состояния (по запросу; ежедневного таймера нет с 0.8.0)
#   CHECK_DRY=1    только напечатать результаты (имя=уровень|значение) и выйти: без тревог и записи состояния
#   CHECK_DRY=1 --summary   напечатать сводку вместо отправки
#
# Общие проверки — здесь. Проверки проектов — подключаемые файлы $CHECKS_DIR/*.sh (лежат в репо
# своих проектов, ops/checks.d/), им доступны note, grade, grade_low и $DB.
#
# /etc/monitoring.env:
#   MONITORING_DB   БД с job_runs/job_schedule/host_checks (по умолчанию stackradar); порог провалов — jobs.sh
#   MONITOR_UNITS   юниты, которые обязаны быть активны (через пробел)
#   MONITOR_REPOS   рабочие деревья git, где ищутся незапушенные коммиты (через пробел)
#   MONITOR_NAME    имя хоста в сообщениях (по умолчанию hostname)
#   CONSOLE_URL, CONSOLE_EXPECT (по умолчанию 401), CERT_PATH, HC_PING_URL — проверка выключена, если пусто
#   OPENROUTER_KEY_FILE, OPENROUTER_WARN_USD (5), OPENROUTER_CRIT_USD (1) — баланс OpenRouter, см. openrouter.sh
#   MONITOR_ENV_FILES, MONITOR_ENV_SKIP — какие /etc/<svc>.env проверять на чтение, см. envread.sh
#   MONITORING_NO_DB=1   хост без Postgres (wsa100, gate02; MON-08): без проверки pg, сторожа задач и host_checks
#   MONITOR_SHADOW       шаблоны ключей через пробел (agent:* mcp:*): смена состояния пишется в журнал и state,
#                        но в Telegram не уходит — «тень» для новых проверок. Глушится только Telegram:
#                        crit в тени по-прежнему даёт worst=crit и /fail в healthchecks.io
#   MONITORING_HOST, MONITORING_STATE_SINK — выгрузка состояния в health.check_state, см. statesink.sh
#   AGENT_RUNS_DIRS, AGENT_QUEUE_CRON_USERS, AGENT_TASKS_CHECKOUTS — проверки хоста агентов, см. agenthost.sh
set -uo pipefail
# MONITORING_ENV_FILE="" (пусто) отключает чтение env хоста — для тестов; без двоеточия, чтобы пустое значение работало.
ENV_FILE=${MONITORING_ENV_FILE-/etc/monitoring.env}
# shellcheck source=/dev/null  # env хоста, в репо его нет
[ -n "$ENV_FILE" ] && [ -f "$ENV_FILE" ] && . "$ENV_FILE"

DB="${MONITORING_DB:-stackradar}"
NAME="${MONITOR_NAME:-$(hostname)}"
CHECKS_DIR="${CHECKS_DIR:-/opt/monitoring/checks.d}"
STATE_DIR=${MONITORING_STATE_DIR:-/var/lib/monitoring} # переопределяется только в тестах
ALERT_CMD=${MONITORING_ALERT_CMD:-/opt/monitoring/alert.sh} # то же
STATE="$STATE_DIR/state"
SUMMARY_MODE=0
[ "${1:-}" = "--summary" ] && SUMMARY_MODE=1
# shellcheck source=/dev/null  # рядом с check.sh
. "$(dirname "$0")/summary.sh"

declare -A SEV VAL HINT
worst=ok

note() { # имя severity значение подсказка
  SEV[$1]=$2
  VAL[$1]=$3
  HINT[$1]=${4:-}
  if [ "$2" = crit ]; then
    worst=crit
  elif [ "$2" = warn ] && [ "$worst" != crit ]; then worst=warn; fi
}

grade() { # значение порог_warn порог_crit -> ok|warn|crit (больше = хуже)
  local v=$1 w=$2 c=$3
  if [ "$v" -ge "$c" ] 2>/dev/null; then
    echo crit
  elif [ "$v" -ge "$w" ] 2>/dev/null; then
    echo warn
  else echo ok; fi
}

grade_low() { # значение порог_warn порог_crit -> ok|warn|crit (меньше = хуже)
  local v=$1 w=$2 c=$3
  if [ "$v" -le "$c" ] 2>/dev/null; then
    echo crit
  elif [ "$v" -le "$w" ] 2>/dev/null; then
    echo warn
  else echo ok; fi
}

# Куда писать историю и от чьего имени. На auto08 база локальная, пишет её владелец. Удалённый
# хост (wsa100, gate02) своего Postgres не имеет и своего бота не получает по замыслу: он ходит
# по Tailscale ролью только на вставку (MON_DB_URL в /etc/monitoring.env), а тревогу за него шлёт
# auto08 проверкой remote:<хост>. Схему заводит только владелец: у вставляющей роли прав на DDL нет.
MON_HOST="${MON_HOST:-${MONITOR_NAME:-$(hostname -s)}}"
if [ -n "${MON_DB_URL:-}" ]; then
  psql_db() { psql -qtAX "$MON_DB_URL" "$@"; }
  DB_OWNER=0
else
  psql_db() { sudo -u postgres psql -qtAX -d "$DB" "$@"; }
  DB_OWNER=1
fi

# --- юниты, которые обязаны быть активны -------------------------------------
for u in ${MONITOR_UNITS:-}; do
  if systemctl is-active --quiet "$u"; then
    note "unit:$u" ok "active"
  else
    note "unit:$u" crit "$(systemctl is-active "$u" 2>&1)" "sudo systemctl status $u --no-pager"
  fi
done

# --- диск --------------------------------------------------------------------
disk=$(df --output=pcent / | tail -1 | tr -dc '0-9')
note disk "$(grade "$disk" 75 88)" "${disk}%" "du -xh --max-depth=2 / | sort -h | tail -20"

# --- память ------------------------------------------------------------------
mem=$(free -m | awk '/^Mem:/{print $7}')
note mem "$(grade_low "$mem" 300 120)" "${mem} МБ доступно" "ps aux --sort=-%mem | head"

NO_DB=${MONITORING_NO_DB:-}
if [ -z "$NO_DB" ]; then
  # --- Postgres ----------------------------------------------------------------
  t0=$(date +%s)
  if psql_db -c 'select 1' >/dev/null 2>&1; then
    t=$(($(date +%s) - t0))
    note pg "$(grade "$t" 2 8)" "select 1 за ${t} с"
  else
    note pg crit "нет соединения" "sudo systemctl status postgresql --no-pager"
  fi

  # --- задачи по расписанию: пропуск запуска и провалы подряд (MON-03) ---------
  # Просрочка — два и четыре интервала job_schedule; провалы подряд — порог fail_threshold. Логика — jobs.sh.
  # shellcheck source=/dev/null  # рядом с check.sh
  . "$(dirname "$0")/jobs.sh"
  jobs_check
fi

# --- сертификат --------------------------------------------------------------
left=""
if [ -n "${CERT_PATH:-}" ]; then
  if [ -r "$CERT_PATH" ] || sudo test -r "$CERT_PATH"; then
    end=$(sudo openssl x509 -enddate -noout -in "$CERT_PATH" 2>/dev/null | cut -d= -f2)
    left=$((($(date -d "$end" +%s) - $(date +%s)) / 86400))
    note cert "$(grade_low "$left" 21 7)" "${left} дн." "sudo certbot renew --dry-run"
  else
    note cert warn "файл сертификата не прочитан"
  fi
fi

# --- консоль снаружи ---------------------------------------------------------
code=""
if [ -n "${CONSOLE_URL:-}" ]; then
  expect="${CONSOLE_EXPECT:-401}"
  code=$(curl -s -o /dev/null -m 15 -w '%{http_code}' "$CONSOLE_URL" || echo 000)
  if [ "$code" = "$expect" ]; then
    note console ok "$code (ожидаемый ответ)"
  elif [ "$code" = "000" ]; then
    note console crit "нет ответа" "sudo systemctl status nginx --no-pager"
  else
    note console warn "код $code вместо $expect" "sudo nginx -t"
  fi
fi

# --- баланс OpenRouter ------------------------------------------------------
if [ -n "${OPENROUTER_KEY_FILE:-}" ]; then
  # shellcheck source=/dev/null  # рядом с check.sh
  . "$(dirname "$0")/openrouter.sh"
  openrouter_check
fi

# --- env сервисов читается их пользователями (MON-02) ------------------------
if [ -r "$(dirname "$0")/envread.sh" ]; then
  # shellcheck source=/dev/null  # рядом с check.sh
  . "$(dirname "$0")/envread.sh"
  envread_check
fi

# --- хост агентов: очередь, задания, оборванные и недосланные запуски (MON-08) ---
if [ -n "${AGENT_RUNS_DIRS:-}${AGENT_QUEUE_CRON_USERS:-}${AGENT_TASKS_CHECKOUTS:-}" ]; then
  # shellcheck source=/dev/null  # рядом с check.sh
  . "$(dirname "$0")/agenthost.sh"
  agenthost_check
fi

# --- код мимо репозитория ----------------------------------------------------
# Код, который живёт только на хосте, теряется вместе с хостом. Считаем две беды:
# неотправленные коммиты (нужен upstream у ветки, @{u}) и незакоммиченные правки
# вместе с неотслеживаемыми файлами.
#
# Вторую половину добавили 26.11: на auto08 правка ops/publish-due.sh и новый
# ops/claim-news.sh пролежали три дня, а проверка всё это время была зелёной -
# она считала только коммиты. Pre-commit запрещает коммит на хосте выката, но
# править файлы не мешает, поэтому грязное дерево там и есть главный сигнал.
unpushed_total=0
unpushed_where=""
dirty_total=0
dirty_where=""
for repo in ${MONITOR_REPOS:-}; do
  [ -d "$repo/.git" ] || continue
  n=$(git -C "$repo" rev-list --count '@{u}..HEAD' 2>/dev/null || echo 0)
  n=${n:-0}
  if [ "$n" -gt 0 ] 2>/dev/null; then
    unpushed_total=$((unpushed_total + n))
    unpushed_where="$unpushed_where $(basename "$repo"):$n"
  fi
  # --porcelain считает и изменённые отслеживаемые, и новые файлы; игнорируемое
  # (сборка, node_modules) сюда не попадает - его прячет .gitignore.
  d=$(git -C "$repo" status --porcelain 2>/dev/null | grep -c . || true)
  d=${d:-0}
  if [ "$d" -gt 0 ] 2>/dev/null; then
    dirty_total=$((dirty_total + d))
    dirty_where="$dirty_where $(basename "$repo"):$d"
  fi
done
if [ -n "${MONITOR_REPOS:-}" ]; then
  if [ "$unpushed_total" -eq 0 ] && [ "$dirty_total" -eq 0 ]; then
    note git_unpushed ok "всё отправлено, деревья чистые"
  else
    msg=""
    [ "$unpushed_total" -gt 0 ] 2>/dev/null && msg="$unpushed_total коммитов не в origin -$unpushed_where"
    if [ "$dirty_total" -gt 0 ] 2>/dev/null; then
      [ -n "$msg" ] && msg="$msg; "
      msg="$msg$dirty_total файлов вне коммита -$dirty_where"
    fi
    note git_unpushed warn "$msg" \
      "git -C <репо> status -sb; git -C <репо> log --oneline @{u}..HEAD"
  fi
fi

# --- проверки проектов -------------------------------------------------------
for plugin in "$CHECKS_DIR"/*.sh; do
  [ -r "$plugin" ] || continue
  # shellcheck source=/dev/null
  . "$plugin"
done

# --- ошибки в журнале за час -------------------------------------------------
# Только err и выше, без фонового шума: sshd ловит сканы, networkctl ругается на исчезнувшие veth docker.
errs=$(journalctl -p err --since '-1 hour' --no-pager 2>/dev/null |
  grep -vcE 'sshd|networkctl|kex_exchange_identification' || true)
errs=${errs:-0}
note journal "$(grade "$errs" 10 60)" "${errs} ошибок в журнале за час" "sudo journalctl -p err --since '-1 hour' --no-pager"

# --- чужие хосты: пишут ли они свои проверки ---------------------------------
# Хост, переставший писать, иначе выглядел бы как «всё хорошо»: своих тревог у него нет по замыслу,
# и его тишина ничем не отличается от спокойной работы. Поэтому смотрим возраст последней строки:
# по умолчанию два интервала на предупреждение, четыре на тревогу.
if [ "$DB_OWNER" = 1 ] && [ -n "${MONITOR_REMOTE_HOSTS:-}" ]; then
  for rh in ${MONITOR_REMOTE_HOSTS}; do
    rh_age=$(psql_db -c "select coalesce(round(extract(epoch from now() - max(checked_at))/60)::int, 99999)
                           from host_checks where host = '${rh//\'/}'" 2>/dev/null)
    rh_age=${rh_age:-99999}
    if [ "$rh_age" -ge 99999 ] 2>/dev/null; then
      note "remote:$rh" warn "проверок от хоста ещё не было" "ssh $rh 'sudo /opt/monitoring/check.sh'"
    else
      note "remote:$rh" "$(grade "$rh_age" "${REMOTE_WARN_MIN:-45}" "${REMOTE_CRIT_MIN:-90}")" \
        "последняя проверка ${rh_age} мин назад" \
        "ssh $rh 'systemctl status host-check.timer --no-pager; sudo /opt/monitoring/check.sh'"
    fi
  done
fi

if [ -n "${CHECK_DRY:-}" ]; then
  [ "$SUMMARY_MODE" = 1 ] && { render_summary; exit 0; }
  for k in $(printf '%s\n' "${!SEV[@]}" | sort); do echo "$k=${SEV[$k]}|${VAL[$k]}"; done
  exit 0
fi

# --- сравнение с прошлым состоянием ------------------------------------------
mkdir -p "$STATE_DIR"
touch "$STATE"
changed=""
shadowed() { # ключ -> 0, если он под шаблоном MONITOR_SHADOW
  local pat
  local -a pats
  # read -ra, а не «for pat in $MONITOR_SHADOW»: иначе шаблон раскрылся бы именами файлов рабочего каталога.
  read -ra pats <<<"${MONITOR_SHADOW:-}"
  # shellcheck disable=SC2254  # шаблон и должен сопоставляться с ключом
  for pat in "${pats[@]}"; do case "$1" in $pat) return 0 ;; esac; done
  return 1
}
: >"$STATE_DIR/state.new"
for k in "${!SEV[@]}"; do
  echo "$k=${SEV[$k]}" >>"$STATE_DIR/state.new"
  prev=$(grep -m1 "^$k=" "$STATE" 2>/dev/null | cut -d= -f2)
  cur=${SEV[$k]}
  [ "$prev" = "$cur" ] && continue
  if [ "$cur" = ok ] && [ -n "$prev" ]; then
    # Тишина = норма (bds-content ADR 0001 п. 9, решение автора 2026-11-15): возврат в норму — информация
    # для системы, а не для человека. Пишется в журнал и host_checks, в Telegram не уходит.
    logger -t monitoring "${NAME}: ${k} снова в норме — ${VAL[$k]}"
  elif [ "$cur" != ok ] && shadowed "$k"; then
    logger -t monitoring "${NAME}: (тень) ${k}=${cur} — ${VAL[$k]}"
  elif [ "$cur" != ok ]; then
    icon=$([ "$cur" = crit ] && echo 🔴 || echo 🟡)
    line="${icon} ${k}: ${VAL[$k]}"
    [ -n "${HINT[$k]}" ] && line="${line}
    → ${HINT[$k]}"
    changed="${changed}
${line}"
  fi
done
sort "$STATE_DIR/state.new" -o "$STATE"
rm -f "$STATE_DIR/state.new"

# --- история в Postgres ------------------------------------------------------
# ingest_age_h заполняет проверка stack-radar; на хосте без неё — null.
# MONITORING_NO_DB=1 — истории нет вовсе; MON_DB_URL — чужой хост только вставляет, схему заводит владелец.
if [ -z "$NO_DB" ] && [ "$DB_OWNER" = 1 ]; then
psql_db >/dev/null 2>&1 <<SQL
create table if not exists host_checks (
  id bigserial primary key,
  checked_at timestamptz not null default now(),
  worst text not null,
  disk_pct int, mem_avail_mb int, ingest_age_h int, cert_days_left int,
  console_code text, journal_errors int
);
-- Чей это прогон. Значение по умолчанию оставляет старые строки за auto08.
alter table host_checks add column if not exists host text not null default 'auto08';
create index if not exists host_checks_host_idx on host_checks (host, checked_at desc);
-- Читать историю должен владелец базы: недельный отчёт stack-radar ходит ролью stackradar,
-- а таблицу создаёт postgres. Выдача повторяется на каждом запуске и ничего не стоит.
do \$\$ begin
  execute format('grant select on host_checks to %I',
    (select pg_get_userbyid(datdba) from pg_database where datname = current_database()));
end \$\$;
SQL
fi
[ -n "$NO_DB" ] || psql_db >/dev/null 2>&1 <<SQL
insert into host_checks (host, worst, disk_pct, mem_avail_mb, ingest_age_h, cert_days_left, console_code, journal_errors)
values ('${MON_HOST//\'/}', '$worst', $disk, $mem, ${ingest_age_h:-null}, ${left:-null}, '${code}', $errs);
SQL

# --- состояние в health.check_state (MON-08) ----------------------------------
# На auto08 это делает надзор (overseer health); хост без надзора отдаёт SQL своей команде-приёмнику.
if [ -n "${MONITORING_STATE_SINK:-}" ]; then
  # shellcheck source=/dev/null  # рядом с check.sh
  . "$(dirname "$0")/statesink.sh"
  if ! sink_err=$(state_sink_push "${MONITORING_HOST:-$NAME}" "$STATE" 2>&1); then
    logger -t monitoring "${NAME}: состояние не выгружено в health.check_state: ${sink_err:0:300}"
  fi
fi

# --- отправка ----------------------------------------------------------------
if [ "$SUMMARY_MODE" = 1 ]; then
  body=$(render_summary)
  "$ALERT_CMD" "" "$body"
elif [ -n "$changed" ]; then
  "$ALERT_CMD" "" "Состояние ${NAME} изменилось:${changed}"
fi

# --- внешний свидетель -------------------------------------------------------
# Молчание пинга дольше периода значит, что лёг весь хост и первые два слоя сообщить не могут.
if [ -n "${HC_PING_URL:-}" ]; then
  if [ "$worst" = crit ]; then
    curl -fsS -m 10 --retry 2 "${HC_PING_URL}/fail" >/dev/null 2>&1 || true
  else
    curl -fsS -m 10 --retry 2 "$HC_PING_URL" >/dev/null 2>&1 || true
  fi
fi

echo "worst=$worst disk=${disk}% mem=${mem}MB ingest=${ingest_age_h:-?}h cert=${left:-?}d console=${code:-?} errs=$errs"
