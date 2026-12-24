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
#   AGENT_RUNS_DIRS, AGENT_QUEUE_CRON_USERS, AGENT_TASKS_CHECKOUTS, AGENT_QUEUE_TICK_FILES, AGENT_CLI_CHECK_CMD —
#                        проверки хоста агентов, см. agenthost.sh
#   PORT_PROBES, PG_PROBES, MCP_PROBES — пробы соседних хостов и MCP-шлюзов, см. netprobe.sh
#   EC2_IDLE_WATCH — забытый включённым инстанс EC2, см. ec2idle.sh
#   HOSTLOAD_OFF, HOSTLOAD_REMOTE — нагрузка по часам для графика (health.host_load), см. hostload.sh
#   PSI_MEM_*, PSI_IO_*, SWAP_*, LOAD_*, PRESSURE_OFF — перегрузка хоста, см. pressure.sh
#   MONITORING_DB_TIMEOUT — предел одного запроса к Postgres, секунд (20)
#   TG_POLLERS — Telegram-поллеры, см. tgpoll.sh;  FEEDS_DB — доля упавших лент, см. feeds.sh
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
  # Пусто или не число — замера нет, а не «норма».
  [[ $v =~ ^-?[0-9]+$ ]] || { echo warn; return; }
  if [ "$v" -ge "$c" ] 2>/dev/null; then
    echo crit
  elif [ "$v" -ge "$w" ] 2>/dev/null; then
    echo warn
  else echo ok; fi
}

grade_low() { # значение порог_warn порог_crit -> ok|warn|crit (меньше = хуже)
  local v=$1 w=$2 c=$3
  [[ $v =~ ^-?[0-9]+$ ]] || { echo warn; return; }
  if [ "$v" -le "$c" ] 2>/dev/null; then
    echo crit
  elif [ "$v" -le "$w" ] 2>/dev/null; then
    echo warn
  else echo ok; fi
}

# Файлов журнала нет — journalctl выходит с 0 и пустым stdout, и это выглядело бы как «0 ошибок».
journal_present() { [[ $(journalctl -n 0 2>&1 >/dev/null) != *'No journal files were found'* ]]; }

# С пределом: зависший Postgres или чужая блокировка не должны остановить такт раньше тревоги. Не ответил на
# select 1 — остальные запросы такта не ждут каждый свой предел, а сразу отказывают.
PG_DOWN=""
psql_db() {
  [ -z "$PG_DOWN" ] || return 1
  timeout -k 5 "${MONITORING_DB_TIMEOUT:-20}" sudo -u postgres psql -qtAX -d "$DB" "$@"
}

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
note disk "$(grade "$disk" 75 88)" "${disk:-?}%" "du -xh --max-depth=2 / | sort -h | tail -20"

# --- память ------------------------------------------------------------------
mem=$(free -m | awk '/^Mem:/{print $7}')
note mem "$(grade_low "$mem" 300 120)" "${mem:-?} МБ доступно" "ps aux --sort=-%mem | head"

# --- перегрузка: давление памяти и диска, подкачка, нагрузка ------------------
# shellcheck source=/dev/null  # рядом с check.sh
. "$(dirname "$0")/pressure.sh"
pressure_check

NO_DB=${MONITORING_NO_DB:-}
if [ -z "$NO_DB" ]; then
  # --- Postgres ----------------------------------------------------------------
  t0=$(date +%s)
  if psql_db -c 'select 1' >/dev/null 2>&1; then
    t=$(($(date +%s) - t0))
    note pg "$(grade "$t" 2 8)" "select 1 за ${t} с"
  else
    PG_DOWN=1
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
    # date -d "" — это сегодняшняя полночь: неразобранный файл выглядел бы истёкшим сертификатом.
    if [ -n "$end" ] && end=$(date -d "$end" +%s 2>/dev/null); then
      left=$(((end - $(date +%s)) / 86400))
      note cert "$(grade_low "$left" 21 7)" "${left} дн." "sudo certbot renew --dry-run"
    else
      note cert warn "срок сертификата не разобран" "sudo openssl x509 -enddate -noout -in $CERT_PATH"
    fi
  else
    note cert warn "файл сертификата не прочитан"
  fi
fi

# --- консоль снаружи ---------------------------------------------------------
code=""
if [ -n "${CONSOLE_URL:-}" ]; then
  expect="${CONSOLE_EXPECT:-401}"
  code=$(curl -s -o /dev/null -m 15 -w '%{http_code}' "$CONSOLE_URL") || code=000 # 000 curl печатает и сам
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
if [ -n "${AGENT_RUNS_DIRS:-}${AGENT_QUEUE_CRON_USERS:-}${AGENT_TASKS_CHECKOUTS:-}${AGENT_QUEUE_TICK_FILES:-}${AGENT_CLI_CHECK_CMD:-}" ]; then
  # shellcheck source=/dev/null  # рядом с check.sh
  . "$(dirname "$0")/agenthost.sh"
  agenthost_check
fi

# --- соседние хосты и шлюзы: порты, Postgres, MCP (MON-09, MON-13) -------------
if [[ ${PORT_PROBES:-}${PG_PROBES:-}${MCP_PROBES:-} =~ [^[:space:]] ]]; then
  # shellcheck source=/dev/null  # рядом с check.sh
  . "$(dirname "$0")/netprobe.sh"
  netprobe_check
fi

# --- забытый включённым инстанс EC2 (MON-09) ---------------------------------
if [[ ${EC2_IDLE_WATCH:-} =~ [^[:space:]] ]]; then
  # shellcheck source=/dev/null  # рядом с check.sh
  . "$(dirname "$0")/ec2idle.sh"
  ec2idle_check
fi

# --- Telegram-поллеры (MON-11) -----------------------------------------------
if [[ ${TG_POLLERS:-} =~ [^[:space:]] ]]; then
  # shellcheck source=/dev/null  # рядом с check.sh
  . "$(dirname "$0")/tgpoll.sh"
  tgpoll_check
fi

# --- доля упавших лент (MON-12) ----------------------------------------------
if [[ ${FEEDS_DB:-} =~ [^[:space:]] ]]; then
  # shellcheck source=/dev/null  # рядом с check.sh
  . "$(dirname "$0")/feeds.sh"
  feeds_check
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
unread_where=""
# Root в чужом дереве получает «dubious ownership», поэтому git идёт от владельца. safe.directory для root не
# ставим: git исполнил бы от root команды из настроек чужого репо.
repo_git() { # репо аргументы git…
  local repo=$1 owner home
  local -a as=()
  shift
  if [ "$(id -u)" = 0 ] && command -v runuser >/dev/null 2>&1; then
    owner=$(stat -c %U "$repo" 2>/dev/null)
    case "$owner" in
      '' | root | UNKNOWN) ;;
      *)
        home=$(getent passwd "$owner" | cut -d: -f6)
        # env -i: иначе токены из /etc/monitoring.env достались бы владельцу дерева через настройки его git.
        as=(runuser -u "$owner" -- env -i HOME="${home:-/}" PATH="$PATH")
        ;;
    esac
  fi
  timeout -k 5 30 "${as[@]}" git --no-optional-locks -C "$repo" "$@" 2>/dev/null
}
for repo in ${MONITOR_REPOS:-}; do
  # Опечатка в пути и отказ git — «не прочитано», а не «чисто». У worktree .git — файл.
  if [ ! -e "$repo/.git" ] || ! st=$(repo_git "$repo" status --porcelain); then
    unread_where="$unread_where $repo"
    continue
  fi
  n=$(repo_git "$repo" rev-list --count '@{u}..HEAD' || echo 0)
  n=${n:-0}
  if [ "$n" -gt 0 ] 2>/dev/null; then
    unpushed_total=$((unpushed_total + n))
    unpushed_where="$unpushed_where $(basename "$repo"):$n"
  fi
  # --porcelain считает и изменённые отслеживаемые, и новые файлы; игнорируемое
  # (сборка, node_modules) сюда не попадает - его прячет .gitignore.
  d=$(grep -c . <<<"$st" || true)
  d=${d:-0}
  if [ "$d" -gt 0 ] 2>/dev/null; then
    dirty_total=$((dirty_total + d))
    dirty_where="$dirty_where $(basename "$repo"):$d"
  fi
done
if [ -n "${MONITOR_REPOS:-}" ]; then
  if [ "$unpushed_total" -eq 0 ] && [ "$dirty_total" -eq 0 ] && [ -z "$unread_where" ]; then
    note git_unpushed ok "всё отправлено, деревья чистые"
  else
    msg=""
    [ "$unpushed_total" -gt 0 ] 2>/dev/null && msg="$unpushed_total коммитов не в origin -$unpushed_where"
    if [ "$dirty_total" -gt 0 ] 2>/dev/null; then
      [ -n "$msg" ] && msg="$msg; "
      msg="$msg$dirty_total файлов вне коммита -$dirty_where"
    fi
    [ -z "$unread_where" ] || msg="${msg:+$msg; }git не прочитал:$unread_where"
    note git_unpushed warn "$msg" \
      "git -C <репо> status -sb; git -C <репо> log --oneline @{u}..HEAD"
  fi
fi

# --- проверки проектов -------------------------------------------------------
for plugin in "$CHECKS_DIR"/*.sh; do
  [ -r "$plugin" ] || continue
  if ! plugin_err=$(bash -n "$plugin" 2>&1); then
    note "plugin:$(basename "$plugin" .sh)" warn "проверки проекта не выполнены: ${plugin_err:0:200}" "bash -n $plugin"
    continue
  fi
  # Без set -u: незаданная переменная в чужом файле оборвала бы весь check.sh до тревог.
  set +u
  # shellcheck source=/dev/null
  . "$plugin"
  set -u
done

# --- ошибки в журнале за час -------------------------------------------------
# Только err и выше, без фонового шума: sshd ловит сканы, networkctl ругается на исчезнувшие veth docker.
# -o json: одна запись — одна строка. В обычном выводе запись с переводами строк считалась несколько раз, а пустой
# журнал («-- No entries --») — за одну ошибку.
# Код — самого journalctl: нечитаемый журнал тоже пуст, а grep без находок выходит с 1.
if journal_present && errs=$(
  journalctl -p err --since '-1 hour' --no-pager -o json 2>/dev/null |
    grep -vcE 'sshd|networkctl|kex_exchange_identification'
  exit "${PIPESTATUS[0]}"
); then
  note journal "$(grade "$errs" 10 60)" "${errs} ошибок в журнале за час" "sudo journalctl -p err --since '-1 hour' --no-pager"
else
  errs="" # в host_checks это null, а не ноль ошибок
  note journal warn "журнал не прочитан" "sudo journalctl -p err --since '-1 hour' --no-pager"
fi

if [ -n "${CHECK_DRY:-}" ]; then
  [ "$SUMMARY_MODE" = 1 ] && { render_summary; exit 0; }
  for k in $(printf '%s\n' "${!SEV[@]}" | sort); do echo "$k=${SEV[$k]}|${VAL[$k]}"; done
  exit 0
fi

# --- сравнение с прошлым состоянием ------------------------------------------
[ -d "$STATE_DIR" ] || install -d -m 755 "$STATE_DIR" # не под umask ручного запуска: каталог читает надзор
# Время файла state — отметка «уровни посчитаны и записаны»: по нему надзор (bds-overseer) решает, жив ли мониторинг.
# До записи файл не трогать: такт, который каждый раз срывается раньше, выглядел бы живым.
# Ручной запуск рядом с тактом таймера перемешал бы state и unsent. Замок не дался — идём без него: повтор лучше тишины.
if command -v flock >/dev/null 2>&1 && exec 9>"$STATE_DIR/.lock"; then
  flock -w "${MONITORING_LOCK_WAIT:-60}" 9 || logger -t monitoring "${NAME}: замок $STATE_DIR/.lock занят, такт идёт без него"
fi
lines_crit=() lines_warn=() keys_crit=() keys_warn=()
shadowed() { # ключ -> 0, если он под шаблоном MONITOR_SHADOW
  local pat
  local -a pats
  # read -ra, а не «for pat in $MONITOR_SHADOW»: иначе шаблон раскрылся бы именами файлов рабочего каталога.
  read -ra pats <<<"${MONITOR_SHADOW:-}"
  # shellcheck disable=SC2254  # шаблон и должен сопоставляться с ключом
  for pat in "${pats[@]}"; do case "$1" in $pat) return 0 ;; esac; done
  return 1
}
# Ключи, чья текущая тревога осталась в тени: снятый с тени ключ сообщает о себе, хотя уровень не менялся.
SHADOWED="$STATE_DIR/shadowed"
# То же и уровни прошлого такта, когда state не записался: без них каждый такт принимал бы те же уровни за новую
# смену. В /run, а не рядом со state: диск состояния в этот момент не пишется.
STATE_TOLD="${MONITORING_RUN_DIR:-/run}/monitoring-state-told"
prev_state=$STATE prev_shadowed=$SHADOWED
# Старше state — остаток прежней версии после отката: такт с тех пор state записал, и верен он. Одно время (грубые часы
# файловой системы) — пара записана тем же тактом сразу после state, верна она.
[ ! -r "$STATE_TOLD" ] || [ "$STATE" -nt "$STATE_TOLD" ] || prev_state=$STATE_TOLD prev_shadowed=$STATE_TOLD.shadowed
while IFS= read -r k; do
  [ -n "$k" ] || continue
  prev=$(grep -m1 "^$k=" "$prev_state" 2>/dev/null | cut -d= -f2)
  cur=${SEV[$k]}
  if [ "$prev" = "$cur" ]; then
    if [ "$cur" = ok ] || shadowed "$k" || ! grep -qxF -- "$k" "$prev_shadowed" 2>/dev/null; then continue; fi
  fi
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
    if [ "$cur" = crit ]; then
      lines_crit+=("$line") keys_crit+=("$icon $k")
    else
      lines_warn+=("$line") keys_warn+=("$icon $k")
    fi
  fi
done < <(printf '%s\n' "${!SEV[@]}" | sort)
# Сначала crit. Сообщение Telegram ограничено: что не вошло целиком, перечисляется ключами, а не пропадает.
lines=(${lines_crit[@]+"${lines_crit[@]}"} ${lines_warn[@]+"${lines_warn[@]}"})
keys=(${keys_crit[@]+"${keys_crit[@]}"} ${keys_warn[@]+"${keys_warn[@]}"})
changed="" rest=""
for i in "${!lines[@]}"; do
  if [ -z "$rest" ] && { [ -z "$changed" ] || [ $((${#changed} + ${#lines[i]})) -le 1800 ]; }; then
    changed="${changed}
${lines[i]}"
  else
    rest="${rest:+$rest, }${keys[i]}"
  fi
done
[ -z "$rest" ] || changed="${changed}
Ещё не в норме (подробно — check.sh --summary): ${rest}"

# Недоставленное ждёт в файле, а не в state: откат уровня в state надзор принял бы за новую смену.
UNSENT="$STATE_DIR/unsent"
# Доставлено, но файл не удалился (диск только на чтение): сумма и длина доставленного начала. Дописанное позже уйдёт.
UNSENT_TOLD="${MONITORING_RUN_DIR:-/run}/monitoring-unsent-told"
unsent_rest() {
  local sum size
  if read -r sum size 2>/dev/null <"$UNSENT_TOLD" && [ "$(head -c "$size" "$UNSENT" | cksum)" = "$sum $size" ]; then
    tail -c "+$((size + 1))" "$UNSENT"
  else
    cat "$UNSENT"
  fi 2>/dev/null
}
unsent_done() { # после доставки
  if rm -f "$UNSENT" 2>/dev/null; then rm -f "$UNSENT_TOLD"; else cksum <"$UNSENT" >"$UNSENT_TOLD"; fi 2>/dev/null
  return 0
}
# Последние строки, до 20 и до 1800 байт: сообщение Telegram ограничено, а пропуск должен быть виден.
unsent=$(unsent_rest | awk -v state="$STATE" 'NF { l[++n] = $0 }
  END {
    # Новейшая строка входит всегда; половину буквы на срезе уберёт alert.sh.
    if (length(l[n]) > 1200) l[n] = substr(l[n], 1, 1200) "… (обрезано)"
    for (i = n; i > 0 && n - i < 20 && (size += length(l[i]) + 1) <= 1800; i--) out = "\n" l[i] out
    if (i > 0) out = "\n(ещё строк: " i ", текущие уровни — " state ")" out
    printf "%s", out
  }')
# Раньше state: такт, прерванный между записью уровня и отправкой, иначе потерял бы тревогу. Снимается после доставки.
told=1 # новые уровни сообщены или ждут в unsent
[ -z "$changed" ] || printf '\n[%s]%s' "$(date '+%d.%m %H:%M')" "$changed" >>"$UNSENT" || told=0
# Задачи не прочитаны — их прежние уровни остаются: иначе старый провал после простоя базы пришёл бы как новый.
jobs_kept() { [ -z "${JOBS_UNREAD:-}" ] || grep '^job:' "$prev_state" 2>/dev/null || true; }
levels() {
  local k
  for k in "${!SEV[@]}"; do echo "$k=${SEV[$k]}"; done
  jobs_kept
}
shadowed_now() {
  local k
  for k in "${!SEV[@]}"; do [ "${SEV[$k]}" = ok ] || ! shadowed "$k" || echo "$k"; done
  # Как и уровни в jobs_kept: иначе задача, снятая с тени за время простоя базы, промолчала бы.
  [ -z "${JOBS_UNREAD:-}" ] || grep '^job:' "$prev_shadowed" 2>/dev/null || true
}
# Уровни вместе со списком тени — в /run, парой: следующий такт сравнивает с ними, пока они новее state.
keep_told() { # уровни
  local list
  list=$(shadowed_now) # до записи: читается, возможно, тот же файл
  { printf '%s\n' "$list" >"$STATE_TOLD.shadowed" && printf '%s\n' "$1" >"$STATE_TOLD"; } 2>/dev/null || rm -f "$STATE_TOLD"
}
# Замена целиком: на полном диске `sort -o` обрезал бы прежний файл, и пустое состояние получило бы свежее время.
# Имя с pid: ручной запуск рядом с таймером не забирает чужой файл. Права явно: state читает надзор под своим
# пользователем, а umask ручного запуска бывает 077.
state_saved=1 state_alert=""
state_new="$STATE_DIR/state.new.$$"
STATE_FAILED="${MONITORING_RUN_DIR:-/run}/monitoring-state-failed"
find "$STATE_DIR" -maxdepth 1 -name 'state.new*' -mmin +60 -delete 2>/dev/null # остатки убитых тактов
if { levels | sort >"$state_new" && chmod 644 "$state_new" && mv -f "$state_new" "$STATE"; }; then
  # После state: такт, прерванный здесь, повторит тревогу снятого с тени ключа, а не потеряет её.
  # Замена целиком, как у state: `>` на полном диске обнулил бы список, и снятый с тени ключ промолчал бы.
  if shadowed_now >"$state_new" && chmod 644 "$state_new" && mv -f "$state_new" "$SHADOWED"; then
    rm -f "$STATE_TOLD" "$STATE_TOLD.shadowed"
  else
    rm -f "$state_new"
    logger -t monitoring "${NAME}: список ключей в тени не записан в ${SHADOWED}, ждёт в ${STATE_TOLD}.shadowed"
    keep_told "$(levels)"
  fi
  rm -f "$STATE_FAILED"
else
  state_saved=0
  rm -f "$state_new"
  worst=crit
  logger -t monitoring "${NAME}: состояние проверок не записано в ${STATE}"
  # Раз в 6 часов, а не каждый такт. Отметка в /run (диск состояния сейчас не пишется) и ставится после доставки.
  if [ -z "$(find "$STATE_FAILED" -mmin -360 2>/dev/null)" ]; then
    state_alert=1
    state_line="
🔴 state: состояние проверок не записано, надзор видит прежнее
    → df -h ${STATE_DIR}"
    changed="${changed}${state_line}"
  fi
fi

# --- история в Postgres ------------------------------------------------------
# ingest_age_h заполняет проверка stack-radar; на хосте без неё — null.
[ -n "$NO_DB" ] || psql_db >/dev/null 2>&1 <<SQL
create table if not exists host_checks (
  id bigserial primary key,
  checked_at timestamptz not null default now(),
  worst text not null,
  disk_pct int, mem_avail_mb int, ingest_age_h int, cert_days_left int,
  console_code text, journal_errors int
);
-- Читать историю должен владелец базы: недельный отчёт stack-radar ходит ролью stackradar,
-- а таблицу создаёт postgres. Выдача повторяется на каждом запуске и ничего не стоит.
do \$\$ begin
  execute format('grant select on host_checks to %I',
    (select pg_get_userbyid(datdba) from pg_database where datname = current_database()));
end \$\$;
insert into host_checks (worst, disk_pct, mem_avail_mb, ingest_age_h, cert_days_left, console_code, journal_errors)
values ('$worst', ${disk:-null}, ${mem:-null}, ${ingest_age_h:-null}, ${left:-null}, '${code}', ${errs:-null});
SQL

# Нагрузка по часам уходит тем же вызовом из файла прошлого такта: сбор идёт последним (ниже), тревоги его не ждут.
# shellcheck source=/dev/null  # рядом с check.sh
. "$(dirname "$0")/hostload.sh"

# --- состояние в health.check_state (MON-08) ----------------------------------
# На auto08 это делает надзор (overseer health); хост без надзора отдаёт SQL своей команде-приёмнику.
# Состояние не записано — не выгружаем: старые уровни получили бы свежее время, и хост выглядел бы живым.
if [ -n "${MONITORING_STATE_SINK:-}" ] && [ "$state_saved" = 1 ]; then
  # shellcheck source=/dev/null  # рядом с check.sh
  . "$(dirname "$0")/statesink.sh"
  if ! sink_err=$(state_sink_push "${MONITORING_HOST:-$NAME}" "$STATE" "$(hostload_sql "$STATE_DIR/hostload")" 2>&1 9>&-); then
    logger -t monitoring "${NAME}: состояние или нагрузка не выгружены в health.check_state, host_load: ${sink_err:0:300}"
  fi
fi

# --- отправка ----------------------------------------------------------------
# Ниже ключ state есть только в тексте сводки: уровни для state и надзора посчитаны раньше.
levels_now=$(levels)
if [ "$SUMMARY_MODE" = 1 ]; then
  [ "$state_saved" = 1 ] || note state crit "состояние проверок не записано, надзор видит прежнее" "df -h ${STATE_DIR}"
  body=$(render_summary)
  # В сводке текущие проблемы целиком: доставлена — ждать в unsent больше нечему.
  "$ALERT_CMD" "" "$body" 9>&- && unsent_done && told=1
elif [ -n "$changed$unsent" ]; then
  if "$ALERT_CMD" "" "Состояние ${NAME} изменилось:${changed}${unsent:+
Раньше, не было доставлено:${unsent}}" 9>&-; then
    unsent_done
    told=1
  elif [ -n "$state_alert" ]; then
    # Остальное уже в unsent. Не легло и это (тот же полный диск) — тревогу о state повторит следующий такт.
    printf '\n[%s]%s' "$(date '+%d.%m %H:%M')" "$state_line" >>"$UNSENT" || state_alert=""
  fi
  [ -z "$state_alert" ] || touch "$STATE_FAILED" 2>/dev/null
fi
# Не сообщено и не отложено в unsent — отметки нет, и следующий такт повторит.
if [ "$state_saved" = 0 ] && [ "$told" = 1 ]; then
  keep_told "$levels_now"
fi

# --- внешний свидетель -------------------------------------------------------
# Молчание пинга дольше периода значит, что лёг весь хост и первые два слоя сообщить не могут.
if [ -n "${HC_PING_URL:-}" ]; then
  hc_url=$HC_PING_URL
  [ "$worst" != crit ] || hc_url="${HC_PING_URL}/fail"
  # Адрес чека в журнал не пишется: по нему можно слать чужие пинги.
  curl -fsS -m 10 --retry 2 "$hc_url" >/dev/null 2>&1 ||
    logger -t monitoring "${NAME}: внешний свидетель не принял пинг (curl $?), проверьте HC_PING_URL"
fi

echo "worst=$worst disk=${disk}% mem=${mem}MB ingest=${ingest_age_h:-?}h cert=${left:-?}d console=${code:-?} errs=${errs:-?}"

# --- нагрузка по часам --------------------------------------------------------
exec 9>&-
# Строго последней, после тревог и пинга: зависший sadf или удалённый хост их не задержит. Файл $STATE_DIR/hostload.
hostload_check
# Код такта — «проверка отработала», а не код последнего сбора: на ненулевой юнит шлёт тревогу (OnFailure).
exit 0
