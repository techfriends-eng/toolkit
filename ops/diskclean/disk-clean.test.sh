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
  stub snap 'if [ "$1" = list ]; then printf "%s\n" "Name Version Rev Tracking Publisher Notes" "core22 1 3129 latest canonical base,disabled" "core22 2 3200 latest canonical base" "snapd 1 28254 latest canonical snapd,disabled"; else echo "snap $*" >>"$CALLS"; fi'
  stub pgrep 'exit "${PGREP_RC:-1}"'
  stub getent '[ "$2" = nobody-x ] || echo "$2:x:1:1::$FAKE_HOME/$2:/bin/sh"'
  stub runuser 'echo "runuser $2" >>"$CALLS"; shift 3; exec "$@"'
  stub npm 'echo "npm $*" >>"$CALLS"'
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
  env PATH="$tmp/bin:$PATH" CALLS="$calls" FAKE_HOME="$homes" DISKCLEAN_UID=0 DISKCLEAN_NPM_MB=1 \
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
grep -qx 'journalctl --quiet --vacuum-size=100M' "$calls" && ok "журнал до 100 МБ" || bad "журнал" "$(cat "$calls")"
grep -qx 'snap remove core22 --revision=3129' "$calls" && grep -qx 'snap remove snapd --revision=28254' "$calls" &&
  [ "$(grep -c '^snap ' "$calls")" = 2 ] && ok "snap: удалены две отключённые версии" || bad "snap" "$(cat "$calls")"
[ "$(grep '^runuser' "$calls")" = "runuser big" ] &&
  [ "$(grep '^npm' "$calls")" = "npm cache clean --force --cache $homes/big/.npm" ] &&
  ok "npm: только кэш сверх предела, от владельца, ссылка пропущена" || bad "npm" "$(cat "$calls")"

fresh
EXTRA=(PGREP_RC=0)
out=$(run --apply)
! grep -q '^npm' "$calls" && grep -q 'работает npm' <<<"$out" && ok "npm занят — пропуск" || bad "npm занят" "$out"

fresh
EXTRA=(APT_RC=100)
out=$(run --apply); rc=$?
[ "$rc" = 1 ] && grep -q '^snap remove' "$calls" && ok "сбой шага: код 1, остальные идут" || bad "сбой шага" "$rc $out"

fresh
EXTRA=(DISKCLEAN_JOURNAL_MB=0)
run --apply >/dev/null
! grep -q vacuum "$calls" && ok "предел журнала 0 — не трогать" || bad "предел 0" "$(cat "$calls")"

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
