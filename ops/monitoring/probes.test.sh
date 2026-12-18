#!/usr/bin/env bash
# A && ok || bad безопасно: ok и bad не падают.
# shellcheck disable=SC2015,SC1091,SC2329,SC2034  # note и подмены зовут модули; VAL — как в check.sh
# Тесты проб волны 2 (netprobe.sh, ec2idle.sh, tgpoll.sh, feeds.sh) без сети, root и AWS.
# Запуск: bash ops/monitoring/probes.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/netprobe.sh"
. "$HERE/ec2idle.sh"
. "$HERE/tgpoll.sh"
. "$HERE/feeds.sh"

fails=0
ok() { echo "ok   $1"; }
bad() {
  echo "FAIL $1 — получено: $2"
  fails=$((fails + 1))
}
declare -A SEV VAL HINT
note() {
  SEV[$1]=$2
  VAL[$1]=$3
  HINT[$1]=${4:-}
}
grade() {
  if [ "$1" -ge "$3" ]; then echo crit; elif [ "$1" -ge "$2" ]; then echo warn; else echo ok; fi
}
reset() {
  SEV=()
  VAL=()
  HINT=()
}
is() { # имя ключ ожидаемый_уровень
  [ "${SEV[$2]:-нет}" = "$3" ] && ok "$1" || bad "$1" "$2=${SEV[$2]:-нет}|${VAL[$2]:-}"
}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# --- netprobe: порты -----------------------------------------------------------
OPEN="10.0.0.1:5432 10.0.0.1:8000 1.2.3.4:5678"
netprobe_tcp() { [[ " $OPEN " == *" $1:$2 "* ]]; }
reset
PORT_PROBES="a=10.0.0.1:open:5432,8000 b=10.0.0.1:open:5432,6543 pub=1.2.3.4:closed:5432,5678 pub2=1.2.3.4:closed:5432 кривая=x:maybe:1"
netprobe_ports
is "порты: все открыты по эталону" ports:a ok
is "порты: закрыт обязательный" ports:b warn
[[ ${VAL[ports:b]} == *" 6543" && ${VAL[ports:b]} != *5432* ]] && ok "порты: назван только закрытый" || bad "порты: назван только закрытый" "${VAL[ports:b]}"
is "порты: открыт запрещённый" ports:pub warn
[[ ${VAL[ports:pub]} == *5678* ]] && ok "порты: назван открытый" || bad "порты: назван открытый" "${VAL[ports:pub]}"
is "порты: закрытые по эталону" ports:pub2 ok
is "порты: кривая запись видна" "ports:кривая" warn

# --- netprobe: Postgres --------------------------------------------------------
netprobe_pg() { [ "$1:$2" = 10.0.0.1:5432 ]; }
reset
PG_PROBES="up=10.0.0.1:5432 down=10.0.0.2:5432"
netprobe_pgs
is "pg: отвечает" pgremote:up ok
is "pg: не отвечает" pgremote:down crit

# --- netprobe: MCP -------------------------------------------------------------
# Подмена: код без секрета берётся из HTTP_<хост>, с секретом — 200 и serverInfo, если в аргументах верный секрет.
netprobe_http() {
  local url=$1
  shift
  printf '%s\n' "$url $*" >>"$tmp/http.log"
  case "$url $*" in
    *"s3cr3t"*) printf '200\n{"result":{"serverInfo":{"name":"x"}}}\n' ;;
    *"Authorization: Bearer"* | *"/wrong/"*) printf '403\n\n' ;;
    https://dead/*) printf '000\n\n' ;;
    https://gw401/*) printf '401\n\n' ;;
    https://gw404/*) printf '404\n\n' ;;
    *) printf '500\n\n' ;;
  esac
}
echo 'bearer=s3cr3t' >"$tmp/bearer"
echo 'bearer=bad' >"$tmp/badbearer"
echo 'url=https://gw404/s3cr3t/mcp' >"$tmp/url"
echo 'что-то' >"$tmp/junk"
reset
MCP_PROBES="dead plain tok badtok path junk wrong-code noconf"
MCP_PROBE_DEAD_URL=https://dead/mcp
MCP_PROBE_PLAIN_URL=https://gw401/mcp
MCP_PROBE_TOK_URL=https://gw401/mcp MCP_PROBE_TOK_AUTH_FILE=$tmp/bearer
MCP_PROBE_BADTOK_URL=https://gw401/mcp MCP_PROBE_BADTOK_AUTH_FILE=$tmp/badbearer
MCP_PROBE_PATH_URL=https://gw404/ MCP_PROBE_PATH_EXPECT=404 MCP_PROBE_PATH_AUTH_FILE=$tmp/url
MCP_PROBE_JUNK_URL=https://gw401/mcp MCP_PROBE_JUNK_AUTH_FILE=$tmp/junk
MCP_PROBE_WRONG_CODE_URL=https://gw404/
netprobe_mcps
is "mcp: нет ответа" mcp:dead crit
is "mcp: 401 без токена" mcp:plain ok
is "mcp: токен, initialize прошёл" mcp:tok ok
is "mcp: неверный токен" mcp:badtok warn
is "mcp: секрет в пути, 404 без него" mcp:path ok
is "mcp: файл секрета не в формате" mcp:junk warn
is "mcp: код не тот (имя с дефисом)" mcp:wrong-code warn
is "mcp: адрес не задан" mcp:noconf warn
leak=0
for k in "${!VAL[@]}"; do [[ "${VAL[$k]}${HINT[$k]}" == *s3cr3t* ]] && leak=1; done
[ "$leak" = 0 ] && ok "mcp: секрет не попал в текст и подсказку" || bad "mcp: секрет не попал в текст и подсказку" "утечка"

# --- ec2idle -------------------------------------------------------------------
export EC2IDLE_NOW
EC2IDLE_NOW=$(date -d '2026-12-18T12:00:00Z' +%s)
ec2idle_describe() {
  case "$1" in
    i-stopped) echo "stopped 2026-12-18T05:00:00+00:00" ;;
    i-fresh) echo "running 2026-12-18T11:00:00+00:00" ;;
    i-old | i-busy | i-idle) echo "running 2026-12-18T08:00:00+00:00" ;;
    i-none) echo "None" ;;
    *) return 1 ;;
  esac
}
ec2idle_busy() { [ "$1" = busy ]; }
reset
EC2_IDLE_WATCH="st=i-stopped@r fresh=i-fresh@r old=i-old@r busy=i-busy@r idle=i-idle@r err=i-err@r none=i-none@r"
EC2_IDLE_BUSY_CMD_BUSY=busy
EC2_IDLE_BUSY_CMD_IDLE=idle
ec2idle_check
is "ec2: выключен" ec2:st ok
is "ec2: включён недавно" ec2:fresh ok
is "ec2: включён 4 ч, команды занятости нет" ec2:old warn
is "ec2: включён 4 ч, занят" ec2:busy ok
is "ec2: включён 4 ч без прогона и ssh" ec2:idle warn
[[ ${VAL[ec2:idle]} == *"240 мин"* ]] && ok "ec2: время в тексте" || bad "ec2: время в тексте" "${VAL[ec2:idle]}"
is "ec2: AWS не ответил" ec2:err warn
is "ec2: пустой ответ" ec2:none warn

# --- tgpoll --------------------------------------------------------------------
export TGPOLL_NOW
TGPOLL_NOW=$(date +%s)
tgpoll_lines() {
  case "$2" in
    quiet) echo "поллер запущен" ;;
    noisy) for _ in 1 2 3 4 5 6; do echo "getUpdates: TypeError: fetch failed"; done ;;
    few) printf '%s\n' "Too Many Requests: retry after 5" "Bad Gateway" ;;
    dup) printf '%s\n' "fetch failed" "409: Conflict: terminated by other getUpdates request" ;;
    empty) ;;
  esac
}
touch "$tmp/beat_fresh"
touch -d '-40 minutes' "$tmp/beat_warn"
touch -d '-3 hours' "$tmp/beat_old"
reset
TG_POLLERS="q=unit:quiet,beat=$tmp/beat_fresh n=unit:noisy,beat=$tmp/beat_warn f=log:few,beat=$tmp/beat_old:130:250 d=unit:dup e=unit:empty,beat=$tmp/none x=file:oops"
tgpoll_check
is "tg: тихий журнал" tg_poll_errors:q ok
is "tg: свежая отметка" tg_poll_age:q ok
is "tg: 6 ошибок за час" tg_poll_errors:n warn
is "tg: отметка 40 мин" tg_poll_age:n warn
is "tg: 2 ошибки ниже порога" tg_poll_errors:f ok
is "tg: свои пороги отметки (180 мин при 130/250)" tg_poll_age:f warn
is "tg: Conflict" tg_poll_errors:d crit
[ -z "${SEV[tg_poll_age:d]:-}" ] && ok "tg: без beat ключа возраста нет" || bad "tg: без beat ключа возраста нет" "${SEV[tg_poll_age:d]}"
is "tg: пустой журнал" tg_poll_errors:e ok
is "tg: отметки нет" tg_poll_age:e warn
is "tg: кривая запись видна" tg_poll_errors:x warn

# --- feeds ---------------------------------------------------------------------
FEEDS_DB=sat
feeds_rows() {
  printf '%s\n' 'bds|18|16|{"503": 16}|12' 'python|52|0|{}|500' 'half|10|5||30' 'kafka|9|x||1'
}
reset
feeds_check
is "ленты: 16 из 18" feeds_down:bds warn
[[ ${VAL[feeds_down:bds]} == *"16 из 18"* && ${VAL[feeds_down:bds]} == *503* ]] && ok "ленты: числа и коды в тексте" || bad "ленты: числа и коды в тексте" "${VAL[feeds_down:bds]}"
is "ленты: без ошибок" feeds_down:python ok
is "ленты: ровно половина — не warn" feeds_down:half ok
[ -z "${SEV[feeds_down:kafka]:-}" ] && ok "ленты: нечисловая строка пропущена" || bad "ленты: нечисловая строка пропущена" "${SEV[feeds_down:kafka]}"
feeds_rows() { return 1; }
reset
feeds_check
is "ленты: база не прочитана" feeds_down warn

echo
[ "$fails" = 0 ] && echo "все тесты прошли" || { echo "провалов: $fails"; exit 1; }
