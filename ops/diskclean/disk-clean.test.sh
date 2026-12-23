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

[ "$fails" = 0 ] || { echo "провалов: $fails"; exit 1; }
echo "все тесты прошли"
