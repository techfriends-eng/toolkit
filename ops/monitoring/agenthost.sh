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
#   AGENT_QUEUE_TICK_FILES   файлы-отметки прохода очереди через пробел (agent-queue трогает ~/.agent-queue/.tick
#                            каждый проход). Пути без пробелов и знаков шаблона. Включать после первого прохода
#                            обновлённой очереди: файла нет — warn. Очередь выключили — убрать и переменную.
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
# В worktree .git — файл «gitdir: …», и FETCH_HEAD у него свой, в этом каталоге. У голого клона .git нет вовсе.
agenthost_gitdir() {
  local g
  if [ -f "$1/.git" ]; then
    g=$(sed -n 's/^gitdir: //p' "$1/.git" | head -1)
    case "$g" in /*) echo "$g" ;; *) echo "$1/$g" ;; esac
  elif [ ! -e "$1/.git" ] && [ -f "$1/HEAD" ] && [ -d "$1/objects" ]; then
    # Голый клон (очередь агентов с AGENT_OS_USERS держит ~/.agent-queue/git/<репо>.git): FETCH_HEAD в самом каталоге.
    echo "$1"
  else
    echo "$1/.git"
  fi
}

# Запуск команды версий: вывод — в файл $1, код — её код. Отдельной функцией — чтобы тест подменил её.
# Не дольше 100 с и ещё 5 с на SIGKILL: зависший sudo или CLI не должен держать такт проверки. Вывод идёт прямо в
# файл, без $(…) и без конвейера: потомок команды, переживший timeout и оставивший себе stdout, держал бы чтение
# до своего конца. Размер файла ограничен ulimit (64 КБ), разбор берёт из него первые 4 КБ.
agenthost_cli_run() {
  (
    ulimit -f 64 2>/dev/null
    timeout -k 5 "${AGENT_CLI_CHECK_TIMEOUT:-100}" bash -c "$AGENT_CLI_CHECK_CMD" </dev/null >"$1" 2>/dev/null
  )
}

# Ответ целиком помещается в разбор: не больше 4096 байт и 20 строк. Больший ответ — неполный для разбора:
# расхождение за пределами лимита потерялось бы, поэтому такой ответ в кэш не идёт.
agenthost_cli_fits() {
  local bytes lines
  bytes=$(wc -c <"$1" 2>/dev/null) || return 1
  lines=$(grep -c '' "$1" 2>/dev/null)
  [ "${bytes:-0}" -le 4096 ] && [ "${lines:-0}" -le 20 ]
}

# Разбор ответа: печатает «число_строк|расхождения|не_узнать». Строка не того вида (сообщение об ошибке, старая
# версия команды, слишком длинное поле) пропускается: значения идут в текст проверки. Не больше 20 строк.
agenthost_cli_parse() {
  local a pin act st n=0 drift="" unknown="" seen=0
  # «|| [ -n "$a" ]»: последняя строка без перевода строки тоже разбирается.
  while IFS=$'\t' read -r a pin act st _ || [ -n "$a" ]; do
    seen=$((seen + 1))
    [ "$seen" -le 20 ] || break
    [[ $a =~ ^[A-Za-z0-9_-]{1,24}$ && $pin =~ ^[A-Za-z0-9._-]{1,24}$ && $act =~ ^[A-Za-z0-9._-]{1,24}$ ]] || continue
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
  done < <(head -c 4096 "$1" 2>/dev/null)
  echo "$n|$drift|$unknown"
}

# Версии CLI агентов против закреплённых (план мониторинга 12.12, MON-18). CLI обновляются сами или руками на одном
# хосте, и агент начинает вести себя иначе, чем описано в профиле. Сверку делает сама команда (закрепление лежит в
# её репо), здесь — только чтение статусов. Ответ сохраняется: звать пять CLI каждый такт незачем. В кэш идёт
# только полный ответ: код команды 0 или 1 (1 — «есть расхождение»), не больше 4096 байт и 20 строк, и хотя бы одна
# строка нужного вида. Обрыв,
# таймаут или мусор не кэшируются, проверка повторится на следующем такте.
agenthost_cli_check() {
  local cache=${AGENT_CLI_CACHE:-/var/lib/monitoring/agent_cli} every=${AGENT_CLI_CHECK_EVERY_MIN:-360}
  local age tmpf="" out="" rc=0 res n drift unknown src=""
  [[ $every =~ ^[0-9]+$ ]] || every=360
  age=$(agenthost_age_min "$cache")
  # Отрицательный возраст (часы перевели назад) — тоже повод обновить.
  if [ -n "$age" ] && [ "$age" -ge 0 ] && [ "$age" -lt "$every" ] && [ -s "$cache" ]; then
    src=$cache
  else
    mkdir -p "$(dirname "$cache")" 2>/dev/null
    # Свой временный файл на запуск (0600): параллельные check.sh и сводка не портят кэш друг другу.
    # Временные файлы прерванных проверок (такт убит до rm) убираются при следующем обновлении.
    find "$(dirname "$cache")" -maxdepth 1 -type f -name "$(basename "$cache").tmp.??????" -mmin +30 -delete 2>/dev/null
    # Имя с «.tmp.»: уборка выше не заденет посторонние файлы рядом с кэшем (agent_cli.backup и подобные).
    if tmpf=$(mktemp "$cache.tmp.XXXXXX" 2>/dev/null) && out=$(mktemp "$cache.tmp.XXXXXX" 2>/dev/null); then
      agenthost_cli_run "$out" || rc=$?
      # Проверяется и публикуется копия: в файл вывода потомок команды, переживший её, может дописать и после
      # проверки, а копия ему недоступна.
      # Сбой копии (диск, права) — ответ неполный: код 74 не проходит проверку ниже, в кэш ничего не идёт.
      # Свой ненулевой код команды (таймаут 124 и подобные) не затирается: в тексте проверки нужен он.
      if ! head -c 8192 "$out" >"$tmpf" 2>/dev/null && { [ "$rc" = 0 ] || [ "$rc" = 1 ]; }; then rc=74; fi
      rm -f "$out"
      res=$(agenthost_cli_parse "$tmpf")
      if { [ "$rc" = 0 ] || [ "$rc" = 1 ]; } && agenthost_cli_fits "$tmpf" && [ "${res%%|*}" -gt 0 ]; then
        chmod 600 "$tmpf" 2>/dev/null
        mv -f "$tmpf" "$cache" 2>/dev/null && src=$cache
      fi
    fi
    rm -f "${tmpf:-}" "${out:-}"
  fi
  if [ -z "$src" ]; then
    # Команда не ответила — не расхождение: ok с пометкой, чтобы сбой sudo не выглядел как смена версии.
    note agent:cli ok "версии CLI не проверены: команда не ответила (код $rc)" "$AGENT_CLI_CHECK_CMD"
    return 0
  fi
  res=$(agenthost_cli_parse "$src")
  n=${res%%|*}
  res=${res#*|}
  drift=${res%%|*} unknown=${res#*|}
  if [ "$n" = 0 ]; then
    rm -f "$cache"
    note agent:cli ok "версии CLI не проверены: сохранённый ответ не разобран" "$AGENT_CLI_CHECK_CMD"
  elif [ -n "$drift" ]; then
    note agent:cli warn "версия CLI расходится с закреплённой:${drift:0:300}${unknown:+; не узнать:${unknown:0:150}}" \
      "agent-run versions; закрепление — AGENT_CLI_PINS в bds-overseer ops/agent-profiles.sh"
  else
    note agent:cli ok "версии CLI совпадают с закреплёнными${unknown:+; не узнать:${unknown:0:150}}"
  fi
}

# Минут с последнего удачного fetch. Неудачный тоже обновляет время FETCH_HEAD, но обнуляет файл: тогда берётся
# время, запомненное при удачном, — один сбой сети не тревога, а истёкший ключ виден через порог.
agenthost_fetch_age() { # каталог
  local fh seen
  fh="$(agenthost_gitdir "$1")/FETCH_HEAD"
  [ -e "$fh" ] || return 0
  seen=${STATE_DIR:+$STATE_DIR/fetch.$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_')}
  if [ -s "$fh" ]; then
    [ -z "$seen" ] || touch -r "$fh" "$seen" 2>/dev/null
    agenthost_age_min "$fh"
  elif [ -n "$seen" ]; then
    agenthost_age_min "$seen"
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
    local -a ticks
    # read -ra, а не «for f in $…»: знак шаблона в пути не раскроется именами файлов.
    read -ra ticks <<<"$AGENT_QUEUE_TICK_FILES"
    for f in "${ticks[@]}"; do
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
      age=$(agenthost_fetch_age "$t")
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
