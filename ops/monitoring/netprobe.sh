# shellcheck shell=bash
# Пробы соседних хостов по сети (план мониторинга 12.12, MON-09 и MON-13, замечания F-03, F-15, F-19).
# Подключается из check.sh; нужен note. Ничего на соседнем хосте не меняет: только видимость.
#
# /etc/monitoring.env (пусто — проверка выключена):
#   PORT_PROBES   записи через пробел: <имя>=<адрес>:<open|closed>:<порт>,<порт>…
#                 Эталон: перечисленные порты обязаны быть открыты (open) или закрыты (closed).
#                 Пример: "supan8n=100.78.10.70:open:5432,6543,8000 supan8n-pub=84.201.168.165:closed:5432,6543"
#                 Ключ ports:<имя>, расхождение с эталоном — warn.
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

# Открыт ли TCP-порт. Отдельной функцией — чтобы тест подменил её.
netprobe_tcp() { timeout "${NETPROBE_TIMEOUT:-4}" bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null; }

# pg_isready. Отдельной функцией — чтобы тест подменил её.
netprobe_pg() { pg_isready -q -h "$1" -p "$2" -t "${NETPROBE_TIMEOUT:-4}" 2>/dev/null; }

# HTTP-запрос: печатает «<код>» первой строкой и тело следом. Аргументы: URL, затем доп. аргументы curl.
# Отдельной функцией — чтобы тест подменил её. Код 000 — нет ответа.
netprobe_http() {
  local url=$1 out
  shift
  out=$(curl -s -m "$((${NETPROBE_TIMEOUT:-4} * 3))" -w '\n%{http_code}' "$@" "$url" 2>/dev/null) || true
  printf '%s\n%s\n' "${out##*$'\n'}" "${out%$'\n'*}"
}

netprobe_ports() {
  local entry name rest addr mode ports p bad n
  for entry in ${PORT_PROBES:-}; do
    name=${entry%%=*}
    rest=${entry#*=}
    ports=${rest##*:}
    rest=${rest%:*}
    mode=${rest##*:}
    addr=${rest%:*}
    if [ -z "$name" ] || [ -z "$addr" ] || [ -z "$ports" ] || { [ "$mode" != open ] && [ "$mode" != closed ]; }; then
      note "ports:${name:-?}" warn "запись PORT_PROBES не разобрана" "проверить PORT_PROBES в /etc/monitoring.env"
      continue
    fi
    bad=""
    n=0
    for p in ${ports//,/ }; do
      n=$((n + 1))
      if netprobe_tcp "$addr" "$p"; then
        [ "$mode" = open ] || bad="$bad $p"
      else
        [ "$mode" = closed ] || bad="$bad $p"
      fi
    done
    if [ -n "$bad" ]; then
      if [ "$mode" = open ]; then
        note "ports:$name" warn "закрыты порты, которые должны быть открыты:$bad" "nc -vz $addr <порт>"
      else
        note "ports:$name" warn "открыты порты, которые должны быть закрыты:$bad" "nc -vz $addr <порт>"
      fi
    else
      note "ports:$name" ok "$n портов по эталону ($mode)"
    fi
  done
}

netprobe_pgs() {
  local entry name addr port
  for entry in ${PG_PROBES:-}; do
    name=${entry%%=*}
    addr=${entry#*=}
    port=${addr##*:}
    addr=${addr%:*}
    if netprobe_pg "$addr" "$port"; then
      note "pgremote:$name" ok "принимает соединения"
    else
      note "pgremote:$name" crit "Postgres не отвечает" "pg_isready -h $addr -p $port"
    fi
  done
}

netprobe_mcps() {
  local name var url expect auth_file auth resp code body
  local init='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"monitoring","version":"1"}}}'
  for name in ${MCP_PROBES:-}; do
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
    resp=$(netprobe_http "$url" -o /dev/null -X POST -H 'Content-Type: application/json' -d '{}')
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
    case "$auth" in
      bearer=?*)
        resp=$(netprobe_http "$url" -X POST -H 'Content-Type: application/json' \
          -H 'Accept: application/json, text/event-stream' -H "Authorization: Bearer ${auth#bearer=}" -d "$init")
        ;;
      url=?*)
        resp=$(netprobe_http "${auth#url=}" -X POST -H 'Content-Type: application/json' \
          -H 'Accept: application/json, text/event-stream' -d "$init")
        ;;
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
