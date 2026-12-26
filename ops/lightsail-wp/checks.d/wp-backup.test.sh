#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2053  # переменные читает подключаемая проверка, ожидание задаётся шаблоном
# Проверка ночной копии на поддельных sudo и ssh. Сети не нужно.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir "$T/bin"
cat > "$T/bin/sudo" <<S
#!/usr/bin/env bash
echo "\$*" >> $T/log
[ ! -e $T/down ] || exit 255
case "\$*" in *" lsf "*) cat $T/list ;; *" cat "*) cat $T/status ;; esac
S
chmod +x "$T/bin/sudo"; export PATH="$T/bin:$PATH"
note() { OUT="$1=$2|$3"; }
STATE_DIR="$T"
WP_BACKUP_HOSTS="demo|backups/demo-network|wp_a,wp_b"
full() { # день размер_сайта_b
  printf '900000|%s_03-00/all_databases.sql.gz\n2000|%s_03-00/configs.tar.gz\n23000000|%s_03-00/wp_a_wp-content.tar.gz\n%s|%s_03-00/wp_b_wp-content.tar.gz\n3|%s_03-00/status.txt\n' "$1" "$1" "$1" "$2" "$1" "$1"
}
at() { # время, ожидание
  WP_BACKUP_NOW=$(date -u -d "$1" +%s); OUT=""
  # shellcheck source=/dev/null
  . "$HERE/wp-backup.sh"
  [[ "$OUT" == $2 ]] || fail "$1: получено «$OUT», ждали «$2»"
}
echo OK > "$T/status"; : > "$T/log"
full 2026-12-25 23000000 > "$T/list"
at "2026-12-26 05:00" "backup:demo=ok|копия за 2026-12-25*"
at "2026-12-26 05:07" "backup:demo=ok|*"
[ "$(grep -c ' lsf ' "$T/log")" = 1 ] || fail "хорошая копия спрошена дважды"
at "2026-12-26 06:15" "backup:demo=crit|*копии за 2026-12-26 нет, последняя: 2026-12-25_03-00"
at "2026-12-26 06:30" "backup:demo=crit|*"
[ "$(grep -c ' lsf ' "$T/log")" = 2 ] || fail "плохая копия спрашивается чаще раза в час"
full 2026-12-26 23000000 >> "$T/list"
at "2026-12-26 07:20" "backup:demo=ok|копия за 2026-12-26 в порядке"
full 2026-12-27 9000000 >> "$T/list"
at "2026-12-27 06:15" "backup:demo=crit|*wp_b_wp-content.tar.gz вдвое меньше*"
rm "$T/wp-backup-demo-demo-network"; full 2026-12-27 23000000 | grep -v wp_a > "$T/list"
at "2026-12-27 06:15" "backup:demo=crit|*нет файла wp_a_wp-content.tar.gz"
rm "$T/wp-backup-demo-demo-network"; full 2026-12-27 23000000 > "$T/list"; echo "копия неполная: база wp_b" > "$T/status"
at "2026-12-27 06:15" "backup:demo=crit|*копия неполная: база wp_b"
rm "$T/wp-backup-demo-demo-network"; touch "$T/down"
at "2026-12-27 06:15" "backup:demo=warn|*не удалось*"
at "2026-12-27 08:15" "backup:demo=crit|*не удалось*"
rm "$T/down"; : > "$T/list"; echo OK > "$T/status"
at "2026-12-27 08:20" "backup:demo=crit|*последняя: ни одной"
C="$T/wp-backup-demo-demo-network"
rm "$C"; full 2026-12-27 23000000 | grep -v status > "$T/list"
at "2026-12-27 06:15" "backup:demo=crit|*нет status.txt"
rm "$C"; full 2026-12-27 500 > "$T/list"
at "2026-12-27 06:15" "backup:demo=crit|*wp_b_wp-content.tar.gz пустой (500 байт)"
rm "$C"; full 2026-12-27 23000000 > "$T/list"
CHECK_DRY=1 at "2026-12-27 06:15" "backup:demo=ok|*"
[ ! -e "$C" ] || fail "CHECK_DRY записал результат"
# Папка с вредным именем не попадает в команду на сервере и не сходит за копию.
{ full 2026-12-27 23000000; printf "3|2026-12-27_99';touch x;'/status.txt\n3|2026-12-27_\$(id)/status.txt\n"; } > "$T/list"; : > "$T/log"
at "2026-12-27 06:15" "backup:demo=ok|*"
if grep -qE 'touch|\$\(id' "$T/log"; then fail "имя папки попало в команду"; fi
rm "$C"; WP_BACKUP_HOSTS="demo|backups/demo-network|"
at "2026-12-27 06:15" "backup:demo=crit|*не названы сайты"
rm "$C"; WP_BACKUP_HOSTS="one|b/x|wp_a demo|backups/demo-network|wp_a,wp_b"; : > "$T/log"
at "2026-12-27 06:15" "backup:demo=ok|*"
[ "$(grep -c ' lsf ' "$T/log")" = 2 ] || fail "проверены не все серверы"
WP_BACKUP_HOSTS=""; at "2026-12-27 06:15" ""
echo "PASS wp-backup"
