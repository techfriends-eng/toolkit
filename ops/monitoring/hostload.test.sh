#!/usr/bin/env bash
# A && ok || bad безопасно: ok и bad не падают.
# shellcheck disable=SC2015,SC1091,SC2016,SC2034
# Тесты нагрузки по часам без sysstat и без базы. Запуск: bash ops/monitoring/hostload.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/hostload.sh"

fails=0
ok() { echo "ok   $1"; }
bad() {
  echo "FAIL $1 — получено: $2"
  fails=$((fails + 1))
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/sa" "$tmp/state"
# Заглушка sadf: печатает файл как есть (в тестах файлы saДД уже текстовые).
printf '#!/usr/bin/env bash\ncat "$3"\n' >"$tmp/bin/sadf"
printf '#!/usr/bin/env bash\necho "$*" >>"%s/log"\n' "$tmp" >"$tmp/bin/logger"
chmod +x "$tmp/bin/"*
PATH="$tmp/bin:$PATH"
export TZ=UTC HOSTLOAD_SA_DIR="$tmp/sa" HOSTLOAD_MEMINFO="$tmp/meminfo"
echo 'MemTotal:  1000 kB' >"$tmp/meminfo"

H=1797933600 # 22.12.2026 10:00 UTC
export HOSTLOAD_NOW=$((H + 1900))
cat >"$tmp/sa/sa22" <<SA
# hostname;interval;timestamp;CPU;%user;%nice;%system;%iowait;%steal;%idle
h;600;$H;-1;1.00;0.00;0.00;5.00;0.00;90.00
h;-1;$((H + 60));LINUX-RESTART	(2 CPU)
# hostname;interval;timestamp;CPU;%user;%nice;%system;%iowait;%steal;%idle
h;600;$((H + 600));-1;1.00;0.00;0.00;10.00;0.00;80.00
h;600;$((H + 1200));-1;1.00;0.00;0.00;30.00;0.00;40.00
h;600;$((H - 2592000));-1;1.00;0.00;0.00;30.00;0.00;1.00
# hostname;interval;timestamp;kbmemfree;kbavail;kbmemused;%memused
h;600;$((H + 600));1;250;1;1.00
h;600;$((H + 1200));1;350;1;1.00
# hostname;interval;timestamp;kbswpfree;kbswpused;%swpused
h;600;$((H + 600));1;1;12.00
SA
printf '# hostname;interval;timestamp;CPU;%%user;%%nice;%%system;%%iowait;%%steal;%%idle\nh;60;%s;-1;0;0;0;0.00;0.00;100.00\n' "$((H - 86400 + 60))" >"$tmp/sa/sa21"

got=$(hostload_collect $((H - 86400)))
want=$(printf '%s\t0.0\t0.0\t0.0\t\t\t1\n%s\t10.0\t10.0\t5.0\t\t\t1\n%s\t40.0\t60.0\t20.0\t70.0\t12.0\t2' $((H - 86400)) $((H - 3600)) "$H")
[ "$got" = "$want" ] && ok "часы: середина интервала, перезапуск, прошлый месяц, среднее и максимум" || bad "часы" "$got"

# 00:30, граница окна — позавчера 23:00: нужны три файла, средний не теряется.
printf '# hostname;interval;timestamp;CPU;%%user;%%nice;%%system;%%iowait;%%steal;%%idle\nh;60;%s;-1;0;0;0;0.00;0.00;99.00\n' "$((H + 7200))" >>"$tmp/sa/sa22"
got=$(HOSTLOAD_NOW=$((H + 14 * 3600 + 86400 + 1800)) hostload_collect $((H + 13 * 3600 - 86400)) | cut -f1)
[[ $got == *"$((H + 3600))"* ]] && ok "окно через две полуночи читает все дни" || bad "три дня" "$got"

out=$(printf "%s\t1.0\t2.0\t3.0\t\t\t4\n%s\t1.0\t2.0\t3.0\t'); drop--\t\t4\nмусор\n" "$H" "$H" | hostload_rows gate02)
[ "$out" = "$(printf 'gate02\t%s\t1.0\t2.0\t3.0\t\t\t4' "$H")" ] && ok "чужие строки отброшены" || bad "фильтр" "$out"

# Удалённый хост: функция уходит текстом на stdin; повтор в том же часу его не опрашивает; сбой не мешает.
STATE_DIR=$tmp/state NAME=wsa100
printf '#!/usr/bin/env bash\necho x >>"%s/calls"\nbash -s\n' "$tmp" >"$tmp/bin/fakessh"
chmod +x "$tmp/bin/fakessh"
HOSTLOAD_REMOTE="supan8n=fakessh; wsa100=fakessh; progon=exit 255; плохо"
hostload_check
hostload_check
f=$tmp/state/hostload
[ "$(grep -c '^wsa100' "$f")" = 3 ] && [ "$(grep -c '^supan8n' "$f")" = 3 ] && ! grep -q '^progon' "$f" && ok "свои и удалённые часы в файле" || bad "файл" "$(cat "$f")"
[ -z "$(cut -f1,2 "$f" | sort | uniq -d)" ] && ok "повтора пары (хост, час) нет" || bad "повтор" "$(cat "$f")"
[ "$(wc -l <"$tmp/calls")" = 2 ] && ok "удалённый хост — раз в час" || bad "раз в час" "$(cat "$tmp/calls")"
grep -q 'не разобрана' "$tmp/log" && ok "неразобранная запись видна в журнале" || bad "журнал" "$(cat "$tmp/log" 2>/dev/null)"

# CloudWatch: порядок строк любой, дробные значения округляются, ожидание диска и память пустые.
printf '#!/usr/bin/env bash\necho "$*" >"%s/aws"\ncat "%s/cw"\n' "$tmp" "$tmp" >"$tmp/bin/aws"
chmod +x "$tmp/bin/aws"
printf '2026-12-22T10:00:00+00:00\t12.345\t99.96\t6.0\n2026-12-22T09:00:00+00:00\t0.04\t1e-02\t12.0\n' >"$tmp/cw"
got=$(echo "лишний ввод" | bash "$HERE/hostload-cloudwatch.sh" eu-north-1 i-1 | hostload_rows progon)
want=$(printf 'progon\t%s\t0.0\t0.0\t\t\t\t12\nprogon\t%s\t12.3\t100.0\t\t\t\t6' $((H - 3600)) "$H")
[ "$got" = "$want" ] && grep -q 'start-time 2026-12-21T10:00:00Z' "$tmp/aws" && ok "CloudWatch: часы" || bad "CloudWatch" "$got $(cat "$tmp/aws")"
echo "$got" >"$tmp/cwrows"
[[ $(hostload_sql "$tmp/cwrows") == *"12.3, 100.0, null, null, null, 6)"* ]] && ok "SQL без ожидания диска" || bad "SQL CloudWatch" "$(hostload_sql "$tmp/cwrows")"
echo None >"$tmp/cw"
[ -z "$(bash "$HERE/hostload-cloudwatch.sh" eu-north-1 i-1)" ] && ok "CloudWatch: пусто" || bad "CloudWatch пусто" "есть строки"
printf '#!/usr/bin/env bash\nexit 254\n' >"$tmp/bin/aws"
bash "$HERE/hostload-cloudwatch.sh" eu-north-1 i-1 && bad "CloudWatch отказ" "код 0" || ok "CloudWatch: отказ — ненулевой код"
grep -q 'ошибка AWS CLI' "$tmp/log" && ok "CloudWatch: отказ виден в журнале" || bad "CloudWatch журнал" "$(cat "$tmp/log")"

# Фоновый потомок удалённой команды сбор не держит.
SECONDS=0
rm -rf "$tmp/state/hostload.d"
HOSTLOAD_REMOTE='bg=setsid sleep 20 & exit 0' hostload_check
[ "$SECONDS" -lt 10 ] && ok "фоновый потомок сбор не держит" || bad "потомок сборщика" "$SECONDS с"

sql=$(hostload_sql "$f")
[[ $sql == *"('wsa100', to_timestamp($H), 40.0, 60.0, 20.0, 70.0, 12.0, 2)"* && $sql == *", null, null, 1)"* && $sql == *"on conflict (host, hour)"* ]] && ok "SQL" || bad "SQL" "$sql"
: >"$f"
hostload_sql "$f" >/dev/null && bad "пустой файл" "код 0" || ok "нет данных — SQL не строится"
echo x >"$f"
HOSTLOAD_OFF=1 hostload_check
[ ! -e "$f" ] && ok "HOSTLOAD_OFF убирает старый файл" || bad "HOSTLOAD_OFF" "файл есть"

[ "$fails" = 0 ] && echo "все тесты прошли" || { echo "упало: $fails"; exit 1; }
