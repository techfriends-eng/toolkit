# shellcheck shell=bash
# Env сервиса читается его пользователем (план мониторинга 12.12, MON-02, замечание F-01).
# Подключается из check.sh; нужен note. check.sh идёт от root (host-check.service без User=).
#
# Зачем: 11.12 18:45 такт bds-offers упал на «/etc/bds-offers.env: Permission denied» после ручной правки env
# (добавляли токен, меняли права). Сторож задач смотрит на просрочку, а разовая тревога runjob не меняет ключ,
# поэтому сбой висел до следующего такта. Права env проверяются раз в 15 минут, а не только при деплое.
#
# Какие файлы: /etc/<имя>.env, если в системе есть пользователь <имя> (bds-offers, bds-overseer,
# bds-sat-kafka, bds-content-report …). /etc/monitoring.env:
#   MONITOR_ENV_FILES   явный список «пользователь:файл» через пробел — вместо автопоиска
#   MONITOR_ENV_SKIP    имена пользователей, которых не проверять (через пробел)

# Пары «пользователь:файл» для проверки. $1 — каталог (для тестов, по умолчанию /etc).
envread_pairs() {
  local dir=${1:-/etc} f u
  if [ -n "${MONITOR_ENV_FILES:-}" ]; then
    tr -s "[:space:]" "\n" <<<"$MONITOR_ENV_FILES" | grep -v "^$"
    return
  fi
  for f in "$dir"/*.env; do
    [ -e "$f" ] || continue
    u=$(basename "$f" .env)
    case " ${MONITOR_ENV_SKIP:-} " in *" $u "*) continue ;; esac
    id -u "$u" >/dev/null 2>&1 || continue
    printf '%s:%s\n' "$u" "$f"
  done
}

# Читает ли пользователь файл. Отдельной функцией — чтобы тест подменил её без sudo.
envread_can() { runuser -u "$1" -- test -r "$2" 2>/dev/null; }

envread_check() {
  local pair u f
  while IFS= read -r pair; do
    [ -n "$pair" ] || continue
    u=${pair%%:*}
    f=${pair#*:}
    if envread_can "$u" "$f"; then
      note "env:$u" ok "$f читается"
    else
      note "env:$u" crit "$f не читается пользователем $u" \
        "ls -l $f  # ожидается 640 root:$u; sudo chown root:$u $f && sudo chmod 640 $f"
    fi
  done < <(envread_pairs "$@")
}
