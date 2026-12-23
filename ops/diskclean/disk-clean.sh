#!/usr/bin/env bash
# Регулярная очистка диска хоста: только то, что система восстановит сама или скачает заново.
#   sudo disk-clean.sh           показать, что и сколько будет удалено; ничего не меняет
#   sudo disk-clean.sh --apply   удалить
# Что чистится: журнал systemd сверх предела, пакеты apt, кэш npm сверх предела, отключённые версии snap.
# Чего здесь нет намеренно: /tmp (его чистит systemd-tmpfiles), клоны, рабочие каталоги, запуски агентов, бэкапы.
#
# Настройки (/etc/disk-clean.env, файл необязателен; переменная, заданная при запуске, сильнее):
#   DISKCLEAN_JOURNAL_MB   предел журнала, МБ, по умолчанию 100; 0 — не трогать
#   DISKCLEAN_NPM_MB       кэш npm больше этого очищается целиком, МБ, по умолчанию 150
#                          пропущен (npm занят или не найден), а кэш втрое больше предела — это отказ с тревогой
#   DISKCLEAN_NPM_USERS    чьи кэши npm смотреть, через пробел, по умолчанию «ubuntu root»
# Выход: 0 — всё прошло или пропущено с причиной, 1 — шаг не удался (остальные выполняются), 2 — неверный вызов.
set -uo pipefail

APPLY=0
case "${1:-}" in
  '') ;;
  --apply) APPLY=1 ;;
  *) echo "disk-clean: неизвестный аргумент «$1», есть только --apply" >&2; exit 2 ;;
esac
[ $# -le 1 ] || { echo "disk-clean: лишние аргументы" >&2; exit 2; }
[ "${DISKCLEAN_UID:-$(id -u)}" = 0 ] || { echo "disk-clean: нужен root" >&2; exit 2; }

# Файл читается и здесь, а не только юнитом: ручной --apply стёр бы то, что в нём велено не трогать.
ENV_FILE=${DISKCLEAN_ENV_FILE-/etc/disk-clean.env}
if [ -n "$ENV_FILE" ] && [ -e "$ENV_FILE" ]; then
  [ -r "$ENV_FILE" ] || { echo "disk-clean: $ENV_FILE не читается" >&2; exit 2; }
  preset=" ${!DISKCLEAN_*} " # заданное в окружении важнее файла; внутри файла, как у systemd, — последняя строка
  while IFS= read -r line || [ -n "$line" ]; do
    [[ $line =~ ^[[:space:]]*(DISKCLEAN_[A-Z_]+)=(.*)$ ]] || continue
    key=${BASH_REMATCH[1]} val=${BASH_REMATCH[2]}
    val=${val%"${val##*[![:space:]]}"}
    case "$val" in \"*\" | \'*\') val=${val:1:${#val}-2} ;; esac
    [[ $preset == *" $key "* ]] || printf -v "$key" '%s' "$val"
  done <"$ENV_FILE"
fi

JOURNAL_MB=${DISKCLEAN_JOURNAL_MB:-100}
NPM_MB=${DISKCLEAN_NPM_MB:-150}
NPM_USERS=${DISKCLEAN_NPM_USERS:-ubuntu root}
APT_DIR=${DISKCLEAN_APT_DIR:-/var/cache/apt}
ROOT_MOUNT=${DISKCLEAN_MOUNT:-/}
for v in "$JOURNAL_MB" "$NPM_MB"; do
  [[ $v =~ ^[0-9]+$ ]] || { echo "disk-clean: предел «$v» не целое число МБ" >&2; exit 2; }
done

rc=0
have() { command -v "$1" >/dev/null 2>&1; }
say() { printf '%-8s %s\n' "$1" "$2"; }
fail() { say "$1" "НЕ УДАЛОСЬ: $2"; rc=1; }
size_mb() { du -xsm "$1" 2>/dev/null | cut -f1; }
# Замок apt или snap на пару минут держит чужое обновление: повтор вместо ложной тревоги.
retry() {
  local n
  for n in 1 2 3; do
    "$@" && return 0
    [ "$n" = 3 ] || sleep "${DISKCLEAN_RETRY_SLEEP:-60}"
  done
  return 1
}
free_mb() { df -Pm "$ROOT_MOUNT" | awk 'NR==2 {print $4}'; }

clean_journal() {
  local used
  [ "$JOURNAL_MB" != 0 ] || { say journal "выключено"; return; }
  have journalctl || { say journal "нет journalctl, пропуск"; return; }
  used=$(journalctl --disk-usage 2>/dev/null) || { fail journal "journalctl --disk-usage"; return; }
  say journal "$used Предел ${JOURNAL_MB} МБ, самые старые записи сверх него удаляются"
  [ "$APPLY" = 1 ] || return 0
  # Без --rotate активные файлы не считаются архивными и предел не соблюдается.
  journalctl --quiet --rotate --vacuum-size="${JOURNAL_MB}M" || fail journal "vacuum"
}

clean_apt() {
  have apt-get || { say apt "нет apt-get, пропуск"; return; }
  say apt "$(size_mb "$APT_DIR") МБ в $APT_DIR"
  [ "$APPLY" = 1 ] || return 0
  retry apt-get clean || fail apt "apt-get clean"
}

# Кэш нужен npm, пока он ставит пакеты. Запущенный через npx сервер живёт сутками и кэш уже не читает,
# поэтому npx считается занятостью только первый час.
# Смотрится только начало команды: «npm ci» в тексте промпта агента занятостью не считается.
# Список процессов не получен — считаем, что занят.
npm_busy() {
  local list
  list=$(ps -eo etimes=,args=) || return 0
  awk '
    { age = $1; sub(/^ *[0-9]+ +/, ""); sub(/^([^ ]*\/)?node +/, "") }
    /^([^ ]*\/)?npm(-cli\.js)?( -[^ ]+)* (install|i|ci|ic|clean-install|install-test|it|install-ci-test|cit|add|update|up|rebuild)( |$)/ { busy = 1 }
    /^([^ ]*\/)?(npm(-cli\.js)?( -[^ ]+)* (exec|x|create|init)|npx(-cli\.js)?)( |$)/ && age < 3600 { busy = 1 }
    END { exit !busy }' <<<"$list"
}

# npm_skip <пользователь> <МБ> <причина>: пропуск молчит, пока кэш не вырос втрое против предела.
npm_skip() {
  if [ "$2" -gt $((NPM_MB * 3)) ]; then fail npm "$1: $2 МБ, $3"; else say npm "$1: $2 МБ, $3, пропуск"; fi
}

clean_npm() {
  local u home cache mb
  for u in $NPM_USERS; do
    home=$(getent passwd "$u" | cut -d: -f6)
    [ -n "$home" ] || { say npm "$u: нет такого пользователя, пропуск"; continue; }
    cache=$home/.npm/_cacache
    if [ -L "$home/.npm" ] || [ -L "$cache" ]; then say npm "$u: кэш — ссылка, пропуск"; continue; fi
    [ -d "$cache" ] || { say npm "$u: кэша нет"; continue; }
    mb=$(size_mb "$cache")
    [[ $mb =~ ^[0-9]+$ ]] || { fail npm "$u: размер $cache не измерен"; continue; }
    if [ "$mb" -le "$NPM_MB" ]; then say npm "$u: $mb МБ, не больше предела $NPM_MB МБ"; continue; fi
    have npm || { npm_skip "$u" "$mb" "npm не найден в PATH"; continue; }
    # Проверка сразу перед удалением: du выше мог идти долго.
    if npm_busy; then npm_skip "$u" "$mb" "npm сейчас ставит пакеты"; continue; fi
    say npm "$u: $mb МБ в $cache, удаляется целиком"
    [ "$APPLY" = 1 ] || continue
    # Штатной командой и от имени владельца: root по чужому домашнему каталогу ничего не стирает.
    runuser -u "$u" -- env HOME="$home" npm cache clean --force --cache "$home/.npm" >/dev/null 2>&1 ||
      fail npm "$u: npm cache clean"
  done
}

clean_snap() {
  local list name rev found=0
  have snap || { say snap "нет snap, пропуск"; return; }
  list=$(LC_ALL=C snap list --all 2>/dev/null) || { fail snap "snap list"; return; }
  # Прежняя версия — отключённая рядом с действующей. Без действующей отключён весь snap: его удаление снесло бы целиком.
  while read -r name rev; do
    [ -n "$name" ] || continue
    found=1
    say snap "$name, версия $rev, отключена"
    [ "$APPLY" = 1 ] || continue
    retry snap remove "$name" --revision="$rev" >/dev/null || fail snap "$name $rev"
  done < <(awk 'NR>1 && $NF ~ /(^|,)disabled(,|$)/ { off[++n] = $1 " " $3; name[n] = $1; next }
    NR>1 { live[$1] = 1 }
    END { for (i = 1; i <= n; i++) if (name[i] in live) print off[i] }' <<<"$list")
  [ "$found" = 1 ] || say snap "отключённых версий нет"
}

before=$(free_mb)
if [ "$APPLY" = 1 ]; then echo "disk-clean: очистка"; else echo "disk-clean: только показ, ничего не удаляется"; fi
clean_journal
clean_apt
clean_npm
clean_snap
after=$(free_mb)
if [ "$APPLY" = 1 ]; then
  echo "disk-clean: свободно было $before МБ, стало $after МБ"
else
  echo "disk-clean: свободно $after МБ. Удалить: sudo $0 --apply"
fi
exit "$rc"
