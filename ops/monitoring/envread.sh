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
  if [[ ${MONITOR_ENV_FILES:-} =~ [^[:space:]] ]]; then
    tr -s "[:space:]" "\n" <<<"$MONITOR_ENV_FILES" | grep -v "^$" || true
    return 0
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
# runuser лежит в /sbin: у таймера PATH systemd, у ручного запуска его может не быть.
envread_can() {
  local ru
  ru=$(command -v runuser || echo /sbin/runuser)
  "$ru" -u "$1" -- test -r "$2" 2>/dev/null
}

envread_check() {
  local pair u f
  # Проверка от чужого имени нужна root (таймер так и идёт). Ручной запуск не от root дал бы ложные crit.
  if [ "${ENVREAD_UID:-$(id -u)}" != 0 ]; then
    note env warn "проверка env пропущена: check.sh запущен не от root" "sudo CHECK_DRY=1 /opt/monitoring/check.sh"
    return 0
  fi
  while IFS= read -r pair; do
    [ -n "$pair" ] || continue
    u=${pair%%:*}
    f=${pair#*:}
    if [[ $pair != *:* || -z $u || -z $f ]]; then
      note env warn "MONITOR_ENV_FILES: «$pair» не в формате «пользователь:файл»" "формат: bds-offers:/etc/bds-offers.env"
      continue
    fi
    if envread_can "$u" "$f"; then
      # Несколько файлов одного пользователя: crit по первому не перекрывается ok по второму.
      [ "${SEV[env:$u]:-}" = crit ] || note "env:$u" ok "$f читается"
    else
      note "env:$u" crit "$f не читается пользователем $u" \
        "ls -l $f  # ожидается 640 root:$u; sudo chown root:$u $f && sudo chmod 640 $f"
    fi
  done < <(envread_pairs "$@")
}
