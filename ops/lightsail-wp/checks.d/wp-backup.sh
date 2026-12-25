# shellcheck shell=bash
# Ночная копия сервера WordPress в Google Drive: есть ли она за сегодня и целая ли. Те же правила, что у Pet
# (pet-network scripts/ops/pet_backup_check.py). Подключается в check.sh на хосте мониторинга, а не на самом сервере:
# так заметно и то, что сервер выключен, и на нём не нужен токен Telegram. Только чтение, по ssh.
#
#   WP_BACKUP_HOSTS="season-wp|backups/season-network|wp_porch_mantel,wp_hem_cape"
#                      вход ssh | папка в gdrive | сайты, чьи файлы обязаны быть; записи через пробел
#   WP_BACKUP_USER     чей ключ ssh использовать (ubuntu)
#   WP_BACKUP_AFTER    с какого времени UTC ждать копию за сегодня (0612)
#
# Google Drive спрашивается раз в день; пока копия плоха, раз в час. Любая беда crit: warn в Telegram не уходит.

wp_backup_remote() { # хост команда…
  local host=$1
  shift
  timeout -k 5 "${WP_BACKUP_TIMEOUT:-90}" sudo -n -u "${WP_BACKUP_USER:-ubuntu}" -H \
    ssh -n -o BatchMode=yes -o ConnectTimeout=15 "$host" "sudo -n rclone --config /home/ubuntu/.config/rclone/rclone.conf $*" 2>/dev/null
}

# Список причин тревоги; пусто, если копия в порядке. Код 2: проверить не удалось.
wp_backup_problems() { # хост папка сайты день
  local host=$1 dir=$2 sites=$3 day=$4 list today status required
  list=$(wp_backup_remote "$host" "lsf -R --files-only --format sp --separator '|' 'gdrive:$dir'") || return 2
  today=$(cut -d'|' -f2- <<<"$list" | cut -d/ -f1 | grep "^$day" | sort | tail -n 1)
  if [ -z "$today" ]; then
    echo "копии за $day нет, последняя: $(cut -d'|' -f2- <<<"$list" | cut -d/ -f1 | grep '^2' | sort | tail -n 1 | grep . || echo ни одной)"
    return 0
  fi
  required="all_databases.sql.gz configs.tar.gz"
  for status in ${sites//,/ }; do required="$required ${status}_wp-content.tar.gz"; done
  # Сравнение с самой большой прежней копией, а не со вчерашней: вторая плохая ночь подряд не сойдёт за норму.
  awk -F'[|/]' -v today="$today" -v day="$day" -v req="$required" '
    $2 == today { size[$3] = $1; seen[$3] = 1 }
    $2 < day && $1 + 0 > old[$3] + 0 { old[$3] = $1 }
    END {
      n = split(req, f, " ")
      for (i = 1; i <= n; i++) {
        if (!(f[i] in seen)) printf "нет файла %s; ", f[i]
        else if (size[f[i]] < 1024) printf "%s пустой (%d байт); ", f[i], size[f[i]]
        else if (size[f[i]] < old[f[i]] * 0.5) printf "%s вдвое меньше прежнего (%d против %d байт); ", f[i], size[f[i]], old[f[i]]
      }
    }' <<<"$list"
  if grep -q "|$today/status.txt$" <<<"$list"; then
    status=$(wp_backup_remote "$host" "cat 'gdrive:$dir/$today/status.txt'") || return 2
  else status="нет status.txt"; fi
  [ "$status" = OK ] || echo "$status"
}

wp_backup_check() {
  local entry host dir sites day now due cache c_day c_level c_text found rc
  now=${WP_BACKUP_NOW:-$(date +%s)} # переопределяется только в тестах
  for entry in ${WP_BACKUP_HOSTS:-}; do
    IFS='|' read -r host dir sites <<<"$entry"
    day=$(date -u -d "@$now" +%F)
    due=$(date -u -d "$day ${WP_BACKUP_AFTER:-0612}" +%s)
    if [ "$now" -lt "$due" ]; then due=$((due - 86400)); day=$(date -u -d "@$due" +%F); fi
    cache="${STATE_DIR:-/var/lib/monitoring}/wp-backup-$host"
    c_day="" c_level="" c_text=""
    [ ! -r "$cache" ] || IFS='|' read -r c_day c_level c_text <"$cache"
    if [ "$c_day" = "$day" ] && { [ "$c_level" = ok ] || [ $((now - $(stat -c %Y "$cache"))) -lt 3600 ]; }; then
      note "backup:$host" "$c_level" "$c_text"
      continue
    fi
    rc=0
    found=$(wp_backup_problems "$host" "$dir" "$sites" "$day") || rc=$?
    found=$(tr '\n' ' ' <<<"$found" | sed 's/[; ]*$//')
    if [ "$rc" -ne 0 ]; then
      # Разовый обрыв связи не тревога; два часа без ответа уже да. Не запоминается: следующий такт спросит снова.
      if [ $((now - due)) -ge 7200 ]; then c_level=crit; else c_level=warn; fi
      note "backup:$host" "$c_level" "копию за $day проверить не удалось: сервер или Google Drive не отвечает" "ssh $host uptime"
      continue
    fi
    if [ -z "$found" ]; then c_level=ok c_text="копия за $day в порядке"; else c_level=crit c_text="ночная копия: $found"; fi
    note "backup:$host" "$c_level" "$c_text" "ssh $host sudo tail -20 /var/log/*-backup.log"
    if [ -z "${CHECK_DRY:-}" ]; then
      printf '%s|%s|%s\n' "$day" "$c_level" "$c_text" >"$cache" || true
      [ -z "${WP_BACKUP_NOW:-}" ] || touch -d "@$now" "$cache"
    fi
  done
}

wp_backup_check
