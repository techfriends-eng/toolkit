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
#
# Ключи: agent:orphaned, agent:pending, agent:queue_cron, agent:tasks_fresh.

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
