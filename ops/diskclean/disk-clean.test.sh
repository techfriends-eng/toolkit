#!/usr/bin/env bash
# A && ok || bad безопасно: ok и bad не падают.
# shellcheck disable=SC2015
# Тесты disk-clean на заглушках, без root. Запуск: bash ops/diskclean/disk-clean.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
fails=0
ok() { echo "ok   $1"; }
bad() {
  echo "FAIL $1 — получено: $2"
  fails=$((fails + 1))
}

tmp=$(mktemp -d) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT
mkdir -p "$tmp/bin" "$tmp/apt"
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$tmp/bin/$1"; chmod +x "$tmp/bin/$1"; }
# shellcheck disable=SC2016  # тело заглушки раскрывается при её запуске
{
  stub journalctl 'echo "journalctl $*" >>"$CALLS"; [ "$1" != --disk-usage ] || echo "Archived and active journals take up 340M."'
  stub apt-get 'echo "apt-get $*" >>"$CALLS"; exit "${APT_RC:-0}"'
  stub snap 'if [ "$1" = list ]; then printf "%s\n" "Name Version Rev Tracking Publisher Notes" "core22 1 3129 latest canonical base,disabled" "core22 2 3200 latest canonical base" "snapd 1 28254 latest canonical snapd,disabled" "snapd 2 28300 latest canonical snapd" "lxd 5 30131 latest canonical disabled"; else echo "snap $*" >>"$CALLS"; fi'
  stub ps 'echo "${PS_OUT:-  5 bash}"; exit "${PS_RC:-0}"'
  stub getent '[ "$2" = nobody-x ] || echo "$2:x:1:1::$FAKE_HOME/$2:/bin/sh"'
  stub runuser 'echo "runuser $2" >>"$CALLS"; shift 3; exec "$@"'
  stub npm 'echo "npm $*" >>"$CALLS"; exit "${NPM_RC:-0}"'
}
# Каждому случаю свой каталог: чистить между случаями нечего.
fresh() {
  case_dir=$(mktemp -d "$tmp/case.XXXXXX") || exit 1
  calls=$case_dir/calls
  homes=$case_dir/homes
  : >"$calls"
  mkdir -p "$homes/big/.npm/_cacache" "$homes/small/.npm/_cacache" "$homes/link/.npm" "$case_dir/victim"
  head -c 3000000 /dev/zero >"$homes/big/.npm/_cacache/blob"
  head -c 3000000 /dev/zero >"$case_dir/victim/blob"
  ln -s "$case_dir/victim" "$homes/link/.npm/_cacache"
}
run() {
  env PATH="$tmp/bin:$PATH" CALLS="$calls" FAKE_HOME="$homes" DISKCLEAN_ENV_FILE="" DISKCLEAN_UID=0 DISKCLEAN_RETRY_SLEEP=0 DISKCLEAN_NPM_MB=1 \
    DISKCLEAN_NPM_USERS="big small link nobody-x" DISKCLEAN_APT_DIR="$tmp/apt" DISKCLEAN_MOUNT="$tmp" "${EXTRA[@]}" \
    bash "$HERE/disk-clean.sh" "$@" 2>&1
}
EXTRA=(A=1)

fresh
out=$(run); rc=$?
[ "$rc" = 0 ] && [ "$(cat "$calls")" = "journalctl --disk-usage" ] &&
  ok "без --apply ничего не удаляется" || bad "без --apply ничего не удаляется" "$rc $(cat "$calls")"
grep -q 'core22, версия 3129' <<<"$out" && ! grep -q 3200 <<<"$out" && ok "показ: только отключённые snap" || bad "показ snap" "$out"

fresh
out=$(run --apply); rc=$?
[ "$rc" = 0 ] && ok "очистка: код 0" || bad "очистка: код 0" "$rc $out"
grep -qx 'journalctl --quiet --rotate --vacuum-size=100M' "$calls" && ok "журнал до 100 МБ" || bad "журнал" "$(cat "$calls")"
grep -qx 'snap remove core22 --revision=3129' "$calls" && grep -qx 'snap remove snapd --revision=28254' "$calls" &&
  [ "$(grep -c '^snap ' "$calls")" = 2 ] && ok "snap: удалены две прежние версии, отключённый целиком lxd цел" || bad "snap" "$(cat "$calls")"
[ "$(grep '^runuser' "$calls")" = "runuser big" ] &&
  [ "$(grep '^npm' "$calls")" = "npm cache clean --force --cache $homes/big/.npm" ] &&
  ok "npm: только кэш сверх предела, от владельца, ссылка пропущена" || bad "npm" "$(cat "$calls")"

for p in "3 npm ci" "9000 npm install --no-audit" "3 node /usr/bin/npm ci" "3 npm clean-install" "3 npm exec some-mcp" "3 node /usr/lib/npm/bin/npx-cli.js x"; do
  fresh
  EXTRA=("PS_OUT=  $p")
  out=$(run --apply); rc=$?
  [ "$rc" = 0 ] && ! grep -q '^npm' "$calls" && grep -q 'ставит пакеты' <<<"$out" && ok "занят: $p" || bad "занят: $p" "$rc $out"
done
for p in "9000 npm exec some-mcp" "9000 npm run dev" "3 gemini -p run npm ci and test" "3 node /usr/bin/claude -p fix; npm install fails"; do
  fresh
  EXTRA=("PS_OUT=  $p")
  run --apply >/dev/null
  grep -q '^npm cache clean' "$calls" && ok "не занят: $p" || bad "не занят: $p" "$(cat "$calls")"
done

fresh
EXTRA=("PS_OUT=  3 npm ci")
head -c 3000000 /dev/zero >"$homes/big/.npm/_cacache/blob2"
out=$(run --apply); rc=$?
[ "$rc" = 1 ] && ! grep -q '^npm' "$calls" && ok "пропуск при кэше втрое больше предела — код 1" || bad "пропуск, кэш втрое" "$rc $out"

fresh
EXTRA=(PS_RC=1)
run --apply >/dev/null
! grep -q '^npm' "$calls" && ok "ps не ответил — кэш не трогать" || bad "ps не ответил" "$(cat "$calls")"

fresh
EXTRA=(NPM_RC=1)
run --apply >/dev/null; rc=$?
[ "$rc" = 1 ] && ok "сбой npm cache clean — код 1" || bad "сбой npm" "$rc"

fresh
EXTRA=(APT_RC=100)
out=$(run --apply); rc=$?
[ "$rc" = 1 ] && [ "$(grep -c '^apt-get' "$calls")" = 3 ] && grep -q '^snap remove' "$calls" && ok "сбой шага: три попытки, код 1, остальные идут" || bad "сбой шага" "$rc $out"

fresh
EXTRA=(DISKCLEAN_JOURNAL_MB=0)
run --apply >/dev/null
! grep -q vacuum "$calls" && ok "предел журнала 0 — не трогать" || bad "предел 0" "$(cat "$calls")"

fresh
printf '# настройки\nDISKCLEAN_JOURNAL_MB=50\nDISKCLEAN_JOURNAL_MB="0"\nDISKCLEAN_NPM_MB=999\n' >"$case_dir/env"
EXTRA=("DISKCLEAN_ENV_FILE=$case_dir/env")
run --apply >/dev/null
! grep -q vacuum "$calls" && ok "ручной запуск читает файл настроек" || bad "файл настроек" "$(cat "$calls")"
grep -q '^npm cache clean' "$calls" && ok "переменная запуска сильнее файла" || bad "сила переменной" "$(cat "$calls")"

for a in DISKCLEAN_JOURNAL_MB=1G DISKCLEAN_NPM_MB=-5 DISKCLEAN_UID=1000; do
  fresh
  EXTRA=("$a")
  run --apply >/dev/null; rc=$?
  [ "$rc" = 2 ] && [ ! -s "$calls" ] && ok "отказ: $a" || bad "отказ: $a" "$rc"
done
fresh
EXTRA=(A=1)
run --aply >/dev/null; rc=$?
[ "$rc" = 2 ] && ok "опечатка в аргументе — отказ" || bad "опечатка" "$rc"

fresh
EXTRA=(DISKCLEAN_SNAP=0)
run --apply >/dev/null
! grep -q '^snap' "$calls" && ok "snap выключен — не трогать" || bad "snap выключен" "$(cat "$calls")"

# Клоны после ревью: git настоящий, «GitHub» — голый репозиторий рядом; gh, stat, mv и /proc — заглушки.
# shellcheck disable=SC2016
{
  stub gh 'case "$*" in
    "api rate_limit"*) exit "${GH_RC:-0}" ;;
    *) echo "gh $2" >>"$CALLS"; [ -n "${GH_FAIL:-}" ] || { echo "${GH_NAME:-${2#repos/}}"; exit 0; }
      echo "{\"message\":\"$GH_FAIL\"}"; echo "gh: $GH_FAIL" >&2; exit 1 ;;
  esac'
  stub stat 'case "$2" in %U) echo "${OWNER:-dev}" ;; *) [ -n "${FAKE_UID:-}" ] && echo "$FAKE_UID" || exec /usr/bin/stat "$@" ;; esac'
  # MV_BUSY: новый запуск занимает каталог ровно в момент переименования.
  stub mv '/usr/bin/mv "$@" || exit 1; [ -z "${MV_BUSY:-}" ] || [ -e "$MV_BUSY/cwd" ] || [[ $* != *.disk-clean.* ]] || { mkdir -p "$MV_BUSY"; ln -s "${@: -1}" "$MV_BUSY/cwd"; }'
}
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
old() { find "$1" -exec touch -h -d '10 days ago' {} +; }
# clones_fresh: клон demo-pr1, все коммиты которого есть «на GitHub».
clones_fresh() {
  fresh
  root=$case_dir/clones c=$root/demo-pr1
  mkdir -p "$root" "$case_dir/proc/1"
  ln -s / "$case_dir/proc/1/cwd"
  git init -q -b main "$c"
  printf 'node_modules/\ndist/\n.env\n' >"$c/.gitignore"
  git -C "$c" add . && git -C "$c" commit -qm one
  git -C "$c" remote add origin https://github.com/acme/demo.git
  hub=$case_dir/hub/acme/demo
  git init -q --bare "$hub"
  push main
  EXTRA=("DISKCLEAN_CLONES=$root/*-pr[0-9]* $root/queue-*" "DISKCLEAN_PROC=$case_dir/proc" "DISKCLEAN_GH_URL=file://$case_dir/hub" DISKCLEAN_CLONE_ORG=acme)
}
push() { git -C "$c" -c push.negotiate=false push -q "$hub" "HEAD:refs/heads/$1"; }
gone() { [ "$rc" = 0 ] && [ ! -e "$c" ] && ok "клон: $1 — удалён" || bad "клон: $1" "$rc $(grep clones <<<"$out")"; }
kept() { [ -e "$c/.git" ] && grep -q "$2" <<<"$out" && ok "клон: $1 — остаётся" || bad "клон: $1" "$rc $(grep clones <<<"$out")"; }
go() { old "$c"; out=$(run "${1:---apply}"); rc=$?; }

clones_fresh; sha=$(git -C "$c" rev-parse HEAD); go; gone "всё на GitHub"
[ -z "$(ls -A "$root")" ] && ok "клон: переименованного остатка нет" || bad "остаток" "$(ls -A "$root")"
grep -q "HEAD $sha" <<<"$out" && ok "клон: SHA для возврата в журнале" || bad "SHA в журнале" "$out"
clones_fresh; old "$c"; out=$(run); rc=$?
kept "без --apply" "удаляется"
clones_fresh; mkdir -p "$c/node_modules/x" "$c/dist" "$c/a/__pycache__"; touch "$c/a/m.py"; git -C "$c" add a/m.py; git -C "$c" commit -qm a
push main; touch "$c/node_modules/x/f" "$c/dist/f" "$c/a/__pycache__/f"
go; gone "только пакеты, сборка и кэш"
clones_fresh; git -C "$c" remote set-url origin /tmp/x.bundle; go; gone "origin — бандл"
grep -qx 'gh repos/acme/demo' "$calls" && ok "клон: репозиторий из имени каталога" || bad "репозиторий из имени" "$(cat "$calls")"

clones_fresh; git -C "$c" remote set-url origin /tmp/x.bundle; mv "$c" "$root/night"; c=$root/night
EXTRA+=("DISKCLEAN_CLONES=$root/night*"); go; kept "origin — бандл, по имени репозиторий не понять" "неизвестно"
clones_fresh; git -C "$c" remote set-url origin https://github.com/stranger/demo; go; kept "репозиторий чужой организации" "не из acme"
clones_fresh; EXTRA+=(DISKCLEAN_CLONE_ORG=); go; kept "организация не задана" "не задан DISKCLEAN_CLONE_ORG"
[ "$rc" = 1 ] && ok "клон: организация не задана — код 1" || bad "организация не задана" "$rc"
clones_fresh; git -C "$c" remote set-url origin "$hub"; git -C "$c" -c push.negotiate=false push -q "$hub" HEAD:refs/heads/pr
git -C "$c" fetch -q; git -C "$hub" update-ref refs/heads/pr "$(git -C "$hub" commit-tree -m forced 'main^{tree}')"
git -C "$c" fetch -q; git -C "$hub" update-ref refs/heads/pr "$(git -C "$hub" commit-tree -m again 'main^{tree}')"
git -C "$c" fetch -q; git -C "$c" remote set-url origin https://github.com/acme/demo; go; gone "ветку origin переписали force-push"
clones_fresh; git -C "$c" checkout -q --detach; git -C "$c" branch -q -D main; go; gone "ни одной ссылки, только detached HEAD"
clones_fresh; mkdir -p "$c/.git/modules/sub"; go; kept "подмодуль" "подмодули"
clones_fresh; git init -q "$c/dist/inner"; go; kept "вложенный репозиторий в игнорируемом каталоге" "вложенный репозиторий"
clones_fresh; git init -q "$c/inner"; git -C "$c/inner" commit -q --allow-empty -m in; git -C "$c" add inner 2>/dev/null
git -C "$c" commit -qm link; push main; go; kept "gitlink без .gitmodules" "вложенный репозиторий"
clones_fresh; git init -q "$c/node_modules/x"; go; gone "репозиторий внутри node_modules"
clones_fresh; EXTRA+=(GH_NAME=stranger/demo); go; kept "репозиторий передан другому владельцу" "теперь не в acme"
clones_fresh; EXTRA+=(DISKCLEAN_CLONE_ORG=ACME); go; gone "регистр имени организации"
clones_fresh; mkdir "$c/.git/rebase-apply"; go; kept "остановленный git am" "не закончена"
clones_fresh; git -C "$c" checkout -q -b side; git -C "$c" commit -q --allow-empty -m two; git -C "$c" reset -q --hard HEAD~1
git -C "$c" checkout -q main; rm "$c/.git/logs/HEAD"; go; kept "брошенный коммит только в reflog ветки" "нет ни в ветках"
clones_fresh; out=$(run --apply); rc=$?; kept "свежий" "менялся"
clones_fresh; echo x >"$c/report.md"; go; kept "неотслеживаемый файл" "свои файлы"
clones_fresh; echo x >"$c/.env"; go; kept "игнорируемый .env" "свои файлы"
clones_fresh; echo x >>"$c/.gitignore"; go; kept "правка" "свои файлы"
clones_fresh; echo x >>"$c/.gitignore"; git -C "$c" stash -q; go; kept "stash" "stash"
clones_fresh; git -C "$c" commit -q --allow-empty -m two; go; kept "коммита нет на GitHub" "нет ни в ветках"
clones_fresh; git -C "$c" commit -q --allow-empty -m two; git -C "$c" reset -q --hard HEAD~1; go; kept "брошенный коммит только в reflog" "нет ни в ветках"
clones_fresh; git -C "$c" branch side; git -C "$c" worktree add -q "$root/wt" side; go; kept "есть worktree" "worktree"
clones_fresh; git clone -q --shared "$c" "$root/user"; go; kept "объекты нужны другому клону" "использует"
clones_fresh; mkdir -p "$case_dir/proc/7/fd"; ln -s "$c/src/f" "$case_dir/proc/7/fd/3"; go; kept "открыт файл" "занят"
clones_fresh; EXTRA+=("PS_OUT=agent-run -C $c review codex"); go; kept "путь в команде" "занят"
clones_fresh; EXTRA+=("PS_OUT=agent-run -C ${c}2 review codex"); go; gone "в команде похожий путь"
clones_fresh; EXTRA+=(PS_RC=1); go; kept "ps не ответил" "занят"
clones_fresh; EXTRA+=("DISKCLEAN_PROC=$case_dir/none"); go; kept "/proc не прочитан" "занят"
clones_fresh; EXTRA+=(OWNER=root); go; kept "владелец root" "владелец"
clones_fresh; mv "$c" "$root/queue-demo"; c=$root/queue-demo; go; kept "клон очереди" "клонов по маскам нет"
clones_fresh; mv "$c" "$case_dir/real"; ln -s "$case_dir/real" "$c"; out=$(run --apply); rc=$?; kept "ссылка вместо каталога" "клонов по маскам нет"
clones_fresh; EXTRA+=("GH_FAIL=Not Found (HTTP 404)"); go; kept "репозиторий не виден gh" "нет доступа к acme/demo"
[ "$rc" = 0 ] && grep -q 'без доступа к репозиторию: 1' <<<"$out" && ok "клон: недоступные посчитаны, код 0" || bad "недоступные посчитаны" "$rc $out"
clones_fresh; EXTRA+=("GH_FAIL=Not Found (HTTP 404)" DISKCLEAN_HIDDEN_MB=0); head -c 2000000 /dev/zero >"$c/.git/pad"; go
[ "$rc" = 1 ] && [ -e "$c" ] && ok "клон: недоступные сверх предела — код 1" || bad "недоступные сверх предела" "$rc $out"
clones_fresh; EXTRA+=("GH_FAIL=rate limit (HTTP 403)"); go; kept "лимит API" "GitHub не ответил"
[ "$rc" = 1 ] && ok "клон: лимит API — код 1" || bad "лимит API" "$rc"
clones_fresh; EXTRA+=("DISKCLEAN_GH_URL=file://$case_dir/none"); go; kept "git clone не прошёл" "GitHub не ответил"
[ "$rc" = 1 ] && ok "клон: git clone не прошёл — код 1" || bad "git clone не прошёл" "$rc"
clones_fresh; git -C "$c" commit -q --allow-empty -m two; push gone; git -C "$hub" update-ref -d refs/heads/gone; go
kept "коммит удалённой ветки: объект на GitHub есть, ссылки нет" "нет ни в ветках"
clones_fresh; git -C "$c" commit -q --allow-empty -m two; git -C "$c" -c push.negotiate=false push -q "$hub" HEAD:refs/pull/5/head; go; gone "коммит в PR"
clones_fresh; git -C "$c" commit -q --allow-empty -m two; git -C "$c" -c push.negotiate=false push -q "$hub" HEAD:refs/pull/5/merge; go
kept "коммит только в пробном слиянии PR" "нет ни в ветках"
clones_fresh; git -C "$c" notes add -m n; go; kept "заметки git notes" "нет ни в ветках"
clones_fresh; git -C "$c" update-ref refs/own/x "$(git -C "$c" rev-parse HEAD:.gitignore)"; go; kept "ссылка на файл" "не на коммит"
for f in assume-unchanged skip-worktree; do
  clones_fresh; git -C "$c" update-index "--$f" .gitignore; echo x >>"$c/.gitignore"; go; kept "правка под $f" "скрытые от git status"
done
clones_fresh; mkdir "$case_dir/other"; git clone -q --shared "$c" "$case_dir/other/user"
echo ../../../../clones/demo-pr1/.git/objects >"$case_dir/other/user/.git/objects/info/alternates"
EXTRA+=("DISKCLEAN_CLONES=$root/*-pr[0-9]* $case_dir/other/*-pr[0-9]*"); go; kept "объекты нужны клону в другом каталоге, путь относительный" "использует"
clones_fresh; EXTRA+=(FAKE_UID=54321); go; kept "внутри чужие файлы" "другого владельца"
clones_fresh; EXTRA+=("MV_BUSY=$case_dir/proc/9"); go; kept "заняли в момент удаления" "занят процессом"
clones_fresh; EXTRA+=(GH_RC=1); go
[ "$rc" = 1 ] && [ -e "$c" ] && ok "gh не работает — код 1, клоны целы" || bad "gh не работает" "$rc $out"
clones_fresh; EXTRA+=(DISKCLEAN_CLONES=); go; kept "маски не заданы" "clones *выключено"
clones_fresh; EXTRA+=(DISKCLEAN_CLONE_DAYS=0); go
[ "$rc" = 2 ] && [ -e "$c" ] && ok "0 суток — отказ" || bad "0 суток" "$rc"

[ "$fails" = 0 ] || { echo "провалов: $fails"; exit 1; }
echo "все тесты прошли"
