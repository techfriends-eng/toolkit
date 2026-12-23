#!/usr/bin/env bash
# A && ok || bad безопасно: ok и bad не падают.
# shellcheck disable=SC2015,SC1091
# Тесты выгрузки состояния без базы. Запуск: bash ops/monitoring/statesink.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/statesink.sh"

fails=0
ok() { echo "ok   $1"; }
bad() {
  echo "FAIL $1 — получено: $2"
  fails=$((fails + 1))
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/state" <<'STATE'
agent:orphaned=warn
disk=ok
unit:mcp-wsa-ro=crit
bad'key=ok
x'); drop table t; --=ok
disk2=unknown
мусор
STATE

sql=$(state_sink_sql wsa100 "$tmp/state")
[[ $sql == *"values ('agent:orphaned', 'warn'), ('disk', 'ok'), ('unit:mcp-wsa-ro', 'crit')),"* ]] && ok "строки state в values, мусор отброшен" || bad "values" "$sql"
[[ $sql != *drop* && $sql != *unknown* && $sql != *"bad'key"* ]] && ok "кавычки и чужие уровни не попадают в SQL" || bad "экранирование" "$sql"
[[ $sql == *"on p.host = 'wsa100' and p.key = c.key"* && $sql == *"on conflict (host, key)"* ]] && ok "смены и upsert в пределах хоста" || bad "host" "$sql"
[[ $sql == *"left join health.check_state p"* && $sql == *"(p.key is null and c.level <> 'ok') or p.level <> c.level"* ]] && ok "новый ключ не в норме — смена с пустым prev" || bad "новый ключ" "$sql"

state_sink_sql "ws'a" "$tmp/state" >/dev/null 2>&1
rc=$?
[ "$rc" = 2 ] && ok "недопустимое имя хоста — отказ" || bad "имя хоста" "код $rc"

printf 'disk=ok\nmem=warn' >"$tmp/nonl"
sql=$(state_sink_sql wsa100 "$tmp/nonl")
[[ $sql == *"('disk', 'ok'), ('mem', 'warn')"* ]] && ok "последняя строка без перевода строки не теряется" || bad "без \\n" "$sql"

: >"$tmp/empty"
state_sink_sql wsa100 "$tmp/empty" >/dev/null 2>&1 && bad "пустой state" "код 0" || ok "пустой state — SQL не строится"

MONITORING_STATE_SINK="cat >'$tmp/got'" state_sink_push gate02 "$tmp/state"
grep -q "select 'gate02', key, level, now() from cur" "$tmp/got" && ok "приёмник получил SQL на stdin" || bad "приёмник" "$(cat "$tmp/got" 2>/dev/null)"

MONITORING_STATE_SINK="exit 3" state_sink_push gate02 "$tmp/state" && bad "сбой приёмника" "код 0" || ok "сбой приёмника виден по коду"
MONITORING_STATE_SINK_TIMEOUT=1 MONITORING_STATE_SINK="sleep 5" state_sink_push gate02 "$tmp/state" && bad "таймаут" "код 0" || ok "зависший приёмник обрывается"

SECONDS=0
MONITORING_STATE_SINK_TIMEOUT=1 MONITORING_STATE_SINK='trap "" TERM; sleep 12; sleep 12' state_sink_push gate02 "$tmp/state"
[ "$SECONDS" -lt 10 ] && ok "приёмник, глухой к TERM, обрывается" || bad "глухой приёмник" "$SECONDS с"
err=$(MONITORING_STATE_SINK='echo причина >&2; exit 3' state_sink_push gate02 "$tmp/state" 2>&1)
[ "$err" = причина ] && ok "ошибка приёмника доходит до журнала" || bad "ошибка приёмника" "$err"

[ "$fails" = 0 ] && echo "все тесты прошли" || { echo "провалов: $fails"; exit 1; }
