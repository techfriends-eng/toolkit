#!/usr/bin/env bash
# A && ok || bad безопасно: ok и bad не падают.
# shellcheck disable=SC2015,SC1091,SC2329,SC2034  # note и envread_can зовёт envread.sh; VAL — как в check.sh
# Тесты сторожа «env читается» без root. Запуск: bash ops/monitoring/envread.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/envread.sh"

fails=0
ok() { echo "ok   $1"; }
bad() {
  echo "FAIL $1 — получено: $2"
  fails=$((fails + 1))
}

declare -A SEV VAL HINT
note() {
  SEV[$1]=$2
  VAL[$1]=$3
  HINT[$1]=${4:-}
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
me=$(id -un)
touch "$tmp/$me.env" "$tmp/nosuchuser-xyz.env"

# Автопоиск: файл есть, пользователя нет — пропуск; пользователь есть — пара.
got=$(MONITOR_ENV_FILES='' envread_pairs "$tmp")
[ "$got" = "$me:$tmp/$me.env" ] && ok "автопоиск по пользователям" || bad "автопоиск по пользователям" "$got"
got=$(MONITOR_ENV_FILES='' MONITOR_ENV_SKIP="$me" envread_pairs "$tmp")
[ -z "$got" ] && ok "MONITOR_ENV_SKIP" || bad "MONITOR_ENV_SKIP" "$got"
got=$(MONITOR_ENV_FILES='a:/x b:/y' envread_pairs "$tmp")
[ "$got" = $'a:/x\nb:/y' ] && ok "явный список" || bad "явный список" "$got"

# Читается — ok; не читается — crit с подсказкой про права.
envread_can() { [ "$2" != /etc/bad.env ]; }
MONITOR_ENV_FILES='good:/etc/good.env bad:/etc/bad.env' envread_check
[ "${SEV[env:good]:-}" = ok ] && ok "читается → ok" || bad "читается → ok" "${SEV[env:good]:-}"
[ "${SEV[env:bad]:-}" = crit ] && ok "не читается → crit" || bad "не читается → crit" "${SEV[env:bad]:-}"
[[ "${HINT[env:bad]:-}" == *"640 root:bad"* ]] && ok "подсказка" || bad "подсказка" "${HINT[env:bad]:-}"

[ "$fails" = 0 ] && echo "все тесты envread прошли" || echo "провалов: $fails"
exit "$fails"
