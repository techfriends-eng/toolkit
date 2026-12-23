#!/usr/bin/env bash
# A && ok || bad безопасно: ok и bad не падают.
# shellcheck disable=SC2015
# Тест alert.sh с подставными curl и logger: без сети и /etc/monitoring.env. Запуск: bash ops/monitoring/alert.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
fails=0
ok() { echo "ok   $1"; }
bad() {
  echo "FAIL $1 — получено: $2"
  fails=$((fails + 1))
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
# Ответы берутся по очереди из $tmp/replies: «код тело»; 000 — ошибка сети. Последний повторяется.
cat >"$tmp/bin/curl" <<'CURL'
#!/usr/bin/env bash
n=$(($(cat "$T/n" 2>/dev/null || echo 0) + 1))
echo "$n" >"$T/n"
printf '%s\n' "$@" >"$T/call$n"
case " $* " in *" -K - "*) cat >"$T/conf$n" ;; esac
line=$(sed -n "${n}p" "$T/replies")
[ -n "$line" ] || line=$(tail -n 1 "$T/replies")
code=${line%% *}
if [ "$code" = 000 ]; then
  echo "curl: (28) timeout $(printf 'x%.0s' $(seq "${PAD:-0}")) https://api.telegram.org/botTOKEN:1/sendMessage" >&2
  printf '\n000'
  exit 28
fi
printf '%s\n%s' "${line#* }" "$code"
CURL
# shellcheck disable=SC2016  # $* и $T раскрывает сам подставной logger
printf '#!/usr/bin/env bash\nshift 2\nprintf "%%s\\n" "$*" >>"$T/journal"\n' >"$tmp/bin/logger"
printf '#!/usr/bin/env bash\necho "строка журнала"\n' >"$tmp/bin/journalctl"
chmod +x "$tmp/bin"/*

run() { # <ответы> <аргументы alert.sh…>
  printf '%s\n' "$1" >"$tmp/replies"
  shift
  rm -f "$tmp"/n "$tmp"/call* "$tmp"/conf* "$tmp/journal"
  env -u ALERT_PROXY -u BDS_TOPIC_LOGS T="$tmp" PATH="$tmp/bin:$PATH" MONITORING_ENV_FILE="" ALERT_RETRY_SLEEP=0 \
    ALERT_STAMP_DIR="$tmp/stamps" TELEGRAM_BOT_TOKEN=TOKEN:1 ALERT_CHAT_ID=-100 ALERT_THREAD_ID=620 \
    bash "$HERE/alert.sh" "$@" 2>"$tmp/err"
  rc=$?
}
calls() { cat "$tmp/n" 2>/dev/null || echo 0; }

run '200 {"ok":true}' "" "привет"
[ "$rc:$(calls)" = 0:1 ] && grep -q '^message_thread_id=620$' "$tmp/call1" && ok "принято с первого раза, тема передана" || bad "успех" "$rc $(calls)"

grep -q 'botTOKEN:1/sendMessage' "$tmp/conf1" && ! grep -q TOKEN "$tmp/call1" && ok "токена в аргументах curl нет" || bad "токен в аргументах" "$(cat "$tmp/call1")"

run $'000 -\n502 bad\n200 {"ok":true}' "" "привет"
[ "$rc:$(calls)" = 0:3 ] && ok "сеть и 5xx повторяются" || bad "повтор" "$rc $(calls)"

run $'429 {"ok":false,"parameters":{"retry_after":0}}\n200 {"ok":true}' "" "привет"
[ "$rc:$(calls)" = 0:2 ] && ok "429 повторяется" || bad "429" "$rc $(calls)"

run $'400 {"ok":false,"description":"Bad Request: message thread not found"}\n200 {"ok":true}' "" "привет"
[ "$rc:$(calls)" = 0:2 ] && ! grep -q message_thread_id "$tmp/call2" && ok "темы нет — отправка в General" || bad "тема" "$rc $(calls)"

run '403 {"ok":false,"description":"Forbidden: bot was kicked"}' "" "привет"
[ "$rc:$(calls)" = 1:1 ] && grep -q 'bot was kicked.*привет' "$tmp/journal" && ok "отказ 4xx: код 1, без повторов, причина в журнале" || bad "4xx" "$rc $(calls) $(cat "$tmp/journal")"

run '000 -' "" "привет"
[ "$rc:$(calls)" = 1:3 ] && ! grep -q 'TOKEN:1' "$tmp/journal" "$tmp/err" && ok "сеть лежит: код 1, токена в журнале нет" || bad "сеть" "$rc $(calls) $(cat "$tmp/journal")"


# Длинная ошибка: место обрезки (300 знаков) перебирается через весь токен.
leak=""
for pad in $(seq 215 4 260); do
  PAD=$pad run '000 -' "" "привет"
  grep -q 'botTOK' "$tmp/journal" "$tmp/err" && leak="$leak $pad"
done
[ -z "$leak" ] && ok "обрезка не оставляет куска токена" || bad "обрезка токена" "$leak"

run $'502 bad\n502 bad\n400 {"ok":false,"description":"Bad Request: message thread not found"}\n200 {"ok":true}' "" "привет"
[ "$rc:$(calls)" = 0:4 ] && ok "уход в General не тратит последнюю попытку" || bad "тема на третьей попытке" "$rc $(calls)"

TMPDIR=/nonexist run '200 {"ok":true}' "" "привет"
[ "$rc:$(calls)" = 0:1 ] && ok "временный файл не создаётся — тревога уходит" || bad "нет /tmp" "$rc $(calls)"

printf '#!/usr/bin/env bash\nexit 127\n' >"$tmp/bin/iconv" && chmod +x "$tmp/bin/iconv"
run '200 {"ok":true}' "" "привет"
grep -q '^text=привет$' "$tmp/call1" && ok "iconv не работает — уходит исходный текст" || bad "iconv" "$(cat "$tmp/call1")"
rm "$tmp/bin/iconv"

run '403 {"ok":false}' x.service
[ "$rc" = 1 ] && run '200 {"ok":true}' x.service && [ "$(calls)" = 1 ] && ok "недоставленная тревога юнита не глушит следующую" || bad "метка после отказа" "$rc $(calls)"
run '200 {"ok":true}' x.service
[ "$rc:$(calls)" = 0:0 ] && ok "доставленная тревога глушит повтор" || bad "повтор юнита" "$rc $(calls)"

run '200 {"ok":true}' "" "$(printf 'привет' | tail -c 11)$(printf 'я%.0s' $(seq 5000))"
grep -q '^… (обрезано)$' "$tmp/call1" && ok "обрезка названа" || bad "обрезка" "$(tail -n 2 "$tmp/call1")"
n=$(sed -n 's/^text=//p' "$tmp/call1" | iconv -f UTF-8 -t UTF-32LE 2>/dev/null | wc -c)
[ "$n" = $(((3885 + 1) * 4)) ] && ok "половина буквы вырезана, текст 3885 знаков и пометка" || bad "текст" "$n байт"

[ "$fails" = 0 ] || exit 1
