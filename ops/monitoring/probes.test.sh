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
journal_present() { [ -z "${NO_JOURNAL:-}" ]; }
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
# Настоящий netprobe_tcp: отказ соединения — «закрыт» (1), несуществующее имя — «сеть не дала проверить» (2),
# а адрес с подстановкой команды не исполняется.
free_port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])' 2>/dev/null || echo 1)
netprobe_tcp 127.0.0.1 "$free_port"
[ $? = 1 ] && ok "tcp: отказ соединения — закрыт" || bad "tcp: отказ соединения — закрыт" "код не 1"
netprobe_tcp no-such-host.invalid 80
[ $? = 2 ] && ok "tcp: нет DNS — не «закрыт»" || bad "tcp: нет DNS — не «закрыт»" "код не 2"
NETPROBE_TIMEOUT=abc netprobe_tcp 127.0.0.1 "$free_port"
[ $? = 1 ] && ok "tcp: нечисловой таймаут заменён на 4" || bad "tcp: нечисловой таймаут заменён на 4" "код не 1"
netprobe_tcp "\$(touch $tmp/pwned)" 80
[ ! -e "$tmp/pwned" ] && ok "tcp: адрес из конфига не исполняется" || bad "tcp: адрес из конфига не исполняется" "файл создан"

OPEN="10.0.0.1:5432 10.0.0.1:8000 1.2.3.4:5678 ::1:5432"
netprobe_tcp() {
  [ "$1" != nodns ] || return 2
  [[ " $OPEN " == *" $1:$2 "* ]]
}
reset
PORT_PROBES="a=10.0.0.1:open:5432,8000 b=10.0.0.1:open:5432,6543 pub=1.2.3.4:closed:5432,5678 pub2=1.2.3.4:closed:5432 кривая=x:maybe:1"
# Вторая строка значения: многострочная переменная читается целиком.
PORT_PROBES="$PORT_PROBES
  line2=10.0.0.1:open:8000 empty=[]:open:80"
PORT_PROBES="$PORT_PROBES v6=[::1]:open:5432 v6b=::1:open:5432 net-c=nodns:closed:80 net-o=nodns:open:80 10.0.0.1:open:80 noaddr=open:80"
( cd "$tmp" && touch 1 : ) 2>/dev/null # файлы, в имена которых раскрылся бы [::1] при globbing
cd "$tmp" || exit 1
netprobe_ports
cd "$HERE" || exit 1
is "порты: IPv6 в скобках" ports:v6 ok
is "порты: IPv6 без скобок" ports:v6b ok
is "порты: нет DNS в режиме closed — не ok" ports:net-c warn
is "порты: нет DNS в режиме open" ports:net-o warn
is "порты: записи без имени и без адреса видны" "ports:?" warn
is "порты: запись без адреса видна" ports:noaddr warn
[ -z "${SEV[ports:10.0.0.1]:-}" ] && ok "порты: запись без имени не стала ключом" || bad "порты: запись без имени не стала ключом" "${SEV[ports:10.0.0.1]}"
is "порты: вторая строка значения прочитана" ports:line2 ok
is "порты: пустые скобки" ports:empty warn
is "порты: все открыты по эталону" ports:a ok
is "порты: закрыт обязательный" ports:b warn
[[ ${VAL[ports:b]} == *" 6543" && ${VAL[ports:b]} != *5432* ]] && ok "порты: назван только закрытый" || bad "порты: назван только закрытый" "${VAL[ports:b]}"
is "порты: открыт запрещённый" ports:pub warn
[[ ${VAL[ports:pub]} == *5678* ]] && ok "порты: назван открытый" || bad "порты: назван открытый" "${VAL[ports:pub]}"
is "порты: закрытые по эталону" ports:pub2 ok
is "порты: кривая запись видна" "ports:?" warn

# --- netprobe: Postgres --------------------------------------------------------
netprobe_pg() { [ "$1:$2" = 10.0.0.1:5432 ]; }
reset
PG_PROBES="up=10.0.0.1:5432 down=10.0.0.2:5432 bad=10.0.0.1 v6=[10.0.0.1]:5432
empty=[]:5432"
netprobe_pgs
is "pg: пустые скобки — не локальный сокет" pgremote:empty warn
is "pg: запись без порта — warn, а не crit" pgremote:bad warn
is "pg: скобки сняты" pgremote:v6 ok
is "pg: отвечает" pgremote:up ok
is "pg: не отвечает" pgremote:down crit

# --- netprobe: MCP -------------------------------------------------------------
# Настоящий netprobe_http с подставным curl: секрет приходит только со stdin, в argv его нет.
mkdir "$tmp/bin"
cat >"$tmp/bin/curl" <<CURL
#!/usr/bin/env bash
printf '%s\n' "\$*" >"$tmp/curl.argv"
cat >"$tmp/curl.stdin"
printf '{"result":{"serverInfo":{}}}\n200'
CURL
chmod +x "$tmp/bin/curl"
resp=$(netprobe_post_cfg 'https://gw/s3cr3t"x/mcp' '{"a":"b"}' 'tok\s3cr3t' | PATH="$tmp/bin:$PATH" netprobe_http)
[ "${resp%%$'\n'*}" = 200 ] && ok "http: код первой строкой" || bad "http: код первой строкой" "$resp"
grep -q s3cr3t "$tmp/curl.argv" && bad "http: секрета нет в argv curl" "$(cat "$tmp/curl.argv")" || ok "http: секрета нет в argv curl"
grep -qF 'url = "https://gw/s3cr3t\"x/mcp"' "$tmp/curl.stdin" && grep -qF 'Authorization: Bearer tok\\s3cr3t' "$tmp/curl.stdin" &&
  grep -qF 'data = "{\"a\":\"b\"}"' "$tmp/curl.stdin" && ok "http: адрес, токен и тело идут со stdin с экранированием" || bad "http: stdin" "$(cat "$tmp/curl.stdin")"
resp=$(netprobe_post_cfg $'https://gw/\n-v' '{}' | PATH="$tmp/bin:$PATH" netprobe_http)
[ "$(grep -c "" "$tmp/curl.stdin")" = 5 ] && grep -qF 'url = "https://gw/\n-v"' "$tmp/curl.stdin" && ok "http: перевод строки в адресе не даёт новой опции curl" || bad "http: перевод строки" "$(cat "$tmp/curl.stdin")"
printf '#!/usr/bin/env bash\nexit 2\n' >"$tmp/bin/curl"
resp=$(netprobe_post_cfg https://gw/ '{}' | PATH="$tmp/bin:$PATH" netprobe_http)
[ "${resp%%$'\n'*}" = 000 ] && ok "http: curl без вывода — 000" || bad "http: curl без вывода — 000" "$resp"

# Подмена: настройки curl приходят со stdin, ответ зависит от адреса и секрета в них.
netprobe_http() {
  local cfg
  cfg=$(cat)
  case "$cfg" in
    *'\r'*) printf '000\n\n' ;;
    *"s3cr3t"*) printf '200\n{"result":{"serverInfo":{"name":"x"}}}\n' ;;
    *"Authorization: Bearer"* | *"/wrong/"*) printf '403\n\n' ;;
    *'"https://dead/'*) printf '000\n\n' ;;
    *'"https://gw401/'*) printf '401\n\n' ;;
    *'"https://gw404/'*) printf '404\n\n' ;;
    *) printf '500\n\n' ;;
  esac
}
echo 'bearer=s3cr3t' >"$tmp/bearer"
echo 'bearer=bad' >"$tmp/badbearer"
echo 'url=https://gw404/s3cr3t/mcp' >"$tmp/url"
echo 'что-то' >"$tmp/junk"
printf 'bearer=s3cr3t\r\n' >"$tmp/crlf"
reset
MCP_PROBES="dead plain tok badtok path junk wrong-code noconf
  crlf"
MCP_PROBE_CRLF_URL=https://gw401/mcp MCP_PROBE_CRLF_AUTH_FILE=$tmp/crlf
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
is "mcp: файл секрета с CRLF, имя со второй строки" mcp:crlf ok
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
    i-nodate) echo "running" ;;
    *) return 1 ;;
  esac
}
ec2idle_busy() { [ "$1" = busy ]; }
export EC2_IDLE_STATE_DIR
EC2_IDLE_STATE_DIR=$(mktemp -d)
reset
EC2_IDLE_WATCH="st=i-stopped@r
 fresh=i-fresh@r old=i-old@r busy=i-busy@r idle=i-idle@r err=i-err@r none=i-none@r nodate=i-nodate@r my-host=i-old@eu-north-1 битая=i-old noat=i-old"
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
is "ec2: running без даты — не ok" ec2:nodate warn
[[ ${VAL[ec2:nodate]} == *"не разобрано"* ]] && ok "ec2: пустая дата не стала полночью" || bad "ec2: пустая дата не стала полночью" "${VAL[ec2:nodate]}"
is "ec2: имя с дефисом" ec2:my-host warn
is "ec2: запись без @ видна" ec2:noat warn
is "ec2: запись с кривым именем видна" "ec2:?" warn
# Потолок непрерывной работы: занятый хост дольше EC2_IDLE_HARD_MAX_MIN — warn; ниже потолка и без потолка — ok.
reset
EC2_IDLE_WATCH="busy=i-busy@r fresh=i-fresh@r idle=i-idle@r"
EC2_IDLE_HARD_MAX_MIN=180
ec2idle_check
is "ec2: занят дольше потолка" ec2:busy warn
[[ ${VAL[ec2:busy]} == *"потолок 180"* ]] && ok "ec2: потолок в тексте" || bad "ec2: потолок в тексте" "${VAL[ec2:busy]}"
is "ec2: потолок не трогает недавно включённый" ec2:fresh ok
[[ ${VAL[ec2:idle]} == *"без прогона"* ]] && ok "ec2: простой важнее потолка" || bad "ec2: простой важнее потолка" "${VAL[ec2:idle]}"
reset
EC2_IDLE_HARD_MAX_MIN=300
ec2idle_check
is "ec2: занят ниже потолка" ec2:busy ok
reset
EC2_IDLE_HARD_MAX_MIN=мусор
ec2idle_check
is "ec2: нечисловой потолок выключен" ec2:busy ok
unset EC2_IDLE_HARD_MAX_MIN
# Отсрочка после занятости: «занят» → «свободен» в пределах EC2_IDLE_GRACE_MIN не warn (мигание 22.12).
rm -rf "$EC2_IDLE_STATE_DIR"
reset
EC2_IDLE_WATCH="flap=i-busy@r"
EC2_IDLE_BUSY_CMD_FLAP=busy
ec2idle_check
is "ec2: занят — ok" ec2:flap ok
[ -f "$EC2_IDLE_STATE_DIR/flap.busy" ] && ok "ec2: отметка занятости записана" || bad "ec2: отметка занятости записана" "нет файла"
EC2_IDLE_BUSY_CMD_FLAP=idle
EC2IDLE_NOW=$((EC2IDLE_NOW + 30 * 60))
reset
ec2idle_check
is "ec2: свободен 30 мин после занятости — ещё ok" ec2:flap ok
[[ ${VAL[ec2:flap]} == *"был занят 30 мин назад"* ]] && ok "ec2: отсрочка в тексте" || bad "ec2: отсрочка в тексте" "${VAL[ec2:flap]}"
EC2IDLE_NOW=$((EC2IDLE_NOW + 15 * 60))
reset
ec2idle_check
is "ec2: свободен 45 мин — warn" ec2:flap warn
# Потолок действует и в отсрочке: выше потолка ключ не возвращается в ok при паузе прогона (ревью PR 24).
reset
EC2IDLE_NOW=$((EC2IDLE_NOW - 30 * 60))
EC2_IDLE_HARD_MAX_MIN=180
ec2idle_check
is "ec2: выше потолка, свободен в отсрочке — warn" ec2:flap warn
[[ ${VAL[ec2:flap]} == *"потолок 180"*"был занят 15 мин назад"* ]] && ok "ec2: потолок и отсрочка в тексте" || bad "ec2: потолок и отсрочка в тексте" "${VAL[ec2:flap]}"
unset EC2_IDLE_HARD_MAX_MIN
EC2IDLE_NOW=$((EC2IDLE_NOW + 30 * 60))
# Имя «.»: отметка — обычный файл с суффиксом, а не сам каталог.
reset
EC2_IDLE_WATCH=".=i-busy@r"
EC2_IDLE_BUSY_CMD__=busy
ec2idle_check
[ -f "$EC2_IDLE_STATE_DIR/..busy" ] && ok "ec2: имя из точки — отметка файлом" || bad "ec2: имя из точки — отметка файлом" "нет файла"
rm -f "$EC2_IDLE_STATE_DIR/..busy"
EC2_IDLE_WATCH="flap=i-busy@r"
reset
EC2_IDLE_GRACE_MIN=0
EC2IDLE_NOW=$((EC2IDLE_NOW - 40 * 60))
ec2idle_check
is "ec2: отсрочка 0 — warn сразу" ec2:flap warn
unset EC2_IDLE_GRACE_MIN
# Сухой прогон отметку не пишет и не стирает; выключенный инстанс отметку снимает.
rm -rf "$EC2_IDLE_STATE_DIR"
reset
EC2_IDLE_BUSY_CMD_FLAP=busy
CHECK_DRY=1 ec2idle_check
[ ! -e "$EC2_IDLE_STATE_DIR/flap.busy" ] && ok "ec2: CHECK_DRY отметку не пишет" || bad "ec2: CHECK_DRY отметку не пишет" "файл есть"
ec2idle_check
EC2_IDLE_WATCH="flap=i-stopped@r"
reset
ec2idle_check
[ ! -e "$EC2_IDLE_STATE_DIR/flap.busy" ] && ok "ec2: выключен — отметка снята" || bad "ec2: выключен — отметка снята" "файл есть"
rm -rf "$EC2_IDLE_STATE_DIR"
EC2IDLE_NOW=$(date -d '2026-12-18T12:00:00Z' +%s)
# Настоящий ec2idle_describe с подставным aws: только describe-instances, файл ключа — через окружение.
cat >"$tmp/bin/aws" <<AWS
#!/usr/bin/env bash
printf '%s|%s\n' "\$*" "\${AWS_SHARED_CREDENTIALS_FILE-unset}" >>"$tmp/aws.log"
echo "stopped 2026-12-18T05:00:00+00:00"
AWS
chmod +x "$tmp/bin/aws"
(
  unset -f ec2idle_describe
  . "$HERE/ec2idle.sh"
  unset AWS_SHARED_CREDENTIALS_FILE
  PATH="$tmp/bin:$PATH" ec2idle_describe i-1 r >/dev/null
  EC2_IDLE_AWS_CREDENTIALS_FILE=/etc/x PATH="$tmp/bin:$PATH" ec2idle_describe i-1 r >/dev/null
)
[ "$(grep -c '^ec2 describe-instances ' "$tmp/aws.log")" = 2 ] && ok "ec2: зовётся только describe-instances" || bad "ec2: зовётся только describe-instances" "$(cat "$tmp/aws.log")"
[[ $(sed -n 1p "$tmp/aws.log") == *"|unset" && $(sed -n 2p "$tmp/aws.log") == *"|/etc/x" ]] && ok "ec2: файл ключа передаётся, только когда задан" || bad "ec2: файл ключа" "$(cat "$tmp/aws.log")"

# --- tgpoll --------------------------------------------------------------------
export TGPOLL_NOW
TGPOLL_NOW=$(date +%s)
tgpoll_lines() {
  case "$2" in
    quiet) echo "поллер запущен" ;;
    noisy) for _ in 1 2 3 4 5 6; do echo "getUpdates: TypeError: fetch failed"; done ;;
    few) printf '%s\n' "Too Many Requests: retry after 5" "Bad Gateway" ;;
    dup) printf '%s\n' "fetch failed" "409: Conflict: terminated by other getUpdates request" ;;
    sql) printf '%s\n' "insert ... ON CONFLICT do update" "merge conflict in file" "HTTP 409 Conflict from api.github.com" ;;
    upper) for _ in 1 2 3 4 5; do echo "getUpdates Error: socket hang up"; done ;;
    empty) ;;
  esac
}
touch "$tmp/beat_fresh"
touch -d '-40 minutes' "$tmp/beat_warn"
touch -d '-3 hours' "$tmp/beat_old"
reset
TG_POLLERS="q=unit:quiet,beat=$tmp/beat_fresh
  n=unit:noisy,beat=$tmp/beat_warn f=log:few,beat=$tmp/beat_old:130:250 d=unit:dup e=unit:empty,beat=$tmp/none x=file:oops s=unit:sql u=unit:upper my-bot=unit:quiet,beat=$tmp/a:b/c:10:20 nokind=unit unit:noname"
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
is "tg: чужой Conflict (SQL, git, 409 другого API) — не crit" tg_poll_errors:s ok
is "tg: Error с заглавной считается" tg_poll_errors:u warn
is "tg: имя с дефисом, двоеточия в пути beat" tg_poll_errors:my-bot ok
[[ ${HINT[tg_poll_age:my-bot]:-} == "ls -l $tmp/a:b/c" ]] && ok "tg: путь beat с двоеточиями разобран" || bad "tg: путь beat с двоеточиями разобран" "${HINT[tg_poll_age:my-bot]:-}"
is "tg: запись без источника видна" tg_poll_errors:nokind warn
is "tg: запись без имени видна" "tg_poll_errors:?" warn
# Настоящий tgpoll_lines для log: каталог вместо файла и старый лог строк не дают.
(
  unset -f tgpoll_lines
  . "$HERE/tgpoll.sh"
  echo "fetch failed" >"$tmp/old.log"
  touch -d '-2 hours' "$tmp/old.log"
  echo "fetch failed" >"$tmp/new.log"
  [ -z "$(tgpoll_lines log "$tmp")" ] && [ -z "$(tgpoll_lines log "$tmp/old.log")" ] && [ -n "$(tgpoll_lines log "$tmp/new.log")" ]
) && ok "tg: log — только свежий файл, каталог не обходится" || bad "tg: log — только свежий файл" "строки не те"

# Файл есть, а чтение отказало; у юнита нет файлов журнала — «не прочитано», а не «0 ошибок».
mkdir -p "$tmp/eio" "$tmp/nofind"
printf '#!/usr/bin/env bash\necho "tail: error reading: Input/output error" >&2\nexit 1\n' | tee "$tmp/eio/tail" >"$tmp/nofind/find"
printf '#!/usr/bin/env bash\necho loaded\n' >"$tmp/eio/systemctl"
printf '#!/usr/bin/env bash\nexit 0\n' >"$tmp/eio/journalctl"
chmod +x "$tmp/eio/"* "$tmp/nofind/find"
(
  unset -f tgpoll_lines
  . "$HERE/tgpoll.sh"
  PATH="$tmp/eio:$PATH" TG_POLLERS="eio=log:$tmp/new.log old=log:$tmp/old.log" tgpoll_check
  PATH="$tmp/nofind:$PATH" TG_POLLERS="find=log:$tmp/new.log" tgpoll_check
  PATH="$tmp/eio:$PATH" NO_JOURNAL=1 TG_POLLERS="nojournal=unit:live" tgpoll_check
  for k in eio old find nojournal; do echo "$k=${SEV[tg_poll_errors:$k]}"; done
) >"$tmp/eio.out"
[ "$(tr '\n' ' ' <"$tmp/eio.out")" = "eio=warn old=ok find=warn nojournal=warn " ] && ok "tg: отказ чтения лога, find и журнала — warn" || bad "tg: отказ чтения" "$(cat "$tmp/eio.out")"

# Источника нет или выражение битое — «не проверено», а не «0 ошибок».
mkdir -p "$tmp/sd"
cat >"$tmp/sd/systemctl" <<'STUB'
#!/usr/bin/env bash
case "${*: -1}" in live) echo loaded ;; gone) echo not-found ;; *) exit 1 ;; esac
STUB
printf '#!/usr/bin/env bash\necho "поллер запущен"\n' >"$tmp/sd/journalctl"
chmod +x "$tmp/sd/systemctl" "$tmp/sd/journalctl"
(
  unset -f tgpoll_lines
  . "$HERE/tgpoll.sh"
  PATH="$tmp/sd:$PATH"
  TG_POLLERS="live=unit:live gone=unit:gone,beat=$tmp/beat_fresh nosd=unit:nosd nolog=log:$tmp/нет.log dir=log:$tmp old=log:$tmp/old.log"
  tgpoll_check
  TG_POLLERS="re=unit:live" TG_POLL_ERR_RE='fetch (failed' tgpoll_check
  for k in live gone nosd nolog dir old re; do echo "$k=${SEV[tg_poll_errors:$k]}|${VAL[tg_poll_errors:$k]}"; done
  echo "age=${SEV[tg_poll_age:gone]}"
) >"$tmp/src.out"
want="live=ok|0 ошибок опроса за час
gone=warn|источник не прочитан: unit:gone
nosd=warn|источник не прочитан: unit:nosd
nolog=warn|источник не прочитан: log:$tmp/нет.log
dir=warn|источник не прочитан: log:$tmp
old=ok|0 ошибок опроса за час
re=warn|выражение TG_POLL_ERR_RE не разобрано
age=ok"
[ "$(cat "$tmp/src.out")" = "$want" ] && ok "tg: нет источника или битое выражение — warn" || bad "tg: источник" "$(cat "$tmp/src.out")"

# --- feeds ---------------------------------------------------------------------
FEEDS_DB=sat
feeds_rows() {
  echo "$1" >"$tmp/feeds.arg"
  printf '%s\n' 'bds|18|16|{"503": 16}|12' 'python|52|0|{}|500' 'half|10|5||30' 'kafka|9|x||1' 'zero|0|0||1'
}
reset
FEEDS_MAX_AGE_H="1; drop table x" FEEDS_WARN_PCT=abc feeds_check
[ "$(cat "$tmp/feeds.arg")" = 72 ] && ok "ленты: нечисловой возраст заменён на 72" || bad "ленты: нечисловой возраст заменён на 72" "$(cat "$tmp/feeds.arg")"
is "ленты: база читается" feeds_down:_db ok
[ -z "${SEV[feeds_down:zero]:-}" ] && ok "ленты: 0 лент — без деления на ноль" || bad "ленты: 0 лент" "${SEV[feeds_down:zero]}"
is "ленты: 16 из 18" feeds_down:bds warn
[[ ${VAL[feeds_down:bds]} == *"16 из 18"* && ${VAL[feeds_down:bds]} == *503* ]] && ok "ленты: числа и коды в тексте" || bad "ленты: числа и коды в тексте" "${VAL[feeds_down:bds]}"
is "ленты: без ошибок" feeds_down:python ok
is "ленты: ровно половина — не warn" feeds_down:half ok
[ -z "${SEV[feeds_down:kafka]:-}" ] && ok "ленты: нечисловая строка пропущена" || bad "ленты: нечисловая строка пропущена" "${SEV[feeds_down:kafka]}"
reset
FEEDS_WARN_PCT=08 feeds_check 2>"$tmp/feeds.err"
[ "${SEV[feeds_down:bds]:-}" = warn ] && [ ! -s "$tmp/feeds.err" ] && ok "ленты: порог 08 — не восьмеричный" || bad "ленты: порог 08" "$(cat "$tmp/feeds.err")"
feeds_rows() { return 1; }
reset
feeds_check
is "ленты: база не прочитана — ключ под шаблоном тени" feeds_down:_db warn
[ -z "${SEV[feeds_down]:-}" ] && ok "ленты: ключа без двоеточия нет" || bad "ленты: ключа без двоеточия нет" "${SEV[feeds_down]}"
FEEDS_DB='sat; drop' feeds_check
is "ленты: кривое имя базы" feeds_down:_db warn

# --- check.sh: пустые и пробельные переменные ничего не включают ------------------
out=$(env -u PORT_PROBES -u PG_PROBES -u MCP_PROBES -u EC2_IDLE_WATCH -u TG_POLLERS FEEDS_DB=" " TG_POLLERS=" " \
  CHECK_DRY=1 MONITORING_ENV_FILE="" MONITORING_NO_DB=1 CHECKS_DIR="$tmp/nochecks" bash "$HERE/check.sh" 2>"$tmp/check.err")
grep -q '^disk=' <<<"$out" && ok "check.sh: сухой прогон без новых переменных идёт" || bad "check.sh: сухой прогон" "$out $(cat "$tmp/check.err")"
grep -qE '^(ports|pgremote|mcp|ec2|tg_poll_errors|tg_poll_age|feeds_down)' <<<"$out" && bad "check.sh: новых ключей без переменных нет" "$out" || ok "check.sh: новых ключей без переменных нет"
out=$(env TG_POLLERS="x=unit:no-such-unit-$$" CHECK_DRY=1 MONITORING_ENV_FILE="" MONITORING_NO_DB=1 CHECKS_DIR="$tmp/nochecks" bash "$HERE/check.sh" 2>"$tmp/check.err")
grep -q '^tg_poll_errors:x=warn|источник не прочитан' <<<"$out" && ! grep -q 'unbound' "$tmp/check.err" && ok "check.sh: модуль подключается под set -u" || bad "check.sh: модуль подключается" "$out $(cat "$tmp/check.err")"

echo
[ "$fails" = 0 ] && echo "все тесты прошли" || { echo "провалов: $fails"; exit 1; }
