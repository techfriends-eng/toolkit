# shellcheck shell=bash
# Пробы соседних хостов по сети (план мониторинга 12.12, MON-09 и MON-13, замечания F-03, F-15, F-19).
# Подключается из check.sh; нужен note. Ничего на соседнем хосте не меняет: только видимость.
#
# /etc/monitoring.env (пусто — проверка выключена):
#   PORT_PROBES   записи через пробел: <имя>=<адрес>:<open|closed>:<порт>,<порт>…
#                 Эталон: перечисленные порты обязаны быть открыты (open) или закрыты (closed).
#                 Пример: "supan8n=100.78.10.70:open:5432,6543,8000 supan8n-pub=84.201.168.165:closed:5432,6543"
#                 Ключ ports:<имя>, расхождение с эталоном — warn. Отказ и таймаут соединения — «закрыт»;
#                 ошибка DNS или маршрута — warn в обоих режимах: упавшая сеть не должна выглядеть как «закрыто».
#                 Адрес IPv6 — в квадратных скобках или без них.
#   PG_PROBES     записи через пробел: <имя>=<адрес>:<порт>. pg_isready без учётных данных.
#                 Ключ pgremote:<имя>, нет ответа — crit.
#   MCP_PROBES    имена MCP-шлюзов через пробел; для каждого имени (в верхнем регистре, «-» → «_»):
#     MCP_PROBE_<ИМЯ>_URL        адрес без секрета
#     MCP_PROBE_<ИМЯ>_EXPECT     код ответа без секрета (401; у шлюзов с секретом в пути — 404)
#     MCP_PROBE_<ИМЯ>_AUTH_FILE  необязательный файл 600 root, одна строка: «bearer=<токен>» или «url=<адрес с секретом>».
#                                С ним проба делает initialize и ждёт 200 с serverInfo. Секрет в текст проверки,
#                                журнал и подсказку не попадает.
#                 Ключ mcp:<имя>: нет ответа — crit; код не тот или initialize не прошёл — warn.
#   NETPROBE_TIMEOUT  секунд на одно соединение (4)

# Открыт ли TCP-порт: 0 — открыт, 1 — закрыт (отказ или таймаут), 2 — сеть не дала проверить (DNS, маршрут).
# Отдельной функцией — чтобы тест подменил её.
netprobe_tcp() {
  local err rc t
  t=$(netprobe_timeout)
  # Сначала имя: зависший резолвер оборвался бы таймаутом и выглядел бы как закрытый порт. IP-адрес getent отдаёт сразу.
  timeout "$t" getent ahosts -- "$1" >/dev/null 2>&1 || return 2
  # Адрес и порт идут аргументами, а не в текст команды: запись из конфига не должна исполняться.
  # LC_ALL=C — чтобы текст ошибки не зависел от локали хоста.
  # shellcheck disable=SC2016  # $1 и $2 раскрывает внутренний bash
  err=$(LC_ALL=C timeout "$t" bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$1" "$2" 2>&1)
  rc=$?
  [ "$rc" = 0 ] && return 0
  # «Закрыт» — только отказ и таймаут соединения (межсетевой экран молча отбрасывает пакеты); всё прочее — сеть.
  [ "$rc" = 124 ] && return 1
  case "$err" in
    *"Connection refused"* | *"Connection timed out"*) return 1 ;;
  esac
  return 2
}

# Таймаут соединения в секундах: целое больше нуля, иначе 4.
netprobe_timeout() {
  local t=${NETPROBE_TIMEOUT:-4}
  [[ $t =~ ^[1-9][0-9]*$ ]] || t=4
  echo "$t"
}

# pg_isready. Отдельной функцией — чтобы тест подменил её.
netprobe_pg() { pg_isready -q -h "$1" -p "$2" -t "$(netprobe_timeout)" 2>/dev/null; }

# Значение для файла настроек curl: в кавычках, с экранированием \, " и переводов строки —
# иначе перевод строки в значении начал бы новую строку настроек, то есть чужую опцию curl.
netprobe_q() {
  local v=${1//\\/\\\\}
  v=${v//\"/\\\"}
  v=${v//$'\n'/\\n}
  printf '"%s"' "${v//$'\r'/\\r}"
}

# HTTP-запрос по настройкам curl со stdin (-K -): адрес и заголовки с секретом не видны в ps.
# Печатает код первой строкой и тело следом; 000 — нет ответа. Отдельной функцией — чтобы тест подменил её.
netprobe_http() {
  local out code
  out=$(curl -s -m "$(($(netprobe_timeout) * 3))" -w '\n%{http_code}' -K - 2>/dev/null) || true
  code=${out##*$'\n'}
  [[ $code =~ ^[0-9]{3}$ ]] || code=000
  printf '%s\n%s\n' "$code" "${out%$'\n'*}"
}

# Настройки curl для POST с JSON. $1 — адрес, $2 — тело, $3 — токен Bearer (необязательно), $4 — «drop»: тело не нужно.
netprobe_post_cfg() {
  printf 'url = %s\nrequest = "POST"\nheader = "Content-Type: application/json"\n' "$(netprobe_q "$1")"
  printf 'header = "Accept: application/json, text/event-stream"\ndata = %s\n' "$(netprobe_q "$2")"
  [ -z "${3:-}" ] || printf 'header = %s\n' "$(netprobe_q "Authorization: Bearer $3")"
  [ "${4:-}" != drop ] || printf 'output = "/dev/null"\n'
}

# Адрес без внешних квадратных скобок IPv6.
netprobe_addr() {
  local a=$1
  [[ $a == \[*\] ]] && a=${a:1:${#a}-2}
  printf '%s' "$a"
}

netprobe_ports() {
  local entry name addr mode ports p bad neterr n rc
  local -a entries
  # read -ra, а не «for entry in $PORT_PROBES»: [::1] раскрылся бы как шаблон имён файлов.
  IFS=$' \t\n' read -r -d '' -a entries <<<"${PORT_PROBES:-}" || true
  for entry in "${entries[@]}"; do
    if ! [[ $entry =~ ^([A-Za-z0-9_.-]+)=(.+):(open|closed):([0-9]+(,[0-9]+)*)$ ]] || [ -z "$(netprobe_addr "${BASH_REMATCH[2]}")" ]; then
      name=${entry%%=*}
      [[ $entry == *=* && $name =~ ^[A-Za-z0-9_.-]+$ ]] || name="?"
      note "ports:$name" warn "запись PORT_PROBES не разобрана" "проверить PORT_PROBES в /etc/monitoring.env"
      continue
    fi
    name=${BASH_REMATCH[1]}
    addr=$(netprobe_addr "${BASH_REMATCH[2]}")
    mode=${BASH_REMATCH[3]}
    ports=${BASH_REMATCH[4]}
    bad=""
    neterr=""
    n=0
    for p in ${ports//,/ }; do
      n=$((n + 1))
      netprobe_tcp "$addr" "$p"
      rc=$?
      if [ "$rc" = 2 ]; then
        neterr="$neterr $p"
      elif [ "$rc" = 0 ]; then
        [ "$mode" = open ] || bad="$bad $p"
      else
        [ "$mode" = closed ] || bad="$bad $p"
      fi
    done
    if [ -n "$neterr" ]; then
      note "ports:$name" warn "порты не проверены — нет DNS или маршрута до $addr:$neterr" "nc -vz $addr <порт>"
    elif [ -n "$bad" ] && [ "$mode" = open ]; then
      note "ports:$name" warn "закрыты порты, которые должны быть открыты:$bad" "nc -vz $addr <порт>"
    elif [ -n "$bad" ]; then
      note "ports:$name" warn "открыты порты, которые должны быть закрыты:$bad" "nc -vz $addr <порт>"
    else
      note "ports:$name" ok "$n портов по эталону ($mode)"
    fi
  done
}

netprobe_pgs() {
  local entry name addr port
  local -a entries
  IFS=$' \t\n' read -r -d '' -a entries <<<"${PG_PROBES:-}" || true
  for entry in "${entries[@]}"; do
    if ! [[ $entry =~ ^([A-Za-z0-9_.-]+)=(.+):([0-9]+)$ ]] || [ -z "$(netprobe_addr "${BASH_REMATCH[2]}")" ]; then
      name=${entry%%=*}
      [[ $entry == *=* && $name =~ ^[A-Za-z0-9_.-]+$ ]] || name="?"
      note "pgremote:$name" warn "запись PG_PROBES не разобрана" "проверить PG_PROBES в /etc/monitoring.env"
      continue
    fi
    name=${BASH_REMATCH[1]}
    addr=$(netprobe_addr "${BASH_REMATCH[2]}")
    port=${BASH_REMATCH[3]}
    if netprobe_pg "$addr" "$port"; then
      note "pgremote:$name" ok "принимает соединения"
    else
      note "pgremote:$name" crit "Postgres не отвечает" "pg_isready -h $addr -p $port"
    fi
  done
}

netprobe_mcps() {
  local name var url expect auth_file auth resp code body
  local -a names
  local init='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"monitoring","version":"1"}}}'
  IFS=$' \t\n' read -r -d '' -a names <<<"${MCP_PROBES:-}" || true
  for name in "${names[@]}"; do
    var=${name^^}
    var=MCP_PROBE_${var//[^A-Z0-9]/_}
    url="${var}_URL"
    url=${!url:-}
    expect="${var}_EXPECT"
    expect=${!expect:-401}
    auth_file="${var}_AUTH_FILE"
    auth_file=${!auth_file:-}
    if [ -z "$url" ]; then
      note "mcp:$name" warn "не задан ${var}_URL" "проверить /etc/monitoring.env"
      continue
    fi
    resp=$(netprobe_post_cfg "$url" '{}' "" drop | netprobe_http)
    code=${resp%%$'\n'*}
    if [ "$code" = 000 ]; then
      note "mcp:$name" crit "шлюз не отвечает" "curl -s -o /dev/null -w '%{http_code}' -X POST $url"
      continue
    fi
    if [ "$code" != "$expect" ]; then
      note "mcp:$name" warn "без секрета код $code вместо $expect" "curl -s -o /dev/null -w '%{http_code}' -X POST $url"
      continue
    fi
    if [ -z "$auth_file" ]; then
      note "mcp:$name" ok "без секрета $code"
      continue
    fi
    auth=$(head -n1 "$auth_file" 2>/dev/null) || auth=""
    auth=${auth%$'\r'} # файл с переводами строк CRLF
    case "$auth" in
      bearer=?*) resp=$(netprobe_post_cfg "$url" "$init" "${auth#bearer=}" | netprobe_http) ;;
      url=?*) resp=$(netprobe_post_cfg "${auth#url=}" "$init" | netprobe_http) ;;
      *)
        note "mcp:$name" warn "файл секрета не прочитан или не в формате bearer=/url=" "sudo ls -l $auth_file"
        continue
        ;;
    esac
    code=${resp%%$'\n'*}
    body=${resp#*$'\n'}
    if [ "$code" = 200 ] && [[ $body == *serverInfo* ]]; then
      note "mcp:$name" ok "без секрета $expect, с секретом initialize 200"
    else
      note "mcp:$name" warn "с секретом initialize не прошёл: код $code" "sudo systemctl status <юнит шлюза> --no-pager"
    fi
  done
}

netprobe_check() {
  netprobe_ports
  netprobe_pgs
  netprobe_mcps
}
