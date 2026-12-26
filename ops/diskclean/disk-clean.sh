#!/usr/bin/env bash
# Регулярная очистка диска хоста: только то, что система восстановит сама или скачает заново.
#   sudo disk-clean.sh           показать, что и сколько будет удалено; ничего не меняет
#   sudo disk-clean.sh --apply   удалить
# Что чистится: журнал systemd сверх предела, пакеты apt, кэш npm сверх предела, отключённые версии snap.
# По отдельной настройке (по умолчанию выключено) — клоны, оставшиеся после ревью: см. DISKCLEAN_CLONES.
# Чего здесь нет намеренно: /tmp (его чистит systemd-tmpfiles), рабочие каталоги, запуски агентов, бэкапы.
#
# Настройки (/etc/disk-clean.env, файл необязателен; переменная, заданная при запуске, сильнее):
#   DISKCLEAN_JOURNAL_MB   предел журнала, МБ, по умолчанию 100; 0 — не трогать
#   DISKCLEAN_NPM_MB       кэш npm больше этого очищается целиком, МБ, по умолчанию 150
#                          пропущен (npm занят или не найден), а кэш втрое больше предела — это отказ с тревогой
#   DISKCLEAN_NPM_USERS    чьи кэши npm смотреть, через пробел, по умолчанию «ubuntu root»
#   DISKCLEAN_SNAP         1 — удалять отключённые версии snap (по умолчанию), 0 — не трогать: это копия для отката
#   DISKCLEAN_CLONES       маски каталогов с клонами через пробел, пусто — выключено, например
#                          "/srv/agent-review/*-pr[0-9]* /home/ubuntu/work/*-pr[0-9]*"
#   DISKCLEAN_CLONE_DAYS   клон, где за столько суток менялся хоть один файл, остаётся, по умолчанию 3
#   DISKCLEAN_CLONE_ORG    своя организация GitHub, обязательна при заданных масках: клоны чужих репозиториев остаются,
#                          а если origin не GitHub (бандл, путь), репозиторий берётся из имени каталога «<репо>-pr<N>»
#   DISKCLEAN_GH_USER      от чьего имени вызывать gh, по умолчанию ubuntu
#   DISKCLEAN_HIDDEN_MB    тревога, если клоны репозиториев, которых gh не видит, занимают больше, МБ, по умолчанию 500
# Клон удаляется, только если его никто не держит, в нём нет своих файлов, правок и stash, а каждый коммит из ссылок
# и reflog достижим на GitHub из ветки, тега или PR. Не удалось проверить — остаётся. Каталоги queue-* (клоны очереди) остаются всегда.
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
SNAP=${DISKCLEAN_SNAP:-1}
CLONES=${DISKCLEAN_CLONES:-}
CLONE_DAYS=${DISKCLEAN_CLONE_DAYS:-3}
CLONE_ORG=${DISKCLEAN_CLONE_ORG:-}
GH_USER=${DISKCLEAN_GH_USER:-ubuntu}
HIDDEN_MB=${DISKCLEAN_HIDDEN_MB:-500}
PROC=${DISKCLEAN_PROC:-/proc}
GH_URL=${DISKCLEAN_GH_URL:-https://github.com}
for v in "$JOURNAL_MB" "$NPM_MB" "$HIDDEN_MB"; do
  [[ $v =~ ^[0-9]+$ ]] || { echo "disk-clean: предел «$v» не целое число МБ" >&2; exit 2; }
done
[[ $CLONE_DAYS =~ ^[1-9][0-9]*$ ]] || { echo "disk-clean: DISKCLEAN_CLONE_DAYS «$CLONE_DAYS» не число суток от 1" >&2; exit 2; }
[[ $SNAP =~ ^[01]$ ]] || { echo "disk-clean: DISKCLEAN_SNAP «$SNAP», а нужно 0 или 1" >&2; exit 2; }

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
  [ "$SNAP" = 1 ] || { say snap "выключено"; return; }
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

# as_user <пользователь> <команда…>: root не должен исполнять то, что записано в чужом .git/config.
as_user() {
  local u=$1 home
  shift
  home=$(getent passwd "$u" | cut -d: -f6)
  [ -n "$home" ] || return 1
  runuser -u "$u" -- env HOME="$home" GIT_OPTIONAL_LOCKS=0 GIT_NO_REPLACE_OBJECTS=1 GIT_TERMINAL_PROMPT=0 "$@" </dev/null
}

# Держит ли кто-то каталог: cwd, открытые файлы или путь в команде. Не узнали — считаем, что держит.
clone_busy() {
  local d=$1 links args
  # Процессы завершаются во время обхода, поэтому код find не важен; пустой список значит, что /proc не прочитан.
  links=$(find "$PROC" -mindepth 2 -maxdepth 3 \( -path "$PROC/[0-9]*/cwd" -o -path "$PROC/[0-9]*/fd/*" \) -printf '%l\n' 2>/dev/null)
  [ -n "$links" ] || return 0
  args=$(ps -eo args=) || return 0
  D=$d awk 'BEGIN { d = ENVIRON["D"] } $0 == d || index($0, d "/") == 1 { f = 1 } END { exit !f }' <<<"$links" && return 0
  D=$d awk 'BEGIN { d = ENVIRON["D"] }
    { s = $0; while (i = index(s, d)) { s = substr(s, i + length(d)); if (s !~ /^[A-Za-z0-9._-]/) f = 1 } }
    END { exit !f }' <<<"$args"
}

# Чьи объекты нужны другим клонам (git clone --shared, --reference): абсолютные пути из alternates рядом со всеми масками.
clone_lenders() {
  local d parents alt line
  # shellcheck disable=SC2086
  parents=$(for d in $CLONES; do dirname "$d"; done | sort -u)
  while IFS= read -r d; do
    for alt in "$d"/*/.git/objects/info/alternates "$d"/*/objects/info/alternates; do
      [ -e "$alt" ] || continue
      while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in '' | '#'*) continue ;; /*) ;; *) line=${alt%/info/alternates}/$line ;; esac
        readlink -m -- "$line"
      done <"$alt"
    done
  done <<<"$parents"
}

own_org() { local o=${1%%/*}; [ "${o,,}" = "${CLONE_ORG,,}" ]; }

# github_commits <репо>: печатает имя файла со всеми коммитами, достижимыми на GitHub из веток, тегов и PR; без него —
# причину и код 1. API commits/<sha> не годится: он отвечает и на коммит удалённой ветки, который GitHub потом сотрёт.
# Скачиваются только коммиты, без файлов, один раз на репозиторий.
github_commits() {
  local repo=$1 list err
  list=$CLONE_TMP/${repo//\//__}
  [ ! -e "$list" ] || { echo "$list"; return; }
  # gh печатает тело ответа 404 в stdout, поэтому решает код возврата.
  if ! err=$(as_user "$GH_USER" gh api "repos/$repo" --jq .full_name 2>&1); then
    # Приватный репозиторий, которого вход gh не видит, тоже отвечает 404.
    if grep -q 'HTTP 404' <<<"$err"; then echo "нет доступа к $repo от имени $GH_USER"; else echo "GitHub не ответил о $repo"; fi
    return 1
  fi
  # Переданный другому владельцу репозиторий отвечает по старому адресу, но под новым именем.
  own_org "$(tail -n 1 <<<"$err")" || { echo "репозиторий $repo теперь не в $CLONE_ORG"; return 1; }
  if ! as_user "$GH_USER" git -c credential.helper= -c 'credential.helper=!gh auth git-credential' \
    clone -q --mirror --filter=tree:0 "$GH_URL/$repo" "$GH_TMP/${repo//\//__}" >/dev/null 2>&1 ||
    ! as_user "$GH_USER" git -C "$GH_TMP/${repo//\//__}" rev-list --exclude='refs/pull/*/merge' --all >"$list.part" 2>/dev/null ||
    ! LC_ALL=C sort -u -o "$list.part" "$list.part" || ! mv "$list.part" "$list"; then
    echo "GitHub не ответил о $repo"
    return 1
  fi
  echo "$list"
}

# clone_keep <каталог> <владелец>: печатает причину оставить клон; пусто — всё проверено, можно удалять.
clone_keep() {
  local d=$1 u=$2 out shas url repo list ref
  local -a git=(as_user "$u" git -c core.fsmonitor=false -c core.hooksPath=/dev/null -C "$d")
  out=$(find "$d" -mtime "-$CLONE_DAYS" -print -quit 2>/dev/null) || { echo "дата файлов не проверена"; return; }
  [ -z "$out" ] || { echo "менялся за последние $CLONE_DAYS сут."; return; }
  # Чужой файл оборвал бы удаление на середине.
  out=$(find "$d" ! -uid "$(stat -c %u -- "$d")" -print -quit 2>/dev/null) || { echo "владелец файлов не проверен"; return; }
  [ -z "$out" ] || { echo "внутри файлы другого владельца"; return; }
  ! clone_busy "$d" || { echo "занят процессом"; return; }

  out=$("${git[@]}" worktree list --porcelain 2>/dev/null) || { echo "git не прочитал клон"; return; }
  [ "$(grep -c '^worktree ' <<<"$out")" = 1 ] || { echo "есть связанные worktree"; return; }
  ! D=$d awk 'index($0, ENVIRON["D"] "/") == 1 { f = 1 } END { exit !f }' <<<"$LENDERS" || { echo "его объекты использует другой клон"; return; }

  # У подмодуля свои stash, reflog и игнорируемые файлы, здесь они не проверяются.
  [ ! -e "$d/.gitmodules" ] && [ ! -e "$d/.git/modules" ] || { echo "есть подмодули"; return; }
  # Вложенный репозиторий без .gitmodules — тоже (в node_modules их ставит npm).
  out=$("${git[@]}" ls-files -s 2>/dev/null) || { echo "файлы не проверены"; return; }
  ! grep -q '^160000 ' <<<"$out" || { echo "есть вложенный репозиторий"; return; }
  out=$(find "$d" -path "$d/.git" -prune -o -name node_modules -prune -o -name .git -print -quit 2>/dev/null) || { echo "вложенные репозитории не проверены"; return; }
  [ -z "$out" ] || { echo "есть вложенный репозиторий"; return; }
  # Патчи остановленного git am или rebase лежат только в .git.
  for out in rebase-apply rebase-merge sequencer MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG; do
    [ ! -e "$d/.git/$out" ] || { echo "не закончена операция git ($out)"; return; }
  done
  out=$("${git[@]}" stash list 2>/dev/null) || { echo "stash не проверен"; return; }
  [ -z "$out" ] || { echo "есть stash"; return; }
  # Файлы с флагами assume-unchanged и skip-worktree git status не сравнивает.
  out=$("${git[@]}" ls-files -v 2>/dev/null) || { echo "файлы не проверены"; return; }
  ! grep -q '^[a-zS] ' <<<"$out" || { echo "есть файлы, скрытые от git status"; return; }
  out=$("${git[@]}" status --porcelain --ignored --untracked-files=normal 2>/dev/null) || { echo "git status не прошёл"; return; }
  # Восстановимое: пакеты и кэши; сборка — только если проект сам её игнорирует. Остальное может быть отчётом или .env.
  out=$(grep -vE '^(\?\?|!!) ([^"]*/)?(node_modules|__pycache__|\.pytest_cache|\.ruff_cache)/?$|^!! ([^"]*/)?(dist|coverage)/$' <<<"$out")
  [ -z "$out" ] || { echo "есть свои файлы или правки ($(grep -c . <<<"$out"))"; return; }

  url=$("${git[@]}" config --get remote.origin.url 2>/dev/null)
  if [[ $url =~ ^(https://([^/@]*@)?github\.com/|git@github\.com:|ssh://git@github\.com/)([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)$ ]]; then
    repo=${BASH_REMATCH[3]%.git}
  else
    out=$(basename "$d")
    [[ $out =~ ^(.+)-pr[0-9] ]] || { echo "неизвестно, какой это репозиторий GitHub"; return; }
    repo=$CLONE_ORG/${BASH_REMATCH[1]}
  fi
  # Чужой репозиторий владелец может удалить вместе с нашими коммитами.
  own_org "$repo" || { echo "репозиторий $repo не из $CLONE_ORG"; return; }
  # Все ссылки, кроме копий веток origin, и их reflog: в нём коммиты, сделанные здесь и потом брошенные.
  out=$("${git[@]}" for-each-ref --format='%(objecttype) %(*objecttype)' 2>/dev/null) || { echo "ссылки не прочитаны"; return; }
  ! grep -qvE '^(commit |tag commit|)$' <<<"$out" || { echo "есть ссылка не на коммит"; return; }
  shas=$("${git[@]}" rev-list --no-walk --exclude='refs/remotes/*' --all HEAD 2>/dev/null) || { echo "коммиты не прочитаны"; return; }
  out=$("${git[@]}" for-each-ref --format='%(refname)' 2>/dev/null) || { echo "ссылки не прочитаны"; return; }
  while IFS= read -r ref; do
    case "$ref" in '' | refs/remotes/* | refs/tags/*) continue ;; esac
    out=$("${git[@]}" rev-list -g "$ref" -- 2>/dev/null) || { echo "reflog $ref не прочитан"; return; }
    [ -z "$out" ] || shas+=$'\n'$out
  done <<<"HEAD"$'\n'"$out"
  [ -n "$shas" ] || { echo "в клоне нет коммитов"; return; }
  list=$(github_commits "$repo") || { echo "$list"; return; }
  out=$(LC_ALL=C sort -u <<<"$shas" | LC_ALL=C comm -23 - "$list") || { echo "коммиты не сверены"; return; }
  [ -z "$out" ] || echo "коммита ${out:0:12} нет ни в ветках, ни в тегах, ни в PR $repo"
}

# remove_clone <каталог> <владелец>: сначала переименовать, чтобы новый запуск не занял каталог посреди удаления.
remove_clone() {
  local d=$1 u=$2 t=$1.disk-clean.$$
  as_user "$u" mv -T -n -- "$d" "$t" && [ ! -e "$d" ] && [ -d "$t" ] || { fail clones "$d: не переименован"; return; }
  if clone_busy "$t" || clone_busy "$d"; then
    as_user "$u" mv -T -n -- "$t" "$d"
    if [ -e "$t" ]; then fail clones "$d: занят, остался под именем $t"; else say clones "$d: занят процессом, остаётся"; fi
    return
  fi
  as_user "$u" rm -rf --one-file-system -- "$t" || fail clones "$t: rm"
}

clean_clones() {
  local d u mb why head found=0 hidden=0 hidden_mb=0
  [ -n "$CLONES" ] || { say clones "выключено"; return; }
  [ -n "$CLONE_ORG" ] || { fail clones "не задан DISKCLEAN_CLONE_ORG"; return; }
  # Без этой проверки отозванный вход gh выглядел бы как «удалять нечего».
  as_user "$GH_USER" gh api rate_limit --jq .rate.limit >/dev/null 2>&1 || { fail clones "gh от имени $GH_USER не работает"; return; }
  CLONE_TMP=$(mktemp -d) || { fail clones "временный каталог"; return; }
  trap 'rm -rf -- "${CLONE_TMP:?}"; [ -z "${GH_TMP:-}" ] || as_user "$GH_USER" rm -rf -- "$GH_TMP"' EXIT
  GH_TMP=$(as_user "$GH_USER" mktemp -d) || { fail clones "временный каталог $GH_USER"; return; }
  LENDERS=$(clone_lenders)
  # shellcheck disable=SC2086  # здесь и раскрываются маски
  for d in $CLONES; do
    [ -d "$d" ] && [ ! -L "$d" ] && [ -d "$d/.git" ] && [ ! -L "$d/.git" ] || continue
    # Путь без ссылок и «..»: с ним сравниваются пути процессов.
    [ "$(readlink -f -- "$d")" = "$d" ] || { say clones "$d: в пути ссылка, остаётся"; continue; }
    case "${d##*/}" in queue-*) continue ;; esac
    found=1
    u=$(stat -c %U -- "$d")
    case "$u" in root | UNKNOWN | '') say clones "$d: владелец «$u», остаётся"; continue ;; esac
    why=$(clone_keep "$d" "$u")
    mb=$(size_mb "$d")
    case "$why" in
      '') ;;
      "GitHub не ответил"*) fail clones "$d: $why"; continue ;;
      *)
        say clones "$d: остаётся, $why"
        [[ $why != "нет доступа"* ]] || hidden=$((hidden + 1)) hidden_mb=$((hidden_mb + ${mb:-0}))
        continue
        ;;
    esac
    head=$(as_user "$u" git -C "$d" rev-parse HEAD 2>/dev/null)
    say clones "$d: $mb МБ, HEAD $head, удаляется"
    [ "$APPLY" = 0 ] || remove_clone "$d" "$u"
  done
  [ "$found" = 1 ] || say clones "клонов по маскам нет"
  [ "$hidden" = 0 ] || say clones "без доступа к репозиторию: $hidden, $hidden_mb МБ"
  # Такие клоны сами не уйдут никогда. Пока их мало, это строка в журнале, дальше — тревога.
  [ "$hidden_mb" -le "$HIDDEN_MB" ] || fail clones "клоны без доступа к репозиторию занимают больше $HIDDEN_MB МБ"
}

before=$(free_mb)
if [ "$APPLY" = 1 ]; then echo "disk-clean: очистка"; else echo "disk-clean: только показ, ничего не удаляется"; fi
clean_journal
clean_apt
clean_npm
clean_snap
clean_clones
after=$(free_mb)
if [ "$APPLY" = 1 ]; then
  echo "disk-clean: свободно было $before МБ, стало $after МБ"
else
  echo "disk-clean: свободно $after МБ. Удалить: sudo $0 --apply"
fi
exit "$rc"
