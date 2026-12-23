#!/usr/bin/env bash
# A && ok || bad безопасно: ok и bad не падают.
# shellcheck disable=SC2015,SC2016  # тело заглушек раскрывается при их запуске
# Тесты runjob.sh без базы: sudo подменён, он пишет SQL в файл и отвечает заготовкой. Запуск: bash ops/monitoring/runjob.test.sh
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
cat >"$tmp/bin/sudo" <<'SUDO'
#!/usr/bin/env bash
[ -z "${HANG:-}" ] || exec sleep 30
case "$*" in *' -c '*) sql=$* ;; *) sql=$(cat) ;; esac
printf '%s\n' "$sql" >>"$T/sql"
case "$sql" in *'insert into job_runs'*) echo 7 ;; *'select count'*) echo "${RECENT:-0}" ;; esac
SUDO
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$2" >>"$T/sent"\nexit "${ALERT_RC:-0}"\n' >"$tmp/bin/alert"
chmod +x "$tmp/bin"/*
run() { # ПЕРЕМЕННЫЕ… -- команда
  local -a e=()
  while [ "$1" != -- ]; do e+=("$1"); shift; done
  rm -f "$tmp/sql" "$tmp/sent"
  env T="$tmp" PATH="$tmp/bin:$PATH" MONITORING_ENV_FILE="" MONITORING_ALERT_CMD="$tmp/bin/alert" "${e[@]}" \
    bash "$HERE/runjob.sh" job1 "$@" >"$tmp/out" 2>&1
  rc=$?
}

run -- echo привет
[ "$rc" = 0 ] && [ ! -e "$tmp/sent" ] && grep -q "values ('job1'" "$tmp/sql" && grep -q привет "$tmp/out" && ok "успех: прогон записан, тревоги нет" || bad "успех" "$rc"

run -- sh -c 'exit 3'
[ "$rc" = 3 ] && grep -q 'job1 упала (код 3' "$tmp/sent" && ok "провал: тревога и код команды" || bad "провал" "$rc $(cat "$tmp/sent" 2>/dev/null)"
grep -q 'set alert_sent_at = now() where id = 7' "$tmp/sql" && ok "доставленная тревога отмечена у своего прогона" || bad "отметка" "$(cat "$tmp/sql")"
q=$(sed -n '/select count/,$p' "$tmp/sql" | sed '/set client_min/,$d')
grep -q "'alert_sent_at')::timestamptz > now() - interval '6 hours'" <<<"$q" && ! grep -q finished_at <<<"$q" && ok "глушение — от отправленной тревоги, а не от провалов" || bad "запрос глушения" "$q"

run RECENT=1 -- false
[ "$rc" = 1 ] && [ ! -e "$tmp/sent" ] && ok "недавняя тревога глушит повтор" || bad "повтор" "$(cat "$tmp/sent" 2>/dev/null)"

run ALERT_RC=1 -- false
[ -s "$tmp/sent" ] && ! grep -q 'set alert_sent_at' "$tmp/sql" && ok "недоставленная тревога следующую не глушит" || bad "недоставленная" "$(cat "$tmp/sql")"

SECONDS=0
run HANG=1 MONITORING_DB_TIMEOUT=1 -- false
[ "$SECONDS" -lt 15 ] && [ "$rc" = 1 ] && [ -s "$tmp/sent" ] && ok "зависшая база: тревога уходит" || bad "зависшая база" "$SECONDS с, код $rc"

[ "$fails" = 0 ] && echo "все тесты прошли" || { echo "провалов: $fails"; exit 1; }
