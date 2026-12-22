#!/usr/bin/env bash
# Нагрузка сервера AWS по часам из CloudWatch для hostload.sh: стенд, который бывает выключен (progon). CloudWatch
# отдаёт прошедшие часы и у остановленного сервера, а ssh к нему держал бы сторожа простоя.
# Строка в /etc/monitoring.env (в HOSTLOAD_REMOTE, запуск от пользователя с профилем AWS):
#   progon=sudo -n -H -u ubuntu /opt/monitoring/hostload-cloudwatch.sh eu-north-1 i-0123456789abcdef0
# Право AWS: cloudwatch:GetMetricStatistics. Вывод — строки hostload_collect; ожидания диска, памяти и подкачки
# в CloudWatch нет, эти колонки пустые. Присланный на stdin сборщик sysstat не нужен и не читается.
set -uo pipefail
region=${1:?регион} id=${2:?id инстанса}
PATH="$PATH:${HOME:-/nonexistent}/.local/bin"
now=${HOSTLOAD_NOW:-$(date +%s)}
since=$(((now / 3600 - 24) * 3600))
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }

out=$(timeout -k 2 20 aws cloudwatch get-metric-statistics --region "$region" --namespace AWS/EC2 \
  --metric-name CPUUtilization --dimensions "Name=InstanceId,Value=$id" --start-time "$(iso "$since")" \
  --end-time "$(iso "$now")" --period 3600 --statistics Average Maximum SampleCount --output text \
  --query 'Datapoints[].[Timestamp,Average,Maximum,SampleCount]' </dev/null) || {
  # stderr сборщик глушит: без строки отказ AWS не отличить от выключенного стенда.
  logger -t monitoring "hostload-cloudwatch: $id — ошибка AWS CLI (вход, право GetMetricStatistics, id)" 2>/dev/null
  exit 1
}

while read -r t avg max n; do
  [ -n "$n" ] || continue # пустой ответ: строка None или ничего
  t=$(date -d "$t" +%s) || continue
  LC_ALL=C awk -v t="$t" -v a="$avg" -v m="$max" -v n="$n" \
    'BEGIN { printf "%d\t%.1f\t%.1f\t\t\t\t%d\n", t - t % 3600, a, m, n }'
done <<<"$out" | sort -n
