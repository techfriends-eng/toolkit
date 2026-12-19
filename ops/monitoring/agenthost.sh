# shellcheck shell=bash
# Проверки хоста, где работают агенты через agent-run (план мониторинга 12.12, MON-08, замечание F-03).
# Подключается из check.sh; нужен note. check.sh идёт от root (host-check.service без User=).
#
# Зачем: wsa100 и gate02 запускают агентов, но за ними никто не смотрел: оборванный запуск, недосланная запись
# в журнал и остановившаяся очередь заданий находились вручную. /etc/monitoring.env (пусто — проверка выключена):
#   AGENT_RUNS_DIRS          каталоги agent-run через пробел (обычно /home/<пользователь>/.agent-runs)
#   AGENT_PENDING_MAX_MIN    сколько минут .pending может ждать досылки (60)
#   AGENT_ORPHAN_GRACE_MIN   сколько минут .running без живого процесса ещё не обрыв (2)
#   AGENT_QUEUE_CRON_USERS   пользователи, в crontab которых обязана быть строка agent-queue
#   AGENT_TASKS_CHECKOUTS    рабочие деревья ветки agent-tasks; свежесть — время последнего fetch
#   AGENT_TASKS_MAX_AGE_MIN  порог свежести в минутах (120)
#   AGENT_QUEUE_TICK_FILES   файлы-отметки прохода очереди (agent-queue трогает ~/.agent-queue/.tick каждый проход)
#   AGENT_QUEUE_TICK_MAX_MIN сколько минут отметка может не обновляться (20)
#   AGENT_CLI_CHECK_CMD      команда, печатающая версии CLI агентов: строки «агент<TAB>закреплено<TAB>факт<TAB>статус»
#                            (bds-overseer `agent-run versions`), например
#                            sudo -n -u ubuntu -H /usr/local/bin/agent-run versions
#   AGENT_CLI_CHECK_EVERY_MIN  как часто её звать (360): между вызовами берётся сохранённый ответ
#   AGENT_CLI_CACHE          где он лежит (/var/lib/monitoring/agent_cli)
#
# Ключи: agent:orphaned, agent:pending, agent:queue_cron, agent:tasks_fresh, agent:queue_tick, agent:cli.

# Жив ли процесс. Отдельной функцией — чтобы тест подменил её.
agenthost_alive() { kill -0 "$1" 2>/dev/null; }

# Crontab пользователя. Отдельной функцией — чтобы тест подменил её без root.
agenthost_crontab() { crontab -l -u "$1" 2>/dev/null; }

# Возраст файла в минутах; файла нет — пусто.
agenthost_age_min() {
  local m
  m=$(stat -c %Y "$1" 2>/dev/null) || return 0
  echo $(((${AGENTHOST_NOW:-$(date +%s)} - m) / 60))
}

# Каталог git, где лежит FETCH_HEAD. Без вызова git: root получил бы отказ «dubious ownership» в чужом дереве.
# В worktree .git — файл «gitdir: …», и FETCH_HEAD у него свой, в этом каталоге.
agenthost_gitdir() {
  local g
  if [ -f "$1/.git" ]; then
    g=$(sed -n 's/^gitdir: //p' "$1/.git" | head -1)
    case "$g" in /*) echo "$g" ;; *) echo "$1/$g" ;; esac
  else
    echo "$1/.git"
  fi
}

# Вывод команды версий. Отдельной функцией — чтобы тест подменил её. Не дольше 2 мин: каждый CLI отвечает секунды,
# но зависший sudo или CLI не должен держать такт проверки.
agenthost_cli_run() { timeout "${AGENT_CLI_CHECK_TIMEOUT:-120}" bash -c "$AGENT_CLI_CHECK_CMD" 2>/dev/null; }

# Версии CLI агентов против закреплённых (план мониторинга 12.12, MON-18). CLI обновляются сами или руками на одном
# хосте, и агент начинает вести себя иначе, чем описано в профиле. Сверку делает сама команда (закрепление лежит в
# её репо), здесь — только чтение статусов. Ответ сохраняется: звать пять CLI каждый такт незачем.
agenthost_cli_check() {
  local cache=${AGENT_CLI_CACHE:-/var/lib/monitoring/agent_cli} every=${AGENT_CLI_CHECK_EVERY_MIN:-360}
  local age out a pin act st drift="" unknown="" n=0
  [[ $every =~ ^[0-9]+$ ]] || every=360
  age=$(agenthost_age_min "$cache")
  if [ -z "$age" ] || [ "$age" -ge "$every" ] || [ ! -s "$cache" ]; then
    # Код 1 у команды — «есть расхождение», вывод при этом полный: берётся вывод, а не код.
    out=$(agenthost_cli_run) || true
    if [ -n "$out" ]; then
      printf '%s\n' "$out" >"$cache.tmp" 2>/dev/null && mv -f "$cache.tmp" "$cache" 2>/dev/null
    fi
  else
    out=$(cat "$cache" 2>/dev/null)
  fi
  while IFS=$'\t' read -r a pin act st _; do
    # Строка не того вида (сообщение об ошибке, старая версия команды) пропускается: значения идут в текст проверки.
    [[ $a =~ ^[A-Za-z0-9_-]+$ && $pin =~ ^[A-Za-z0-9._-]+$ && $act =~ ^[A-Za-z0-9._-]+$ ]] || continue
    case $st in
      ok | unpinned | absent) n=$((n + 1)) ;;
      drift)
        n=$((n + 1))
        drift="$drift $a:$act≠$pin"
        ;;
      unknown)
        n=$((n + 1))
        unknown="$unknown $a"
        ;;
    esac
  done <<<"$out"
  if [ "$n" = 0 ]; then
    # Команда не ответила — не расхождение: ok с пометкой, чтобы сбой sudo не выглядел как смена версии.
    note agent:cli ok "версии CLI не проверены: команда не ответила" "$AGENT_CLI_CHECK_CMD"
  elif [ -n "$drift" ]; then
    note agent:cli warn "версия CLI расходится с закреплённой:$drift${unknown:+; не узнать:$unknown}" \
      "agent-run versions; закрепление — AGENT_CLI_PINS в bds-overseer ops/agent-profiles.sh"
  else
    note agent:cli ok "версии CLI совпадают с закреплёнными${unknown:+; не узнать:$unknown}"
  fi
}

agenthost_check() {
  local base d pid age max grace orphaned=0 pending=0 where="" nodir="" u missing="" t stale=""

  if [[ ${AGENT_RUNS_DIRS:-} =~ [^[:space:]] ]]; then
    max=${AGENT_PENDING_MAX_MIN:-60}
    grace=${AGENT_ORPHAN_GRACE_MIN:-2}
    for base in $AGENT_RUNS_DIRS; do
      if [ ! -d "$base/runs" ]; then
        nodir="$nodir $base"
        continue
      fi
      for d in "$base"/runs/*/; do
        d=${d%/}
        [ -d "$d" ] || continue
        if [ -f "$d/.running" ]; then
          # Запуск мог завершиться между проверкой и чтением, а PID пишется не в тот же миг, что создаётся файл:
          # пустой, битый или мёртвый PID считается обрывом, только если .running старше grace минут и всё ещё на месте.
          pid=$(head -n1 "$d/.running" 2>/dev/null | tr -d '[:space:]') || pid=""
          if ! [[ $pid =~ ^[1-9][0-9]*$ ]] || ! agenthost_alive "$pid"; then
            age=$(agenthost_age_min "$d/.running")
            if [ -n "$age" ] && [ "$age" -ge "$grace" ] && [ -f "$d/.running" ]; then
              orphaned=$((orphaned + 1))
              where="$where $(basename "$d")"
            fi
          fi
        fi
        if [ -f "$d/.pending" ]; then
          age=$(agenthost_age_min "$d/.pending")
          [ "${age:-0}" -ge "$max" ] && pending=$((pending + 1))
        fi
      done
    done
    # Пропавший каталог — warn, даже если остальные на месте: опечатка в env не должна выглядеть как «всё чисто».
    if [ -n "$nodir" ]; then
      note agent:orphaned warn "нет каталога runs в:$nodir${where:+; оборванных: $orphaned —$where}" "проверить AGENT_RUNS_DIRS в /etc/monitoring.env"
    elif [ "$orphaned" -gt 0 ]; then
      note agent:orphaned warn "оборванных запусков: $orphaned —$where" "agent-run ls; agent-run flush"
    else
      note agent:orphaned ok "оборванных запусков нет"
    fi
    # Ключ пишется всегда: иначе прежний warn остался бы в health.check_state навсегда.
    if [ "$pending" -gt 0 ]; then
      note agent:pending warn "не дослано в журнал дольше $max мин: $pending" "agent-run flush"
    else
      note agent:pending ok "недосланных записей нет"
    fi
  fi

  if [[ ${AGENT_QUEUE_CRON_USERS:-} =~ [^[:space:]] ]]; then
    for u in $AGENT_QUEUE_CRON_USERS; do
      # awk читает поток до конца: grep -q вышел бы раньше и под pipefail дал бы ложный warn по SIGPIPE.
      agenthost_crontab "$u" | awk '!/^[[:space:]]*#/ && /agent-queue/ {ok=1} END {exit !ok}' || missing="$missing $u"
    done
    if [ -n "$missing" ]; then
      note agent:queue_cron warn "нет строки agent-queue в crontab:$missing" "sudo crontab -l -u <пользователь>"
    else
      note agent:queue_cron ok "agent-queue в crontab"
    fi
  fi

  # Очередь жива, если проходит: строка в crontab есть и при сломанном окружении, при зависшем замке или когда
  # cron остановлен. Отметку agent-queue трогает в начале каждого прохода, до всех проверок.
  if [[ ${AGENT_QUEUE_TICK_FILES:-} =~ [^[:space:]] ]]; then
    local f tick="" tmax=${AGENT_QUEUE_TICK_MAX_MIN:-20}
    for f in $AGENT_QUEUE_TICK_FILES; do
      age=$(agenthost_age_min "$f")
      if [ -z "$age" ]; then
        tick="$tick $f:нет"
      elif [ "$age" -ge "$tmax" ]; then
        tick="$tick $f:${age}м"
      fi
    done
    if [ -n "$tick" ]; then
      note agent:queue_tick warn "очередь заданий не проходит (порог $tmax мин):$tick" "tail -20 ~/agent-queue.log; crontab -l | grep agent-queue"
    else
      note agent:queue_tick ok "очередь заданий проходит"
    fi
  fi

  if [[ ${AGENT_CLI_CHECK_CMD:-} =~ [^[:space:]] ]]; then
    agenthost_cli_check
  fi

  if [[ ${AGENT_TASKS_CHECKOUTS:-} =~ [^[:space:]] ]]; then
    max=${AGENT_TASKS_MAX_AGE_MIN:-120}
    for t in $AGENT_TASKS_CHECKOUTS; do
      age=$(agenthost_age_min "$(agenthost_gitdir "$t")/FETCH_HEAD")
      if [ -z "$age" ]; then
        stale="$stale $(basename "$t"):нет"
      elif [ "$age" -ge "$max" ]; then
        stale="$stale $(basename "$t"):${age}м"
      fi
    done
    if [ -n "$stale" ]; then
      note agent:tasks_fresh warn "agent-tasks давно не обновлялся (порог $max мин):$stale" "git -C <каталог> fetch origin agent-tasks"
    else
      note agent:tasks_fresh ok "agent-tasks свежий"
    fi
  fi
}
