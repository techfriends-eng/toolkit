# shellcheck shell=bash
# Единый сторож Telegram-поллеров (план мониторинга 12.12, MON-11, замечание F-12).
# Подключается из check.sh; нужны note, grade и journal_present. Сам getUpdates проверка не зовёт (ручной опрос запрещён:
# второй поллер на том же токене даёт Conflict) — смотрит только следы работы бота.
#
# /etc/monitoring.env (пусто — проверка выключена):
#   TG_POLLERS   записи через пробел: <бот>=<источник>[,beat=<файл>[:<warn мин>:<crit мин>]]
#                источник — unit:<юнит systemd> (ошибки из журнала за час) или log:<файл> (ошибки в хвосте лога,
#                если лог менялся за последний час). beat — файл, который бот трогает при удачном опросе.
#                Пример: "overseer=unit:bds-overseer-bot,beat=/var/lib/bds-overseer/tg_poll_ok:15:60
#                         visualwiki=log:/home/ubuntu/wiki_visualizer/logs/approve.log,beat=/home/ubuntu/wiki_visualizer/logs/approve.log:130:250"
#   TG_POLL_ERR_WARN   сколько ошибок опроса за час — warn (5)
#   TG_POLL_ERR_RE     расширенное выражение ошибки опроса (без учёта регистра)
#
# Ограничения: шаблон ошибок общий (fetch failed, Bad Gateway…) — у юнита, который кроме Telegram ходит в другие API,
# его стоит сузить через TG_POLL_ERR_RE. У log: нет меток времени: берётся хвост в 200 строк, и при редкой записи
# старая ошибка считается, пока лог менялся за последний час.
#
# Ключи: tg_poll_errors:<бот> (Conflict — crit: токен опрашивает второй поллер), tg_poll_age:<бот> (только с beat).

TGPOLL_ERR_RE_DEFAULT='fetch failed|ETELEGRAM|ECONNRESET|ETIMEDOUT|EAI_AGAIN|Too Many Requests|Bad Gateway|aborted due to timeout|getUpdates.*(error|ошибк)'
# Conflict — только ошибка опроса Telegram, а не любое «conflict» (ON CONFLICT в SQL, git, 409 чужого API).
TGPOLL_CONFLICT_RE='terminated by other getUpdates|Conflict.*getUpdates|getUpdates.*Conflict'

# Строки источника за последний час. Отдельной функцией — чтобы тест подменил её.
# Код 1 — источника нет или он не читается: тишина тогда ничего не говорит о поллере.
tgpoll_lines() { # вид значение
  local load fresh
  case "$1" in
    unit)
      # journalctl на незнакомый юнит молчит с кодом 0, поэтому спрашивается systemd.
      load=$(systemctl show --property=LoadState --value -- "$2" 2>/dev/null)
      [ -n "$load" ] && [ "$load" != not-found ] || return 1
      journal_present || return 1
      journalctl -u "$2" --since '-1 hour' --no-pager -o cat 2>/dev/null || return 1
      ;;
    log)
      [ -f "$2" ] && [ -r "$2" ] || return 1
      # У лога нет общих меток времени: берётся хвост, и только если файл менялся за последний час.
      fresh=$(find "$2" -maxdepth 0 -type f -mmin -60 2>/dev/null) || return 1
      [ -z "$fresh" ] || tail -n 200 "$2" 2>/dev/null || return 1
      ;;
  esac
  return 0
}

# Возраст файла в минутах; файла нет — пусто.
tgpoll_age_min() {
  local m
  m=$(stat -c %Y "$1" 2>/dev/null) || return 0
  echo $(((${TGPOLL_NOW:-$(date +%s)} - m) / 60))
}

tgpoll_check() {
  local entry bot kind target beat bw bc lines errs conflicts age re warn_n hint
  local -a entries
  local missing
  re=${TG_POLL_ERR_RE:-$TGPOLL_ERR_RE_DEFAULT}
  warn_n=${TG_POLL_ERR_WARN:-5}
  [[ $warn_n =~ ^[0-9]+$ ]] || warn_n=5
  IFS=$' \t\n' read -r -d '' -a entries <<<"${TG_POLLERS:-}" || true
  for entry in "${entries[@]}"; do
    if ! [[ $entry =~ ^([A-Za-z0-9_.-]+)=(unit|log):([^,]+)(,beat=(.+))?$ ]]; then
      bot=${entry%%=*}
      [[ $entry == *=* && $bot =~ ^[A-Za-z0-9_.-]+$ ]] || bot="?"
      note "tg_poll_errors:$bot" warn "запись TG_POLLERS не разобрана" "проверить TG_POLLERS в /etc/monitoring.env"
      continue
    fi
    bot=${BASH_REMATCH[1]}
    kind=${BASH_REMATCH[2]}
    target=${BASH_REMATCH[3]}
    beat=${BASH_REMATCH[5]:-}
    if [ "$kind" = unit ]; then
      hint="sudo journalctl -u $target --since '-1 hour' --no-pager"
    else
      hint="tail -n 50 $target"
    fi
    missing=""
    lines=$(tgpoll_lines "$kind" "$target") || missing=1
    # grep -c печатает 0 и выходит с кодом 1, когда совпадений нет: «|| true», а не «|| echo 0».
    conflicts=$(printf '%s\n' "$lines" | grep -aciE "$TGPOLL_CONFLICT_RE" || true)
    # Код 2 — выражение не разобрано, и число ошибок неизвестно.
    errs=$(printf '%s\n' "$lines" | grep -aciE -- "$re" 2>/dev/null) || [ $? = 1 ] || errs=""
    if [ "${conflicts:-0}" -gt 0 ]; then
      note "tg_poll_errors:$bot" crit "$conflicts Conflict за час — токен опрашивает второй поллер" "$hint"
    elif [ -n "$missing" ]; then
      note "tg_poll_errors:$bot" warn "источник не прочитан: $kind:$target" "проверить TG_POLLERS в /etc/monitoring.env; $hint"
    elif [ -z "$errs" ]; then
      note "tg_poll_errors:$bot" warn "выражение TG_POLL_ERR_RE не разобрано" "проверить TG_POLL_ERR_RE в /etc/monitoring.env"
    elif [ "$errs" -ge "$warn_n" ]; then
      note "tg_poll_errors:$bot" warn "$errs ошибок опроса за час (порог $warn_n) — сеть/DNS хоста или Telegram" "$hint"
    else
      note "tg_poll_errors:$bot" ok "$errs ошибок опроса за час"
    fi
    [ -n "$beat" ] || continue
    bw=15
    bc=60
    if [[ $beat =~ ^(.+):([0-9]+):([0-9]+)$ ]]; then
      beat=${BASH_REMATCH[1]}
      bw=${BASH_REMATCH[2]}
      bc=${BASH_REMATCH[3]}
    fi
    age=$(tgpoll_age_min "$beat")
    if [ -z "$age" ]; then
      note "tg_poll_age:$bot" warn "отметки опроса ещё не было" "ls -l $beat"
    else
      note "tg_poll_age:$bot" "$(grade "$age" "$bw" "$bc")" "удачный опрос $age мин назад" "$hint"
    fi
  done
}
