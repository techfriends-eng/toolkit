#!/usr/bin/env bash
# Отправка тревоги в Telegram.
# Вызов 1: alert.sh <имя-юнита>            — из alert@.service по OnFailure
# Вызов 2: alert.sh "" "произвольный текст" — из check.sh
# Код 0 — Telegram принял сообщение (или повтор заглушен), 1 — не принял; причина в stderr и journalctl -t monitoring.
set -uo pipefail
ENV_FILE=${MONITORING_ENV_FILE-/etc/monitoring.env}
# shellcheck source=/dev/null  # env-файлы хоста, в репо их нет
[ -n "$ENV_FILE" ] && [ -f "$ENV_FILE" ] && . "$ENV_FILE"
# Общий конфиг служебного чата и тем (T4): отсюда берётся тема Логи,
# если ALERT_THREAD_ID не задан явно.
# shellcheck source=/dev/null
[ -r /etc/bds-telegram.env ] && . /etc/bds-telegram.env

UNIT="${1:-}"
TEXT="${2:-}"
STAMP=""

# Повтор тревоги по одному и тому же юниту глушим так же, как у задач: ночь
# из восьми одинаковых сообщений ничего не добавляет к первому.
REPEAT_H="${ALERT_REPEAT_HOURS:-6}"
STAMP_DIR=${ALERT_STAMP_DIR:-/var/lib/monitoring/alerts}
if [ -n "$UNIT" ] && [ -z "$TEXT" ]; then
  mkdir -p "$STAMP_DIR" 2>/dev/null
  STAMP="$STAMP_DIR/$(echo "$UNIT" | tr -c 'A-Za-z0-9._-' '_')"
  if [ -f "$STAMP" ]; then
    AGE=$(( $(date +%s) - $(stat -c %Y "$STAMP" 2>/dev/null || echo 0) ))
    if [ "$AGE" -lt $(( REPEAT_H * 3600 )) ]; then
      exit 0
    fi
  fi
  : > "$STAMP"
fi

if [ -z "$TEXT" ]; then
  LOG=$(journalctl -u "$UNIT" -n 12 --no-pager 2>/dev/null | tail -12)
  TEXT="🔴 Отказ юнита: ${UNIT}
хост: ${MONITOR_NAME:-$(hostname)}

${LOG}

Разбор: sudo systemctl status ${UNIT} --no-pager"
fi

# Тема передаётся только когда задана: в General её указывать нельзя,
# Telegram ответит ошибкой. В личном чате темы тоже нет.
THREAD="${ALERT_THREAD_ID:-${BDS_TOPIC_LOGS:-}}"
case "${ALERT_CHAT_ID:-}" in -*) ;; *) THREAD="" ;; esac

# Хвост лога режут по байтам (tail -c в runjob.sh): половину буквы Telegram отвергает, как и текст длиннее 4096 знаков.
CLEAN=$(printf '%s' "$TEXT" | iconv -c -f UTF-8 -t UTF-8 2>/dev/null)
[ -n "$CLEAN" ] && TEXT=$CLEAN
TEXT=$(LC_ALL=C.UTF-8; [ "${#TEXT}" -le 3900 ] && printf '%s' "$TEXT" || printf '%s\n… (обрезано)' "${TEXT:0:3885}")

# Ответ Telegram: BODY — тело, HTTP — код (000 — ответа нет), ERR — ошибка curl.
# ALERT_PROXY — для хоста, откуда Telegram недоступен напрямую (supan8n в Yandex Cloud ходит через
# прокси gate01 по Tailscale, как n8n на том же хосте).
send() {
  local out err
  # Без временного файла (диск только для чтения, кончились inode) тревога всё равно уходит, теряется лишь текст ошибки.
  err=$(mktemp 2>/dev/null) || err=/dev/null
  # Адрес с токеном — через stdin (-K -), а не аргументом: список процессов виден всем пользователям хоста.
  # Кавычка, обратная черта и перевод строки в значении начали бы чужую опцию curl; в токене их не бывает.
  # shellcheck disable=SC1003
  out=$(printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$(tr -d '\r\n"\\' <<<"${TELEGRAM_BOT_TOKEN:-}")" |
    curl -sS -m 20 ${ALERT_PROXY:+--proxy "$ALERT_PROXY"} -w '\n%{http_code}' -X POST -K - \
    --data-urlencode "chat_id=${ALERT_CHAT_ID:-}" \
    ${THREAD:+--data-urlencode "message_thread_id=${THREAD}"} \
    --data-urlencode "text=${TEXT}" \
    --data-urlencode "disable_web_page_preview=true" 2>"$err")
  HTTP=${out##*$'\n'} BODY=${out%$'\n'*}
  ERR=$(cat "$err")
  [ "$err" = /dev/null ] || rm -f "$err"
}

# Сбой сети, 5xx и 429 — до трёх попыток; тема удалена — в General: тревога не в той теме лучше потерянной.
try=0
while [ "$try" -lt 3 ]; do
  try=$((try + 1))
  send
  [ "$HTTP" = 200 ] && exit 0
  pause=${ALERT_RETRY_SLEEP:-5}
  case "$HTTP" in
    429)
      wait_s=$(printf '%s' "$BODY" | sed -n 's/.*"retry_after":\([0-9]\{1,6\}\).*/\1/p')
      [ -n "$wait_s" ] && pause=$((wait_s > 30 ? 30 : wait_s))
      ;;
    400)
      [[ -n $THREAD && $BODY == *"message thread not found"* ]] || break
      logger -t monitoring "alert.sh: темы ${THREAD} нет, тревога уходит в General" 2>/dev/null
      THREAD="" # уход в General попытку не тратит; второй раз сюда не попасть
      try=$((try - 1))
      continue
      ;;
    4*) break ;;
  esac
  [ "$try" = 3 ] || sleep "$pause"
done

# Метка повтора снимается: недоставленная тревога не должна глушить следующую.
[ -z "$STAMP" ] || rm -f "$STAMP"
why="HTTP ${HTTP:-000}: $(printf '%s' "$BODY" | sed -n 's/.*"description":"\([^"]*\)".*/\1/p')${ERR}"
[ -n "${TELEGRAM_BOT_TOKEN:-}" ] && why=${why//"$TELEGRAM_BOT_TOKEN"/***}
why="тревога НЕ доставлена в Telegram (${why:0:300}): $(printf '%s' "$TEXT" | head -n 2 | tr '\n' ' ')"
echo "alert.sh: $why" >&2
logger -t monitoring "$why" 2>/dev/null
exit 1
